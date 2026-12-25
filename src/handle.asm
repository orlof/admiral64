// -----------------------------------------------------------------------------
// Handle manipulation primitives — shared by routines that operate on
// heap-allocated objects. Called from inside preamble-wrapped routines.
//
// NOTE: these helpers INTENTIONALLY write specific W registers (documented in
// each name) as their output. They do not use preamble/postamble — they are
// "controlled clobbers" used by routines that have already saved caller state
// via preamble and are using the W/B file as scratch.
//
// All heap objects share the layout [len_lo, len_hi, payload ...], so the
// "resolve handle → payload pointer + length" operation is universal.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"

// -----------------------------------------------------------------------------
// deref_{W0,W1,RV}_to_{W2,W3} — resolve a handle to its payload pointer.
//   in:  source ZP register (W0/W1/RV) = handle address
//   out: destination ZP register (W2/W3) = first payload byte
//        A = O_LEN low byte
//        X = O_LEN high byte
//   clobbers: A, X, Y. Destination ZP is the only ZP written.
//
// O_LEN is a 16-bit field: STR/LIST/TUPLE/DICT can exceed 255 elements.
// Callers iterating or comparing must use the (A,X) pair as a word, not just A.
// Old byte-only callers that just `sta B0` still work for objects < 256.
// INT lengths are byte-bounded by design, so byte-only is fine for those.
//
// The two destinations share a tail (`_deref_finish_W{2,3}`) that does the
// O_LEN read + O_HEADER advance. Each entry thunk loads the handle into the
// destination ZP and then jmp's (or falls through) to the matching tail.
// -----------------------------------------------------------------------------
deref_RV_to_W2:
    ldy #H_PTR
    lda (RV),y
    sta W2
    iny
    lda (RV),y
    sta W2+1
    jmp _deref_finish_W2
deref_W0_to_W2:
    ldy #H_PTR
    lda (W0),y
    sta W2
    iny
    lda (W0),y
    sta W2+1
_deref_finish_W2:
    ldy #O_LEN+1
    lda (W2),y
    tax                              // X = O_LEN high byte
    dey                              // y = O_LEN
    lda (W2),y
    pha                              // stash low byte across W2 += O_HEADER
    lda W2
    clc
    adc #O_HEADER
    sta W2
    bcc !+
    inc W2+1
!:
    pla                              // A = O_LEN low byte
    rts

// hptr_size_w0_to_w2w3 — W2 = W0.H_PTR (block address), W3 = W0.H_SIZE (block
// size, header included). clobbers: A, Y.
hptr_size_w0_to_w2w3:
    .errorif H_PTR != 0 || H_SIZE != 2 || W3 != W2 + 2, "hptr_size_w0_to_w2w3: one 4-byte copy"
    ldy #3
!:  lda (W0),y
    sta W2,y
    dey
    bpl !-
    rts

// block_w0_to_w2 — W2 = the address of W0's data block (its O_LEN word, not
// the payload). out: A = low byte of O_LEN (Z set from it), Y = 0.
block_w0_to_w2:
    ldy #H_PTR + 1
    lda (W0),y
    sta W2+1
    dey
    lda (W0),y
    sta W2
    .errorif H_PTR != 0 || O_LEN != 0, "block_w0_to_w2 relies on Y = 0 = O_LEN"
    lda (W2),y
    rts

// deref_W0_len_b0 — deref_W0_to_W2, with the length also left in B0:B1.
deref_W0_len_b0:
    jsr deref_W0_to_W2
    sta B0
    stx B1
    rts

// rv_to_w0 — W0 = RV. clobbers: A.
rv_to_w0:
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    rts

// -----------------------------------------------------------------------------
// w0_type / w1_type / rv_type — the type tag of the value word in W0 / W1 / RV.
//   out: A = the tag (N and Z from it), Y = H_TYPE. Keeps X and C.
// A value word is a handle (even, not 0) or a small INT (odd: 2n + 1, no
// object behind it — defs.asm, "Value words"). **These three are the only
// way to ask a value of unknown type what it is**: nothing may read through
// a word before it knows the word is a handle.
// rs_peek_w0_type — W0 = RS top (not popped), then w0_type.
// -----------------------------------------------------------------------------
w1_type:
    ldy #H_TYPE
    lda W1
    and #1
    bne _wt_int
    lda (W1),y
    rts
rv_type:
    ldy #H_TYPE
    lda RV
    and #1
    bne _wt_int
    lda (RV),y
    rts
rs_peek_w0_type:
    jsr rs_peek_w0
w0_type:
    ldy #H_TYPE
    lda W0
    and #1
    bne _wt_int
    lda (W0),y
    rts
_wt_int:
    lda #TYPE_INT
    rts

deref_W1_to_W3:
    ldy #H_PTR
    lda (W1),y
    sta W3
    iny
    lda (W1),y
    sta W3+1
_deref_finish_W3:
    ldy #O_LEN+1
    lda (W3),y
    tax
    dey
    lda (W3),y
    pha
    lda W3
    clc
    adc #O_HEADER
    sta W3
    bcc !+
    inc W3+1
!:
    pla
    rts

// -----------------------------------------------------------------------------
// int_to_unsigned_byte_W0 — read an INT (either form) or a BOOL as an unsigned
// 0..255 byte. Used by builtins that take small bounded ints (screen
// coordinates, char codes, ...) and want to reject negatives + values >= 256
// uniformly without each writing the same length-walk.
//
//   in:  W0 = the value word
//   out: C = 1, A = value (0..255)        — non-negative int that fits in a byte
//        C = 0                            — negative / value > 255
//   panics: ERR_TYPE when the handle is not a number at all.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
int_to_unsigned_byte_W0:
    lda W0
    lsr
    bcc _itub_handle
    tay                          // a small INT, 2n + 1: n is 0..255 when the
    lda W0+1                     // word's high byte is 0 or 1
    lsr
    bne _itub_fail
    tya
    bcc !+
    ora #$80                     // (the high byte's bit 0 is n's bit 7)
!:
    sec
    rts
_itub_handle:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    beq _itub_int
    cmp #TYPE_BOOL
    beq !+
    jmp panic_type               // not a number at all
!:
    // BOOL is still a boxed singleton (payload byte 0/1) — deref + read it.
    jsr deref_W0_to_W2
    ldy #0
    lda (W2),y
    sec
    rts
_itub_int:
    // Inline int: bytes 1..3 (high 24 bits) must all be zero, else the value
    // is negative or > 255. Byte 0 is the result.
    ldy #1
    lda (W0),y
    iny
    ora (W0),y
    iny
    ora (W0),y
    bne _itub_fail
    ldy #0
    lda (W0),y
    sec
    rts
_itub_fail:
    clc
    rts

