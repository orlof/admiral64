// -----------------------------------------------------------------------------
// tuple.asm — TYPE_TUPLE constructor. Everything else lives in array.asm.
//
// Tuples are immutable, fixed-length sequences of handles: `tuple_from_rs`
// builds one from the items on RS, and from that point on it is treated as
// immutable. Element access is array.asm's (`tuple_set_leaf`, `array_at_w`).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "array.asm"

// -----------------------------------------------------------------------------
// tuple_from_rs — the top N items of RS as a TYPE_TUPLE, the deepest first.
// seq_from_rs   — the same as an object of type X (the two-slot lazy targets
//                 TYPE_REF / TYPE_SUB: alloc_ref, alloc_sub).
//   in:  A = N (0..255). RS: [.., item 0, .., item N-1].
//   out: RV = the tuple; the N items are off RS.
//   clobbers: A, X, Y, W0..W3, B1. No frame.
// The items root themselves until the tuple exists; nothing allocates after
// that, so the tuple needs no root while it is filled — and every slot is
// filled before anything else can allocate (the allocator leaves them as
// they are).
// -----------------------------------------------------------------------------
tuple_from_rs:
    ldx #TYPE_TUPLE
seq_from_rs:
    sta B1                       // B1 = items left: RS top is item B1 - 1
    jsr _array_alloc_init        // RV = the tuple (keeps the W/B file)
    jsr rv_to_w0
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
