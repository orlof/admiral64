// -----------------------------------------------------------------------------
// int_parse — a digit span as a fixed 32-bit inline int.
//
//   in:  W2 = the span's first byte
//        A  = its length in bytes
//        X  = the bits a digit holds: 4 = "0X..", 1 = "0B.." (the span starts
//             with that two-char prefix), 0 = decimal
//   out: RV = TYPE_INT handle
//
// One loop: acc = acc * base + digit in B0..B3, one alloc_int_b0 at the end
// (nothing allocates before it, so the span cannot move). The first digit goes
// into the zeroed accumulator as it is — the loop multiplies only between two
// digits. A value that does not fit wraps mod 2^32.
//
// The span is trusted: the lexer hands over digits of the right base, at least
// one of them; INT("...") checks its string first.
//
// No frame: runs in the register file of its caller (nud_int in expression
// context, INT) and clobbers B0..B5; a decimal past 259 takes 6 bytes of HW
// stack. W0..W3 (the span pointer with them), B6 and B7 are left alone.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "int_util.asm"

int_parse:
    sta B5                       // the length
    stx B4                       // the bits a digit (0: decimal)
    ldy #0                       // the index, and the accumulator's zero
    sty B0
    sty B1
    sty B2
    sty B3
    txa
    beq _ip_digit
    ldy #2                       // past "0X" / "0B"
_ip_digit:
    lda (W2),y
    cmp #$41                     // 'A'
    bcc !+
    adc #8                       // C = 1: 'A' + 9 has low nibble $A
!:
    and #$0F
    adc B0                       // C = 0 on both ways here
    sta B0
    bcc !+
    inc B1
    bne !+
    inc B2
    bne !+
    inc B3
!:
    iny
    cpy B5
    bcs _ip_done
    ldx B4
    beq _ip_mul10
_ip_shift:
    jsr shl_b0
    dex
    bne _ip_shift
    beq _ip_digit                // always

    // acc *= 10. Below 26 — after the first digit of every literal, after the
    // second of 100..259 — that is one byte's work: (acc*4 + acc)*2 <= 250.
_ip_mul10:
    lda B1
    ora B2
    ora B3
    bne _ip_full
    lda B0
    cmp #26
    bcs _ip_full
    asl
    asl
    adc B0                       // C = 0: acc*4 < 104
    asl
    sta B0
    bcc _ip_digit                // always
_ip_full:
    lda B3                       // (acc*4 + acc) * 2, the copy on the HW stack
    pha
    lda B2
    pha
    lda B1
    pha
    lda B0
    pha
    jsr shl_b0
    jsr shl_b0
    clc
    pla
    adc B0
    sta B0
    pla
    adc B1
    sta B1
    pla
    adc B2
    sta B2
    pla
    adc B3
    sta B3
    jsr shl_b0
    jmp _ip_digit

_ip_done:
    jmp alloc_int_b0             // RV = the INT in B0..B3
