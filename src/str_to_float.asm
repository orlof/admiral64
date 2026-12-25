// -----------------------------------------------------------------------------
// str_to_float.asm — the text of a number into a TYPE_FLOAT, through the
// BASIC ROM's FIN.
//
//   str_to_float   in:  RS top = a TYPE_STR (consumed)           FLOAT("...")
//   float_parse    in:  W2 = the text, A = its length            a literal's span
//                  out: RV = a new TYPE_FLOAT
//
// No frame: both run in their caller's expression context and clobber W0, W2
// (the text is not read after the copy, and the value is in FAC1 before
// anything allocates, so nothing needs a root).
//
// FIN reads its text through CHRGET (zero page $73-$8A, put there by BASIC's
// cold start; TXTPTR at $7A is the operand of its LDA) with the BASIC ROM
// banked in — so the text cannot be read where it is: the heap lies under
// the ROMs. It is copied into FIN_BUF (defs.asm; low RAM), right-aligned
// against a 0 at FIN_END, which CHRGET takes as the end of a line. FIN stops
// at the first byte that cannot go on a number and leaves TXTPTR there:
// anything but FIN_END means the text was not wholly a number.
//
// Nothing yields between the copy and FIN, so the two tasks share the buffer.
//
// What is a number: FIN's syntax — [+-] digits [. digits] [E [+-] digits],
// the E in upper case only, as the lexer has it — with at least one digit.
// ERR_TYPE otherwise: "", "AB", "1.5X", "-", ".", a text of more than
// FIN_MAX bytes. Blanks are skipped wherever they are (CHRGET does that) and
// an E with no digits after it is E0: FLOAT(" 7") is 7.0, FLOAT("1E") 1.0.
// A value out of range leaves through the ROM's error vector (fp_rom_error:
// ERR_OVERFLOW) — and so does a text of more than 38 digits after its
// leading zeros, whatever its value: FIN gathers them all into the mantissa
// before it scales. A value too small to hold is 0.0.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "handle.asm"
#import "float.asm"          // basic_op, _fp_alloc_and_pack

.errorif (FIN_BUF >> 8) != (FIN_END >> 8), "str_to_float: the buffer must lie in one page (TXTPTR's high byte is a constant, the end test compares low bytes)"
.errorif FIN_MAX > 127, "str_to_float: the copy loop ends on Y going negative"

str_to_float:
    jsr rs_pop_w0
    jsr deref_W0_to_W2          // W2 = the text, A:X = its length
    cpx #0
    bne _s2f_bad
float_parse:
    cmp #FIN_MAX + 1
    bcs _s2f_bad
    tay                         // Y = length
    eor #$FF
    sec
    adc #<FIN_END               // FIN_END - length: where the text starts
    sta TXTPTR
    lda #>FIN_END
    sta TXTPTR+1
    ldx #0                      // X = the digits seen
    stx FIN_END                 // the end of the line
_s2f_copy:
    dey
    bmi _s2f_parse
    lda (W2),y
    sta (TXTPTR),y
    cmp #'0'
    bcc _s2f_copy
    cmp #'9'+1
    bcs _s2f_copy
    inx
    bne _s2f_copy               // always: FIN_MAX digits at most
_s2f_parse:
    txa
    beq _s2f_bad                // not one digit: FIN would call it 0
    basic_op(_s2f_rom)          // FAC1 = the number
    lda TXTPTR
    cmp #<FIN_END
    bne _s2f_bad                // FIN stopped before the end
    jmp _fp_alloc_and_pack      // RV = FAC1 as a new TYPE_FLOAT
_s2f_bad:
    jmp panic_type

// What the envelope calls with the ROMs banked in: CHRGOT fetches the byte at
// TXTPTR the way FIN wants its first one (C clear for a digit, blanks
// skipped), FIN takes it from there.
_s2f_rom:
    jsr CHRGOT
    jmp BASIC_FIN
