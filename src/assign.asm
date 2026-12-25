// -----------------------------------------------------------------------------
// assign.asm — the lazy targets, and reading and writing through them.
//
// The parser does the common cases itself, with no object in between: a name
// that is only read, `NAME = expr`, `NAME op= expr`, `o.a = expr`,
// `c[i] = expr` (nud_name, led_dot, led_lbrack). Everything else that may be
// an assignment target — `o.a += 1`, `c[i] += 1`, an item of `A, B = ...`, a
// FOR target, DEL's operand — is one of the lazy types (defs.asm):
//
//   TYPE_NAME   a bare name: a string's layout, the name's bytes.
//   TYPE_REF    `obj.attr`: two slots, (obj, name string). obj is a dict.
//   TYPE_SUB    `c[i]`: two slots, (container, index / key).
//   TYPE_TUPLE  with FLAG_LAZY: a comma or parenthesis tuple whose items may
//               be lazy — a value once `eval` has forced them, a pattern when
//               it is the target of `assign`.
//
// `eval` turns one into its value, `assign` stores a value through one.
// sub_read / sub_write are the subscript itself, shared with the parser's
// direct paths.
//
// **Nothing in this file builds a frame.** Every routine runs in its caller's
// register file — expression or statement context, where W0..W3 / B0..B6 are
// scratch — and keeps B7 (an rbp, a counter). The walk over a tuple keeps its
// index on the HW stack and the tuple on RS.
//
// **A lazy object never becomes a value**: nothing stores one in a container
// or binds a name to one — `eval` would take it for a target and read through
// it. So a name that `assign` binds for the first time gets a TYPE_STR copy
// of the name as its key (_as_new), never the TYPE_NAME itself.
//
// GC: TYPE_REF / TYPE_SUB are two-slot containers, marked like a 2-tuple.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"
#import "int_util.asm"
#import "array.asm"
#import "tuple.asm"
#import "scope.asm"
#import "dict.asm"

// =============================================================================
// alloc_ref — a TYPE_REF for `obj.name`.   RS: [obj, name]
// alloc_sub — a TYPE_SUB for `c[index]`.   RS: [container, index]
//   out: RV = the new object; the two are off RS.
//   clobbers: A, X, Y, W0..W3, B1 (tuple_from_rs with another type).
// =============================================================================
alloc_ref:
    ldx #TYPE_REF
    .byte $2C                        // BIT abs: skip the ldx
alloc_sub:
    ldx #TYPE_SUB
    lda #2
    jmp seq_from_rs

// _pair_unpack — W0 = a REF / SUB handle.
//   out: W0 = slot 0 (obj / container), W1 = slot 1 (name / index).
//   clobbers: A, X, Y, W2.
_pair_unpack:
    .errorif W1 != W0 + 2, "_pair_unpack: one 4-byte copy into W0 / W1"
    jsr deref_W0_to_W2
    ldy #3
!:  lda (W2),y
    sta W0,y
    dey
    bpl !-
    rts

// name_find — the entry of a name in the current scope (not its parents).
//   in:  W0 = a TYPE_NAME handle.
//   out: as dict_find — Z = 1: not bound there, RV = the place it belongs at;
//        else RV = the entry's place. W1 = the scope's block (dict_slot /
//        dict_val / dict_put_rs). B0:B1 = the name's length.
//   clobbers: dict_find's — W0..W3, B0..B6; B7 is kept.
name_find:
    jsr deref_W0_len_b0              // W2 = the name's bytes, B0:B1 = length
    lda #0
    sta B6                           // dict_find: a string key, by its bytes
    lda CURRENT_SCOPE
    sta W0
    lda CURRENT_SCOPE+1
    sta W0+1
    jmp dict_find

// -----------------------------------------------------------------------------
// _ev_tup — eval's tuple: RV = a TYPE_TUPLE, Y = H_TYPE.
// A lazy one (FLAG_LAZY): every item is forced where it lies, then the tuple
// is a value (the flag goes: no walk again). The tuple waits on RS — an
// item's read may allocate —, the index on the HW stack; a tuple inside it
// is one more turn of this on the HW stack (3 bytes a level, and no deeper
// than the brackets that built it). tuple_from_rs made it: 255 items at most.
// -----------------------------------------------------------------------------
_ev_tup:
    iny
    lda (RV),y
    and #FLAG_LAZY
    beq _ev_tup_rts                  // a value already
    jsr rs_push_rv                   // RS: [tuple]
    lda #0
_ev_tl:
    pha                              // the index
    jsr rs_peek_w0                   // W0 = the tuple
    jsr block_w0_to_w2               // A = its item count
    tsx
    cmp $0101,x
    beq _ev_td
    pla
    pha
    ldx #0
    jsr array_at_w                   // A:X = item i
    jsr _rv_set_ax
    jsr eval_rv                      // RV = its value
    jsr rs_peek_w0
    lda RV
    sta W1
    lda RV+1
    sta W1+1
    pla
    pha
    jsr tuple_set_leaf               // item i = the value
    pla
    clc
    adc #1
    bne _ev_tl                       // always: 255 items at most
_ev_td:
    pla
    jsr rs_pop_rv                    // RV = the tuple itself
    ldy #H_FLAGS
    lda (RV),y
    and #$FF - FLAG_LAZY
    sta (RV),y
_ev_tup_rts:
    rts

// =============================================================================
// eval — force a handle into a value.
//
//   eval      RS top (taken off)     → RV
//   eval_rv   RV                     → RV; RS is not involved
//   eval_top  RS top, forced in place → RS top = RV = the value: for a LED
//             that goes on with its left operand on RS
//
//   TYPE_NAME   the value bound to the name (scope_find; ERR_NAME)
//   TYPE_REF    the attribute along the prototype chain; NONE when absent
//   TYPE_SUB    sub_read
//   TYPE_TUPLE with FLAG_LAZY: its items are forced in place, the flag goes
//   anything else is a value already — a small INT (an odd word) by its
//   bit 0, before anything is read through it —: a few tests, nothing
//   touched but A and Y.
//
//   clobbers (a lazy handle only): W0..W3, B0..B6. B7 is kept.
// A REF / SUB / NAME is read without being rooted: nothing allocates before
// its parts are in registers, and of the reads only the 1-char string of a
// string subscript allocates, after its byte is read.
// =============================================================================
eval_top:
    .errorif TYPE_SUB != TYPE_REF + 1 || TYPE_NAME != TYPE_REF + 2, "eval: REF, SUB, NAME must be consecutive"
    .errorif TYPE_TUPLE > TYPE_REF, "eval: TYPE_TUPLE must be below TYPE_REF"
    jsr rs_peek_rv
    jsr rv_type
    cmp #TYPE_TUPLE
    beq _et_force
    cmp #TYPE_REF
    bcc _ev_rts
    cmp #TYPE_NAME + 1
    bcs _ev_rts
_et_force:
    jsr eval_rv                      // (the operand stays on RS meanwhile)
    ldy #0
    lda RV
    sta (RSP),y
    iny
    lda RV+1
    sta (RSP),y
_ev_rts:
    rts

eval:
    jsr rs_pop_rv
eval_rv:
    .errorif H_FLAGS != H_TYPE + 1, "eval_rv: H_FLAGS follows H_TYPE"
    lda RV
    lsr
    bcs _ev_rts                      // a small INT: a value, and no handle
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_TUPLE
    beq _ev_tup
    cmp #TYPE_REF
    bcc _ev_rts
    cmp #TYPE_NAME
    beq _ev_name
    bcs _ev_rts
    pha                              // REF or SUB
    jsr rv_to_w0
    jsr _pair_unpack                 // W0 = obj / container, W1 = name / index
    pla
    cmp #TYPE_REF
    beq _ev_ref
    // fall through: TYPE_SUB

// -----------------------------------------------------------------------------
// sub_read — the value of `container[key]`.
//   in:  W0 = container, W1 = the key / index handle.
//   out: RV = the element; for a STR a fresh 1-char string; for a DICT the
//        value of its own entry (no prototype chain: that is `obj.attr`,
//        dict_attr), NONE when the key is absent.
//   panics: ERR_TYPE (no container, index not an INT), ERR_INDEX.
//   clobbers: W0..W3, B0..B6 — never B7. led_lbrack reads through here
//   without building a TYPE_SUB first. Only the STR path allocates, after
//   the byte is read, so nothing needs rooting.
// -----------------------------------------------------------------------------
sub_read:
    jsr w0_type
    cmp #TYPE_DICT
    beq _sr_dict
    cmp #TYPE_STR
    beq _sr_str
    cmp #TYPE_LIST
    beq _sr_arr
    cmp #TYPE_TUPLE
    beq _sr_arr
_sr_type:
    jmp panic_type

_ev_name:
    jsr rv_to_w0
    jsr deref_W0_len_b0              // W2 = the name's bytes, B0:B1 = length
    jmp scope_find                   // RV = the value

// `obj.attr`: the value along the prototype chain, as led_dot reads it
// (dict_attr). led_dot builds a REF for a dict only, so no type check.
_ev_ref:
    jsr dict_key
    jsr dict_proto                   // Z set: absent
    beq _sr_none
    rts

_sr_dict:
    jsr dict_search                  // Z set: absent. The dict's own entries
    beq _sr_none                     // only — `IN`, KEYS and LEN see no more;
    jmp dict_val                     // the prototype chain is `O.A`'s
_sr_none:
    jmp rv_none                      // an absent key reads as NONE

_sr_arr:
    jsr array_index                  // A:X = index: an INT, normalised, in range
    jsr array_at_w
    jmp _rv_set_ax

_sr_str:
    jsr array_index                  // A:X = the index (checked), W2 = payload
    jmp str_char                     // RV = that byte as a 1-char string

// -----------------------------------------------------------------------------
// sub_write — `container[key] = value` (and `obj.attr = value`: the key is
// the name as a string).
//   in:  RS: [container, key, value] — all consumed.
//   out: W0 = the value.
//   LIST: the key is an index (array_index: an INT, negative from the end,
//   ERR_INDEX outside the list); DICT: dict_set_x. Anything else: ERR_TYPE.
//   clobbers: W0..W3, B0..B6 — never B7. A list slot is written in place.
//   led_lbrack writes `c[i] = v` through here without a TYPE_SUB.
// -----------------------------------------------------------------------------
sub_write:
    ldy #4
    jsr rs_peek_at_w0                // W0 = the container
    jsr w0_type
    cmp #TYPE_DICT
    bne !+
    jmp dict_set_x                   // RS is [dict, key, value] already
!:
    cmp #TYPE_LIST
    bne _sr_type
    ldy #2
    jsr rs_peek_at_w1                // W1 = the index
    jsr array_index                  // B5:B6 = it: an INT, normalised, in range
    jsr rs_peek_w1                   // W1 = the value
    lda B5
    ldx B6
    jsr array_set_leaf_w
    jsr rs_pop_w0                    // W0 = the value
    jmp rs_drop2                     // the index, the list

// =============================================================================
// assign — store a value through a target.
//   in:  RS: [target, value] — both consumed.
//   out: W0 = the value (_assign_rv).
//
//   TYPE_NAME    the name in the current scope: its entry gets the value —
//                one search, nothing allocated — or, for a name that is not
//                bound there yet, a new entry at the place the search missed
//                at, with a TYPE_STR copy of the name as the key.
//   TYPE_REF     `obj.attr = v`   — sub_write with the name as the key
//   TYPE_SUB     `c[i] = v`       — sub_write
//   TYPE_TUPLE   a pattern: the value is a tuple or a list of the same
//                length (ERR_ARITY), assigned item by item — a pattern
//                inside a pattern is one more turn of this on the HW stack.
//   anything else is ERR_TYPE — a string too: `"X" = 1` binds nothing.
//
//   clobbers: W0..W3, B0..B6, RV. B7 is kept.
// =============================================================================
assign:
    .errorif (TYPE_REF & 1) != 0 || TYPE_SUB != TYPE_REF + 1, "assign: REF / SUB differ in bit 0 only"
    ldy #2
    jsr rs_peek_at_w0                // W0 = the target
    jsr w0_type
    cmp #TYPE_NAME
    beq _as_name
    cmp #TYPE_TUPLE
    beq _as_tuple
    ora #1
    cmp #TYPE_SUB
    bne _as_type

    // REF / SUB: RS [target, value] → [container, key, value].
    jsr _pair_unpack                 // W0 = container, W1 = index / key / name
    jsr rs_pop_w3                    // the value
    jsr _rs_inc_rsp                  // the target (nothing allocates until the
    jsr rs_push_w0                   //   three are back)
    jsr rs_push_w1
    jsr rs_push_w3
    jmp sub_write

_as_name:
    jsr name_find
    beq _as_new
    jsr dict_put_rs                  // the value, off RS, into the entry
    jmp _rs_inc_rsp                  // the target

// A name that is not bound in this scope yet. Its key is a string of its
// own: the TYPE_NAME may be used as a target again (a FOR target is, every
// turn), and a lazy object must not get into a dict (see the top).
_as_new:
    lda RV
    pha
    lda RV+1
    pha                              // the place the name belongs at waits
    ldy #2
    jsr rs_peek_at_w0                // W0 = the name (on RS: rooted)
    lda #0
    sta B2
    sta B3                           // from its first byte; B0:B1 = its length
    jsr str_part                     // RV = the key
    jsr rs_pop_w0                    // the value — nothing allocates until it
    jsr _rs_inc_rsp                  //   is back on RS; the target
    rs_push(CURRENT_SCOPE)
    jsr rs_push_rv
    jsr rs_push_w0                   // RS: [scope, key, value]
    pla
    tax
    pla                              // A:X = the place
    jmp dict_ins_x                   // W0 = the value; B7 is kept

_as_type:
    jmp panic_type
_as_arity:
    jmp panic_arity

_as_tuple:
    jsr rs_peek_w1                   // W1 = the value
    jsr w1_type
    cmp #TYPE_TUPLE
    beq !+
    cmp #TYPE_LIST
    bne _as_type
!:
    // The same number of items on both sides, as words. The index below is
    // a byte: a pattern has 255 items at most (tuple_from_rs), and a tuple
    // of more is none.
    jsr block_w0_to_w2               // W2 = the pattern's block
    jsr deref_W1_to_W3               // A:X = the value's length
    ldy #O_LEN
    cmp (W2),y
    bne _as_arity
    iny
    txa
    cmp (W2),y
    bne _as_arity
    tax
    bne _as_type
_as_tl:                              // A = the index (0 at first)
    pha
    ldy #2
    jsr rs_peek_at_w0                // W0 = the pattern
    jsr block_w0_to_w2               // A = its item count
    tsx
    cmp $0101,x
    beq _as_td
    pla
    pha
    ldx #0
    jsr array_at_w                   // A:X = target i
    jsr rs_push_const_ax             // RS: [pattern, value, target i]
    ldy #2
    jsr rs_peek_at_w0                // W0 = the value
    pla
    pha
    ldx #0
    jsr array_at_w
    jsr rs_push_const_ax             // RS: [pattern, value, target i, value i]
    jsr assign
    pla
    clc
    adc #1
    bne _as_tl                       // always: 255 items at most
_as_td:
    pla
    jsr rs_pop_w0                    // W0 = the value
    jmp _rs_inc_rsp                  // the pattern
