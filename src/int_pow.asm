// -----------------------------------------------------------------------------
// int_pow — integer exponentiation base ** exp, by squaring.
//
//   in:  RS bottom→top: base, exp (INT / BOOL; ERR_TYPE otherwise).
//   out: RV = base ** exp (inline int; the products wrap mod 2^32).
//
//   exp >= 0   r = 1, p = base; while exp: if exp & 1: r *= p; exp >>= 1;
//              p *= p (not after the last bit)
//   exp <  0   1 / base ** |exp| as an integer: 0 — except for the bases 1
//              and -1, whose powers are their own reciprocals (the loop runs
//              on the exponent as it is: only its parity matters to them),
//              and for the base 0: ERR_DIV_ZERO.
//
// No frame, and one object: the loop works on raw values through mul32 —
// r in W2:W3, p and the exponent in IPOW_P / IPOW_E, eight bytes of OUT_BUF
// (print.asm's scratch; nothing renders, allocates or yields in here).
// W0..W3 and B0..B7 of the caller are clobbered.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"
#import "int_mul.asm"

.label IPOW_P = OUT_BUF          // the running power of the base
.label IPOW_E = OUT_BUF + 4      // the exponent's bits still to do

int_pow:
    jsr int_enter2               // base → B0..B3, exp → B4..B7; both off RS
    ldx #3
!:
    lda B0,x
    sta IPOW_P,x                 // p = base
    lda B4,x
    sta IPOW_E,x
    lda #0
    sta W2,x                     // r = 0 ...
    dex
    bpl !-
    inc W2                       // ... r = 1
    lda B7
    bpl _ipow_loop
    // exp < 0: by |base| (p has the base itself) — 1 goes on, 0 is 1 / 0,
    // anything greater gives 0.
    jsr int_abs_b0
    lda B1
    ora B2
    ora B3
    bne _ipow_zero
    ldx B0
    bne !+
    jmp panic_div_zero
!:
    dex
    beq _ipow_loop
_ipow_zero:
    lda #0
    jmp alloc_int_a              // RV = 0

_ipow_loop:
    lsr IPOW_E+3                 // exp >>= 1; C = the bit
    ror IPOW_E+2
    ror IPOW_E+1
    ror IPOW_E
    bcc _ipow_square
    ldx #3                       // r = r * p
!:
    lda W2,x
    sta B0,x
    lda IPOW_P,x
    sta B4,x
    dex
    bpl !-
    jsr mul32                    // W0:W1 = the product (keeps X = $FF)
    ldx #3
!:
    lda W0,x
    sta W2,x
    dex
    bpl !-
_ipow_square:
    lda IPOW_E
    ora IPOW_E+1
    ora IPOW_E+2
    ora IPOW_E+3
    beq _ipow_done               // no bit left: p is not needed again
    ldx #3                       // p = p * p
!:
    lda IPOW_P,x
    sta B0,x
    sta B4,x
    dex
    bpl !-
    jsr mul32
    ldx #3
!:
    lda W0,x
    sta IPOW_P,x
    dex
    bpl !-
    bmi _ipow_loop               // always
_ipow_done:
    ldx #W2
    jmp alloc_int_x              // RV = r
