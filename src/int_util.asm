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
//     `alloc_int_b0` (→ RV). W0..W3 are free scratch after the loads.
//
// These are leaf helpers (rts, no preamble): they run inside an op's V4'
// frame and clobber the B/W cells the op intends to use anyway.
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

// int_enter2 — entry of a binary integer operation: the V4' frame for two RS
// args (a deeper, b on top), then a → B0..B3 and b → B4..B7, type-checked.
int_enter2:
    preamble_args(2, 0)
    rs_peek_at(W0, 1)
    jsr int_load_a
    rs_peek_at(W1, 0)
    jmp int_load_b

// shl_b0 — the 32-bit value in B0..B3 shifted left by one. C = the bit shifted
// out. clobbers: nothing else.
shl_b0:
    asl B0
    rol B1
    rol B2
    rol B3
    rts

// int_post_b0 — exit of an integer operation: RV = a new INT holding B0..B3,
// then the V4' return.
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

// alloc_int_b0 — materialize B0..B3 (LE 32-bit) as a fresh inline TYPE_INT.
//   out: RV = new handle. Tail-calls alloc_inline_int (its postamble returns
//        to OUR caller; RV survives).
alloc_int_b0:
    lda B0
    sta W2
    lda B1
    sta W2+1
    lda B2
    sta W3
    lda B3
    sta W3+1
    jmp alloc_inline_int
