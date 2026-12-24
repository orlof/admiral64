// -----------------------------------------------------------------------------
// assign.asm — runtime support for admiral-style deferred-eval evaluation.
//
// Lazy handle types (defs.asm):
//   TYPE_NAME   — a bare name reference. eval → scope_find(name).
//   TYPE_REF    — `obj.attr`. Payload = (receiver, name_str). 2-handle array.
//                  eval → dict_proto(receiver, name): the prototype chain.
//                  assign → sub_write(receiver, name, value).
//   TYPE_SUB    — `obj[i]`. Payload = (container, index). 2-handle array.
//                  eval → sub_read(container, index).
//                  assign → sub_write(container, index, value).
//   TYPE_TUPLE  — used both as a value and as an LHS pattern. assign on a
//                  tuple recursively unpacks the corresponding RHS sequence.
//
// GC: TYPE_REF / TYPE_SUB use the same 2-handle payload shape as a 2-tuple,
// so gc_mark walks them like any other container.
//
// `eval` is the universal "give me a value" call — it's idempotent on
// already-evaluated handles (TYPE_INT, TYPE_LIST, ...) so call sites can
// be sprinkled defensively without worrying about double-eval.
//
// `assign` consumes a target handle (TYPE_NAME / TYPE_REF / TYPE_SUB /
// TYPE_TUPLE) and a value handle. For TYPE_TUPLE targets, it arity-checks
// against the value's payload and recursively assigns each pair, so
// `a, (b, c) = (1, (2, 3))` works in a single call.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"
#import "int_util.asm"
#import "array.asm"
#import "scope.asm"
#import "dict.asm"

// =============================================================================
// alloc_ref — allocate a TYPE_REF for `receiver.name`.
//   in:  RS depth 1 = receiver, depth 0 = name.
//   out: RV = new TYPE_REF handle. Args consumed.
// V4'.
// =============================================================================
alloc_ref:
    preamble_args(2, 0)
    lda #2
    ldx #TYPE_REF
    jsr _array_alloc_init
    jmp _altgt_finish

// =============================================================================
// alloc_sub — allocate a TYPE_SUB for `container[index]`.
//   in:  RS depth 1 = container, depth 0 = index.
//   out: RV = new TYPE_SUB handle. Args consumed.
// V4'.
// =============================================================================
alloc_sub:
    preamble_args(2, 0)
    lda #2
    ldx #TYPE_SUB
    jsr _array_alloc_init

_altgt_finish:
    rs_push(RV)
    jsr rv_to_w0

    rs_peek_at(W1, 2)
    lda #0
    jsr tuple_set_leaf

    rs_peek_at(W1, 1)
    lda #1
    jsr tuple_set_leaf

    jmp postamble

// =============================================================================
// eval — universal "force this handle into a concrete value". Idempotent on
// already-evaluated types so call sites can be sprinkled freely.
//   in:  RS top: handle.
//   out: RV = value handle. Arg consumed.
//
// Dispatch:
//   TYPE_NAME   → scope_find(name)
//   TYPE_REF    → the attribute along the prototype chain (dict_proto)
//   TYPE_SUB    → sub_read on (container, index)
//   TYPE_TUPLE with FLAG_LAZY → its items are forced in place, the flag goes
//   anything else → return as-is (no-op).
//
// Negative integer indices on list/tuple containers normalize to len+i,
// matching Python semantics (`a[-1]`).
// V4'.
// =============================================================================
eval:
    // A value — everything but the four lazy types — goes straight back with
    // no frame: every operand of every operator passes through here.
    .errorif TYPE_SUB != TYPE_REF + 1 || TYPE_NAME != TYPE_REF + 2, "eval: REF, SUB, NAME must be consecutive"
    .errorif TYPE_TUPLE > TYPE_REF, "eval: TYPE_TUPLE must be below TYPE_REF"
    jsr rs_pop_rv
// eval_rv — the same for a handle in RV (RS is not involved for a value).
//   clobbers A, Y for a value; a lazy one goes through the V4' path below.
eval_rv:
    .errorif H_FLAGS != H_TYPE + 1, "eval_rv: H_FLAGS follows H_TYPE"
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_TUPLE
    beq _ev_tup
    cmp #TYPE_REF
    bcc _ev_value
    cmp #TYPE_NAME + 1
    bcc _ev_push
_ev_value:
    rts                              // RV = the handle
_ev_tup:
    // A tuple is a value unless the parser built it from items that may be
    // lazy (FLAG_LAZY: led_comma, nud_lparen) and nobody has forced it yet.
    iny
    lda (RV),y
    and #FLAG_LAZY
    beq _ev_value

_ev_push:
    jsr rs_push_rv
_ev_lazy:
    preamble_args(1, 0)
    jsr rs_peek_w0_type

    cmp #TYPE_NAME
    beq _ev_name
    cmp #TYPE_TUPLE
    bne _ev_sub                      // REF / SUB; A = which
    jmp _ev_tuple

_ev_name:
    // The name's bytes are its payload: scope_find takes them from there.
    jsr deref_W0_len_b0              // W2 = bytes, B0:B1 = length
    jsr scope_find                   // RV = value (ERR_NAME if unbound)
    jmp postamble

// _pair_unpack — W0 = a REF/SUB handle (a 2-slot payload).
//   out: W0 = slot 0 (receiver / container), W1 = slot 1 (name / index).
//   clobbers: A, X, Y, W2.
_pair_unpack:
    jsr deref_W0_to_W2
    ldy #0
    lda (W2),y
    sta W0
    iny
    lda (W2),y
    sta W0+1
    iny
    lda (W2),y
    sta W1
    iny
    lda (W2),y
    sta W1+1
    rts

_ev_sub:
    pha                              // REF or SUB
    rs_pop(W0)                       // W0 = REF/SUB handle
    jsr _pair_unpack                 // W0 = container, W1 = index / key / name
    pla
    cmp #TYPE_REF
    beq _ev_ref
    jsr sub_read
_ev_post:
    jmp postamble
_ev_ref:
    // `obj.attr`: the value along the prototype chain, as led_dot reads it
    // (dict_attr). led_dot builds a REF for a dict only, so no type check.
    jsr dict_key
    jsr dict_proto                   // Z set: absent
    bne _ev_post
    jmp postamble_return_none

// -----------------------------------------------------------------------------
// sub_read — the value of `container[key]`.
//   in:  W0 = container, W1 = the key / index handle.
//   out: RV = the element; for a STR a fresh 1-char string; for a DICT the
//        value of its own entry (no prototype chain: that is `obj.attr`,
//        dict_attr), NONE when the key is absent.
//   panics: ERR_TYPE (no container, index not an INT), ERR_INDEX.
//   clobbers: W0..W3, B0..B6 — never B7. No frame: led_lbrack reads through
//   here without building a TYPE_SUB first. Only the STR path allocates,
//   after the byte is read, so nothing needs rooting.
// -----------------------------------------------------------------------------
sub_read:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_DICT
    beq _sr_dict
    cmp #TYPE_STR
    beq _sr_str
    cmp #TYPE_LIST
    beq _sr_arr
    cmp #TYPE_TUPLE
    beq _sr_arr
    jmp panic_type

_sr_dict:
    jsr dict_search                  // Z set: absent. The dict's own entries
    beq !+                           // only — `IN`, KEYS and LEN see no more;
    jmp dict_pair_val                // the prototype chain is `O.A`'s
!:
    jmp rv_none                      // an absent key reads as NONE

_sr_arr:
    jsr array_index                  // A:X = index: an INT, normalised, in range
    jsr array_at_w
    sta RV
    stx RV+1
_sr_rts:
    rts

_sr_str:
    // STR subscript: the byte at the index becomes a fresh 1-char string.
    // The byte is read before the allocation, so the container needs no
    // rooting and no second deref.
    jsr array_index                  // B5:B6 = index (checked), W2 = payload
    clc
    lda W2
    adc B5
    sta W2
    lda W2+1
    adc B6
    sta W2+1
    ldy #0
    lda (W2),y
    sta B0
    jmp str_alloc_1_b0               // RV = 1-char STR

// _ev_tuple — force every element in-place. After this, the tuple holds value
// handles instead of lazy ones and FLAG_LAZY is cleared.
//
// Mirrors admiral's :eval_tuple at parser.dasm16's eval dispatch — see
// stdlib.dasm16:259 in the DCPU port.
_ev_tuple:
    rs_peek(W0)                       // W0 = tuple handle
    jsr deref_W0_len_b0                            // B0:B1 = N (word)

    lda #0
    sta B2
    sta B3                            // B2:B3 = i (word)

_ev_tup_loop:
    // Loop while i < N (16-bit unsigned compare).
    lda B2
    cmp B0
    lda B3
    sbc B1
    bcs _ev_tup_done

    // W3 = payload + 2*i.
    lda B2
    ldx B3
    jsr slot_w2                  // W3 = W2 + 2*index

    // Load tuple[i] → W1.
    ldy #0
    lda (W3),y
    sta W1
    iny
    lda (W3),y
    sta W1+1

    rs_push(W1)
    jsr eval                          // RV = forced value (consumes 1)

    // Re-deref tuple (eval may alloc).
    jsr rs0_deref_w2

    // W3 = payload + 2*i (recompute — W2 just refreshed).
    lda B2
    ldx B3
    jsr slot_w2                  // W3 = W2 + 2*index

    ldy #0
    lda RV
    sta (W3),y
    iny
    lda RV+1
    sta (W3),y

    // i++ (16-bit).
    inc B2
    bne !+
    inc B3
!:
    jmp _ev_tup_loop

_ev_tup_done:
    rs_peek(W0)
    ldy #H_FLAGS
    lda (W0),y
    and #$FF - FLAG_LAZY               // a value from now on: no walk again
    sta (W0),y
    jmp postamble_pop_rv               // RV = the tuple itself

// =============================================================================
// assign — generic lvalue write. Dispatches on target's H_TYPE.
//   in:  RS depth 1 = target, depth 0 = value.
//   out: side effect; both args consumed.
//
//   TYPE_NAME / TYPE_STR → scope_set(name, value)
//   TYPE_REF             → dict_set(receiver, name, value)
//   TYPE_SUB             → sub_write (list slot or dict_set)
//   TYPE_TUPLE           → arity-check & recurse pairwise
//   else                 → ERR_TYPE.
// Preserves W0..W3 / B0..B7 (the name path uses none of them, the rest is
// V4'); RV is not kept.
//
// assign_x — the same for a caller that keeps nothing in W0..W3 / B0..B6 (B7
// is kept): a name that is bound in the current scope — a loop variable from
// the second iteration on — is updated in its pair through dict_find, with
// no frame at all. Anything else is `assign`.
// =============================================================================
assign_x:
    jsr rs_peek2_w0_w1               // W0 = the target
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_NAME
    bne assign
    jsr name_find
    beq assign                       // not bound here yet: dict_set inserts
    jsr pair_put_rs                  // the value, off RS, into the pair
    jmp _rs_inc_rsp                  // the target

// name_find — the entry of a name in the current scope (not its parents).
//   in:  W0 = a TYPE_NAME (or TYPE_STR) handle.
//   out: as dict_find — Z = 1: not bound there; else RV = the entry's index,
//        W1 = the scope's block (dict_pair / dict_pair_val / pair_put_rs).
//   clobbers: dict_find's — W0..W3, B0..B6; B7 is kept. No frame.
name_find:
    jsr deref_W0_len_b0              // W2 = the name's bytes, B0:B1 = length
    lda #0
    sta B6                           // dict_find: a string key, by its bytes
    lda CURRENT_SCOPE
    sta W0
    lda CURRENT_SCOPE+1
    sta W0+1
    jmp dict_find
assign:
    // A plain name, the usual target, goes straight to scope_set: no frame
    // here (scope_set builds none either; dict_set's is the only one).
    ldy #2
    lda (RSP),y
    sta RV
    iny
    lda (RSP),y
    sta RV+1                         // RV = the target (RS[1])
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_NAME
    beq _as_name
    cmp #TYPE_STR
    bne _as_other
_as_name:
    jmp scope_set                    // RS is already [name, value]

_as_other:
    preamble_args(2, 0)

    rs_peek_at(W0, 1)
    ldy #H_TYPE
    lda (W0),y

    cmp #TYPE_REF
    beq _as_sub                      // `obj.attr = v` is `obj["attr"] = v`
!next:
    cmp #TYPE_SUB
    beq _as_sub
!next:
    cmp #TYPE_TUPLE
    bne !err+
    jmp _as_tuple
!err:
    jmp panic_type

_as_sub:
    rs_pop(W3)                       // W3 = value
    rs_pop(W0)                       // W0 = REF/SUB target
    jsr _pair_unpack                 // W0 = container, W1 = index / key / name
    rs_push(W0)
    rs_push(W1)
    rs_push(W3)
    jsr sub_write
    jmp postamble

// -----------------------------------------------------------------------------
// sub_write — `container[key] = value` (and `obj.attr = value`: the key is
// the name as a string).
//   in:  RS: [container, key, value] — all consumed.
//   LIST: the key is an index (array_index: an INT, negative from the end,
//   ERR_INDEX outside the list); DICT: dict_set. Anything else: ERR_TYPE.
//   clobbers: W0..W3, B0..B6 — never B7. No frame: a list slot is
//   written in place, a dict goes through dict_set_x. led_lbrack writes
//   `c[i] = v` through here without a TYPE_SUB.
// -----------------------------------------------------------------------------
sub_write:
    ldy #4
    lda (RSP),y
    sta W0
    iny
    lda (RSP),y
    sta W0+1                         // W0 = the container
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_DICT
    bne !+
    jmp dict_set_x                   // RS is [dict, key, value] already
!:
    cmp #TYPE_LIST
    beq !+
    jmp panic_type
!:
    jsr rs_pop_w3                    // the value
    jsr rs_pop_w1                    // the index
    jsr rs_pop_w0
    jsr array_index                  // B5:B6 = index: an INT, normalised, in range
    lda W3
    sta W1
    lda W3+1
    sta W1+1                         // W1 = value (the index handle is done with)
    lda B5
    ldx B6
    jmp array_set_leaf_w

_as_tuple:
    rs_peek_at(W0, 0)                // value
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_TUPLE
    beq _as_tup_lens
    cmp #TYPE_LIST
    beq _as_tup_lens
    jmp panic_type

_as_tup_lens:
    jsr rs1_deref_w2
    sta B0
    rs_peek_at(W0, 0)
    jsr deref_W0_to_W2
    cmp B0
    beq _as_tup_loop_init
    jmp panic_arity

_as_tup_loop_init:
    lda #0
    sta B1

_as_tup_loop:
    lda B1
    cmp B0
    beq _as_tup_done

    jsr rs1_deref_w2
    lda B1
    asl
    tay
    lda (W2),y
    sta W3
    iny
    lda (W2),y
    sta W3+1

    rs_peek_at(W0, 0)
    jsr deref_W0_to_W2
    lda B1
    asl
    tay
    lda (W2),y
    sta W1
    iny
    lda (W2),y
    sta W1+1

    rs_push(W3)
    rs_push(W1)
    jsr assign

    inc B1
    jmp _as_tup_loop

_as_tup_done:
    jmp postamble
