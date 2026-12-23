// -----------------------------------------------------------------------------
// Built-in functions.
//
// Calling convention (v3 — arguments on RS):
//   - The call (`_call_dispatch`, parser.asm) evaluates the positional
//     arguments onto RS, sets ARGC and jumps to the implementation. No tuple
//     is built.
//     Function call f(a, b)   → RS: [a, b]
//     Method call obj.m(a, b) → RS: [obj, a, b]   (receiver is argument 0)
//   - Each builtin uses `preamble_call(MIN, MAX)` from preamble.asm:
//       out: a V4' frame whose RS args are the arguments (postamble takes
//            them off), W3 = the argument base, B7 = arg count.
//       Panics ERR_ARITY if count not in [MIN, MAX].
//   - Args are read via `arg_get(i, dst)` (mandatory) or
//     `arg_get_or(i, fallback_const, dst)` (optional with default).
//     W3 points into RS (see ARGV_Y0, defs.asm): it stays valid through any
//     allocation, and the arguments are rooted for the whole call. A body
//     that needs W3 for something else reads its arguments first.
//   - A small builtin builds NO frame (`args0` / `args1` / `args2` /
//     `argc_is` below): the call runs it in expression context, where
//     W0..W3 / B0..B7 are scratch. It takes its arguments off RS, leaves RV
//     and returns with rts — LEN, ORD, CHR, TYPE, ID, BOOL, ABS, CMP, INT,
//     FLOAT, STR, REPR, PEEK, POKE, KEY, GETC, GLOBALS, LOCALS, MEM,
//     list.APPEND, list.POP. A frame costs ~760 cycles: more than these do.
//   - A builtin that builds a string writes it with out_char (print.asm),
//     as the producer of `str_build` (str.asm): HEX, UPPER, LOWER, REPLACE,
//     JOIN. STR / REPR are val_str / val_repr.
//
// A builtin is its implementation (e.g., `builtin_len`) and a line in
// tools/build_tst.py's BUILTINS (or METHODS): the generated name tables map
// the name to the address. Builtins are not values — `nud_name` resolves the
// name when a `(` follows it.
//
// Note on `range`: returns a Python-2-style list, not an iterator: the
// for-loop iterates it by index like any list.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"

// =============================================================================
// builtin_len(x) — element count for STR / LIST / TUPLE / DICT.
//   in:   args = (x)
//   out:  RV = TYPE_INT handle holding len.
// =============================================================================
builtin_len:
    jsr args1
    // Type-guard before the deref: TYPE_INT / TYPE_FLOAT / TYPE_BOOL / TYPE_NONE
    // are not heap-allocated payloads, so dereferencing one (H_PTR is the
    // inline value, not a heap pointer) reads garbage. Panic instead.
    cmp #TYPE_INT
    beq _blen_panic
    cmp #TYPE_FLOAT
    beq _blen_panic
    cmp #TYPE_BOOL
    beq _blen_panic
    cmp #TYPE_NONE
    beq _blen_panic
    jsr deref_W0_to_W2           // A:X = O_LEN word
    jmp alloc_int_ax
_blen_panic:
    jmp panic_type

// =============================================================================
// builtin_range — Python-style range as a list (not an iterator).
//   range(end)              → the INTs 0 .. end-1
//   range(start, end)       → start .. end-1
//   range(start, end, step) → start, start+step, ... short of end; a negative
//                             step counts down. step == 0 gives an empty list.
// Every argument must be an INT.
//
// Two passes over raw 32-bit values, no handle arithmetic:
//   1. count the elements (cur += step while it is short of the end);
//   2. a list of that many slots, filled from its last one down with
//      cur -= step — so the start need not be kept.
// An element costs one inline INT and one slot store: no frame, no growth.
//
//   B0..B3  step (negated for pass 2)     W0:W1  end; pass 2: W0 = 2 * the
//   B4..B7  cur                                  slots left = the block
//   W2      the count; pass 2: the slot          offset of the next slot
//   W3      the argument base (pass 1)
// =============================================================================
builtin_range:
    preamble_call(1, 3)
    lda B7
    pha                          // the count: B4..B7 become the start
    lda #0
    ldx #7
!:
    sta B0,x
    dex
    bpl !-
    inc B0                       // start = 0, step = 1
    pla
    pha
    cmp #1
    beq _br_end                  // range(end)
    ldy #ARGV_Y0
    ldx #B4
    jsr _br_arg                  // start
    ldy #ARGV_Y0 - 2
    .byte $2C                    // BIT abs: skip the ldy
_br_end:
    ldy #ARGV_Y0
    ldx #W0
    jsr _br_arg                  // end
    pla
    cmp #3
    bne !+
    ldy #ARGV_Y0 - 4
    ldx #B0
    jsr _br_arg                  // step
!:
    // --- Pass 1: W2 = the number of elements ---
    lda #0
    sta W2
    sta W2+1
    lda B0
    ora B1
    ora B2
    ora B3
    beq _br_alloc                // step 0: an empty list
_br_count:
    // Is cur short of the end, in the step's direction? Signed 32-bit:
    // cur < end going up, end < cur going down.
    ldx #B4
    ldy #W0
    lda B3
    bpl !+
    ldx #W0
    ldy #B4
!:
    sec
    lda $00,x
    sbc $0000,y
    lda $01,x
    sbc $0001,y
    lda $02,x
    sbc $0002,y
    lda $03,x
    sbc $0003,y
    bvc !+
    eor #$80
!:
    bpl _br_alloc                // N ^ V clear: not below — the range ends
    inc W2
    bne !+
    inc W2+1
    bit W2+1
    bvs _br_oom                  // 16 384 elements fit no heap
!:
    jsr _br_step                 // cur += step
    bvc _br_count                // (past the INT range: the range ends there)

    // --- Pass 2: the list, filled from the end ---
_br_alloc:
    jsr neg_b0                   // step = -step
    lda W2
    ldy W2+1
    ldx #TYPE_LIST
    jsr _aai_ay                  // RV = a list of W2 null slots
    jsr rs_push_rv               // RS: [args.., list]
    .errorif O_HEADER != 2 || H_PTR != 0, "builtin_range: slot i is at block + 2*(i+1)"
    lda ALLOC_SIZE
    sta W0
    lda ALLOC_SIZE+1
    sta W0+1                     // W0 = 2 * count
_br_fill:
    lda W0
    ora W0+1
    beq _br_done
    jsr _br_step                 // cur -= step: the element of this slot
    ldx #B4
    jsr alloc_int_x              // RV = it as an INT (keeps the W/B file)
    // The slot, from the handle every time: the allocation may have
    // collected, and compaction moves the list's block.
    jsr rs_peek_w3               // W3 = the list
    ldy #H_PTR
    clc
    lda (W3),y
    adc W0
    sta W2
    iny
    lda (W3),y
    adc W0+1
    sta W2+1
    ldy #0
    lda RV
    sta (W2),y
    iny
    lda RV+1
    sta (W2),y
    lda W0                       // W0 -= 2 (it is even)
    bne !+
    dec W0+1
!:
    dec W0
    dec W0
    jmp _br_fill
_br_done:
    jmp postamble_pop_rv         // RV = the list
_br_oom:
    jmp panic_oom

// _br_step — cur (B4..B7) += step (B0..B3). V = signed overflow.
_br_step:
    clc
    lda B4
    adc B0
    sta B4
    lda B5
    adc B1
    sta B5
    lda B6
    adc B2
    sta B6
    lda B7
    adc B3
    sta B7
    rts

// _br_arg — the INT argument at (W3),y → the four ZP bytes at X.
//   ERR_TYPE unless it is an INT. clobbers: A, X, Y, RV2.
_br_arg:
    lda (W3),y
    sta RV2
    iny
    lda (W3),y
    sta RV2+1
    ldy #H_TYPE
    lda (RV2),y
    cmp #TYPE_INT
    beq !+
    jmp panic_type
!:
    ldy #0
!:
    lda (RV2),y
    sta $00,x
    inx
    iny
    cpy #4
    bne !-
    rts

// -----------------------------------------------------------------------------
// args0 / args1 / args2 — open a FRAMELESS builtin: ERR_ARITY unless it was
// called with 0 / 1 / 2 arguments, which come off RS into W0 (and W1).
// args1 leaves A = the type of W0.
// argc_is — the arity check alone (A = the count wanted): for a builtin that
// leaves its arguments on RS — for a routine that consumes them, or as the
// root of a value it still reads after it has allocated.
//
// _call_dispatch runs a builtin in expression context: W0..W3 / B0..B7 are
// scratch there, so a builtin that is a few instructions long needs no frame
// (760 cycles). It takes its arguments off RS, leaves RV and returns with
// rts. Off RS they are roots no more: read them before allocating — most of
// these end in the allocation of their result.
// -----------------------------------------------------------------------------
args2:
    lda #2
    jsr argc_is
    jsr rs_pop_w1
    jmp rs_pop_w0
args1:
    lda #1
    jsr argc_is
    jsr rs_pop_w0
    ldy #H_TYPE
    lda (W0),y
    rts
args0:
    lda #0
argc_is:
    cmp ARGC
    beq _argc_ok
    jmp panic_arity
// rv_w0 — RV = W0.
rv_w0:
    lda W0
    sta RV
    lda W0+1
    sta RV+1
_argc_ok:
    rts

// =============================================================================
// builtin_bool(x) — coerce any value to TRUE/FALSE via val_truthy.
// =============================================================================
builtin_bool:
    jsr args1
    jsr val_truthy               // A = 0 (falsy) or non-zero (truthy)
    jmp rv_bool_a

// =============================================================================
// builtin_abs(x) — magnitude. INT/BOOL → INT (negate if negative).
// FLOAT → FLOAT (clear sign bit). Other types panic ERR_TYPE.
// =============================================================================
builtin_abs:
    jsr args1
    cmp #TYPE_INT
    beq _babs_int
    cmp #TYPE_BOOL
    beq rv_w0                    // a bool is not negative
    cmp #TYPE_FLOAT
    beq _babs_float
    jmp panic_type

_babs_int:
    ldy #3
    lda (W0),y                   // the top byte: bit 31 is the sign
    bpl rv_w0
    jsr int_load_a
    jsr neg_b0
    jmp alloc_int_b0

_babs_float:
    // Packed MS-Basic float: byte 1 of payload holds (sign|mantissa-msb).
    jsr deref_W0_to_W2
    ldy #1
    lda (W2),y
    bpl rv_w0
    jsr rs_push_w0
    jmp float_neg                // consumes it; RV = -x

// =============================================================================
// builtin_chr(n) — INT/BOOL n → 1-byte TYPE_STR with payload = n & $FF.
// =============================================================================
builtin_chr:
    jsr args1
    jsr int_load_a               // B0..B3 = code; ERR_TYPE unless a number
    lda B1
    ora B2
    ora B3
    beq !+
    jmp panic_overflow           // not 0..255
!:
    jmp str_alloc_1_b0           // RV = the 1-char string

// =============================================================================
// builtin_ord(s) — TYPE_STR of length 1 → INT 0..255 of its byte.
// Any other length is ERR_TYPE.
// =============================================================================
builtin_ord:
    jsr args1
    jsr need_str_a
    jsr deref_W0_to_W2           // W2 = the bytes, A:X = their count, Y = 0
    cmp #1
    bne _bord_bad
    txa
    bne _bord_bad
    lda (W2),y
    jmp alloc_int_a
_bord_bad:
    jmp panic_type

// =============================================================================
// builtin_int(x) — coerce STR / BOOL / FLOAT / INT to TYPE_INT.
//   STR   → an optional `-`, then decimal digits and nothing else
//           (ERR_TYPE otherwise).
//   BOOL  → 1 or 0.
//   FLOAT → float_to_int (truncate toward zero).
//   INT   → the same handle.
// =============================================================================
builtin_int:
    lda #1
    jsr argc_is
    jsr rs_peek_w0_type              // the argument stays on RS ...
    cmp #TYPE_FLOAT
    bne !+
    jmp float_to_int                 // ... for this: consumes it, RV = INT
!:
    pha
    jsr _rs_inc_rsp                  // (nothing below allocates before it has
    pla                              // read the argument)
    cmp #TYPE_INT
    beq _bint_same
    cmp #TYPE_STR
    beq _bint_from_str
    jsr int_load_a                   // a BOOL: 1 / 0; ERR_TYPE for the rest
    jmp alloc_int_b0

_bint_from_str:
    jsr deref_W0_to_W2               // W2 = the bytes, A:X = their count
    cpx #0
    bne _bint_value_error            // (no number has 256 digits)
    sta B1                           // B1 = len
    tax
    beq _bint_value_error            // empty string

    lda #0
    sta B6                           // B6 = sign flag (int_parse_dec works
                                     // in B0..B5 / W2 / W3)

    ldy #0
    lda (W2),y
    cmp #'-'
    bne _bint_str_no_sign
    inc B6
    jsr inc_w2_w
    dec B1
    beq _bint_value_error            // string was just "-"
_bint_str_no_sign:
    // Digits only: int_parse_dec trusts its input (the lexer hands it a
    // checked span), and INT("12X") used to come back as a number.
    ldy B1
!:
    dey
    lda (W2),y
    cmp #'0'
    bcc _bint_value_error
    cmp #'9' + 1
    bcs _bint_value_error
    cpy #0
    bne !-
    lda W2
    sta W0
    lda W2+1
    sta W0+1
    lda B1
    jsr int_parse_dec                // RV = positive int

    lda B6
    beq _bint_str_done
    jsr rs_push_rv
    jmp int_negate                   // RV = negated
_bint_str_done:
    rts
_bint_same:
    jmp rv_w0

_bint_value_error:
    jmp panic_type

// =============================================================================
// builtin_float(x) — coerce INT / BOOL / FLOAT / STR to TYPE_FLOAT.
//   FLOAT → return same handle.
//   INT/BOOL → int_to_float.
//   STR → str_to_float (BASIC FIN).
// =============================================================================
builtin_float:
    lda #1
    jsr argc_is
    jsr rs_peek_w0_type               // the argument stays on RS: the
    cmp #TYPE_STR                     // conversions consume it
    bne !+
    jmp str_to_float
!:
    cmp #TYPE_FLOAT
    beq _bflt_same
    jsr int_load_a                    // (ERR_TYPE unless INT / BOOL)
    jmp int_to_float
_bflt_same:
    jsr rv_w0
    jmp _rs_inc_rsp

// =============================================================================
// builtin_exp / builtin_log / builtin_sqrt / builtin_sin / builtin_cos /
// builtin_tan / builtin_atan — INT / BOOL / FLOAT → TYPE_FLOAT.
//
// All seven funnel through one body (`_b_trig_body`) that handles the entire
// arc: preamble, coerce-to-float, unpack into FAC1, bank in BASIC + KERNAL,
// JSR into a *self-modified* ROM target, bank out, alloc + pack, postamble.
// Each user-facing entry is a 3-byte stub that loads its index 0..6 into A
// and falls into `_b_trig_dispatch`, which patches the JSR target from a
// 7-entry lo/hi table.
//
// Domain errors (LOG(x<=0), SQR(x<0), TAN at π/2 + nπ, EXP overflow) trip
// BASIC's own error vector — same exposure `**` already has via FPWRT.
// =============================================================================
// (Each `.byte $2C` — BIT abs — skips the next entry's `lda #n`: its read
// of $01A9..$06A9 is RAM, nothing happens.)
builtin_exp:  lda #0
              .byte $2C
builtin_log:  lda #1
              .byte $2C
builtin_sqrt: lda #2
              .byte $2C
builtin_sin:  lda #3
              .byte $2C
builtin_cos:  lda #4
              .byte $2C
builtin_tan:  lda #5
              .byte $2C
builtin_atan: lda #6
              // fall through

// Patch `_fp_basic_target` AFTER coerce, not before — int_to_float (called
// by the INT-coerce path) internally invokes basic_op(GIVAYF / FADDT / ...),
// which rewrites the target. Patching first would lose our ROM address.
// HW-stack PHA/PLA survives preamble_call_1_1_w0 + the coerce subroutine
// because preamble's own PHAs are balanced 1:1 with PLAs.
_b_trig_dispatch:
    pha                              // save index 0..6 across coerce
    jsr preamble_call_1_1_w0
    jsr _coerce_arg0_to_rs_float
    pla
    tax
    lda _b_trig_lo,x
    sta _fp_basic_target+1
    lda _b_trig_hi,x
    sta _fp_basic_target+2

    rs_peek_at(W0, 0)
    jsr deref_W0_to_W2
    jsr _fp_unpack_to_fac1

    jsr _fp_basic_envelope

    jsr _fp_alloc_and_pack
    jmp postamble

_b_trig_lo:
    .byte <BASIC_EXP, <BASIC_LOG, <BASIC_SQR, <BASIC_SIN, <BASIC_COS, <BASIC_TAN, <BASIC_ATN
_b_trig_hi:
    .byte >BASIC_EXP, >BASIC_LOG, >BASIC_SQR, >BASIC_SIN, >BASIC_COS, >BASIC_TAN, >BASIC_ATN

// _coerce_arg0_to_rs_float — after preamble_call_1_1_w0, W0 = arg-0 handle.
// Pushes a TYPE_FLOAT equivalent onto RS:
//   FLOAT      → push the original handle.
//   INT / BOOL → int_to_float (BOOL's 1-byte payload reads as a tiny int).
//   anything else → panic_type. `float(s)` is the explicit STR path.
_coerce_arg0_to_rs_float:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_FLOAT
    beq _c2f_float
    jsr int_load_a                   // ERR_TYPE unless INT / BOOL (B0..B3)
    jsr arg0_w0_push
    jsr int_to_float
    jmp rs_push_rv                   // tail
_c2f_float:
    jmp arg0_w0_push                 // tail

// =============================================================================
// builtin_str(x)  — the text of any value as a TYPE_STR: a string is itself
//                   (the same handle).
// builtin_repr(x) — the same, a string quoted: 'AB'. What a container shows
//                   of its items.
//
// Both are val_str / val_repr (print.asm): one renderer writes the text —
// INT, FLOAT, BOOL, NONE, CODE, and LIST "[e0,e1]", TUPLE "(e0,e1)", DICT
// "<k0:v0>" with every item as REPR — into a string allocated once.
// =============================================================================
builtin_str:
    lda #1
    jsr argc_is
    jsr val_str                       // (RS top = the argument: its root)
    jmp _rs_inc_rsp

builtin_repr:
    lda #1
    jsr argc_is
    jsr val_repr
    jmp _rs_inc_rsp

// =============================================================================
// builtin_rnd([start[, end]]) — random number, mirroring Admiral semantics.
//
//   rnd()              → FLOAT in [0, 1)
//   rnd(end)           → INT in [0, end)              if end is INT
//                      → FLOAT in [0, end)            if end is FLOAT
//   rnd(start, end)    → INT or FLOAT in [start, end). Mixed INT+FLOAT auto-
//                        casts to FLOAT (via cast_common_number_type), like
//                        Admiral's `built_in_rnd_2`.
//
// BOOL is rejected with ERR_TYPE in any bounded form (matches Admiral's
// `ifc c, TYPE_INT + TYPE_FLOAT` check). STR / containers also panic.
//
// rnd(end) is run as rnd(0, end): the INT path then computes
// 0 + rand31 % (end - 0) and the FLOAT path 0.0 + random() * (end - 0.0),
// both bit-identical to the dedicated one-arg forms (BASIC FP adds and
// subtracts zero exactly). One rand draw per call either way.
//
// Distribution: INT path allocates a non-negative 31-bit random integer and
// computes `rand % diff` (at most ~1/256 modulo bias for any payload size),
// mirroring Admiral's `int_random`. FLOAT path uses 31-bit mantissa entropy
// via `float_random` (4× rand8 + FSUB by 1.0).
// =============================================================================
builtin_rnd:
    preamble_call(0, 2)
    lda B7
    bne _brnd_bounded
    jsr float_random                  // rnd() → FLOAT in [0, 1)
    jmp postamble

_brnd_bounded:
    // Normalise to RS: [args, start, end]; rnd(end) = rnd(INT_0, end).
    cmp #2
    beq _brnd_two
    rs_push_const(INT_0)
    jsr _brnd_push_arg0
    jmp _brnd_common
_brnd_two:
    jsr _brnd_push_arg0
    arg_get(1, W0)
    jsr _brnd_push_num
_brnd_common:
    jsr cast_common_number_type       // both INT or both FLOAT
    jsr rs_peek_w0_type
    cmp #TYPE_FLOAT
    beq _brnd_float

    // -------- INT: start + rand31 % (end - start) --------
    jsr _brnd_push_end_start          // RS: [args, start, end, end, start]
    jsr int_sub_f                     // RV = diff (framed: W3 = the args)
    rs_push(RV)                       // RS: [args, start, end, diff]
    jsr _brnd_alloc_rand              // RV = rand31
    jsr _brnd_push_rv_diff            // RS: [.., diff, rand, diff]
    jsr int_mod_f                     // RV = rand % diff; RS: [.., diff]
    jsr _brnd_push_start_rv           // RS: [.., diff, start, mod]
    jsr int_add_f
    jmp postamble

_brnd_float:
    // -------- FLOAT: start + random() * (end - start) --------
    jsr _brnd_push_end_start
    jsr float_sub                     // RV = diff
    rs_push(RV)
    jsr float_random                  // RV = frnd
    jsr _brnd_push_rv_diff
    jsr float_mul                     // RV = frnd * diff
    jsr _brnd_push_start_rv
    jsr float_add
    jmp postamble

// _brnd_push_arg0 / _brnd_push_num — push args[0] / W0 after checking it is
// INT or FLOAT (anything else, BOOL included, is ERR_TYPE).
_brnd_push_arg0:
    arg_get(0, W0)
_brnd_push_num:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    beq _brnd_num_ok
    cmp #TYPE_FLOAT
    beq _brnd_num_ok
    jmp panic_type
_brnd_num_ok:
    jmp rs_push_w0

// RS: [.., start, end] → push end, start (for sub: minuend deeper).
_brnd_push_end_start:
    jsr rs_peek2_w0_w1
    rs_push(W1)
    jmp rs_push_w0

// RS: [.., diff] + RV → push RV, diff (for mod/mul: RV deeper).
_brnd_push_rv_diff:
    rs_push(RV)
    rs_peek_at(W0, 1)
    jmp rs_push_w0

// RS: [.., start, end, diff] + RV → push start, RV (for add).
_brnd_push_start_rv:
    rs_peek_at(W0, 2)
    rs_push(W0)
    jmp rs_push_rv

// Leaf helper: build a non-negative 31-bit random inline INT.
//   out: RV = new INT handle (0 .. 2^31-1).
//   clobbers: A, X, Y, B0..B3, W2/W3. (rand8 preserves X/Y/ZP.)
_brnd_alloc_rand:
    ldx #3
!:
    jsr rand8                         // (keeps X)
    sta B0,x
    dex
    bpl !-
    lsr B3                            // bit 31 off → non-negative
    jmp alloc_int_b0                  // tail: RV = inline int, returns to caller

// =============================================================================
// builtin_type(x) — return INT holding the H_TYPE tag byte.
// =============================================================================
builtin_type:
    jsr args1
    jmp alloc_int_a

// =============================================================================
// builtin_id(x) — return the handle address of x as a non-negative INT.
// =============================================================================
builtin_id:
    jsr args1
    lda W0
    ldx W0+1
    jmp alloc_int_ax

// =============================================================================
// builtin_globals() / builtin_locals() — return a scope dict.
//   globals() = ROOT_SCOPE (the task's top-level scope)
//   locals()  = CURRENT_SCOPE (current; differs from ROOT_SCOPE only inside a
//              string-call lambda where led_lparen swaps to a per-call scope)
//
// Mirrors Admiral's `built_in_globals` / `built_in_locals`
// (builtin.dasm16:260, 251).
//
// Body shared via the `.byte $2C` BIT-abs trick: X = 0 reads ROOT_SCOPE,
// X = $FE (-2, `lda zp,x` wraps inside page 0) CURRENT_SCOPE.
// =============================================================================
builtin_globals:
    ldx #0
    .byte $2C                    // BIT abs — eats next 2 bytes
builtin_locals:
    ldx #$FE                     // -2: shifts ZP base from ROOT_SCOPE to CURRENT_SCOPE
    lda ROOT_SCOPE,x
    sta RV
    lda ROOT_SCOPE+1,x
    sta RV+1
    jmp args0                    // (the arity; keeps RV)

// =============================================================================
// builtin_mem() — full GC cycle, then return the contiguous free heap byte
// count as INT. Free = NEXT_HANDLE - NEXT_DATA (below 64 KB: never negative).
// Mirrors Admiral's `built_in_mem` (builtin.dasm16:232).
// =============================================================================
builtin_mem:
    jsr args0
    jsr gc_collect               // (clobbers W0..W3 / B0..B7: scratch here)
    sec
    lda NEXT_HANDLE
    sbc NEXT_DATA
    tay
    lda NEXT_HANDLE+1
    sbc NEXT_DATA+1
    tax
    tya
    jmp alloc_int_ax

// =============================================================================
// builtin_cmp(a, b) — three-way compare via val_cmp.
//   Returns INT: -1 if a < b, 0 if a == b, 1 if a > b.
// =============================================================================
builtin_cmp:
    lda #2
    jsr argc_is
    jsr val_cmp                        // A = $FF / $00 / $01; consumes the two
    jmp alloc_int_sa                   // -1 / 0 / 1

// =============================================================================
// builtin_hex(x) — render INT/BOOL as a hex string. Format: "0XDD…" for
// non-negative values, "-0XDD…" for negatives. Two hex chars per significant
// magnitude byte (leading all-zero bytes trimmed; minimum one byte → "0X00").
// Upper case throughout: a lower-case letter is a graphics character on the
// C64 screen, and the lexer reads `0XBEEF` back as it does `0xbeef`.
//
// Written through out_char as the producer of str_build: 11 bytes at most,
// so the string is there after one run.
// =============================================================================
builtin_hex:
    jsr preamble_call_1_1_w0
    jsr int_load_a                       // B0..B3 = the value (a BOOL is
                                         // 1 / 0); ERR_TYPE for anything else
    jsr str_build
    jsr rs_peek_w0
    jsr int_load_a
    lda B3
    bpl _bhex_abs
    lda #'-'
    jsr out_char
    jsr neg_b0
_bhex_abs:
    lda #$30                             // '0'
    jsr out_char
    lda #$58                             // 'X': upper case, as every
    jsr out_char                         // letter the C64 screen shows
    ldx #3
_bhex_top:
    lda B0,x                             // the highest byte that is not 0,
    bne _bhex_byte                       // or the lowest
    dex
    bne _bhex_top
_bhex_byte:
    stx B4                               // (out_char keeps B4)
    lda B0,x
    lsr
    lsr
    lsr
    lsr
    jsr _bhex_digit
    ldx B4
    lda B0,x
    and #$0F
    jsr _bhex_digit
    ldx B4
    dex
    bpl _bhex_byte
    rts

_bhex_digit:
    cmp #10
    bcc _bhex_num
    adc #($41 - $30 - 10 - 1)            // C=1: 10..15 → 'A'..'F' below
_bhex_num:
    adc #$30                             // 0..9 → '0'..'9'
    jmp out_char

// =============================================================================
// builtin_wset(col, row, ch) — direct screen poke at (col, row).
//   col, row : INTs in [0, SCREEN_COLS) / [0, SCREEN_ROWS).
//   ch       : 1-char TYPE_STR (PETSCII).
// PETSCII is translated to a screen code via the same rule as
// screen_put_char. Color RAM is left untouched — call MC.COLOR or POKE
// $D800+ explicitly to change a cell's color.
// Returns None. Out-of-range / wrong types → return None silently (Admiral
// `built_in_win_set` parity, builtin.dasm16:831).
// =============================================================================
builtin_wset:
    preamble_call(3, 3)
    jsr _arg_cell                // B0 = col, B1 = row
    bne _bws_done                // outside the screen

    arg_get(2, W0)
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    bne _bws_done
    jsr deref_W0_to_W2
    cmp #1
    bne _bws_done
    ldy #0
    lda (W2),y                   // PETSCII byte
    jsr petscii_to_screen_code
    pha

    lda B1
    jsr scr_row_offset_to_w2_a   // W2 = row base on the task's output console
    ldy B0
    pla
    sta (W2),y

_bws_done:
    jmp postamble_return_none

// _arg_cell — arguments 0 and 1 as a screen cell: B0 = the column, B1 = the
// row, each clipped to the screen. Z = 0 (B2 != 0) if either was outside it.
// ERR_TYPE unless both are numbers. clobbers: A, X, Y, W0, W2, B3.
_arg_cell:
    lda #0
    sta B2
    ldy #ARGV_Y0
    lda #SCREEN_COLS
    jsr _arg_coord
    sta B0
    ldy #ARGV_Y0 - 2
    lda #SCREEN_ROWS
    jsr _arg_coord
    sta B1
    lda B2
    rts
// A = the limit, Y = the argument's place → A = its value, at most limit - 1.
_arg_coord:
    sta B3
    jsr arg_get_w0
    jsr int_to_unsigned_byte_W0  // C = 1: A = 0..255
    bcc !+
    cmp B3
    bcc _arg_coord_ok
!:
    inc B2
    ldx B3
    dex
    txa
_arg_coord_ok:
    rts


// =============================================================================
// builtin_wget(col, row) — read screen at (col, row), return 1-char TYPE_STR.
// Out-of-range → return None.
//
// Reverses screen_put_char's translation: screen codes $00..$1F → PETSCII
// $40..$5F. Anything else passes through unchanged.
// =============================================================================
builtin_wget:
    preamble_call(2, 2)
    jsr _arg_cell                // B0 = col, B1 = row
    bne _bws_done                // outside the screen: None

    lda B1
    jsr scr_row_offset_to_w2_a
    ldy B0
    lda (W2),y                   // screen code
    cmp #$20
    bcs _bwg_no_inv
    adc #$40                     // $00..$1F → $40..$5F PETSCII (C = 0 here)
_bwg_no_inv:
    sta B0                       // PETSCII byte
    jsr str_alloc_1_b0
    jmp postamble


// =============================================================================
// builtin_peek(addr) — the byte at an address, 0..255.
// builtin_poke(addr, val) — store the low byte of val there; returns NONE.
//
// addr, val: INT (or BOOL), else ERR_TYPE; the low 16 / 8 bits count.
// MEM_IO ($35) is banked across the byte access so VIC/SID/CIA registers are
// reachable. Frameless.
// =============================================================================
builtin_peek:
    jsr args1
    jsr int_load_a                      // B0:B1 = the address
    ldx $01
    ldy #MEM_IO
    sty $01
    ldy #0
    lda (B0),y
    stx $01
    jmp alloc_int_a

builtin_poke:
    jsr args2
    jsr int_load_a                      // B0:B1 = the address
    jsr int_load_b                      // B4 = the value's low byte
    ldx $01
    ldy #MEM_IO
    sty $01
    ldy #0
    lda B4
    sta (B0),y
    stx $01
    jmp rv_none

// =============================================================================
// builtin_code(s) — clone a TYPE_STR's payload into a new TYPE_CODE handle.
// The returned value is callable as `code(arg1, ..., arg5)` — `f(args)`
// dispatches to a JSR into the byte payload when f is TYPE_CODE, with W0 set
// to the code's own load address and arg handles in W1/W2/W3/B0:B1/B2:B3.
// Use this around hand-written `\xNN` literals or any STR you want to mark as
// machine code. asm.admiral's A.GO() also returns TYPE_CODE.
// =============================================================================
builtin_code:
    jsr preamble_call_1_1_w0
    jsr need_str_a

    // Unified TYPE_CODE framing: every payload is a PIC plugin image.
    //   +0 jsr SYS_LENTER  (signature; sets W0 = base+3)
    //   +3 the caller's bytes (position-independent by contract)
    // Size = len + 3.
    jsr deref_W0_to_W2                  // A:X = the source's length
    clc
    adc #3
    sta ALLOC_SIZE
    txa
    adc #0
    sta ALLOC_SIZE+1
    jsr str_alloc                       // RV = new object (rooted below)
    rs_push(RV)                         // RS: [args, code]
    ldy #H_TYPE
    lda #TYPE_CODE
    sta (RV),y                          // retag in place
    jsr deref_RV_to_W2                  // W2 = dest payload (data start)

    // Header: `jsr SYS_LENTER`.
    ldy #0
    lda #$20                            // JSR opcode
    sta (W2),y
    iny
    lda #<SYS_LENTER
    sta (W2),y
    iny
    lda #>SYS_LENTER
    sta (W2),y

    // The source's bytes to dest+3. The source is derefed again, after the
    // allocation (a collection may have moved it).
    clc
    lda W2
    adc #3
    sta GC_DEST
    lda W2+1
    adc #0
    sta GC_DEST+1
    jsr arg0_w0_deref                   // W2 = the source's bytes, A:X = length
    sta W3
    stx W3+1
    jsr mem_copy_down                   // W3 bytes, (W2) → (GC_DEST)
    jmp postamble_pop_rv                // RV = the new TYPE_CODE

// =============================================================================
// builtin_exec(src) — execute `src` in the ROOT scope: statements run one by
// one and the last statement's value is returned (NONE for statements and
// NONE-valued expressions). Nothing is printed and `_` is not bound here —
// that is shell policy (examples/sh.admiral binds GLOBALS()["_"] and prints).
//
// Runs in ROOT_SCOPE (Python-exec-style globals): a user shell's variables
// must live in the root scope so they survive the shell call's own local
// scope — and a panic-triggered shell restart.
//
// The caller sits mid-parse in its own source, so the outer lexer state is
// saved around parser_exec (same discipline as stmt_while's re-lex).
// =============================================================================
builtin_exec:
    jsr preamble_call_1_1_w0
    jsr need_str_a
    // Swap to the root scope; keep the caller's scope on FS. (The handle
    // value is stable and the scope object stays rooted via the call
    // chain's RS entries.)
    fs_push(CURRENT_SCOPE)
    lda ROOT_SCOPE
    sta CURRENT_SCOPE
    lda ROOT_SCOPE+1
    sta CURRENT_SCOPE+1

    jsr lexer_save                     // outer program's position → FS
    jsr arg0_w0_push                   // RS: [..., src] for parser_exec
    jsr parser_exec                    // consumes src; RV = last value
    jsr lexer_restore

    fs_pop(CURRENT_SCOPE)
    jmp postamble                      // RV = parser_exec's last value

// =============================================================================
// builtin_bitmap(on) — warm-restart Admiral into a heap config that does
// (or doesn't) reserve VIC bitmap memory.
//   falsy  → text-only / full-heap (handle ceiling $FFF8).
//   truthy → bitmap-capable: reserve $DC00-$FFFF for the screen RAM +
//            hi-res / multicolor bitmap (handle ceiling $DC00).
// Sets GFX_CONFIG, then JMPs to boot — NEVER returns (re-enters the REPL).
// boot resets the HW stack + RS/FS. The
// workspace is wiped (it's a restart) — programs/data persist on disk.
// (Named for the VIC's bitmap mode the reservation enables; this function
// only sets up the memory map — the actual VIC mode flip happens later via
// HIRES.SHOW() / MC.SHOW() / TEXT.SHOW() in user-space extensions.)
// =============================================================================
builtin_bitmap:
    jsr preamble_call_1_1_w0     // W0 = arg0 handle
    jsr val_truthy               // A = 0 (falsy) / 1 (truthy); leaf, no GC
    sta GFX_CONFIG
    jmp boot                     // never returns

// =============================================================================
// builtin_cursor([col, row]) — get/set cursor.
//   0 args : returns (col, row) tuple of two 1-byte INTs.
//   2 args : sets cursor (clamped to screen bounds), returns None.
//   1 arg  : ERR_ARITY.
// Mirrors Admiral's `built_in_cursor` (builtin.dasm16:753).
// =============================================================================
builtin_cursor:
    preamble_call(0, 2)
    lda B7
    beq _bcur_get
    cmp #2
    beq _bcur_set
    jmp panic_arity

_bcur_set:
    jsr _arg_cell                // B0 = col, B1 = row, clipped to the screen
    lda B0
    sta SCREEN_COL
    lda B1
    sta SCREEN_ROW
    jmp postamble_return_none

_bcur_get:
    lda SCREEN_COL
    jsr alloc_int_a
    jsr rs_push_rv               // RS: [col]
    lda SCREEN_ROW
    jsr alloc_int_a
    jsr rs_push_rv               // RS: [col, row]
    lda #2
    jsr tuple_from_rs            // RV = (col, row)
    jmp postamble


// =============================================================================
// builtin_format() — re-initialize the disk in drive 8 with name "ADMIRAL",
// id "01". Wipes all files. Returns None.
//   Raises ERR_DISK if the 1541 reports a non-zero status code.
// =============================================================================
builtin_format:
    jsr preamble_call_0_0

    lda #<DOS_CMD_FORMAT
    sta W0
    lda #>DOS_CMD_FORMAT
    sta W0+1
    lda #DOS_CMD_FORMAT_LEN
    sta B0
    jsr _disk_cmd
    jmp postamble_return_none

// _disk_cmd — a DOS command (W0 = its bytes, B0 = their count) and its status.
// _disk_end — close the data channel and read the status.
// _disk_ok  — ERR_DISK unless the DOS status code in A is below 20 (00-19
//             are informational, CBM convention: 01,FILES SCRATCHED).
_disk_cmd:
    jsr disk_dos_cmd_check            // A = DOS status code
    jmp _disk_ok
_disk_end:
    jsr disk_close_data
    jsr disk_status_check             // A = DOS status code
_disk_ok:
    cmp #20
    bcc _disk_rts
    jmp panic_disk

// _disk_name — a file name: W0 = the handle → W0 = W2 = its bytes, B0 = its
// length. ERR_TYPE unless it is a string of 1..12 characters.
//   clobbers: A, X, Y.
_disk_name:
    jsr need_str_w0
    jsr deref_W0_to_W2                // W2 = name bytes, A:X = length
    sta B0
    cpx #0
    bne _disk_name_bad
    cmp #0
    beq _disk_name_bad
    cmp #13
    bcs _disk_name_bad
    lda W2
    sta W0
    lda W2+1
    sta W0+1
_disk_rts:
    rts
_disk_name_bad:
    jmp panic_type


// =============================================================================
// builtin_load(name) — read the file `name` and reconstruct the object graph.
// Returns the root handle (the first record of the stream).
//   name : TYPE_STR, 1..12 chars (PETSCII).
//   Raises ERR_TYPE for bad name; ERR_DISK if the read fails.
// =============================================================================
builtin_load:
    jsr preamble_call_1_1_w0          // W0 = name handle
    jsr load_w0
    jmp postamble

// load_w0 — LOAD's body, shared with IMPORT (stmt_import): W0 = name handle
// → RV = root handle. Runs in the caller's V4' frame (clobbers W0-W2, B0).
load_w0:
    inc PAUSE_BLOCKED                 // suppress NMI banner during disk op
    jsr _disk_name                    // W0 = the name's bytes, B0 = length
    jsr disk_open_seq_r               // CHKIN lfn 2

    jsr disk_deserialize              // RV = root handle; 0 = empty stream

    rs_push(RV)                       // root via RS so close+status are safe
    jsr _disk_end
    jsr rs_pop_rv
    lda RV+1                          // (no handle lives in page 0)
    bne !+
    jmp panic_disk                    // no DOS error, yet not one record
!:
    dec PAUSE_BLOCKED                 // happy-path balance
    rts


// =============================================================================
// builtin_save(name, obj) — serialize `obj` (and everything reachable from it)
// to disk under `name`. Returns None.
//   name : TYPE_STR, 1..12 chars (PETSCII).
//   obj  : any value; container subtypes are walked recursively.
//   Existing files with this name are silently overwritten (DOS @0:NAME,S,W).
//
//   Raises ERR_TYPE for non-string name, oversized/empty name.
//   Raises ERR_DISK if the 1541 reports a non-zero post-write status (write
//     protect, disk full, etc.).
// =============================================================================
builtin_save:
    jsr preamble_call_2_2_w0_w1       // W0 = name, W1 = obj
    inc PAUSE_BLOCKED                 // suppress NMI banner during disk op
    jsr _disk_name                    // W0 = the name's bytes, B0 = length
    rs_push(W1)                       // obj: read back after the open call
    jsr disk_open_seq_w               // CHKOUT lfn 2

    rs_peek(W0)                       // W0 = obj
    jsr disk_serialize_w0
    jsr _disk_end

    dec PAUSE_BLOCKED                 // happy-path balance; panic paths reset via error_handler
    jmp postamble_return_none


// =============================================================================
// builtin_rm(name) — delete a file by name. Returns None.
//   name : TYPE_STR, 1..12 chars (PETSCII).
//   Raises ERR_TYPE for non-string args, oversized names, or empty names.
//   Raises ERR_DISK if the DOS scratch fails (file not found, write-protect,
//     etc.).
//
// Builds "S:NAME" in disk_filename_buf and dispatches via the cmd channel.
// =============================================================================
builtin_rm:
    jsr preamble_call_1_1_w0          // W0 = filename handle
    jsr _disk_name                    // W2 = the name's bytes, B0 = length

    // "S:" + the name into disk_filename_buf.
    lda #$53                          // 'S'
    sta disk_filename_buf
    lda #$3A                          // ':'
    sta disk_filename_buf + 1
    ldy B0
_brm_copy:
    dey
    lda (W2),y
    sta disk_filename_buf + 2,y
    tya
    bne _brm_copy

    lda #<disk_filename_buf
    sta W0
    lda #>disk_filename_buf
    sta W0+1
    inc B0
    inc B0                            // + the "S:" prefix
    jsr _disk_cmd
    jmp postamble_return_none


// =============================================================================
// builtin_dir() — read directory and return { TYPE_STR name : TYPE_INT blocks }.
//   Empty disk → empty dict. Header line and "BLOCKS FREE." footer are skipped.
//   Raises ERR_DISK if the post-read status is non-zero.
// =============================================================================
builtin_dir:
    jsr preamble_call_0_0
    jsr disk_dir                       // RV = dict
    rs_push(RV)                        // root across close + status
    jsr _disk_end
    jmp postamble_pop_rv


// =============================================================================
// builtin_getc() — block until a key arrives; return it as a 1-char
// TYPE_STR. Mirrors Admiral's `built_in_getchar` (builtin.dasm16:661).
// The wait is kbd_getchar's (keyboard.asm): only the shown console's owner
// reads, the others yield meanwhile.
// =============================================================================
builtin_getc:
    jsr args0
    jsr kbd_getchar
    sta B0
    jmp str_alloc_1_b0


// =============================================================================
// builtin_key() — non-blocking GETIN poll. Returns a 1-char TYPE_STR if a
// key was buffered, else None. Mirrors Admiral's `built_in_key`. Only the
// shown console's owner reads the keyboard (as GETC/INPUT): the others get
// None.
// =============================================================================
builtin_key:
    jsr args0
    // Interactive wait → this task's shell-restart guard is satisfied.
    ldx ts_cur
    lda #0
    sta t_shell_retry,x
    cpx CON_VIS
    bne _bky_empty
    jsr kbd_getin                      // A = the key, 0 = none
    beq _bky_empty
    sta B0
    jmp str_alloc_1_b0
_bky_empty:
    jmp rv_none


// =============================================================================
// builtin_input([prompt [, hist]]) — print the optional prompt, then read one
// edited line through the shared assembly line editor (_rpl_read_line):
// cursor keys, history recall, live cursor, redraw + horizontal scroll.
// Returns the line as a TYPE_STR (without the trailing newline).
//
// `hist` is a TYPE_LIST of TYPE_STR the user keeps (a shell appends each
// line itself): UP/DOWN recall its entries newest-first. Its handle sits on
// FS while the editor runs (0 = no history); the editor re-derefs it on
// every recall, so a GC during the key wait is harmless. Line length caps
// at REPL_LINE_CAP (64).
builtin_input:
    preamble_call(0, 2)

    // Print the prompt (if any) so the cursor lands at the text start column.
    lda B7
    beq _bin_no_prompt
    arg_get(0, W0)
    jsr need_str_w0
    jsr rs_push_w0
    jsr print_str
_bin_no_prompt:

    // History list (arg 1, optional) → word on FS for the editor's UP/DOWN
    // (_rpl_hist_len reads it there); 0 = none.
    lda #0
    sta W0
    sta W0+1
    lda B7
    cmp #2
    bcc _bin_no_hist
    arg_get(1, W0)
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_LIST
    beq _bin_no_hist
    jmp panic_type
_bin_no_hist:
    fs_push(W0)

    // Anchor the editor on the prompt's row; base_col/prompt_last are
    // captured by _rpl_read_line from the live cursor + screen.
    lda SCREEN_ROW
    sta repl_line_anchor_row
    jsr _rpl_read_line               // fills repl_line_buf / repl_line_len
    fs_pop(W0)                       // drop the history word

    // Copy repl_line_buf[0..len) into a fresh TYPE_STR.
    lda repl_line_len
    sta ALLOC_SIZE
    lda #0
    sta ALLOC_SIZE+1
    jsr str_alloc                    // RV = new STR (may GC; buf is static)
    rs_push(RV)                      // RS: [args, result]
    jsr deref_RV_to_W2               // W2 = payload
    ldy #0
_bin_copy:
    cpy repl_line_len
    beq _bin_copy_done
    lda repl_line_buf,y
    sta (W2),y
    iny
    bne _bin_copy                    // always: a line is REPL_LINE_CAP at most
_bin_copy_done:

    // Echo the closing newline so subsequent output starts on a fresh row.
    lda #$0D
    jsr screen_put_char

    jmp postamble_pop_rv             // RV = result

// =============================================================================
// Method-style builtins. The receiver is argument 0 — `led_dot` stages
// METHOD_RECEIVER, which `_call_dispatch` pushes on RS before the arguments.
// For an N-arg method like obj.m(a, b) the arguments are (obj, a, b) and the
// impl reads obj via `arg_get(0, ...)`.
// =============================================================================

// The string methods. A search is str_scan (str.asm) on raw pointers loaded
// by str_pair; a method that builds a string writes it with out_char as the
// producer of str_build. The receiver is a string by dispatch, an argument is
// whatever the caller wrote: need_str_* / str_pair check it.

// w2_add_b6 — W2 += B6:B7: a pointer to an offset in the bytes it points at.
//   clobbers: A. C = the carry out.
w2_add_b6:
    clc
    lda W2
    adc B6
    sta W2
    lda W2+1
    adc B7
    sta W2+1
    rts

// need_str_w0 / need_str_w1 — ERR_TYPE unless the handle in W0 / W1 is a
// TYPE_STR.
//   clobbers: A, Y.
need_str_w0:
    ldy #H_TYPE
    lda (W0),y
    bne _need_str                     // always (type tags are non-zero)
need_str_w1:
    ldy #H_TYPE
    lda (W1),y
// need_str_a — the same for a type tag in A (preamble_call_1_1_w0 leaves it).
need_str_a:
_need_str:
    cmp #TYPE_STR
    beq !+
_need_str_bad:
    jmp panic_type
!:
    rts

// --- str.upper() / str.lower() — a copy with the letters of the other case
// folded ($61-$7A → $41-$5A, or back).
builtin_str_upper:
    lda #$61
    .byte $2C
builtin_str_lower:
    lda #$41
    sta _bs_case_lo+1
    clc
    adc #26
    sta _bs_case_hi+1
    jsr preamble_call_1_1_w0
    jsr str_build
    jsr rs0_deref_w2                  // the receiver: W2 = bytes, A:X = count
    sta B0
    stx B1
    ora B1
    beq _bs_case_done
_bs_case_loop:
    ldy #0
    lda (W2),y
_bs_case_lo:
    cmp #$00                          // (patched) the first letter to fold
    bcc _bs_case_out
_bs_case_hi:
    cmp #$00                          // (patched) the last one + 1
    bcs _bs_case_out
    eor #$20
_bs_case_out:
    jsr out_char                      // (the string sinks keep W2)
    jsr inc_w2_w
    jsr dec_b01_w
    lda B0
    ora B1
    bne _bs_case_loop
_bs_case_done:
    rts

// --- str.find(sub[, start[, end]]) — the first position of sub in
// me[start:end], or -1. start / end are clipped as a slice's bounds are
// (negative counts from the end); an empty sub is found at start.
builtin_str_find:
    preamble_call(2, 4)
    jsr arg0_w0_deref                 // A:X = me's length
    sta B0
    stx B1
    ldx B7                            // the argument count (_asl_bound keeps X)
    lda #0
    sta B2
    sta B3                            // B2:B3 = start
    cpx #3
    bcc _bfind_end
    arg_get(2, W1)
    jsr _asl_bound                    // B5:B6 = the bound, 0..length
    lda B5
    sta B2
    lda B6
    sta B3
_bfind_end:
    lda B0
    sta B5
    lda B1
    sta B6                            // B5:B6 = end: the length, or ...
    cpx #4
    bcc _bfind_range
    arg_get(3, W1)
    jsr _asl_bound
_bfind_range:
    sec                               // B0:B1 = end - start: the bytes to search
    lda B5
    sbc B2
    sta B0
    lda B6
    sbc B3
    sta B1
    bcs !+
    lda B5                            // start is past end: an empty range there
    sta B2
    lda B6
    sta B3
    lda #0
    sta B0
    sta B1
!:
    lda B2
    sta B6
    lda B3
    sta B7                            // B6:B7 = start
    arg_get(0, W0)
    arg_get(1, W1)
    jsr str_pair                      // W2 = me's bytes, W3 / B2:B3 = sub
    php                               // Z: sub is empty
    lda W2
    sta W1
    lda W2+1
    sta W1+1                          // W1 = me's first byte
    jsr w2_add_b6                          // from start ...
    lda B0
    sta B4
    lda B1
    sta B5                            // ... B4:B5 bytes
    plp
    beq _bfind_at                     // an empty sub is at start
    jsr str_scan
    bcc _bfind_none
_bfind_at:
    sec
    lda W2
    sbc W1
    tay
    lda W2+1
    sbc W1+1
    tax
    tya
    jmp postamble_set_rv_uint16
_bfind_none:
    lda #$FF                          // -1
    jsr alloc_int_sa
    jmp postamble

// --- str.startswith(prefix) / str.endswith(suffix)
builtin_str_startswith:
    lda #0
    .byte $2C
builtin_str_endswith:
    lda #1
    pha
    jsr preamble_call_2_2_w0_w1
    jsr str_pair
    sec                               // B6:B7 = the only place for a suffix
    lda B4
    sbc B2
    sta B6
    lda B5
    sbc B3
    sta B7
    pla
    bcc _bsw_false                    // me is the shorter
    beq _bsw_at
    jsr w2_add_b6
_bsw_at:
    jsr str_at
    bne _bsw_false
    jmp postamble_return_true
_bsw_false:
    jmp postamble_return_false

// --- str.split([sep]) — the list of the parts of me.
//   SPLIT()    : the words — the runs between spaces / line ends ($0D, $0A);
//                none in "".
//   SPLIT(sep) : the parts between each sep: "A,,B".SPLIT(",") is
//                ['A','','B'], "".SPLIT(",") is ['']. An empty sep is ERR_TYPE.
//
// RS: [me, sep, list] — without a sep, me once more in its place. Every part
// allocates (and the list may grow), so the state between two parts is
// offsets: B6:B7 = where the next part starts; the pointers are loaded again
// for each one (_bsp_load: W1 = me's length, B4:B5 = the bytes left).
builtin_str_split:
    preamble_call(1, 2)
    lda B7
    pha                               // 1: no separator
    lsr
    bne _bsp_sep
    jsr arg0_w0_push                  // RS: [me, me]
    jmp _bsp_list
_bsp_sep:
    arg_get(1, W0)
    jsr need_str_w0
    jsr deref_W0_to_W2                // A:X = the separator's length
    stx B0
    ora B0
    beq _bsp_type                     // an empty separator
_bsp_list:
    lda #0
    sta B6
    sta B7
    ldx #TYPE_LIST
    jsr _array_alloc_init             // RV = []
    jsr rs_push_rv                    // RS: [me, sep, list]
    pla
    lsr
    beq _bsp_words

_bsp_next:
    jsr _bsp_load
    jsr str_scan                      // C = 1: a separator at W2
    php
    jsr _bsp_here                     // B0:B1 = the part's end
    clc
    lda B0
    adc B2
    pha
    lda B1
    adc B3
    pha                               // past the separator: the next start
    jsr _bsp_part
    pla
    sta B7
    pla
    sta B6
    plp
    bcs _bsp_next
_bsp_done:
    jmp postamble_pop_rv              // RV = the list
_bsp_type:
    jmp panic_type

_bsp_words:
    jsr _bsp_load
    lda #0
    jsr _bsp_run                      // over the whitespace
    lda B4
    ora B5
    beq _bsp_done                     // nothing after it
    jsr _bsp_here
    lda B0
    sta B6
    lda B1
    sta B7                            // the word starts here
    lda #1
    jsr _bsp_run                      // over the word
    jsr _bsp_here                     // B0:B1 = its end
    lda B0
    pha
    lda B1
    pha
    jsr _bsp_part
    pla
    sta B7
    pla
    sta B6
    jmp _bsp_words

// me and the separator loaded, from offset B6:B7 on.
_bsp_load:
    rs_peek_at(W0, 2)
    rs_peek_at(W1, 1)
    jsr str_pair
    lda B4
    sta W1
    lda B5
    sta W1+1                          // W1 = me's length
    jsr w2_add_b6
    sec
    lda B4
    sbc B6
    sta B4
    lda B5
    sbc B7
    sta B5
    rts

// B0:B1 = the offset W2 is at: the length less the bytes left.
_bsp_here:
    sec
    lda W1
    sbc B4
    sta B0
    lda W1+1
    sbc B5
    sta B1
    rts

// Step W2 over the bytes that are whitespace (A = 0) or are not (A = 1).
_bsp_run:
    sta B2
_bsp_run_loop:
    lda B4
    ora B5
    beq _bsp_run_end
    ldy #0
    lda (W2),y
    ldx #0
    cmp #$20
    beq !+
    cmp #$0D
    beq !+
    cmp #$0A                          // "\n"
    beq !+
    inx
!:
    cpx B2
    bne _bsp_run_end
    jsr inc_w2_w
    lda B4
    bne !+
    dec B5
!:
    dec B4
    jmp _bsp_run_loop
_bsp_run_end:
    rts

// Append me[B6:B7 .. B0:B1] to the list. Keeps B4..B7.
_bsp_part:
    lda B6
    sta B2
    lda B7
    sta B3
    sec
    lda B0
    sbc B6
    sta B0
    lda B1
    sbc B7
    sta B1
    rs_peek_at(W0, 2)
    jsr str_part                      // RV = the part
    jsr rs_dup                        // RS: [me, sep, list, list]
    jsr rs_push_rv
    jmp list_append                   // consumes 2

// --- str.replace(old, new) — a copy with every old replaced by new.
// An empty old is ERR_TYPE.
builtin_str_replace:
    preamble_call(3, 3)
    arg_get(2, W0)
    jsr need_str_w0                   // new
    arg_get(1, W0)
    jsr need_str_w0                   // old
    jsr deref_W0_to_W2
    stx B0
    ora B0
    beq _bsj_type                     // nothing to look for
    jsr str_build
    // RS: [me, old, new]
    rs_peek_at(W0, 2)
    rs_peek_at(W1, 1)
    jsr str_pair
_bsr_next:
    lda W2
    sta W1
    lda W2+1
    sta W1+1                          // W1 = the bytes before the next old
    jsr str_scan
    php
    sec
    lda W2
    sbc W1
    sta B0
    lda W2+1
    sbc W1+1
    sta B1
    jsr out_mem                       // B0:B1 bytes from (W1)
    plp
    bcc _bsr_done                     // that was the rest
    lda W2
    pha
    lda W2+1
    pha
    jsr rs_peek_w0                    // new
    jsr out_bytes                     // (clobbers W1, W2, B0, B1)
    pla
    sta W2+1
    pla
    sta W2
    clc                               // past the old
    lda W2
    adc B2
    sta W2
    lda W2+1
    adc B3
    sta W2+1
    sec
    lda B4
    sbc B2
    sta B4
    lda B5
    sbc B3
    sta B5
    jmp _bsr_next
_bsr_done:
    rts

// --- str.join(items) — the strings of a list or tuple with me between them.
// ERR_TYPE for anything else, and for an item that is not a string.
builtin_str_join:
    jsr preamble_call_2_2_w0_w1
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_LIST
    beq !+
    cmp #TYPE_TUPLE
    beq !+
_bsj_type:
    jmp panic_type
!:
    jsr str_build
    // RS: [me, items]
    lda #0
    sta B4
    sta B5                            // B4:B5 = the item's index
_bsj_next:
    jsr rs0_deref_w2                  // W0 = items, A:X = their count
    cmp B4
    bne _bsj_item
    cpx B5
    beq _bsr_done
_bsj_item:
    lda B4
    ora B5
    beq !+
    rs_peek_at(W0, 1)
    jsr out_bytes                     // me, between two items
    jsr rs_peek_w0
!:
    lda B4
    ldx B5
    jsr array_at_w                    // A:X = the item
    sta W0
    stx W0+1
    jsr need_str_w0
    jsr out_bytes
    inc B4
    bne _bsj_next
    inc B5
    bne _bsj_next                     // always (fewer than 32768 items)

// --- str.isalpha() / str.isdigit() — TRUE if me is not empty and every byte
// is a letter (either case) / a digit.
builtin_str_isalpha:
    lda #$DF                          // the case bit off
    ldx #$41
    ldy #$5B
    bne _bis_go                       // always
builtin_str_isdigit:
    lda #$FF
    ldx #$30
    ldy #$3A
_bis_go:
    sta _bis_mask + 1
    stx _bis_lo + 1
    sty _bis_hi + 1
    jsr preamble_call_1_1_w0
    jsr deref_W0_len_b0
    ora B1
    beq _bis_false                    // an empty string
_bis_loop:
    ldy #0
    lda (W2),y
_bis_mask:
    and #$FF                          // (patched)
_bis_lo:
    cmp #$00                          // (patched)
    bcc _bis_false
_bis_hi:
    cmp #$00                          // (patched)
    bcs _bis_false
    jsr inc_w2_w
    jsr dec_b01_w
    lda B0
    ora B1
    bne _bis_loop
    jmp postamble_return_true
_bis_false:
    jmp postamble_return_false

// --- list.append(item) — push item; returns NONE -----------------------------
//   in:  args = (me, item)   me: TYPE_LIST
// =============================================================================
builtin_list_append:
    lda #2
    jsr argc_is
    jsr list_append                   // consumes the two: [me, item]
    jmp rv_none

// --- list.insert(idx, item) — splice in at idx; returns NONE -----------------
//   in:  args = (me, idx, item)   me: TYPE_LIST, idx: TYPE_INT
// =============================================================================
builtin_list_insert:
    preamble_call(3, 3)
    arg_get(1, W1)                    // index
    jsr int_load_b                    // B4..B7 = index; ERR_TYPE unless a number
    arg_get(0, W0)                    // me
    // As in Python: a negative index counts from the end, and one outside
    // the list clips to its nearest end (array_insert clips the high side).
    lda B6
    ldx B7
    bpl _bli_pos
    and B7
    eor #$FF                          // Z = index ≥ -65536
    php
    jsr deref_W0_to_W2                // A:X = length
    plp
    bne _bli_front
    clc
    adc B4
    sta B4
    txa
    adc B5
    sta B5
    bcs _bli_go                       // length + index ≥ 0
_bli_front:
    lda #0
    beq _bli_set                      // (always)
_bli_pos:
    ora B7
    beq _bli_go                       // 0..65535
    lda #$FF                          // ≥ 65536: past any end
_bli_set:
    sta B4
    sta B5
_bli_go:
    arg_get(2, W1)                    // item
    fs_push(B4)
    rs_push(W0)                       // RS: [args.., me]
    rs_push(W1)                       // RS: [args.., me, item]
    jsr array_insert                  // consumes 2 RS + 1 FS; mutates me

    jmp postamble_return_none

// --- list.pop() — remove and return last element ----------------------------
//   in:  args = (me,)   me: TYPE_LIST. Empty list → ERR_INDEX. Frameless.
// =============================================================================
builtin_list_pop:
    jsr args1

    // W2 = object base (at O_LEN), B0:B1 = O_LEN word.
    jsr block_w0_to_w2           // W2 = block; A = O_LEN low, Y = 0
    sta B0
    iny
    lda (W2),y
    sta B1
    ora B0
    bne _bpop_have
    jmp panic_index              // POP from an empty list
_bpop_have:
    jsr dec_b01_w                // the new O_LEN = the index of the last item

    // W3 = W2 + 2*(B0:B1): the item's slot, less the header.
    lda B0
    ldx B1
    jsr slot_w2

    // RV = payload[B0:B1].
    ldy #O_HEADER
    lda (W3),y
    sta RV
    iny
    lda (W3),y
    sta RV+1

    // Write new O_LEN word at W2.
    ldy #O_LEN
    lda B0
    sta (W2),y
    iny
    lda B1
    sta (W2),y
    rts

// --- dict.keys() — list of keys --------------------------------------------
//   in:  args = (me,)   me: TYPE_DICT
// =============================================================================
builtin_dict_keys:
    lda #0                            // the key's byte offset in an entry
    .byte $2C                         // BIT abs: skip the lda
builtin_dict_values:
    lda #2                            // the value's
    pha
    jsr preamble_call_1_1_w0
    pla
    sta B7                            // B7 = entry slot byte offset

    jsr deref_W0_len_b0               // B0:B1 = entry count (word)
    ldx #TYPE_LIST
    jsr _array_alloc_init_w           // RV = list of B0:B1 null slots
    rs_push(RV)                       // RS: [me, list]

    // Nothing allocates below: the list is filled from the dict as it is.
    lda #0
    sta B2
    sta B3                            // B2:B3 = current entry index
_bdb_loop:
    lda B2
    cmp B0
    lda B3
    sbc B1
    bcs _bdb_done

    // dict.payload[i] → entry tuple handle in W0.
    rs_peek_at(W0, 1)
    lda B2
    ldx B3
    jsr array_at_w                    // A:X = the entry
    sta W0
    stx W0+1

    // Deref the entry; read the field at offset B7 (key or value handle).
    jsr deref_W0_to_W2
    ldy B7
    lda (W2),y
    sta W1
    iny
    lda (W2),y
    sta W1+1

    // Write the field handle into list[i].
    rs_peek(W0)                       // list
    lda B2
    ldx B3
    jsr array_set_leaf_w

    inc B2
    bne _bdb_loop
    inc B3
    bne _bdb_loop                     // always (count < 32768)
_bdb_done:
    jmp postamble_pop_rv              // RV = the list

// --- dict.create() — empty dict with me as prototype -----------------------
//   in:  args = (me,)   me: TYPE_DICT
//   out: RV = new dict, with new["^"] = me
//
// Mirrors Admiral's `built_in__dict_create` (builtin.dasm16:64). The new dict
// holds a single ("^", me) entry — the link dict_attr's prototype walk
// follows (DCPU Admiral called the key "_").
// =============================================================================
builtin_dict_create:
    jsr preamble_call_1_1_w0

    jsr dict_alloc                    // RV = new dict
    jsr rs_push_rv                    // RS: [me, new]
    // dict_set(new, "^", me)
    jsr rs_push_rv                    // RS: [me, new, new]
    rs_push_const(STR_PARENT)         // RS: [me, new, new, "^"]
    jsr arg0_w0_push                  // RS: [me, new, new, "^", me]
    jsr dict_set                      // consumes top 3; RS: [me, new]

    jmp postamble_peek_rv             // RV = new (slot 0)

// =============================================================================
// Static name lookup: the keywords, the builtin functions and the methods.
// One table format (tools/build_tst.py → tst_builtins.asm), one scan.
//
// A table is bucketed by first letter. A bucket is a run of records
//     .byte len, chars 1 .. len-1, payload
// ended by a 0: the first letter chose the bucket, so the length byte stands
// in its place, record[y] lines up with name[y] and the payload starts at
// record[len]. Skipping a record is one add.
//
// Functions are not first-class values in admiral, so a hit materializes no
// handle: the impl address goes straight to the caller in W3 for
// `_call_dispatch`.
// =============================================================================

// -----------------------------------------------------------------------------
// builtin_lookup — a name as a builtin function.
//   in:  W2 = the name's bytes (the source text will do), X = its length
//   out: A = 1 (Z clear), W3 = impl address; or A = 0 (Z set) on a miss.
//   clobbers: A, Y, NAME_TAB. X, W2 and the rest of the W/B file are kept.
//
// method_lookup — the same over one bucket of whole names (str_methods,
// list_methods, dict_methods: too small for an index). Such a record holds
// len + 1 and every char, so the scan is handed the name one byte early and
// one byte longer: its first char is then compared like any other.
//   in:  NAME_TAB = the table, W2 = the name's bytes - 1, X = its length + 1
//   out, clobbers: as builtin_lookup.
// -----------------------------------------------------------------------------
builtin_lookup:
    ldy #0
    lda (W2),y
    sec
    sbc #$41                     // 'A' -> 0
    cmp #builtin_idx_hi - builtin_idx_lo
    bcs _bl_miss                 // no letter, or one past the last bucket
    tay
    lda builtin_idx_lo,y
    sta NAME_TAB
    lda builtin_idx_hi,y
    beq _bl_rts                  // no builtin starts with this letter
    sta NAME_TAB+1
method_lookup:
    ldy #W2
    jsr name_scan2               // A = >impl (never 0), Y = its place
    beq _bl_rts
    sta W3+1
    iny
    lda (NAME_TAB),y
    sta W3
    lda #1
_bl_rts:
    rts
_bl_miss:
    lda #0
    rts

// -----------------------------------------------------------------------------
// name_scan1 / name_scan2 — find a name among the records of one bucket; the
// payload of a record is 1 / 2 bytes.
//   in:  NAME_TAB = the first record
//        X = the name's length (1..255)
//        Y = the zero-page address of the pointer to the name's bytes
//   out: hit:  A = the first payload byte, Z clear — it must not be 0 (a token
//              kind; the high byte of an address). Y = its index, NAME_TAB =
//              the record: a second payload byte is at (NAME_TAB),y+1.
//        miss: A = 0, Z set.
//   clobbers: A, Y, NAME_TAB. X is kept.
//
// Leaf, and no register of the W/B file: the three inputs are patched into
// the operands below (there is no yield point in here, so tasks cannot
// collide). The name's byte 0 is never read — it chose the bucket.
// The chars are compared from the last one down: names of one bucket and one
// length tend to share their beginning.
// -----------------------------------------------------------------------------
name_scan1:
    lda #1
    .byte $2C                    // skip the lda
name_scan2:
    lda #2
    sta _ns_pay + 1
    stx _ns_len + 1
    sty _ns_cmp + 1
_ns_rec:
    ldy #0
    lda (NAME_TAB),y             // the record's length; 0 ends the bucket
    beq _ns_rts
_ns_len:
    cmp #$00                     // (patched) the name's length
    bne _ns_skip
    tay
_ns_char:
    dey
    beq _ns_hit                  // chars len-1 .. 1 are equal
    lda (NAME_TAB),y
_ns_cmp:
    cmp ($00),y                  // (patched) the name
    beq _ns_char
    ldy #0
    lda (NAME_TAB),y
_ns_skip:
    // A = the record's length: NAME_TAB += length + payload size.
    clc
_ns_pay:
    adc #$00                     // (patched) 1 or 2; leaves C clear
    adc NAME_TAB
    sta NAME_TAB
    bcc _ns_rec
    inc NAME_TAB+1
    bne _ns_rec                  // always
_ns_hit:
    ldy _ns_len + 1              // the payload follows the chars
    lda (NAME_TAB),y
_ns_rts:
    rts

#import "tst_builtins.asm"

