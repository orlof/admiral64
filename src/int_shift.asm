// -----------------------------------------------------------------------------
// int_lshift / int_rshift — fixed 32-bit shifts.
//
//   in:  RS bottom→top: a, n (INT / BOOL; ERR_TYPE otherwise).
//   out: RV = a << n  (logical)  /  a >> n  (arithmetic, sign-preserving).
//
// n >= 32 gives what shifting that far leaves: 0 for <<, 0 or -1 for >>
// (<< drops the bits past bit 31). A negative n is ERR_OVERFLOW — it is not
// a shift the other way, and it is not a huge count either.
// No frame: W0, W1 and B0..B7 of the caller are clobbered.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

// The entry of both: a → B0..B3, n → B4..B7, both off RS.
//   out: C = 0: X = n (0..31), Z = 1 if it is 0. C = 1: n >= 32.
_shift_enter:
    jsr int_enter2
    lda B7
    bpl !+
    jmp panic_overflow           // a negative count
!:
    ora B6
    ora B5
    bne _she_big
    lda B4
    cmp #32
    bcs _she_big
    tax
    rts                          // C = 0
_she_big:
    sec
    rts

int_lshift:
    jsr _shift_enter
    bcs _sh_zero
    beq _sh_done
!:
    jsr shl_b0
    dex
    bne !-
_sh_done:
    jmp alloc_int_b0             // RV = the INT in B0..B3

int_rshift:
    jsr _shift_enter
    bcs _sh_all
    beq _sh_done
!:
    lda B3
    cmp #$80                     // C = sign bit → preserved through ROR
    ror B3
    ror B2
    ror B1
    ror B0
    dex
    bne !-
    beq _sh_done                 // always

// Everything shifted out: the sign is what is left of >>, nothing of <<.
_sh_all:
    lda B3
    bpl _sh_zero
    lda #$FF
    .byte $2C                    // BIT abs: skip the lda #0
_sh_zero:
    lda #0
    ldx #3
!:
    sta B0,x
    dex
    bpl !-
    bmi _sh_done                 // always
