// -----------------------------------------------------------------------------
// val.asm — generic equality (val_eq) and 3-way comparison (val_cmp).
//
// Both routines share the same dispatch shape:
//   1. Same handle? → trivially equal.
//   2. Cross-type? → val_eq returns 0; val_cmp orders by type-tag.
//   3. Same type → per-type body.
//
// Type-specific bodies:
//   TYPE_INT  → val_cmp's frameless front (signed 32-bit, inline values)
//   TYPE_STR  → byte-wise lexicographic (unsigned)
//   TYPE_BOOL → byte compare (TRUE=1, FALSE=0)
//   TYPE_NONE → always equal (only one NONE; reaches here only via two
//               distinct NONE-typed handles, which are still semantically equal)
//   TYPE_TUPLE / TYPE_LIST / TYPE_DICT → element-wise recursion. Dict's
//               elements are 2-tuples, so the recursion bottoms out via
//               tuple → key/value, naturally.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// =============================================================================
// val_truthy — Python-style truthiness test. Leaf helper, no preamble.
//   in:  W0 = handle
//   out: A = 1 if truthy, 0 if falsy
//   clobbers: A, X, Y, W2.
//
// Rules:
//   NONE                                → False
//   BOOL / INT / FLOAT                  → any payload byte non-zero → True
//   STR / LIST / TUPLE / DICT           → O_LEN != 0 → True
// =============================================================================
val_truthy:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_NONE
    beq _vt_false
    cmp #TYPE_INT
    beq _vt_int
    pha
    ldy #H_PTR + 1
    lda (W0),y
    sta W2+1
    dey
    lda (W0),y
    sta W2                       // W2 = block; Y = 0 = O_LEN
    .errorif H_PTR != 0 || O_LEN != 0, "val_truthy relies on Y = 0 here"
    pla
    cmp #TYPE_BOOL
    beq _vt_first
    cmp #TYPE_FLOAT
    beq _vt_first
    // STR / LIST / TUPLE / DICT / CODE — truthy iff the length is non-zero.
    lda (W2),y
    iny
    ora (W2),y
    bne _vt_true
    rts                          // A = 0
_vt_first:
    // BOOL: the one payload byte. FLOAT: the exponent, 0 iff the value is 0.
    ldy #O_HEADER
    lda (W2),y
    bne _vt_true
_vt_false:
    lda #0
    rts
_vt_int:
    // Inline int: truthy iff any of the 4 value bytes is non-zero.
    ldy #3
    lda #0
!:  ora (W0),y
    dey
    bpl !-
    tay
    beq _vt_false
_vt_true:
    lda #1
    rts

// =============================================================================
// is_num_type — Z = 1 if the type tag in A is a number's: INT, BOOL or FLOAT.
//   Keeps A, X, Y.
// type_class — the type tag in A as val_cmp / val_eq order it: TYPE_NAME is
//   TYPE_STR (a lazy name compares like the string), and the three numeric
//   types are one class, TYPE_INT — numbers compare by value whatever their
//   type, and sort together (so `D[1.0]` finds the key 1, and a dict's key
//   order stays a total order). Keeps X, Y.
// =============================================================================
type_class:
    cmp #TYPE_NAME
    bne !+
    lda #TYPE_STR
!:
    jsr is_num_type
    bne !+
    lda #TYPE_INT
!:
    rts

is_num_type:
    cmp #TYPE_INT
    beq !+
    cmp #TYPE_BOOL
    beq !+
    cmp #TYPE_FLOAT
!:
    rts

// _val_ab — the two operands on RS, left there: RV = a (the deeper one),
// GC_DEST = b. The entry of val_eq's and val_cmp's frameless fronts.
//   clobbers: A, Y.
_val_ab:
    ldy #0
    lda (RSP),y
    sta GC_DEST
    iny
    lda (RSP),y
    sta GC_DEST+1                // GC_DEST = b
    iny
    lda (RSP),y
    sta RV
    iny
    lda (RSP),y
    sta RV+1                     // RV = a
    rts

// =============================================================================
// val_eq — boolean equality. Returns A = 1 if equal, 0 otherwise.
//   in: RS — a (deeper), b (top).
// Numbers are equal by value across INT / BOOL / FLOAT; every other pair of
// different types is unequal. Allocates nothing.
// =============================================================================
val_eq:
    // The frameless front (as val_cmp has one): the same handle, or two
    // INTs — what a membership test over a list of numbers compares, once
    // per element. Runs in A, Y, RV and GC_DEST only.
    jsr _val_ab                  // RV = a, GC_DEST = b
    lda RV
    cmp GC_DEST
    bne !+
    lda RV+1
    cmp GC_DEST+1
    beq _veq_yes                 // one object
!:
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_INT
    bne _veq_framed
    cmp (GC_DEST),y
    bne _veq_framed
    ldy #3
!:
    lda (RV),y
    cmp (GC_DEST),y
    bne _veq_no
    dey
    bpl !-
_veq_yes:
    lda #1
    .byte $2C                    // BIT abs: skip the lda
_veq_no:
    lda #0
    pha
    jsr rs_drop2                 // both consumed
    pla
    rts

_veq_framed:
    preamble_args(2, 0)

    jsr rs_peek2_w0_w1

    // The two type classes (type_class: a lazy name is a string, every
    // number is one class) must match.
    ldy #H_TYPE
    lda (W0),y
    jsr type_class
    sta B0
    lda (W1),y
    jsr type_class
    cmp B0
    beq _veq_types_match
    jmp postamble_a_zero

_veq_types_match:
    // Numbers are equal when they compare equal: `1 == 1.0`, `TRUE == 1` —
    // val_cmp knows how (two INTs cost no frame there).
    cmp #TYPE_INT
    bne _veq_not_int
    rs_push(W0)
    rs_push(W1)
    jsr val_cmp
    cmp #0
    bne _veq_not_equal
    jmp postamble_a_one
_veq_not_int:
    jsr deref_W0_len_b0                       // B0:B1 = length of W0 (16-bit)
    jsr deref_W1_to_W3           // A:X = O_LEN word of W1
    cmp B0
    bne _veq_not_equal
    cpx B1
    bne _veq_not_equal

_veq_lengths_match:
    // B0:B1 = matched length (16-bit count of bytes for STR or elements for
    // LIST/TUPLE/DICT — see _veq_array for the 2x stride on arrays).
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_TUPLE
    beq _veq_array
    cmp #TYPE_LIST
    beq _veq_array
    cmp #TYPE_DICT
    beq _veq_array

    // Leaf: the payload bytes, both B0:B1 long.
    lda B0
    sta B2
    lda B1
    sta B3
    jsr str_cmp
    bne _veq_not_equal

_veq_equal:
    jmp postamble_a_one

_veq_not_equal:
    jmp postamble_a_zero

    // Sequence/dict recursion: element-wise val_eq.
_veq_array:
_veq_array_loop:
    lda B0
    ora B1
    beq _veq_equal

    ldy #0
    lda (W2),y
    sta W0
    iny
    lda (W2),y
    sta W0+1
    ldy #0
    lda (W3),y
    sta W1
    iny
    lda (W3),y
    sta W1+1

    rs_push(W0)
    rs_push(W1)
    jsr val_eq
    cmp #1
    bne _veq_not_equal

    clc
    lda W2
    adc #2
    sta W2
    bcc !+
    inc W2+1
!:
    clc
    lda W3
    adc #2
    sta W3
    bcc !+
    inc W3+1
!:
    jsr dec_b01_w
    jmp _veq_array_loop


// =============================================================================
// val_cmp — 3-way compare. Returns A = $FF if a<b, $00 if a==b, $01 if a>b.
//   in: RS — a (deeper), b (top). Both args consumed.
//
// Mirrors Admiral's val_cmp dispatch order (stdlib.dasm16:158). When the two
// arguments share a type class (type_class), the class's comparator runs —
// numbers compare by value across INT / BOOL / FLOAT. When they don't, the
// class tags are compared numerically: every number sorts before every
// string, and so on. This is also the key order of a dict.
//
// Allocates nothing (the sequence compare below, dict_search and the sort
// hold raw pointers across it).
//
// Two INTs — every `I < N` — are compared straight from their handles (the
// value is inline, H_PTR + H_SIZE): no frame, no register of the W/B file;
// RV and GC_DEST are the two pointers. Everything else takes the V4' body.
// =============================================================================
val_cmp:
    jsr _val_ab                  // RV = a, GC_DEST = b
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_INT
    bne _vc_framed
    cmp (GC_DEST),y
    bne _vc_framed
    jsr rs_drop2                 // both consumed
    // Signed 32-bit: differing sign bits decide; else unsigned from the top.
    ldy #3
    lda (RV),y
    eor (GC_DEST),y
    bpl _vci_bytes
    lda (GC_DEST),y
    bmi _vci_gt                  // b negative, a not: a > b
    bpl _vci_lt
_vci_bytes:
    lda (RV),y
    cmp (GC_DEST),y
    bne _vci_diff
    dey
    bpl _vci_bytes
    lda #0
    rts
_vci_diff:
    bcs _vci_gt
_vci_lt:
    lda #$FF
    rts
_vci_gt:
    lda #1
    rts

_vc_framed:
    preamble_args(2, 0)

    jsr rs_peek2_w0_w1

    // 1. Same handle → 0.
    lda W0
    cmp W1
    bne _vc_diff_handles
    lda W0+1
    cmp W1+1
    bne _vc_diff_handles
    jmp postamble_a_zero

_vc_diff_handles:
    // 2. Different type classes (type_class) → the class tags decide.
    // b's class goes into B0, then a's into A, so `cmp B0` computes a - b
    // (carry set when a >= b).
    ldy #H_TYPE
    lda (W1),y
    jsr type_class
    sta B0
    lda (W0),y
    jsr type_class
    cmp B0
    beq _vc_same_type
    bcs _vc_pos
    jmp postamble_a_ff

_vc_same_type:
    // 3. One class. A = the class tag.
    cmp #TYPE_INT
    beq _vc_num
    cmp #TYPE_STR
    beq _vc_str                  // (names compare bytewise like strings)
    cmp #TYPE_CODE
    beq _vc_str                  // code blobs compare bytewise (same payload shape)
    cmp #TYPE_TUPLE
    beq _vc_array
    cmp #TYPE_LIST
    beq _vc_array
    cmp #TYPE_DICT
    beq _vc_array
    // TYPE_NONE or unknown: equal-by-default.
    jmp postamble_a_zero

_vc_pos:
    jmp postamble_a_one

// --- Numbers — by value, whatever the types --------------------------------
// With a FLOAT on either side: float_cmp, which takes INT and BOOL too.
// Otherwise (INT with BOOL, two BOOLs — two INTs never get here) as signed
// 32-bit integers, a BOOL being 1 / 0.
_vc_num:
    lda (W0),y
    cmp #TYPE_FLOAT
    beq _vc_float
    lda (W1),y
    cmp #TYPE_FLOAT
    beq _vc_float
    jsr int_load_a               // B0..B3 = a
    jsr int_load_b               // B4..B7 = b
    lda B3
    eor B7
    bpl _vc_num_bytes
    lda B7
    bmi _vc_pos                  // b negative, a not: a > b
    bpl _vc_neg
_vc_num_bytes:
    ldx #3
!:
    lda B0,x
    cmp B4,x
    bne _vc_num_diff
    dex
    bpl !-
    jmp postamble_a_zero
_vc_num_diff:
    bcs _vc_pos
_vc_neg:
    jmp postamble_a_ff

// float_cmp pops two handles from RS — exactly the args still rooted at our
// frame. Same target_RSP as our preamble, so its postamble lands us where
// ours expects.
_vc_float:
    jsr float_cmp
    jmp postamble

// --- TYPE_STR / TYPE_NAME / TYPE_CODE — byte-wise, unsigned ------------------
_vc_str:
    jsr deref_W0_len_b0          // W2 = a's bytes, B0:B1 = its length
    jsr deref_W1_to_W3           // W3 = b's bytes, A:X = its length
    sta B2
    stx B3
    jsr str_cmp
    jmp postamble

_vc_zero:
    jmp postamble_a_zero

// --- Sequence (tuple/list/dict) — element-wise recursive val_cmp ------------
// First mismatching element decides; if all common-prefix elements match,
// the shorter sequence is "less than" the longer.
// 16-bit element counts: B0:B1 = a remaining, B2:B3 = b remaining.
_vc_array:
    jsr deref_W0_len_b0
    jsr deref_W1_to_W3           // W3 = b payload, A:X = b O_LEN
    sta B2
    stx B3

_vc_array_loop:
    lda B0
    ora B1
    beq _vc_array_a_end
    lda B2
    ora B3
    beq _vc_array_b_end

    // Load a[next] into W0 from (W2)+0/+1, b[next] from (W3)+0/+1.
    ldy #0
    lda (W2),y
    sta W0
    iny
    lda (W2),y
    sta W0+1
    ldy #0
    lda (W3),y
    sta W1
    iny
    lda (W3),y
    sta W1+1

    rs_push(W0)
    rs_push(W1)
    jsr val_cmp                  // recursive
    cmp #0
    bne _vc_array_done           // first non-zero result wins

    // Advance W2 and W3 by 2; decrement both word counters.
    clc
    lda W2
    adc #2
    sta W2
    bcc !+
    inc W2+1
!:
    clc
    lda W3
    adc #2
    sta W3
    bcc !+
    inc W3+1
!:
    jsr dec_b01_w
    lda B2
    bne !+
    dec B3
!:
    dec B2
    jmp _vc_array_loop

_vc_array_done:
    jmp postamble

_vc_array_a_end:
    lda B2
    ora B3
    beq _vc_zero                 // both ended together → equal
    jmp postamble_a_ff           // a is shorter

_vc_array_b_end:
    jmp postamble_a_one

// -----------------------------------------------------------------------------
// str_cmp — compare two byte strings: unsigned bytes, and on a common prefix
// the shorter one is the smaller. This is the order of TYPE_STR / TYPE_NAME /
// TYPE_CODE in val_cmp and so of the string keys of a dict (dict_find).
//   in:  W2 = a's bytes, B0:B1 = a's length
//        W3 = b's bytes, B2:B3 = b's length
//   out: A = $FF (a < b) / $00 (equal) / $01 (a > b); N and Z follow A.
//   clobbers: X, Y. W2+1 and W3+1 are stepped once for every whole page that
//   was compared (only when both strings are 256 bytes or longer); the
//   lengths are kept.
// Leaf: no frame, no other register. The byte count of the last page is
// patched into the loop (no yield point in here, so tasks cannot collide).
// -----------------------------------------------------------------------------
str_cmp:
    // X pages, then Y bytes: the shorter of the two lengths.
    ldx B1
    ldy B0                       // a is the shorter, unless ...
    lda B0
    cmp B2
    lda B1
    sbc B3
    bcc !+
    ldx B3                       // ... b is not longer
    ldy B2
!:
    sty _scmp_n + 1
    ldy #0
    txa
    beq _scmp_tail
_scmp_page:
    lda (W2),y
    cmp (W3),y
    bne _scmp_diff
    iny
    bne _scmp_page
    inc W2+1
    inc W3+1
    dex
    bne _scmp_page
_scmp_tail:
_scmp_n:
    cpy #$00                     // (patched) bytes in the last page
    beq _scmp_len
    lda (W2),y
    cmp (W3),y
    bne _scmp_diff
    iny
    bne _scmp_tail               // always: Y < n <= 255
_scmp_len:
    // The common prefix is equal: the lengths decide.
    lda B1
    cmp B3
    bne _scmp_diff
    lda B0
    cmp B2
    beq _scmp_eq
_scmp_diff:
    bcs _scmp_gt
    lda #$FF
    rts
_scmp_gt:
    lda #1
    rts
_scmp_eq:
    lda #0
    rts
