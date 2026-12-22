// -----------------------------------------------------------------------------
// int_negate — fixed 32-bit two's-complement negation.
//   in:  handle on RS (top)
//   out: RV = -value (inline int). Negating INT_MIN wraps to itself (standard
//        two's-complement; no overflow trap).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

int_negate:
    preamble_args(1, 0)
    rs_peek(W0)
    jsr int_load_a               // B0..B3 = value
    jsr neg_b0
    jmp int_post_b0              // RV = the INT in B0..B3; return
