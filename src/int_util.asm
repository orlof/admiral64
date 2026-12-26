// -----------------------------------------------------------------------------
// int_util — shared helpers for fixed 32-bit inline integers.
//
// Every TYPE_INT is a handle whose 32-bit two's-complement value lives INLINE
// in the handle bytes: H_PTR (offset 0,1) = low 16 bits, H_SIZE (offset 2,3) =
// high 16 bits, little-endian. There is no heap payload. See alloc_inline_int
// in alloc.asm and PLANS/fixed-32-integers.md.
//
// Op calling convention (used across int_add/sub/mul/... ):
//   - Operand A value → B0..B3 (LE 32-bit), loaded from handle in W0.
//   - Operand B value → B4..B7 (LE 32-bit), loaded from handle in W1.
//   - Result built in B0..B3, materialized to a fresh inline int via
//     `alloc_int_b0` (alloc.asm → RV). W0..W3 are free scratch after the loads.
//
// The binary operations (int_add, int_sub, int_mul, int_div, int_mod, int_pow,
// the bitwise ones and the shifts) build NO frame: they take their two
// operands off RS and work in the register file of the caller, all of which —
// W0..W3 and B0..B7 — they may clobber. That is what the parser's LEDs want
// (expression context; expr_a restores its rbp in B7 after every
// handler). A caller with something to keep parks it on RS (RND does).
// The arithmetic itself is on raw values — mul32 (int_mul.asm), divmod32
// (int_divmod.asm) — so a routine that multiplies or divides more than once
// makes one object, at its end.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "alloc.asm"

// int_load_a — the integer value of the value word in W0 → B0..B3
//   (little-endian). int_load_b — the same for W1 → B4..B7.
//   A small INT (4n + 3) is unpacked and sign-extended; an INT
//   handle gives its four bytes — whatever the value: a boxed INT that would
//   fit a word is read like any other; TRUE / FALSE count as 1 / 0 (a BOOL
//   is a number in arithmetic); anything else is ERR_TYPE. Every integer
//   operation gets its operands through these two, so none of them can take
//   a non-number's handle bytes for a value.
//   clobbers: A, Y.
int_load_a:
    lda W0
    lsr
    bcs _ila_small
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    bne _ila_bool
    ldy #3
!:
    lda (W0),y
    sta B0,y
    dey
    bpl !-
    rts

int_load_b:
    lda W1
    lsr
    bcs _ilb_small
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_INT
    bne _ilb_bool
    ldy #3
!:
    lda (W1),y
    sta B4,y
    dey
    bpl !-
    rts

// A small INT: the word shifted right twice as a signed 16-bit number is the
// value's low word, its sign the high one.
_ila_small:
    lsr
    bcc _il_type                 // a short string
    lda W0+1
    cmp #$80                     // C = the sign
    ror
    sta B1
    lda W0
    ror
    sta B0
    lda B1
    cmp #$80
    ror B1
    ror B0
    ldy #B0
    bne _il_ext                  // (always)
_il_type:
    jmp panic_type
_ilb_small:
    lsr
    bcc _il_type
    lda W1+1
    cmp #$80
    ror
    sta B5
    lda W1
    ror
    sta B4
    lda B5
    cmp #$80
    ror B5
    ror B4
    ldy #B4
_il_ext:
    lda $0001,y
    ora #$7F                     // $FF negative, $7F not
    bmi !+
    lda #0
!:
    sta $0002,y
    sta $0003,y
    rts

// Not an INT. A = the type; Y := the ZP address of the destination.
_ila_bool:
    ldy #B0
    .byte $2C
_ilb_bool:
    ldy #B4
    cmp #TYPE_BOOL
    beq !+
    jmp panic_type
!:
    lda #0
    sta $0001,y
    sta $0002,y
    sta $0003,y
    lda W0                       // BOOLs are the two statics: the low byte
    cpy #B0                      // of the handle address tells them apart
    beq !+
    lda W1
!:
    cmp #<TRUE
    beq !+
    lda #0
    .byte $2C
!:
    lda #1
    sta $0000,y
    rts
.errorif (<TRUE) == (<FALSE), "int_load: TRUE / FALSE must differ in the low address byte"

// int_enter2 — entry of a binary integer operation: the two RS args (a
// deeper, b on top) are taken off RS, then a → B0..B3 and b → B4..B7,
// type-checked. No frame. (The values are copies: the handles need no root.)
int_enter2:
    jsr rs_peek2_w0_w1
    jsr rs_drop2
    jsr int_load_a
    jmp int_load_b

// div10_b0 — the unsigned 32-bit value in B0..B3 divided by 10, in place.
//   out: B0..B3 = the quotient, A = the remainder (0..9).
//   clobbers: X, Y.
// A byte at a time from the top; a zero byte under a zero remainder — every
// leading byte of a small number — costs nothing: 8 steps for a value below
// 256, not 32.
div10_b0:
    lda #0                       // the remainder
    ldx #3
_d10_byte:
    tay
    ora B0,x
    beq _d10_next                // 0 remainder, 0 byte: both stay
    tya
    ldy #8
_d10_bit:
    asl B0,x
    rol
    cmp #10
    bcc !+
    sbc #10
    inc B0,x                     // the quotient's bit
!:
    dey
    bne _d10_bit
_d10_next:
    dex
    bpl _d10_byte
    rts

// shl_b0 — the 32-bit value in B0..B3 shifted left by one. C = the bit shifted
// out. clobbers: nothing else.
shl_b0:
    asl B0
    rol B1
    rol B2
    rol B3
    rts

// int_post_b0 — exit of a V4' integer routine (float_to_int, ...):
// RV = a new INT holding B0..B3, then the V4' return. The frameless binary
// operations end in alloc_int_b0 itself.
int_post_b0:
    jsr alloc_int_b0
    jmp postamble

// int_index_w1_b5b6 — the INT in W1 as a subscript or a slice bound:
//   out: B5:B6 = the low 16 bits of its value (lo:hi),
//        Y = byte 2 and A = byte 3 of it (N and Z from A): the high word,
//        which the caller looks at — $0000 or $FFFF for a value that fits.
// ERR_TYPE unless W1 is an INT (a subscript or a slice bound is nothing
// else — not a BOOL either). A negative index is the caller's to handle.
//   clobbers: A, Y. X is kept.
int_index_w1_b5b6:
    lda W1
    lsr
    bcc _iix_handle
    lsr
    bcc _iix_type                // a short string
    lda W1+1                     // a small INT: unpack, then its sign twice
    cmp #$80
    ror
    sta B6
    lda W1
    ror
    sta B5
    lda B6
    cmp #$80
    ror B6
    ror B5
    lda B6
    ora #$7F
    bmi !+
    lda #0
!:
    tay
    rts
_iix_handle:
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_INT
    beq !+
_iix_type:
    jmp panic_type
!:
    ldy #0
    lda (W1),y
    sta B5
    iny
    lda (W1),y
    sta B6
    ldy #3
    lda (W1),y
    pha
    dey
    lda (W1),y
    tay
    pla
    rts

// int_abs_b0 — B0..B3 = |B0..B3|, B5 = $FF if the value was negative else 0.
//   clobbers: A, X, Y. (INT_MIN stays $80000000 — its magnitude, read as
//   unsigned: what the conversion to a float wants.)
int_abs_b0:
    lda #0
    sta B5
    lda B3
    bpl _iab_done
    dec B5                    // falls through: negate B0..B3
// neg_b0 — B0..B3 = -B0..B3 (32-bit two's complement, in place).
// neg32_x — the same for the 4 ZP bytes at X.
//   clobbers: A, X, Y (exit Y = 0).
neg_b0:
    ldx #B0
neg32_x:
    ldy #4
    sec
!:
    lda #0
    sbc $00,x
    sta $00,x
    inx
    dey
    bne !-
_iab_done:
    rts

// -----------------------------------------------------------------------------
// arg_int_x — SYS_ARG_INT: an integer argument of a TYPE_CODE payload. A call
// passes its arguments as value words (parser.asm, _llp_code_call); the word
// at the ZP address X — W1, W2, W3, B0, B2 or B4 — is replaced by the low 16
// bits of the INT it stands for, a small one or a handle. ERR_TYPE for
// anything else.
//   out: A = the low byte; X = X + 2, the next argument's place.
//   clobbers: Y, RV. No allocation.
// -----------------------------------------------------------------------------
arg_int_x:
    lda $00,x
    lsr
    bcc _aix_handle
    lsr
    bcc _aix_type                // a short string
    lda $01,x                    // small: the word >> 2, arithmetically
    cmp #$80
    ror $01,x
    ror $00,x
    lda $01,x
    cmp #$80
    ror $01,x
    ror $00,x
    bcs _aix_out                 // (always: bit 1 was set)
_aix_handle:
    lda $00,x
    sta RV
    lda $01,x
    sta RV+1
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_INT
    bne _aix_type
    ldy #1
    lda (RV),y
    sta $01,x
    dey
    lda (RV),y
    sta $00,x
_aix_out:
    lda $00,x
    inx
    inx
    rts
_aix_type:
    jmp panic_type
