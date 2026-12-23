// -----------------------------------------------------------------------------
// assign.asm — runtime support for admiral-style deferred-eval evaluation.
//
// Lazy handle types (defs.asm):
//   TYPE_NAME   — a bare name reference. eval → scope_find(name).
//   TYPE_REF    — `obj.attr`. Payload = (receiver, name_str). 2-handle array.
//                  eval → sub_read(receiver, name).
//                  assign → dict_set(receiver, name, value).
//   TYPE_SUB    — `obj[i]`. Payload = (container, index). 2-handle array.
//                  eval → list/dict_get(container, index).
//                  assign → list/dict_set(container, index, value).
//   TYPE_TUPLE  — used both as a value and as an LHS pattern. assign on a
//                  tuple recursively unpacks the corresponding RHS sequence.
//
// GC: TYPE_REF / TYPE_SUB use the same 2-handle payload shape as a 2-tuple,
// so gc_mark walks them via the existing tuple tracer.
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
//   TYPE_REF    → sub_read(receiver, name)
//   TYPE_SUB    → list_get / dict_get on (container, index)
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
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_TUPLE
    beq _ev_push
    cmp #TYPE_REF
    bcc _ev_value
    cmp #TYPE_NAME + 1
    bcc _ev_push
_ev_value:
    rts                              // RV = the handle

_ev_push:
    jsr rs_push_rv
_ev_lazy:
    preamble_args(1, 0)
    jsr rs_peek_w0_type

    cmp #TYPE_NAME
    beq _ev_name
    cmp #TYPE_TUPLE
    bne _ev_sub                      // REF (`obj.attr` is `obj["attr"]`) / SUB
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
    rs_pop(W0)                       // W0 = REF/SUB handle
    jsr _pair_unpack                 // W0 = container, W1 = index / key / name
    jsr sub_read
    jmp postamble

// -----------------------------------------------------------------------------
// sub_read — the value of `container[key]` (and of `obj.attr`: the key is the
// name as a string).
//   in:  W0 = container, W1 = the key / index handle.
//   out: RV = the element; for a STR a fresh 1-char string; for a DICT the
//        value along the prototype chain, NONE when the key is absent.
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
    jsr dict_key
    jsr dict_proto                   // Z set: absent
    bne _sr_rts
    jmp rv_none                      // an absent attribute/key reads as NONE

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
// handles instead of lazy ones. Idempotent (TYPE_INT etc. eval to themselves).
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
    jmp postamble_pop_rv               // RV = the tuple itself

// =============================================================================
// assign — generic lvalue write. Dispatches on target's H_TYPE.
//   in:  RS depth 1 = target, depth 0 = value.
//   out: side effect; both args consumed.
//
//   TYPE_NAME / TYPE_STR → scope_set(name, value)
//   TYPE_REF             → dict_set(receiver, name, value)
//   TYPE_SUB             → list_set or dict_set
//   TYPE_TUPLE           → arity-check & recurse pairwise
//   else                 → ERR_TYPE.
// Preserves W0..W3 / B0..B7 (the name path uses none of them, the rest is
// V4'); RV is not kept.
// =============================================================================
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

    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_LIST
    beq _as_sub_list
    cmp #TYPE_DICT
    beq _as_sub_dict
    jmp panic_type

_as_sub_list:
    jsr array_index                  // B5:B6 = index: an INT, normalised, in range
    lda W3
    sta W1
    lda W3+1
    sta W1+1                         // W1 = value (the index handle is done with)
    lda B5
    ldx B6
    jsr array_set_leaf_w
    jmp postamble

_as_sub_dict:
    rs_push(W0)
    rs_push(W1)
    rs_push(W3)
    jsr dict_set
    jmp postamble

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
