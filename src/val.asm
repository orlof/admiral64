// -----------------------------------------------------------------------------
// val.asm — the 3-way comparison of any two values (val_cmp), equality on
// top of it (val_eq), truthiness, and the byte-string compare they share.
//
// val_cmp's dispatch:
//   1. Two INTs → signed: two small ones as their words, otherwise 32-bit
//      from the handles, a small one unpacked first (no frame).
//   2. Different type classes → the class tags decide (no frame).
//   3. The same handle → equal (no frame).
//   4. One class → its body:
//        numbers    INT with BOOL as integers; anything with a FLOAT in
//                   float_cmp (by value, no conversion object)
//        STR / NAME / CODE → byte-wise lexicographic (unsigned), str_cmp
//        TUPLE / LIST / DICT → element-wise recursion (a dict's elements
//                   are its pairs, so the recursion bottoms out via
//                   tuple → key / value)
//        NONE       always equal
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
//   INT                                 → not 0 (a small INT: not the word
//                                         $0001; a handle: its four bytes)
//   BOOL / FLOAT                        → the payload's first byte non-zero
//   STR / LIST / TUPLE / DICT           → O_LEN != 0 → True
// =============================================================================
val_truthy:
    lda W0
    lsr
    bcc _vt_handle
    lda W0+1                     // the INT 0 is $0003, "" is $0001
    bne _vt_true
    lda W0
    cmp #4
    bcs _vt_true
    lda #0
    rts
_vt_handle:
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
// type_class — the type tag in A as val_cmp / val_eq order it: the three
//   numeric types are one class, TYPE_INT — numbers compare by value whatever
//   their type, and sort together (so `D[1.0]` finds the key 1, and a dict's
//   key order stays a total order). Keeps X, Y. (A lazy type is no value and
//   never gets here.)
// =============================================================================
type_class:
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
// GC_DEST = b. The entry of val_cmp's frameless front.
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
//   in: RS — a (deeper), b (top). Both consumed.
// Equality is val_cmp's "neither less nor greater" — one definition for `==`,
// `IN`, INDEX and the dict keys: numbers are equal by value across INT /
// BOOL / FLOAT, every other pair of different types is unequal. Two INTs —
// what a membership test over a list of numbers compares, once an element —
// and two operands of different types never get past val_cmp's frameless
// front. Allocates nothing; keeps the W/B file.
// =============================================================================
val_eq:
    jsr val_cmp
    tax                          // (flags from the result)
    beq !+
    lda #0
    rts
!:
    lda #1
    rts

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
// hold raw pointers across it) and keeps the W/B file.
//
// The frameless front decides what needs no look at a payload, in A, Y, RV
// and GC_DEST only:
//   two INTs               every `I < N`: two small INTs (odd words) are
//                          compared as words; an INT handle gives its four
//                          bytes (H_PTR + H_SIZE), a small INT next to one
//                          is unpacked into VC_TMP
//   different type classes `X == NONE`, `K != ""` with K a number: the tags
//   one object             `X == NONE` with X none, `F == TRUE`: equal
// Everything else — strings, containers, a FLOAT or a BOOL among two numbers —
// takes the V4' body.
// =============================================================================
val_cmp:
    jsr _val_ab                  // RV = a, GC_DEST = b
    lda RV
    and GC_DEST
    lsr
    bcc _vc_handle               // a handle among them
    lsr
    bcc _vc_odd                  // a short string among them
    // Two small INTs — every `I < N`: the words 4n + 3 order as their values
    // do, as signed 16-bit numbers.
    jsr rs_drop2                 // both consumed
    lda RV+1
    eor GC_DEST+1
    bpl _vci_words
    lda GC_DEST+1
    bmi _vci_gt                  // b negative, a not: a > b
    bpl _vci_lt
_vci_words:
    lda RV+1
    cmp GC_DEST+1
    bne _vci_diff
    lda RV
    cmp GC_DEST
    bne _vci_diff
    // fall through
_vci_eq:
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

    // Two odd words, not both INTs: two short strings order as unsigned
    // words, a string and an INT by their classes.
_vc_odd:
    lda RV
    ora GC_DEST
    and #2
    bne _vc_other
    jsr rs_drop2
    jmp _vci_words

    // A handle among the two. Two INTs still need no frame: a small one is
    // unpacked into VC_TMP and its register pointed there, so the compare
    // below reads four value bytes on either side.
_vc_handle:
    ldy #H_TYPE
    lda GC_DEST
    lsr
    bcs _vc_b_odd
    lda (GC_DEST),y
    cmp #TYPE_INT
    bne _vc_other
    lda RV
    lsr
    bcc !+
    lsr
    bcc _vc_other                // a short string
    ldy #RV                      // a is the small one
    bne _vc_unpack               // (always)
!:
    lda (RV),y
    cmp #TYPE_INT
    bne _vc_other
_vc_boxed:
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
    bmi _vci_eq                  // (always)
_vc_b_odd:
    lsr
    bcc _vc_other                // a short string
    lda (RV),y                   // (a is a handle: the two were not both small)
    cmp #TYPE_INT
    bne _vc_other
    ldy #GC_DEST
_vc_unpack:                      // the small INT in the ZP word at Y → VC_TMP
    lda $0001,y
    cmp #$80                     // C = the sign
    ror
    sta VC_TMP+1
    lda $0000,y
    ror
    sta VC_TMP
    lda VC_TMP+1
    cmp #$80
    ror VC_TMP+1
    ror VC_TMP
    lda VC_TMP+1
    ora #$7F                     // $FF negative, $7F not
    bmi !+
    lda #0
!:
    sta VC_TMP+2
    sta VC_TMP+3
    lda #VC_TMP
    sta $0000,y
    lda #0
    sta $0001,y
    beq _vc_boxed                // (always)

    // Not two INTs. b's class is patched into the compare (nothing yields
    // in here), so the front needs no register.
_vc_other:
    lda GC_DEST
    lsr
    bcs _vc_b_tag
    ldy #H_TYPE
    lda (GC_DEST),y
    jsr type_class
    jmp !+
_vc_b_tag:                       // (an odd word has no handle to ask)
    jsr _wt_odd_lsr
!:
    sta _vc_bclass + 1
    jsr rv_type
    jsr type_class
_vc_bclass:
    cmp #$00                     // (patched) a's class - b's class
    beq _vc_one_class
    php                          // C = 1: a's class is the greater
    jsr rs_drop2
    plp
    bcs !+
    jmp _vci_lt
!:
    jmp _vci_gt
_vc_one_class:
    lda RV
    cmp GC_DEST
    bne _vc_framed
    lda RV+1
    cmp GC_DEST+1
    bne _vc_framed
    jsr rs_drop2                 // one object
    jmp _vci_eq

_vc_framed:
    preamble_args(2)

    jsr rs_peek2_w0_w1

    // One class, two objects. A = the class tag.
    jsr w0_type
    jsr type_class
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
    jsr w0_type
    cmp #TYPE_FLOAT
    beq _vc_float
    jsr w1_type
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

// float_cmp takes the two operands off RS and runs in this frame's register
// file; the postamble puts RSP where it belongs either way.
_vc_float:
    jsr float_cmp
    jmp postamble

// --- TYPE_STR / TYPE_CODE — byte-wise, unsigned -------------------------------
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
