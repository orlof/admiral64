// -----------------------------------------------------------------------------
// int_sub — fixed 32-bit subtraction (wraps mod 2^32; no overflow trap).
//   in:  2 handles on RS — a (deeper), b (top)
//   out: RV = a - b (inline int).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

int_sub:
    jsr int_enter2               // a → B0..B3, b → B4..B7; both off RS
    sec
    lda B0
    sbc B4
    sta B0
    lda B1
    sbc B5
    sta B1
    lda B2
    sbc B6
    sta B2
    lda B3
    sbc B7
    sta B3
    jmp alloc_int_b0             // RV = the INT in B0..B3
