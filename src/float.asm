// -----------------------------------------------------------------------------
// float.asm — TYPE_FLOAT primitives, backed by C64 BASIC ROM FP routines.
//
// On real hardware steady state is $01=$36 (BASIC banked OUT). Each FP op
// banks BASIC IN ($01=$37) only across the JSR into BASIC space, then back
// OUT. Heap reads and writes always happen with BASIC OUT, so the heap can
// freely live in $A000-$BFFF.
//
// Heap object layout: O_LEN = 5 + 5 packed MS-Basic bytes.
//   byte 0:    exponent (excess-128; $00 = value is exactly zero)
//   byte 1:    bit 7 = sign, bits 6..0 = high mantissa bits (hidden 1 implicit)
//   bytes 2-4: mantissa low bits
//
// FAC1 ($61-$66) and FAC2 ($69-$6E) are unpacked: 6 bytes each, with the
// hidden bit explicit in byte +1 and a separate sign byte at byte +5
// ($00 positive, $FF negative). Pack/unpack helpers convert between forms.
//
// All binary ops use **register-form** BASIC routines (FADDT/FSUBT/FMULTT/
// FDIVT). Compare uses FSUBT and tests the result. No memory-form ops, no
// scratch buffer, no FCOMP.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "rnd.asm"
#import "int_util.asm"

// -----------------------------------------------------------------------------
// basic_op(addr) / basic_binop(addr) — a BASIC ROM floating-point routine,
// called through the shared envelope further down (_fp_basic_xy): BASIC and
// KERNAL banked in around the JSR, the zero page bytes the ROM writes saved
// and restored. basic_binop is the same macro under the name the
// register-form binary operations (FADDT / FSUBT / FMULTT / FDIVT / FPWRT)
// are called by: the envelope always prepares ARISGN and A = FAC1's exponent.
// -----------------------------------------------------------------------------
.macro basic_binop(addr) { basic_op(addr) }

// -----------------------------------------------------------------------------
// _fp_unpack_to_fac1 / _fp_unpack_to_fac2 — packed heap bytes (5) → unpacked
// FAC{1,2} (6 bytes).
//
// Two entry points share one body. They differ only in the FAC base offset
// (0 → FAC1 at $61; 8 → FAC2 at $69), so we parameterize on X and use
// `STA $61,x` zero-page-X addressing throughout. Saves ~54 bytes vs the
// pre-merge duplicates.
//
// Entry from `_fp_unpack_to_fac1` falls through `BEQ _fp_unpack` (always
// taken, since `LDX #0` set Z=1) past the `LDX #8` instruction. Entry from
// `_fp_unpack_to_fac2` lands directly on `LDX #8`.
//
//   in:  W2 = pointer to 5 packed bytes
//   out: FAC{1,2} ($61-$66 / $69-$6E) loaded
//   clobbers: A, X, Y. One byte staged through HW stack across the X-keyed
//             store sequence (X is occupied by the FAC base offset, so we
//             can't TAX/TXA the saved byte). W2 preserved.
//
// Zero-exponent fast path canonicalizes to all-zero unpacked form so that
// downstream BASIC ops see a clean zero.
// -----------------------------------------------------------------------------
_fp_unpack_to_fac1:
    ldx #0
    stx FACOV                 // a fresh FAC1 has no bits below its mantissa
    beq _fp_unpack            // always taken (LDX #0 → Z=1)
_fp_unpack_to_fac2:
    ldx #8
_fp_unpack:
    ldy #0
    lda (W2),y
    sta $61,x                 // exp
    beq _fpu_zero

    iny
    lda (W2),y
    pha                       // save sign+mantissa MSB across X-keyed stores
    ora #$80                  // force hidden bit explicit
    sta $62,x
    iny
    lda (W2),y
    sta $63,x
    iny
    lda (W2),y
    sta $64,x
    iny
    lda (W2),y
    sta $65,x

    pla
    and #$80
    beq _fpu_pos
    lda #$FF
    sta $66,x
    rts
_fpu_pos:
    lda #$00
    sta $66,x
    rts

_fpu_zero:
    lda #0
    sta $62,x
    sta $63,x
    sta $64,x
    sta $65,x
    sta $66,x
    rts

// -----------------------------------------------------------------------------
// _fp_pack_from_fac1 — unpacked FAC1 → packed 5 bytes at (W2).
//   in:  W2 = destination pointer (5 bytes will be written)
//   out: 5 packed bytes written
//   clobbers: A, X, Y (W2 preserved)
//
// On exp=0, writes canonical all-zero (so val_eq's bytewise compare works).
// On non-zero, folds the FAC sign byte into bit 7 of mantissa MSB and clears
// the hidden 1 bit (it's implicit in packed form).
// -----------------------------------------------------------------------------
_fp_pack_from_fac1:
    // Order matters: LDY #0 sets Z based on Y, which would clobber the
    // exponent's zero flag. Set Y first, *then* LDA the exponent so the
    // BNE that follows tests the exponent — STA preserves flags.
    ldy #0
    lda FAC1
    sta (W2),y
    bne _fpp_nonzero

    // Zero — write canonical zero in remaining 4 bytes.
    iny
    lda #0
    sta (W2),y
    iny
    sta (W2),y
    iny
    sta (W2),y
    iny
    sta (W2),y
    rts

_fpp_nonzero:
    lda FAC1+1
    and #$7F                  // strip hidden bit
    ldx FAC1+5
    bpl _fpp_pos
    ora #$80                  // sign bit on
_fpp_pos:
    iny
    sta (W2),y                // byte 1 (sign + mantissa MSB)
    iny
    lda FAC1+2
    sta (W2),y
    iny
    lda FAC1+3
    sta (W2),y
    iny
    lda FAC1+4
    sta (W2),y
    rts

// -----------------------------------------------------------------------------
// _fp_load_left_right — the two operands of a binary operation into the FACs.
//   in:  RS deeper = left, top = right: each a FLOAT, an INT or a BOOL
//        (anything else: ERR_TYPE). RS is left as it is.
//   out: FAC2 = left, FAC1 = right.
//   clobbers: A, X, Y, W0, W2, B0..B3, B5.
// _fp_left_to_fac2 / _fp_right_to_fac2 — one of them, into FAC2 (float_mod).
// An integer is converted in the FAC (_num_w0_to_fac): mixed arithmetic makes
// no FLOAT object for it, and no ROM call.
// -----------------------------------------------------------------------------
_fp_load_left_right:
    jsr _fp_left_to_fac2
    jsr rs_peek_w0
    jmp _num_w0_to_fac1
_fp_left_to_fac2:
    ldy #2
    .byte $2C                 // BIT abs: skip the ldy #0
_fp_right_to_fac2:
    ldy #0
    jsr rs_peek_at_w0
    jmp _num_w0_to_fac2

// -----------------------------------------------------------------------------
// _fp_alloc_and_pack — allocate a fresh TYPE_FLOAT and pack FAC1 into it.
//   out: RV = new handle. Payload populated from FAC1.
//   clobbers: A, X, Y, W2 (the allocator leaves the W/B file alone).
// -----------------------------------------------------------------------------
_fp_alloc_and_pack:
    jsr _fp_alloc
    jmp _fp_pack_from_fac1   // tail-call: rts back to our caller

// _fp_alloc — a fresh TYPE_FLOAT, payload not yet written.
//   out: RV = handle, W2 = its 5-byte payload.
_fp_alloc:
    lda #5
    sta ALLOC_SIZE
    lda #0
    sta ALLOC_SIZE+1
    lda #TYPE_FLOAT
    sta ALLOC_TYPE
    jsr alloc
    jmp deref_RV_to_W2

// _fp_alloc_pack_post — `jsr _fp_alloc_and_pack ; jmp postamble` shortcut for
// the V4' routines that pack and return (str_to_float, the transcendentals).
_fp_alloc_pack_post:
    jsr _fp_alloc_and_pack
    jmp postamble

// -----------------------------------------------------------------------------
// float_add / float_sub / float_mul / float_pow / float_div / float_floordiv /
// float_mod — the binary operations.
//   in:  RS — left (deeper), right (top): numbers of any kind — FLOAT, INT,
//        BOOL (ERR_TYPE otherwise). Both consumed.
//   out: RV = the result, a new TYPE_FLOAT.
//
// No frame, like the integer operations: W0, W2 and B0..B5 of the caller are
// clobbered (W1, W3, B6, B7 are kept). The operands are values in the FACs
// before anything allocates, so they need no root.
//
// FAC convention of the ROM's register-form routines: left → FAC2,
// right → FAC1, result in FAC1 (FADDT: FAC2 + FAC1, FSUBT: FAC2 - FAC1,
// FMULTT: FAC2 * FAC1, FDIVT: FAC2 / FAC1, FPWRT: FAC2 ** FAC1).
// add / sub / mul / pow differ in the ROM address only: one body.
// -----------------------------------------------------------------------------
float_add:
    ldx #<BASIC_FADDT
    ldy #>BASIC_FADDT
    bne _fp_binop             // always (no ROM routine in page 0)
float_sub:
    ldx #<BASIC_FSUBT
    ldy #>BASIC_FSUBT
    bne _fp_binop
float_mul:
    ldx #<BASIC_FMULTT
    ldy #>BASIC_FMULTT
    bne _fp_binop
float_pow:
    ldx #<BASIC_FPWRT
    ldy #>BASIC_FPWRT
_fp_binop:
    stx _fp_basic_target+1
    sty _fp_basic_target+2
    jsr _fp_load_left_right
    jsr _fp_basic_envelope
// The exit of every binary operation: the operands off RS, RV = FAC1 as a
// new FLOAT.
_fp_binop_done:
    jsr rs_drop2
    jmp _fp_alloc_and_pack

// float_div — `/` with a FLOAT on either side. A zero divisor is
// ERR_DIV_ZERO, raised here before the ROM's own handler would be.
float_div:
    jsr _fp_load_divide
    jmp _fp_binop_done

// float_floordiv — floor(a / b), Python's `//`.
float_floordiv:
    jsr _fp_load_divide
    basic_op(BASIC_INT)       // FAC1 = floor(FAC1)
    jmp _fp_binop_done

// FAC1 = left / right (ERR_DIV_ZERO if right is zero).
_fp_load_divide:
    jsr _fp_load_left_right
    lda FAC1                  // the divisor's exponent: 0 = the value 0
    bne !+
    jmp panic_div_zero
!:
    basic_binop(BASIC_FDIVT)
    rts

// -----------------------------------------------------------------------------
// _basic_zp_save / _basic_zp_restore — bracket every BASIC-ROM call: the ROM's
// floating-point code keeps its own state at $4E-$72, but it also writes a
// few bytes that are ours. Those — and only those — are saved and put back:
//
//   $07        FP+1              CHARAC (INT, and what calls it: EXP, SIN, ...)
//   $12        W1                TANSGN (SIN / COS / TAN)
//   $22-$25    NEXT_DATA,        INDEX (the memory-form helpers the series
//              ALLOC_SIZE        routines and FOUT / FIN use)
//   $26-$2A    ALLOC_TYPE,       RESHO (the product / quotient of FMULT,
//              ERROR_CODE,       FDIV, MUL10)
//              FREE_HEAD,
//              ALLOC_GC_TRIED
//   $47        METHOD_RECEIVER+1 FOUT
//
// The list is every zero-page write below $48 that can be reached from the
// ROM entries the kernel calls (FADDT FSUBT FMULTT FDIVT FPWRT INT FOUT FIN
// EXP LOG SQR SIN COS TAN ATN): tests/test_operators.py walks the ROM from
// every BASIC_* entry of defs.asm (and FIN) and fails if the ROM writes a
// byte that is not in _basic_zp_tab; a second test runs programs and compares
// the whole of $02-$47 around every bracket. A new ROM entry is a new
// BASIC_* constant — and, if the walk says so, a new byte here.
//
// Leaf — clobbers A, X, Y. ~220 cycles each way (saving the whole of
// $02-$47 took 987).
// -----------------------------------------------------------------------------
_basic_zp_tab:
    .byte $07, $12, $22, $23, $24, $25, $26, $27, $28, $29, $2A, $47
.label BASIC_ZP_N = * - _basic_zp_tab

_basic_zp_save:
    ldx #BASIC_ZP_N - 1
!loop:
    ldy _basic_zp_tab,x
    lda $0000,y
    sta _basic_zp_buf,x
    dex
    bpl !loop-
    rts
_basic_zp_restore:
    ldx #BASIC_ZP_N - 1
!loop:
    ldy _basic_zp_tab,x
    lda _basic_zp_buf,x
    sta $0000,y
    dex
    bpl !loop-
    rts
_basic_zp_buf:
    .fill BASIC_ZP_N, 0

// -----------------------------------------------------------------------------
// basic_op(addr) / _fp_basic_envelope — the shared bank-flip + JSR + restore
// around every ROM call. The envelope always does the binary operations'
// ARISGN sign-prep and A = FAC1's exponent preload, both of which are
// harmless to the unary entries that ignore them.
//
// Each call is `ldx/ldy/jsr _fp_basic_xy` (7 bytes) and shares the envelope.
// Self-modifies the JMP target — nothing yields in here, and no IRQ-time
// code enters the FP routines.
// -----------------------------------------------------------------------------
.macro basic_op(addr) {
    ldx #<addr
    ldy #>addr
    jsr _fp_basic_xy
}

_fp_basic_xy:
    stx _fp_basic_target+1
    sty _fp_basic_target+2
_fp_basic_envelope:
    jsr _basic_zp_save
    // ARISGN ($6F) = FAC1.sign XOR FAC2.sign — required by FMULTT/FDIVT/FPWRT
    // for result-sign computation; harmless to other ROM entries (they don't
    // read ARISGN). Unary callers may see a random XOR if FAC2 was never set
    // up — still harmless because they don't read ARISGN either.
    lda FAC1+5
    eor FAC2+5
    sta ARISGN
    inc $01
    inc $01
    inc $01
    // A = FAC1 exp — required by register-form binops (BNE/BEQ on A at entry).
    // Other ROM entries ignore A or load their own; the preload is harmless.
    // INC $01 above clobbers Z/N so the LDA must come *after* it.
    lda FAC1
    jsr _fp_basic_target
    dec $01
    dec $01
    dec $01
    jmp _basic_zp_restore               // tail-jmp
_fp_basic_target:
    jmp $0000                            // patched per call

// -----------------------------------------------------------------------------
// fp_rom_error — BASIC's error vector ($0300) points here while Admiral runs
// (set at boot). The ROM's FP routines report trouble by `JMP ($0300)` with
// X = the BASIC error number: ?OVERFLOW (EXP(1000), 1E38*10), ?ILLEGAL
// QUANTITY (LOG / SQRT of a negative) and ?DIVISION BY ZERO. Left alone, that
// lands in BASIC's own handler — which prints the message and drops to the
// READY prompt with our heap and stacks still in place.
//
// Every ROM entry is bracketed by _basic_zp_save, so the ZP image is pending:
// bank the ROMs out, put zero page back, and raise the Admiral error.
// -----------------------------------------------------------------------------
fp_rom_error:
    lda #MEM_NORMAL
    sta $01
    txa
    pha
    jsr _basic_zp_restore
    pla
    cmp #20                              // ?DIVISION BY ZERO
    bne !+
    jmp panic_div_zero
!:
    jmp panic_overflow

// -----------------------------------------------------------------------------
// float_mod — Python-style float `%`: a - floor(a/b) * b (the sign of b).
// RS [a, b] stays in place until the end, for the two reloads.
// No frame (see float_add).
// -----------------------------------------------------------------------------
float_mod:
    jsr _fp_load_divide              // FAC1 = a / b
    basic_op(BASIC_INT)              // FAC1 = floor(a/b)
    jsr _fp_right_to_fac2            // FAC2 = b
    basic_binop(BASIC_FMULTT)        // FAC1 = floor(a/b) * b
    jsr _fp_left_to_fac2             // FAC2 = a
    basic_binop(BASIC_FSUBT)         // FAC1 = a - floor(a/b)*b
    jmp _fp_binop_done

// -----------------------------------------------------------------------------
// float_neg — -x for a FLOAT: the sign bit of a copy, no ROM call.
//   in:  RS top = a FLOAT handle (consumed).
//   out: RV = a new FLOAT holding -x (zero stays the canonical zero).
// No frame: W0 and W2 of the caller are clobbered.
// -----------------------------------------------------------------------------
float_neg:
    jsr rs_pop_w0
    jsr deref_W0_to_W2
    jsr _fp_unpack_to_fac1
    lda FAC1
    beq !+                           // 0.0 has no sign
    lda FAC1+5
    eor #$FF
    sta FAC1+5
!:
    jmp _fp_alloc_and_pack

// -----------------------------------------------------------------------------
// float_random — return a TYPE_FLOAT in [0, 1).
//
//   in:  (no args)
//   out: RV = freshly-allocated TYPE_FLOAT, ~31-bit mantissa precision.
//
// Build a value in [1.0, 2.0) by stuffing 4 rand8 bytes directly into FAC1
// (top mantissa byte's bit 7 is the explicit hidden-1; the remaining 31 bits
// are random), then subtract 1.0 to translate the range to [0.0, 1.0).
// Mirrors admiral's float__random uniformity. Costs 4× rand8 + one FSUB.
// -----------------------------------------------------------------------------
float_random:
    preamble_args(0, 0)

    lda #$81
    sta FAC1                        // exp = 1 (excess-128) → value in [1.0, 2.0)

    jsr rand8
    and #$7F                         // clear sign bit of mantissa MSB...
    ora #$80                         // ...and force the hidden-1 bit explicit.
    sta FAC1+1
    jsr rand8
    sta FAC1+2
    jsr rand8
    sta FAC1+3
    jsr rand8
    sta FAC1+4

    lda #0
    sta FAC1+5                       // sign byte = positive

    jsr _fp_alloc_and_pack           // RV = packed [1.0, 2.0)

    // Subtract 1.0: float_sub takes RS [a, b], returns a - b.
    rs_push(RV)
    lda #<FLOAT_ONE
    sta W0
    lda #>FLOAT_ONE
    sta W0+1
    rs_push(W0)
    jsr float_sub                    // RV = our_random - 1.0 → [0.0, 1.0)
    jmp postamble

// -----------------------------------------------------------------------------
// float_cmp — three-way compare of two NUMBERS: each a FLOAT, an INT or a
// BOOL (val_cmp sends every pair with a float in it here, so `1 < 1.5` and
// `1 == 1.0` need no conversion object). The two unpacked FACs are compared
// field by field — sign, then exponent and mantissa as one big-endian
// magnitude — so nothing is computed and nothing can overflow (a subtraction
// would: `1E38 > -1E38`). A 32-bit integer is exact in the 32-bit mantissa,
// so INT against FLOAT loses nothing.
//
//   in:  RS — left (deeper), right (top). Both consumed.
//   out: A = $FF / $00 / $01 (left < / == / > right). No allocation, no ROM.
// No frame: W0, W2 and B0..B5 of the caller are clobbered (val_cmp calls it
// inside its own frame).
// -----------------------------------------------------------------------------
float_cmp:
    jsr _fp_load_left_right     // FAC2 = left, FAC1 = right
    jsr rs_drop2
    lda FAC2+5
    eor FAC1+5
    bpl _fc_same_sign
    lda FAC2+5                  // different signs: the negative one is less
    bmi _fc_lt
    bpl _fc_gt
_fc_same_sign:
    ldx #0
!:
    lda FAC2,x                  // exponent, then the mantissa from the top
    cmp FAC1,x
    bne _fc_diff
    inx
    cpx #5
    bne !-
    lda #0
    rts
_fc_diff:
    ror                         // bit 7 = C: |left| > |right|
    eor FAC2+5                  // ... which is the smaller of two negatives
    bmi _fc_gt
_fc_lt:
    lda #$FF
    rts
_fc_gt:
    lda #1
    rts

// -----------------------------------------------------------------------------
// int_to_float — TYPE_INT (or BOOL) → a new TYPE_FLOAT.
//   in:  RS top = the number (consumed). A FLOAT is copied.
//   out: RV = new TYPE_FLOAT handle.
// No frame: W0, W2, B0..B3 and B5 of the caller are clobbered. Only FLOAT()
// needs the object; arithmetic and comparison convert in the FAC.
// -----------------------------------------------------------------------------
int_to_float:
    jsr rs_pop_w0
    jsr _num_w0_to_fac1
    jmp _fp_alloc_and_pack

// -----------------------------------------------------------------------------
// _num_w0_to_fac1 / _num_w0_to_fac2 — FAC1 / FAC2 = the number in W0: a
// FLOAT, an INT or a BOOL (anything else: ERR_TYPE). No allocation, no ROM.
//   clobbers: A, X, Y, W2; for an integer also B0..B3 and B5.
//
// An integer is normalised by hand: its magnitude is the 32-bit mantissa of
// a number with exponent $A0 (2^32 times the fraction), shifted left — the
// exponent stepping down — until the top bit is set. Exact, and a few
// hundred cycles where the ROM's GIVAYF, and FADDT for every byte, took
// 5 000 - 9 000.
// -----------------------------------------------------------------------------
_num_w0_to_fac1:
    lda #0
    sta FACOV                   // a fresh FAC1 has no bits below its mantissa
    .byte $2C                   // BIT abs: skip the next lda
_num_w0_to_fac2:
    lda #FAC2 - FAC1
    pha                         // the FAC's offset from FAC1
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_FLOAT
    bne _i2f_int
    jsr deref_W0_to_W2
    pla
    tax
    jmp _fp_unpack
_i2f_int:
    jsr int_load_a              // B0..B3 = the value (ERR_TYPE unless INT / BOOL)
    jsr int_abs_b0              // B0..B3 = |value|, B5 = $FF if it was negative
    pla
    tax
    lda B5
    sta FAC1+5,x                // the sign byte (0 for zero)
    ldy #$A0
    lda B0
    ora B1
    ora B2
    ora B3
    bne _i2f_norm
    tay                         // zero: exponent 0, mantissa 0
    beq _i2f_store              // always
_i2f_norm:
    lda B3
    bmi _i2f_store
    jsr shl_b0
    dey
    bne _i2f_norm               // always: a bit is set, Y stays above $80
_i2f_store:
    sty FAC1,x
    lda B3
    sta FAC1+1,x
    lda B2
    sta FAC1+2,x
    lda B1
    sta FAC1+3,x
    lda B0
    sta FAC1+4,x
    rts

// -----------------------------------------------------------------------------
// float_to_int — V4' conversion: TYPE_FLOAT → TYPE_INT (truncated toward zero).
//
// By hand from the mantissa and the exponent, the mirror of the integer path
// of _num_w0_to_fac. A magnitude of 2^31 or more wraps mod 2^32 like all
// integer arithmetic (PLANS/fixed-32-integers.md); 2^64 and up gives 0.
// (The ROM's QINT stops at signed 32 bits and leaves through BASIC's error
// vector beyond.)
//
//   1. exponent 0 (the value 0) or N = exponent - 128 <= 0 (|value| < 1): 0.
//   2. The 32-bit mantissa, hidden bit explicit, is the integer shifted by
//      N - 32 bits: left if positive, right if negative; 32 or more either
//      way leaves 0.
//   3. A negative value is negated.
//
//   in:  RS top = float handle.
//   out: RV = new TYPE_INT handle.
// -----------------------------------------------------------------------------
float_to_int:
    preamble_args(1, 0)

    rs_peek_at(W0, 0)
    jsr deref_W0_to_W2
    jsr _fp_unpack_to_fac1

    // exp = 0 → zero.
    lda FAC1
    bne _f2i_nonzero
    jmp _f2i_zero
_f2i_nonzero:
    sec
    sbc #128                    // A = N (binary-point position)
    bcs _f2i_n_ok
    jmp _f2i_zero               // exp < 128 → |value| < 1 → 0
_f2i_n_ok:
    beq _f2i_zero               // exp == 128 → [.5,1) → 0
_f2i_n_nonzero:
    sta B0                      // B0 = N (1..127)

    // 32-bit mantissa magnitude → B4..B7 (LE). FAC1+1 holds the hidden bit.
    lda FAC1+4
    sta B4
    lda FAC1+3
    sta B5
    lda FAC1+2
    sta B6
    lda FAC1+1
    sta B7

    // shift = N - 32 : + → left, − → right by abs. Result wraps mod 2^32.
    lda B0
    sec
    sbc #32
    beq _f2i_sign
    bpl _f2i_left

    // right shift by (32 - N)
    eor #$FF
    clc
    adc #1
    cmp #32
    bcs _f2i_zero               // shifts everything out
    tax
_f2i_rloop:
    lsr B7
    ror B6
    ror B5
    ror B4
    dex
    bne _f2i_rloop
    jmp _f2i_sign

_f2i_left:
    cmp #32
    bcs _f2i_zero               // all significant bits shifted past bit 31
    tax
_f2i_lloop:
    asl B4
    rol B5
    rol B6
    rol B7
    dex
    bne _f2i_lloop

_f2i_sign:
    // magnitude → B0..B3
    lda B4
    sta B0
    lda B5
    sta B1
    lda B6
    sta B2
    lda B7
    sta B3
    lda FAC1+5
    bpl _f2i_store
    jsr neg_b0                  // negate
_f2i_store:
    jmp int_post_b0              // RV = the INT in B0..B3; return

_f2i_zero:
    lda #0
    sta B0
    sta B1
    sta B2
    sta B3
    jmp int_post_b0              // RV = the INT in B0..B3; return
