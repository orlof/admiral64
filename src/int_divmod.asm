// -----------------------------------------------------------------------------
// int_div / int_mod — fixed 32-bit signed division, FLOORED like Python's
// `//` and `%` (and like the float operations): the quotient is rounded
// toward minus infinity and the remainder has the sign of the divisor,
// q * b + r == a.
//
//     7 //  2 =  3     7 %  2 =  1
//    -7 //  2 = -4    -7 %  2 =  1
//     7 // -2 = -4     7 % -2 = -1
//    -7 // -2 =  3    -7 % -2 = -1
//
//   in:  2 handles on RS — a (dividend, deeper), b (divisor, top)
//   out: RV = the quotient (int_div) / the remainder (int_mod), an inline int.
// Division by zero panics (ERR_DIV_ZERO). -2^31 // -1 wraps to -2^31.
// No frame: W0..W3 and B0..B7 of the caller are clobbered. One object each —
// the half of the result nobody asked for is not allocated.
//
// divmod32 — both, on raw values.
//   in:  B0..B3 = a, B4..B7 = b.
//   out: B0..B3 = floor(a / b), W0:W1 ($10..$13) = a - q * b.
//   clobbers: A, X, Y, W2, W3, B4..B7, $FB, $FC.
//
// The operands are reduced to magnitudes, then the classic restoring division
// of the 64-bit (rem:quot) shift register runs: "shift left; if rem >=
// divisor: rem -= divisor, set quot bit 0". quot starts as |a| and ends as
// |a| / |b|, truncated. Whole zero bytes at the top of |a| are shifted in a
// byte at a time first (rem stays 0 through them), so a dividend below 256
// takes eight rounds, not 32. Then the signs: when they differ and the
// remainder is not zero, flooring moves the truncated quotient one further
// from zero and the remainder becomes |b| - rem.
//
// Register map during the loop:
//   B0..B3 = quot   B4..B7 = |b|   W0:W1 = rem   W2:W3 = trial-subtract
//   $FB = sign of b    $FC = sign of a XOR sign of b    (bit 7; spare ZP,
//   untouched by the allocator — nothing yields in here)
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

int_div:
    jsr int_enter2               // a → B0..B3, b → B4..B7; both off RS
    jsr divmod32
    jmp alloc_int_b0             // RV = the quotient

int_mod:
    jsr int_enter2
    jsr divmod32
    ldx #W0
    jmp alloc_int_x              // RV = the remainder

divmod32:
    lda B4
    ora B5
    ora B6
    ora B7
    bne !+
    jmp panic_div_zero
!:
    lda B7
    sta $FB                      // sign of b
    eor B3
    sta $FC                      // signs differ
    lda B3
    bpl !+
    jsr neg_b0                   // |a|
!:
    lda B7
    bpl !+
    ldx #B4
    jsr neg32_x                  // |b|
!:
    lda #0                       // rem = 0
    sta W0
    sta W0+1
    sta W1
    sta W1+1

    // The leading zero bytes of |a|: 8 rounds each that only shift.
    ldy #32
_dm_skip:
    lda B3
    bne _dm_loop
    lda B2
    sta B3
    lda B1
    sta B2
    lda B0
    sta B1
    lda #0
    sta B0
    tya
    sec
    sbc #8
    tay
    bne _dm_skip
    beq _dm_signs                // a is zero: q = r = 0

_dm_loop:
    // (rem:quot) <<= 1
    asl B0
    rol B1
    rol B2
    rol B3
    rol W0
    rol W0+1
    rol W1
    rol W1+1
    // trial = rem - divisor  (W2:W3)
    sec
    lda W0
    sbc B4
    sta W2
    lda W0+1
    sbc B5
    sta W2+1
    lda W1
    sbc B6
    sta W3
    lda W1+1
    sbc B7
    bcc _dm_nosub                // borrow → rem < divisor
    sta W1+1
    lda W3
    sta W1
    lda W2+1
    sta W0+1
    lda W2
    sta W0
    inc B0                       // the quotient's bit (bit 0 is 0 after the shift)
_dm_nosub:
    dey
    bne _dm_loop

_dm_signs:
    lda $FC
    bpl _dm_rsign                // same signs: the truncated quotient is the floor
    lda W0
    ora W0+1
    ora W1
    ora W1+1
    beq _dm_qneg                 // exact: only the sign
    // floor: |q| + 1, rem = |b| - rem
    inc B0
    bne !+
    inc B1
    bne !+
    inc B2
    bne !+
    inc B3
!:
    sec
    ldx #0
    ldy #4
!:
    lda B4,x
    sbc W0,x
    sta W0,x
    inx
    dey
    bne !-
_dm_qneg:
    jsr neg_b0                   // the quotient is negative
_dm_rsign:
    lda $FB
    bpl !+
    ldx #W0                      // the remainder takes the divisor's sign
    jsr neg32_x
!:
    rts
