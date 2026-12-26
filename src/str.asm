// -----------------------------------------------------------------------------
// String primitives.
//
// A string is a TYPE_STR heap object. Payload is raw bytes; O_LEN is the
// in-use byte count. No terminator — length is always explicit. Encoding is
// the caller's concern (PETSCII, screen codes, raw bytes — all supported by
// the same allocator). str_alloc is the sole public entry for now.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "preamble.asm"
#import "stacks.asm"
#import "handle.asm"

// -----------------------------------------------------------------------------
// str_alloc — convenience wrapper: alloc() with type = TYPE_STR.
//   in:  ALLOC_SIZE (word) preset by caller
//   out: RV = new string handle. OOM is a fatal panic, not a return value.
//
// Payload bytes are unspecified on entry — the caller must fill them before
// the string is handed off as a logical value. O_LEN is preset to ALLOC_SIZE
// by alloc (fully-used by default). If the caller over-allocates, it must
// overwrite O_LEN to reflect the actual used count.
// -----------------------------------------------------------------------------
str_alloc:
    lda #TYPE_STR
    sta ALLOC_TYPE
    jmp alloc

// -----------------------------------------------------------------------------
// str_char — one byte of a string as a fresh 1-char string: `S[i]`, and the
// item of `FOR C IN S`.
//   in:  W2 = the string's bytes, A:X = the offset (checked by the caller).
//   out: RV = new TYPE_STR handle. clobbers: A, X, Y, W2, B0.
// The byte is read before the allocation, so no pointer has to survive it.
//
// str_alloc_1_b0 — allocate a 1-byte TYPE_STR with payload[0] = B0.
//   in:  B0 = byte value to write into the string
//   out: RV = new TYPE_STR handle.
//   clobbers: A, X, Y, W2. (B0 preserved.)
// -----------------------------------------------------------------------------
str_char:
    clc
    adc W2
    sta W2
    txa
    adc W2+1
    sta W2+1
    ldy #0
    lda (W2),y
    sta B0
    // fall through
str_alloc_1_b0:
    lda B0
    beq !+
    bmi !+
    asl                          // a short string: the word c << 9 | 1
    sta RV+1
    lda #1
    sta RV
    rts
!:
    lda #1
    sta ALLOC_SIZE
    lda #0
    sta ALLOC_SIZE+1
    jsr str_alloc
    jsr deref_RV_to_W2
    lda B0
    ldy #0
    sta (W2),y
    rts

// -----------------------------------------------------------------------------
// str_norm — RV = the string RV (an object just made) as a short string, if
// it is one. The object is garbage then. For the makers that know the length
// only afterwards; the others ask str_short before they allocate.
//   clobbers: A, Y, GC_DEST. X is kept.
// str_short_buf — the short string of the ALLOC_SIZE bytes in OUT_BUF: C = 1
// and RV, or C = 0. clobbers: A, Y, GC_DEST.
// -----------------------------------------------------------------------------
str_norm:
    ldy #H_PTR
    lda (RV),y
    sta GC_DEST
    iny
    lda (RV),y
    sta GC_DEST+1
    ldy #O_LEN+1
    lda (GC_DEST),y
    bne _snm_rts
    dey
    lda (GC_DEST),y
    cmp #3
    bcs _snm_rts
    pha
    clc
    lda GC_DEST
    adc #O_HEADER
    sta GC_DEST
    bcc !+
    inc GC_DEST+1
!:
    lda RV
    sta ALLOC_SIZE               // (str_short may leave half a word in RV)
    lda RV+1
    sta ALLOC_SIZE+1
    pla
    jsr str_short
    bcs _snm_rts
    lda ALLOC_SIZE
    sta RV
    lda ALLOC_SIZE+1
    sta RV+1
_snm_rts:
    rts

str_short_buf:
    lda ALLOC_SIZE+1
    bne _snm_no
    lda #<OUT_BUF
    sta GC_DEST
    lda #>OUT_BUF
    sta GC_DEST+1
    lda ALLOC_SIZE
    jmp str_short
_snm_no:
    clc
    rts

// -----------------------------------------------------------------------------
// str_box_rs — the source of a lexer: a short string on RS top becomes an
// object there (the lexer keeps pointers into the payload).
//   clobbers: A, X, Y, W0, W2, W3, RV, GC_DEST. May collect.
// -----------------------------------------------------------------------------
str_box_rs:
    ldy #0
    lda (RSP),y
    lsr
    bcc _snm_rts
    jsr rs_peek_w0
    jsr deref_W0_to_W2           // W2 = the bytes in SS_BUF: nothing moves them
    sta ALLOC_SIZE
    stx ALLOC_SIZE+1
    sta W3
    stx W3+1
    ldx #TYPE_STR
    jsr seq_new                  // RV; GC_DEST = its payload
    ldy #0
    lda RV
    sta (RSP),y
    iny
    lda RV+1
    sta (RSP),y
    jmp mem_copy_down

// -----------------------------------------------------------------------------
// One substring search, for FIND, IN, SPLIT, REPLACE, STARTSWITH and ENDSWITH.
// All of it is leaf code on raw pointers: nothing allocates, so the callers
// load the pointers (str_pair), search, and reload after anything that does.
//
// str_pair — a haystack and a needle, loaded for str_scan / str_at.
//   in:  W0 = the haystack (a string), W1 = the needle (any handle)
//   out: W2 = the haystack's bytes, B4:B5 = its length
//        W3 = the needle's bytes,   B2:B3 = its length
//        Z = 1 (A = 0) if the needle is empty
//   ERR_TYPE unless the needle is a string.
//   clobbers: A, X, Y.
// -----------------------------------------------------------------------------
str_pair:
    jsr w1_type
    cmp #TYPE_STR
    beq !+
    jmp panic_type
!:
    jsr deref_W1_to_W3
    sta B2
    stx B3
    jsr deref_W0_to_W2
    sta B4
    stx B5
    lda B2
    ora B3
    rts

// -----------------------------------------------------------------------------
// str_scan — the next place the needle is at.
//   in:  W2 = where to look from, B4:B5 = the bytes from there to the end
//        W3 = the needle's bytes, B2:B3 = its length (not 0)
//   out: C = 1: found. W2 = the place, B4:B5 = the bytes from there on.
//        C = 0: not there. W2 = the end, B4:B5 = 0.
//   clobbers: A, X, Y, B0, B1. W3 and B2:B3 are kept.
// The needle's first byte is patched into the loop (no yield point in here);
// only a place that starts with it is compared in full (str_at).
// -----------------------------------------------------------------------------
str_scan:
    ldy #0
    lda (W3),y
    sta _ss_first + 1
_ss_loop:
    lda B4
    cmp B2
    lda B5
    sbc B3
    bcc _ss_none                      // fewer bytes left than the needle has
    ldy #0
    lda (W2),y
_ss_first:
    cmp #$00                          // (patched)
    bne _ss_step
    jsr str_at
    beq _ss_found
_ss_step:
    inc W2
    bne !+
    inc W2+1
!:
    lda B4
    bne !+
    dec B5
!:
    dec B4
    jmp _ss_loop
_ss_none:
    clc                               // to the end: what is left is no match
    lda W2
    adc B4
    sta W2
    lda W2+1
    adc B5
    sta W2+1
    lda #0
    sta B4
    sta B5
    clc
    rts
_ss_found:
    sec
    rts

// str_at — Z = 1 if the needle (W3, B2:B3 bytes) is at (W2); the caller has
// checked that many bytes are there. Any length: str_cmp does the work.
//   clobbers: A, X, Y, B0, B1.
str_at:
    lda B2
    sta B0
    lda B3
    sta B1
    lda W2+1
    pha
    lda W3+1
    pha
    jsr str_cmp                       // A = 0: the same bytes
    tax
    pla
    sta W3+1                          // (str_cmp steps these a page at a time)
    pla
    sta W2+1
    txa
    rts

// (str_part — a new string from a part of one — is seq_part's STR entry:
// array.asm.)

// -----------------------------------------------------------------------------
// str_build — the rest of a builtin as the producer of a string.
//
//       jsr str_build
//       ...                          // writes the text with out_char
//       rts
//
// The code after the call runs once, or twice for a text longer than
// OUT_SMALL (see print.asm), and the builtin then leaves through postamble
// with RV = the string. The producer may be run again after a collection:
// it loads every pointer itself, from the arguments on RS (rs_peek_at — W3
// is its own), and allocates nothing. Not reentrant (the producer's address
// is patched in).
// -----------------------------------------------------------------------------
str_build:
    pla
    clc
    adc #1
    sta _sb_run + 1
    pla
    adc #0
    sta _sb_run + 2
    jsr out_begin
    jsr _sb_run
    jsr out_str
    bcc !+
    jsr _sb_run
!:
    jmp postamble
_sb_run:
    jmp $FFFF                         // (patched)
