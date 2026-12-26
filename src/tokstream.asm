// -----------------------------------------------------------------------------
// tokstream.asm — PROTOTYPE (branch feature/token-stream): the parser reads a
// token stream, not text.
//
// A source string is lexed ONCE, by the text lexer (lexer.asm: tlex_init /
// tlex_next), into a byte stream; `lexer_next` — what the parser calls — only
// steps through that stream. The stream is one leaf block (H_TYPE TYPE_CODE,
// so nothing takes it for text), kept on RS in the place of the source for
// as long as it runs, and remembered per source handle in a small cache
// (KROOTS slot 3: a tuple of TC_SLOTS (source, stream) pairs, both strong
// roots; dropped by gc_collect).
//
// Stream format — one kind byte (TK_*) per token, then for
//   TK_INT        2 bytes: the value word of a small INT
//   TK_HEX        4 bytes: a wide INT's value (any base in the source)
//   TK_FLOAT_LIT  5 bytes: the packed float
//   TK_STR        length (word), then the bytes with the escapes decoded
//   TK_NAME       4 bytes: the name's constant (a TYPE_STR of the unit), then
//                 the place the name was last found at in a scope — a byte
//                 offset as dict_find gives it, $FFFF before the first
//                 time (name cache: _nc_probe / _nc_learn, parser.asm)
// The layout tokens NEWLINE / INDENT / DEDENT / EOF are in it as the text
// lexer gives them. LEX_TOKEN_START / END are the operand's span (the name's
// or the string's bytes, the number's bytes), so the parser's span code
// works on the stream as it did on text; LEX_SRC_HANDLE is the stream.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "sys.inc"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"
#import "lexer.asm"

.label TOK_ROOT = KROOTS + 2*3
.const TC_BYTES = 32                     // 8 pairs of two words

// -----------------------------------------------------------------------------
// lexer_init — start on a source string.
//   in:  RS top = the source TYPE_STR. It is REPLACED by its token stream,
//        which the caller keeps there as the GC root while the lexer reads it.
//   out: LEX_* set, the first token current. Clobbers A, X, Y, RV.
// -----------------------------------------------------------------------------
lexer_init:
    jsr rs_peek_rv
    jsr _tc_lookup
    bne _li_have
    jsr rs_dup
    jsr tokenize                 // RV = the stream
    jsr rs_push_rv               // RS: [src, stream]
    jsr _tc_store
    jsr rs_pop_rv
_li_have:
    ldy #0
    lda RV
    sta (RSP),y
    iny
    lda RV+1
    sta (RSP),y                  // RS top = the unit
    lda (RV),y
    sta GC_DEST+1
    dey
    lda (RV),y
    sta GC_DEST                  // its block: slot 0 is the stream
    ldy #O_HEADER
    lda (GC_DEST),y
    sta LEX_SRC_HANDLE
    iny
    lda (GC_DEST),y
    sta LEX_SRC_HANDLE+1
    ldy #1
    dey
    lda (LEX_SRC_HANDLE),y
    sta LEX_END
    iny
    lda (LEX_SRC_HANDLE),y
    sta LEX_END+1
    clc
    lda LEX_END
    adc #O_HEADER
    sta LEX_PTR
    sta LEX_TOKEN_START
    lda LEX_END+1
    adc #0
    sta LEX_PTR+1
    sta LEX_TOKEN_START+1
    ldy #O_LEN
    clc
    lda (LEX_END),y
    adc LEX_PTR
    tax
    iny
    lda (LEX_END),y
    adc LEX_PTR+1
    sta LEX_END+1
    stx LEX_END
    lda #0
    sta lex_pdepth
    beq lexer_next               // always

// -----------------------------------------------------------------------------
// lexer_advance — the current token must be of kind A (else ERR_SYNTAX);
// then lexer_next.
// lexer_next — the next token of the stream: LEX_TOKEN_KIND, and for a token
// with an operand LEX_TOKEN_START / END. LEX_PTR is past the token (on a
// TK_EOF it stays). lex_pdepth follows the brackets.
// Leaf. Clobbers A, X, Y; W0-W3 and B0-B7 are not touched.
// -----------------------------------------------------------------------------
lexer_advance:
    cmp LEX_TOKEN_KIND
    beq lexer_next
    jmp panic_syntax
lexer_next:
    ldy #0
    lda (LEX_PTR),y
    sta LEX_TOKEN_KIND
    beq _ln_rts
    cmp #TK_LPAREN
    bcs _ln_plain
    cmp #TK_INT
    bcc _ln_one
    tax
    lda _ln_size - TK_INT,x
    tax
    ldy #0
    lda #1
_ln_span:                        // A = header bytes, X / Y = operand bytes
    clc
    adc LEX_PTR
    sta LEX_TOKEN_START
    lda LEX_PTR+1
    adc #0
    sta LEX_TOKEN_START+1
    clc
    txa
    adc LEX_TOKEN_START
    sta LEX_TOKEN_END
    sta LEX_PTR
    tya
    adc LEX_TOKEN_START+1
    sta LEX_TOKEN_END+1
    sta LEX_PTR+1
    rts
_ln_plain:
    cmp #TK_COMMA
    bcs _ln_one
    lsr
    bcs !close+
    inc lex_pdepth
    bcc _ln_one                  // always
!close:
    dec lex_pdepth
_ln_one:
    inc LEX_PTR
    bne _ln_rts
    inc LEX_PTR+1
_ln_rts:
    rts
_ln_size: .byte 2, 4, 0, 5, 2, 4 // TK_INT, TK_HEX, TK_BIN, TK_FLOAT_LIT, TK_STR, TK_NAME
.errorif TK_HEX != TK_INT + 1 || TK_FLOAT_LIT != TK_INT + 3 || TK_STR != TK_INT + 4 || TK_NAME != TK_STR + 1 || TK_LPAREN != TK_NAME + 1, "lexer_next: the operand kinds are TK_INT .. TK_NAME"

// -----------------------------------------------------------------------------
// lexer_skip_block — the current token is the TK_INDENT of a block: step over
// the block, its DEDENT included; the token after it is current.
// Leaf. Clobbers A, X, Y (and LEX_INDENT_CURRENT, the depth count).
// -----------------------------------------------------------------------------
lexer_skip_block:
    lda #0
    sta LEX_INDENT_CURRENT
_lsb_loop:
    jsr lexer_next
    lda LEX_TOKEN_KIND
    beq _ln_rts                  // the stream ended
    cmp #TK_INDENT
    bne !+
    inc LEX_INDENT_CURRENT
    bne _lsb_loop                // always
!:
    cmp #TK_DEDENT
    bne _lsb_loop
    dec LEX_INDENT_CURRENT
    bpl _lsb_loop
    jmp lexer_next

// -----------------------------------------------------------------------------
// lexer_get_token_as_string — the current token's operand (a string's bytes,
// a name) as a fresh TYPE_STR.
//   out: RV. Clobbers A, X, Y, RV2, GC_DEST. No W/B register.
// -----------------------------------------------------------------------------
lexer_get_token_as_string:
    ldy #0
    lda (LEX_TOKEN_START),y
    sta RV
    iny
    lda (LEX_TOKEN_START),y
    sta RV+1
    rts

// The constant of the name last taken by _name_span (parser.asm). Lives from
// there to the store that needs the key; no yield in between (across the
// right-hand side of an assignment it waits on the HW stack).
tk_name: .word 0
// Name cache (branch feature/name-cache): the place cached in the token of
// that name, and the token's operand as a distance back from LEX_END — the
// form that survives a compaction and a call in an assignment's right-hand
// side, where it waits on the HW stack beside tk_name.
tk_off:  .word 0
tk_dist: .word 0
// The counting loop's counter (_sft, parser.asm): the lazy target of the loop
// that started last, the constant of its name and the place it was found at.
// One entry: an inner loop takes it over and the outer one searches again —
// its target is another object, so it never reads the inner loop's place.
for_tgt: .word 0
for_key: .word 0
for_off: .word 0

// -----------------------------------------------------------------------------
// tokenize — a source string as a token stream.
//   in:  RS: [src] (consumed).   out: RV = the stream.
// Framed: the callers of lexer_init keep their registers. The stream is
// allocated at its upper bound (3 bytes a source byte + 40) and cut at the
// end; while it is written its O_LEN is the count so far, so a collection
// (a wide INT or a FLOAT literal allocates) needs nothing rebased.
// -----------------------------------------------------------------------------
_tk_oom:
    jmp panic_oom
tokenize:
    preamble_args(1)
    jsr str_box_rs               // (a short string: the lexer needs an object)
    jsr tlex_init                // the text lexer, on RS top
    jsr rs_peek_w0
    jsr deref_W0_to_W2           // A:X = the length
    sta B6
    stx B7
    asl
    sta ALLOC_SIZE
    txa
    rol
    sta ALLOC_SIZE+1
    bcs _tk_oom
    lda ALLOC_SIZE
    adc B6
    sta ALLOC_SIZE
    lda ALLOC_SIZE+1
    adc B7
    sta ALLOC_SIZE+1
    bcs _tk_oom
    lda ALLOC_SIZE
    adc #40
    sta ALLOC_SIZE
    bcc !+
    inc ALLOC_SIZE+1
    beq _tk_oom
!:
    jsr str_alloc
    jsr rs_push_rv               // RS: [src, stream]
    jsr list_new
    jsr rs_push_rv               // RS: [src, stream, unit]
    jsr rs_dup
    ldy #4
    jsr _tk_pick
    jsr list_append              // unit[0] = the stream
    jsr _tk_open
    lda #0
    tay
    sta (GC_DEST),y
    iny
    sta (GC_DEST),y              // O_LEN = 0: nothing written
    sta B7                       // no token before the first

_tk_loop:
    lda LEX_TOKEN_KIND
    cmp #TK_IN
    bcc !+
    ldx B7
    cpx #TK_DOT
    bne !+
    jmp _tk_name                 // a keyword after a dot is an attribute's name
!:
    cmp #TK_INT
    bcc _tk_plain
    cmp #TK_LPAREN
    bcc _tk_operand
_tk_plain:
    pha
    jsr _tk_open
    pla
_tk_last:
    jsr _tk_put
_tk_next:
    jsr _tk_close
    lda LEX_TOKEN_KIND
    sta B7                       // the token before the next one
    bne !+
    jmp _tk_done                 // TK_EOF is the last token
!:
    jsr tlex_next
    jmp _tk_loop

_tk_operand:
    cmp #TK_NAME
    bne !+
    jmp _tk_name
!:
    cmp #TK_STR
    bne !+
    jmp _tk_str
!:
    cmp #TK_FLOAT_LIT
    beq _tk_float
    // TK_INT / TK_HEX / TK_BIN
    ldx #0
    cmp #TK_INT
    beq !+
    ldx #4
    cmp #TK_HEX
    beq !+
    ldx #1
!:
    jsr _lex_span_w2
    jsr int_parse                // RV = the value word
    jsr _tk_open
    lda RV
    lsr
    bcc _tk_wide
    lda #TK_INT
    jsr _tk_put
    lda RV
    jsr _tk_put
    lda RV+1
    jmp _tk_last
_tk_wide:
    lda #TK_HEX
    jsr _tk_put
    ldy #0
!:
    lda (RV),y
    jsr _tk_put
    iny
    cpy #4
    bne !-
    jmp _tk_next
_tk_float:
    jsr _lex_span_w2
    jsr float_parse              // RV = a TYPE_FLOAT
    jsr _tk_open
    lda #TK_FLOAT_LIT
    jsr _tk_put
    jsr deref_RV_to_W2           // W2 = its 5 bytes
    ldy #0
!:
    lda (W2),y
    jsr _tk_put
    iny
    cpy #5
    bne !-
    jmp _tk_next

_tk_name:
    sec
    lda LEX_TOKEN_END
    sbc LEX_TOKEN_START
    sta B6
    lda LEX_TOKEN_END+1
    sbc LEX_TOKEN_START+1
    bne _tk_long
    lda B6
    cmp #254
    bcc !+
_tk_long:
    jmp panic_lex                // a name of 254 chars or more
!:
    // One or two characters: the name is a short string, a word in the
    // stream with no object behind it (a name's characters all have a code).
    cmp #3
    bcs !+
    ldx LEX_TOKEN_START
    stx GC_DEST
    ldx LEX_TOKEN_START+1
    stx GC_DEST+1
    jsr str_short
    bcs _tk_name_emit
!:
    jsr _tk_setw2
    jsr _tk_find                 // Z clear: RV = the constant
    bne _tk_name_emit
    lda B6
    sta ALLOC_SIZE
    lda #0
    sta ALLOC_SIZE+1
    jsr str_alloc
    jsr _tk_setw2                // (the text may have moved)
    ldy #0
    lda (RV),y
    sta GC_DEST
    iny
    lda (RV),y
    sta GC_DEST+1
    ldy B6
    iny
!:
    lda (W2),y
    sta (GC_DEST),y
    dey
    cpy #O_HEADER
    bcs !-
    jsr _tk_add
_tk_name_emit:
    jsr _tk_open
    lda #TK_NAME
    jsr _tk_put
    lda RV
    jsr _tk_put
    lda RV+1
    jsr _tk_put
    lda #$FF                     // its place in a scope: none known yet
    jsr _tk_put
    lda #$FF
    jmp _tk_last
_tk_const:                       // A = the kind, RV = the constant
    pha
    jsr _tk_open
    pla
    jsr _tk_put
    lda RV
    jsr _tk_put
    lda RV+1
    jmp _tk_last

// W2 = LEX_TOKEN_START - O_HEADER: a name in the text, indexed like a block.
_tk_setw2:
    sec
    lda LEX_TOKEN_START
    sbc #O_HEADER
    sta W2
    lda LEX_TOKEN_START+1
    sbc #0
    sta W2+1
    rts

// _tk_find — the unit's constant with the B6 bytes at (W2) + O_HEADER.
//   out: Z clear: RV = it. Z set: none. Clobbers W3, B4, B5, RV2, GC_DEST.
_tk_find:
    ldy #0
    lda (RSP),y
    sta RV2
    iny
    lda (RSP),y
    sta RV2+1
    lda (RV2),y
    sta W3+1
    dey
    lda (RV2),y
    sta W3                       // W3 = the unit's block
    sec
    lda (W3),y
    sbc #1
    sta B4
    iny
    lda (W3),y
    sbc #0
    sta B5                       // B4:B5 = the constants (slot 0 is the stream)
    clc
    lda W3
    adc #O_HEADER + 2
    sta W3
    bcc _tkf_loop
    inc W3+1
_tkf_loop:
    lda B4
    ora B5
    beq _tkf_rts                 // Z set: no such constant
    ldy #0
    lda (W3),y
    sta RV2
    iny
    lda (W3),y
    sta RV2+1
    lda (RV2),y
    sta GC_DEST+1
    dey
    lda (RV2),y
    sta GC_DEST
    iny
    lda (GC_DEST),y
    bne _tkf_next                // 256 bytes or more
    dey
    lda (GC_DEST),y
    cmp B6
    bne _tkf_next
    ldy B6
    iny
!:
    lda (GC_DEST),y
    cmp (W2),y
    bne _tkf_next
    dey
    cpy #O_HEADER
    bcs !-
    lda RV2
    sta RV
    lda RV2+1
    sta RV+1                     // Z clear: a handle's high byte
_tkf_rts:
    rts
_tkf_next:
    clc
    lda W3
    adc #2
    sta W3
    bcc !+
    inc W3+1
!:
    lda B4
    bne !+
    dec B5
!:
    dec B4
    jmp _tkf_loop

// _tk_add — RV (a new string) becomes a constant of the unit. RV is kept.
_tk_add:
    jsr rs_push_rv               // RS: [.., unit, str]
    ldy #2
    jsr _tk_pick
    ldy #2
    jsr _tk_pick                 // RS: [.., unit, str, unit, str]
    jsr list_append
    jmp rs_pop_rv

// _tk_pick — push the RS word at offset Y.
_tk_pick:
    lda (RSP),y
    sta RV
    iny
    lda (RSP),y
    sta RV+1
    jmp rs_push_rv

_tk_str:
    jsr _tk_open                 // RV2 = the stream's free end: scratch
    lda RV2
    sta W3
    lda RV2+1
    sta W3+1
    lda LEX_TOKEN_START
    sta W2
    lda LEX_TOKEN_START+1
    sta W2+1
_tks_loop:
    lda W2
    cmp LEX_TOKEN_END
    bne !+
    lda W2+1
    cmp LEX_TOKEN_END+1
    beq _tks_done
!:
    jsr _tk_get
    cmp #$5C                     // '\'
    bne _tks_put
    jsr _tk_get                  // the escape char: _lh_string checked it
    jsr _lex_esc_find
    lda _lex_esc_val,x
    dex
    bpl _tks_put                 // every escape but \X
    jsr _tk_nibble
    asl
    asl
    asl
    asl
    sta B6
    jsr _tk_nibble
    ora B6
_tks_put:
    jsr _tk_put
    jmp _tks_loop
_tks_done:
    sec                          // the length
    lda RV2
    sbc W3
    sta B4
    sta ALLOC_SIZE
    lda RV2+1
    sbc W3+1
    sta B5
    sta ALLOC_SIZE+1
    jsr str_alloc                // (the scratch moves with the stream's block)
    jsr _tk_open
    lda RV2
    sta W2
    lda RV2+1
    sta W2+1
    lda B4
    sta W3
    lda B5
    sta W3+1
    ldy #0
    clc
    lda (RV),y
    adc #O_HEADER
    sta GC_DEST
    iny
    lda (RV),y
    adc #0
    sta GC_DEST+1
    jsr mem_copy_down
    jsr str_norm                 // a short string is a word: no constant
    lda RV
    lsr
    bcs !+
    jsr _tk_add
!:
    lda #TK_STR
    jmp _tk_const

_tk_done:
    jsr _tk_open                 // GC_DEST = the stream's block: cut it to O_LEN
    ldy #0
    lda (GC_DEST),y
    sta ALLOC_SIZE
    iny
    lda (GC_DEST),y
    sta ALLOC_SIZE+1
    ldy #2
    jsr _tk_pick
    jsr heap_realloc             // a cut cannot fail
    ldy #2
    lda (RSP),y
    sta RV2
    iny
    lda (RSP),y
    sta RV2+1
    ldy #H_TYPE
    lda #TYPE_CODE               // no text: nothing may take it for a string
    sta (RV2),y
    jsr rs_peek_rv               // RV = the unit
    jmp postamble

// _tk_open — GC_DEST = the stream's block (RS top), RV2 = its write place
// (block + O_HEADER + O_LEN). Clobbers A, X, Y.
_tk_open:
    ldy #2
    lda (RSP),y
    sta RV2
    iny
    lda (RSP),y
    sta RV2+1
    ldy #H_PTR
    lda (RV2),y
    sta GC_DEST
    iny
    lda (RV2),y
    sta GC_DEST+1
    ldy #O_LEN
    clc
    lda (GC_DEST),y
    adc GC_DEST
    tax
    iny
    lda (GC_DEST),y
    adc GC_DEST+1
    sta RV2+1
    txa
    clc
    adc #O_HEADER
    sta RV2
    bcc !+
    inc RV2+1
!:
    rts
// _tk_put — A to the stream; keeps X and Y.
_tk_put:
    sty ALLOC_TYPE
    ldy #0
    sta (RV2),y
    inc RV2
    bne !+
    inc RV2+1
!:
    ldy ALLOC_TYPE
    rts

// _tk_close — O_LEN = RV2 - block - O_HEADER.
_tk_close:
    sec
    lda RV2
    sbc GC_DEST
    tax
    lda RV2+1
    sbc GC_DEST+1
    pha
    txa
    sec
    sbc #O_HEADER
    ldy #O_LEN
    sta (GC_DEST),y
    pla
    sbc #0
    iny
    sta (GC_DEST),y
    rts

// _tk_get — A = the byte at W2; W2 += 1. Keeps X.
_tk_get:
    ldy #0
    lda (W2),y
    inc W2
    bne !+
    inc W2+1
!:
    rts
_tk_nibble:
    jsr _tk_get
    cmp #$41                     // 'A'
    bcc !+
    adc #8
!:
    and #$0F
    rts

// -----------------------------------------------------------------------------
// The stream cache: TOK_ROOT is a tuple of 8 (source, stream) pairs, the place
// chosen by the source handle's address. Only a source in the handle table is
// remembered (a static or a hand-placed handle may change its text).
//
// _tc_lookup — RV = a source. Z clear: RV = its stream. Z set: none.
// _tc_store  — RS: [src, stream] (kept). May allocate the tuple.
// tok_cache_clear — forget everything (gc_collect: the streams are garbage
//                   unless they run).
// Clobber A, X, Y, GC_DEST, ALLOC_*.
// -----------------------------------------------------------------------------
_tc_lookup:
    jsr _tc_block
    beq _tc_rts                  // no cache yet
    lda RV
    lsr
    and #$1C
    clc
    adc #O_HEADER
    tay
    lda (GC_DEST),y
    cmp RV
    bne _tc_miss
    iny
    lda (GC_DEST),y
    cmp RV+1
    bne _tc_miss
    iny
    lda (GC_DEST),y
    tax
    iny
    lda (GC_DEST),y
    sta RV+1
    stx RV
    rts                          // Z clear: a handle's high byte
_tc_miss:
    lda #0
_tc_rts:
    rts

// GC_DEST = the tuple's block; Z set when there is none.
_tc_block:
    lda TOK_ROOT
    sta GC_DEST
    lda TOK_ROOT+1
    sta GC_DEST+1
    beq _tc_rts
    ldy #H_PTR
    lda (GC_DEST),y
    tax
    iny
    lda (GC_DEST),y
    sta GC_DEST+1
    stx GC_DEST
    rts                          // Z clear

_tc_store:
    ldy #2
    lda (RSP),y
    cmp NEXT_HANDLE
    iny
    lda (RSP),y
    sbc NEXT_HANDLE+1
    bcc _tc_rts                  // not in the handle table: not remembered
    lda TOK_ROOT+1
    bne _tcs_have
    lda #TC_BYTES
    sta ALLOC_SIZE
    lda #0
    sta ALLOC_SIZE+1
    lda #TYPE_TUPLE
    sta ALLOC_TYPE
    jsr alloc
    lda RV
    sta TOK_ROOT
    lda RV+1
    sta TOK_ROOT+1
    jsr _tc_block
    ldy #TC_BYTES + O_HEADER - 1
    lda #0
!:
    sta (GC_DEST),y
    dey
    bne !-                       // (leaves O_LEN's low byte)
    lda #TC_BYTES / 2
    sta (GC_DEST),y              // O_LEN = 16 slots
_tcs_have:
    jsr _tc_block
    ldy #2
    lda (RSP),y
    pha                          // src lo
    lsr
    and #$1C
    clc
    adc #O_HEADER
    tax                          // X = the pair's offset
    iny
    lda (RSP),y
    pha                          // src hi
    ldy #1
    lda (RSP),y
    pha                          // stream hi
    dey
    lda (RSP),y
    pha                          // stream lo
    txa
    tay
    iny
    iny
    pla
    sta (GC_DEST),y
    iny
    pla
    sta (GC_DEST),y
    dey
    dey
    pla
    sta (GC_DEST),y
    dey
    pla
    sta (GC_DEST),y
    rts

tok_cache_clear:
    lda #0
    sta TOK_ROOT
    sta TOK_ROOT+1
    rts
