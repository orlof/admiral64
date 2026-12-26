// -----------------------------------------------------------------------------
// int_add — fixed 32-bit addition (wraps mod 2^32; no overflow trap).
//   in:  2 value words on RS — a (deeper), b (top)
//   out: RV = a + b.
//
// Two small INTs — the usual pair — are added as their words, with nothing
// unpacked: (4a + 3) + (4b + 3) - 3 = 4(a + b) + 3. A sum outside the small
// range overflows the word (V) and takes the long way, as any other pair.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

int_add:
    ldy #2
    lda (RSP),y                  // a's low byte
    ldy #0
    and (RSP),y                  // ... and b's: 11 = both small INTs
    and #3
    cmp #3
    bne _iadd_long
    lda (RSP),y
    eor #3                       // b's word - 3
    ldy #2
    clc
    adc (RSP),y
    tax
    dey
    lda (RSP),y
    ldy #3
    adc (RSP),y
    bvs _iadd_long
    sta RV+1
    stx RV
    jmp rs_drop2
_iadd_long:
    jsr int_enter2               // a → B0..B3, b → B4..B7; both off RS
    clc
    lda B0
    adc B4
    sta B0
    lda B1
    adc B5
    sta B1
    lda B2
    adc B6
    sta B2
    lda B3
    adc B7
    sta B3
    jmp alloc_int_b0             // RV = the INT in B0..B3
