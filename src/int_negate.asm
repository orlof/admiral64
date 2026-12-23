// -----------------------------------------------------------------------------
// int_negate — fixed 32-bit two's-complement negation.
//   in:  handle on RS (top): an INT, or a BOOL as 1 / 0 (else ERR_TYPE)
//   out: RV = -value (inline int). Negating INT_MIN wraps to itself (standard
//        two's-complement; no overflow trap).
// No frame, like the binary integer operations: W0 and B0..B3 of the caller
// are clobbered (unary minus in an expression, ABS and INT at their end).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

int_negate:
    jsr rs_pop_w0
    jsr int_load_a               // B0..B3 = value
    jsr neg_b0
    jmp alloc_int_b0             // RV = the INT in B0..B3
