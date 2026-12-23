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
// The binary operations (int_add, int_sub, int_mul, int_div, int_mod, the
// bitwise ones and the shifts) build NO frame: they take their two operands
// off RS and work in the register file of the caller, all of which —
// W0..W3 and B0..B7 — they may clobber. That is what the parser's LEDs want
// (expression context; expr_a restores its rbp in B7 after every
// handler). A caller that keeps registers across the call uses the framed
// twins at the end of this file: int_add_f, int_sub_f, int_mul_f, int_mod_f.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "alloc.asm"

// int_load_a — integer value of the handle in W0 → B0..B3 (little-endian).
// int_load_b — the same for the handle in W1 → B4..B7.
//   An INT gives its value; TRUE / FALSE count as 1 / 0 (a BOOL is a number
//   in arithmetic); anything else is ERR_TYPE. Every integer operation gets
//   its operands through these two, so none of them can take a non-number's
//   handle bytes for a value.
//   clobbers: A, Y.
int_load_a:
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

// int_index_w1_b5b6 — read the inline int in W1 as a signed 16-bit subscript
// index: B5 = low byte, B6 = high byte (the low 16 bits of the 32-bit value).
// Container subscripts only ever use 16-bit indices; the high 16 bits are
// ignored. Negative indices (bit 15 set) are handled by the caller.
//   clobbers: A, Y.
int_index_w1_b5b6:
    ldy #0
    lda (W1),y
    sta B5
    iny
    lda (W1),y
    sta B6
    rts

// int_abs_b0 — B0..B3 = |B0..B3|, B5 = $FF if the value was negative else 0.
//   clobbers: A, X, Y. (INT_MIN stays INT_MIN, as two's complement does.)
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
// int_add_f / int_sub_f / int_mul_f / int_mod_f — the binary operation in a
// V4' frame of its own: W0..W3 / B0..B7 of the caller survive (RANGE, RND and
// int_pow keep state there). Same RS contract: a, b consumed; RV = result.
// -----------------------------------------------------------------------------
int_add_f:
    preamble_args(2, 0)
    jsr int_add
    jmp postamble
int_sub_f:
    preamble_args(2, 0)
    jsr int_sub
    jmp postamble
int_mul_f:
    preamble_args(2, 0)
    jsr int_mul
    jmp postamble
int_mod_f:
    preamble_args(2, 0)
    jsr int_mod
    jmp postamble
