// -----------------------------------------------------------------------------
// int_mul — fixed 32-bit multiplication, low 32 bits (wraps; no overflow trap).
//
//   in:  2 handles on RS — a (deeper), b (top)
//   out: RV = (a * b) mod 2^32 (inline int).
//
// mul32 — the multiplication itself, on raw values (int_pow multiplies
// through it too, without making an object a step).
//   in:  B0..B3 = a, B4..B7 = b.
//   out: W0:W1 ($10..$13) = the low 32 bits of a * b.
//   clobbers: A, B0..B7. Keeps X, Y, W2, W3.
//
// Shift-add: "b >>= 1; if the bit fell out: result += a; a <<= 1", until b
// is zero — a multiplier below 256 takes eight rounds, not 32. The low bits
// of a two's-complement product do not depend on the signs, so there is no
// sign handling (a negative multiplier does take all 32 rounds).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

int_mul:
    jsr int_enter2               // a → B0..B3, b → B4..B7; both off RS
    jsr mul32
    ldx #W0
    jmp alloc_int_x              // RV = the INT in W0:W1

mul32:
    lda #0
    sta W0
    sta W0+1
    sta W1
    sta W1+1
_mul_loop:
    lsr B7                       // b >>= 1; C = the bit
    ror B6
    ror B5
    ror B4
    bcc _mul_noadd
    clc
    lda W0
    adc B0
    sta W0
    lda W0+1
    adc B1
    sta W0+1
    lda W1
    adc B2
    sta W1
    lda W1+1
    adc B3
    sta W1+1
_mul_noadd:
    lda B4
    ora B5
    ora B6
    ora B7
    beq _mul_done                // no bit left in b
    asl B0                       // a <<= 1
    rol B1
    rol B2
    rol B3
    jmp _mul_loop
_mul_done:
    rts
