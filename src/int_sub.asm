// -----------------------------------------------------------------------------
// int_sub — fixed 32-bit subtraction (wraps mod 2^32; no overflow trap).
//   in:  2 value words on RS — a (deeper), b (top)
//   out: RV = a - b.
//
// Two small INTs are subtracted as their words (int_add):
// (4a + 3) - (4b + 3) + 3 = 4(a - b) + 3; V sends the pair the long way.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

int_sub:
    ldy #2
    lda (RSP),y                  // a's low byte
    ldy #0
    and (RSP),y                  // ... and b's: 11 = both small INTs
    and #3
    cmp #3
    bne _isub_long
    ldy #2                       // (C = 1)
    lda (RSP),y
    ldy #0
    sbc (RSP),y
    ora #3                       // a multiple of 4, + 3
    tax
    ldy #3
    lda (RSP),y
    ldy #1
    sbc (RSP),y
    bvs _isub_long
    sta RV+1
    stx RV
    jmp rs_drop2
_isub_long:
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
