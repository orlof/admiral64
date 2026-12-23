// -----------------------------------------------------------------------------
// tuple.asm — TYPE_TUPLE allocator. Everything else lives in seq.asm.
//
// Tuples are immutable, fixed-length sequences of handles. Construction:
//   1. `tuple_alloc(N)` (A = N) → RV = handle, payload zeroed.
//   2. Caller rs_push(RV) immediately to root.
//   3. Caller writes children via `tuple_set_leaf` (= seq_set_leaf alias).
//   4. From this point on the tuple is treated as immutable.
//
// `tuple_get`, `tuple_len`, `tuple_set_leaf` are all aliases for their
// `seq_*` counterparts in seq.asm — see that file for documentation.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "array.asm"

tuple_alloc:
    preamble_args(0, 0)
    ldx #TYPE_TUPLE
    jsr _array_alloc_init        // A = N (preserved by preamble)
    jmp postamble

// -----------------------------------------------------------------------------
// tuple_from_rs — the top N items of RS as a TYPE_TUPLE, the deepest first.
//   in:  A = N (0..255). RS: [.., item 0, .., item N-1].
//   out: RV = the tuple; the N items are off RS.
//   clobbers: A, X, Y, W0..W3, B0, B1. No frame.
// The items root themselves until the tuple exists; nothing allocates after
// that, so the tuple needs no root while it is filled.
// -----------------------------------------------------------------------------
tuple_from_rs:
    ldx #TYPE_TUPLE
    jsr _array_alloc_init        // RV = the tuple, B0 = N
    jsr rv_to_w0
    lda B0
    sta B1                       // B1 = items left: RS top is item B1 - 1
_tfr_loop:
    lda B1
    beq _tfr_done
    dec B1
    jsr rs_pop_w1
    lda B1
    jsr tuple_set_leaf           // W0 = tuple, W1 = item, A = index
    jmp _tfr_loop
_tfr_done:
    rts
