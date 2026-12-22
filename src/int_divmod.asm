// -----------------------------------------------------------------------------
// int_divmod — fixed 32-bit signed long division, BOTH quotient and remainder.
// Truncating (C/Java) semantics:  sign(q)=sign(a)^sign(b), sign(r)=sign(a),
// q*b + r == a.
//
//   in:  2 handles on RS — a (dividend, deeper), b (divisor, top)
//   out: RV  = signed quotient (inline int)
//        RV2 = signed remainder (inline int)
//
// Division by zero panics (ERR_DIV_ZERO).
//
// Operands reduced to unsigned magnitudes, then classic restoring division of
// the 64-bit (rem:quot) shift register: 32 iterations of "shift left; if
// rem>=divisor, rem-=divisor and set quot bit0". quot starts as |a| and ends
// as |q|; rem ends as |r|. Signs applied afterward.
//
// Register map during the loop:
//   B0..B3 = quot   B4..B7 = divisor   W0:W1 = rem   W2:W3 = trial-subtract
//   $FB = sign_a    $FC = sign_q    (spare ZP, untouched by GC and sub-calls)
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

// int_div — floor division is int_divmod with RV2 (the remainder) ignored:
// the same routine under a second name.
int_div:
int_divmod:
    jsr int_enter2               // V4\' frame; a → B0..B3, b → B4..B7

    // Divisor zero?
    lda B4
    ora B5
    ora B6
    ora B7
    bne _dm_nonzero
    jmp panic_div_zero
_dm_nonzero:

    // sign_a (bit7 of B3), sign_q = sign_a XOR sign_b.
    lda B3
    sta $FB
    eor B7
    sta $FC

    // |a|
    lda B3
    bpl _dm_a_pos
    jsr neg_b0
_dm_a_pos:
    // |b|
    lda B7
    bpl _dm_b_pos
    ldx #B4
    jsr neg32_x
_dm_b_pos:

    // rem = 0
    lda #0
    sta W0
    sta W0+1
    sta W1
    sta W1+1

    ldy #32
_dm_loop:
    // (rem:quot) <<= 1
    jsr shl_b0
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
    sta W3+1
    bcc _dm_nosub                // borrow → rem < divisor
    lda W2
    sta W0
    lda W2+1
    sta W0+1
    lda W3
    sta W1
    lda W3+1
    sta W1+1
    lda B0
    ora #1
    sta B0
_dm_nosub:
    dey
    bne _dm_loop

    // Apply sign_q to quotient (B0..B3).
    lda $FC
    bpl _dm_q_pos
    jsr neg_b0
_dm_q_pos:
    // Apply sign_a to remainder (W0:W1).
    lda $FB
    bpl _dm_r_pos
    ldx #W0                      // W0:W1 are 4 contiguous ZP bytes
    jsr neg32_x
_dm_r_pos:

    // Alloc the quotient, root it, then alloc the remainder. The remainder
    // in W0:W1 survives the first allocation: it is a raw value (nothing for
    // GC to move) and alloc_inline_int's postamble restores the W file.
    jsr alloc_int_b0             // RV = quotient (from B0..B3)
    rs_push(RV)                  // root quotient across the remainder alloc
    lda W0
    sta W2
    lda W0+1
    sta W2+1
    lda W1
    sta W3
    lda W1+1
    sta W3+1
    jsr alloc_inline_int         // RV = remainder (from W2:W3)

    // Harvest: RV2 = remainder, RV = quotient (popped from RS).
    lda RV
    sta RV2
    lda RV+1
    sta RV2+1
    jmp postamble_pop_rv
