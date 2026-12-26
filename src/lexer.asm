// -----------------------------------------------------------------------------
// Lexer — pull-model tokenizer over a TYPE_STR source.
//
// One current token in ZP (LEX_TOKEN_KIND + LEX_TOKEN_START..END); the parser
// pulls the next one with `lexer_next` / `lexer_advance`. A token is a span:
// kind + (start, end) absolute pointers into the source string's payload.
// Materialization (a TYPE_STR for a TK_NAME / TK_STR span) is left to the
// parser, through `lexer_get_token_as_string`.
//
// No routine here builds a V4' frame, and none touches the W/B register file:
// they work in A, X, Y and the lexer's own cells. LEX_TOKEN_END doubles as
// scratch while a token is being scanned (it is written when the token is
// finished). The keyword lookup runs name_scan (builtins.asm), whose state is
// NAME_TAB and its own patched operands. Only `lexer_get_token_as_string`
// allocates.
//
// Source rooting: the caller keeps the source-string handle on RS for the
// duration of lexing. LEX_SRC_HANDLE is a ZP copy of that handle.
//
// Pointer staleness across `gc_compact`: LEX_PTR / LEX_END / LEX_TOKEN_* are
// absolute pointers into the source's heap payload, and any allocation
// anywhere can move that payload. They are kept valid in two ways:
//
//   (1) `gc_collect` brackets `gc_compact` with `_lex_to_offsets` /
//       `_lex_from_offsets` (gc.asm), and so does the task switch for a task
//       that is switched out (task.asm).
//   (2) `lexer_save` stores the pointers as OFFSETS from the payload base, so
//       a snapshot survives a compaction between save and reload.
//
// End of source: `_lex_cur` returns 0 at LEX_END, and a NUL byte in the text is
// the same thing — it ends the source wherever it stands.
//
// Char dispatch: one 128-byte class table, `lex_class`. Per character it holds
// two flag bits (identifier char, hex digit) and a 6-bit code: a handler index,
// or — for punctuation and operators — the token kind itself.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"

// -----------------------------------------------------------------------------
// Lexer state outside zero page: fixed RAM in the unused datasette buffer,
// after the task tables (task.asm T_TABLES end at $0393). The two
// bytes after the indent stack belong to the snapshot and to the per-task
// context (`_ts_ctx_tab`), so they must stay contiguous with it.
//
// indent_stack — column count at each indent level; indent_stack[0] is always
// 0 (top level). indent_depth is the index of the topmost live entry.
// -----------------------------------------------------------------------------
.const INDENT_STACK_MAX = 16
.label indent_stack = $03C8
.label indent_depth = indent_stack + INDENT_STACK_MAX
.label lex_pdepth   = indent_depth + 1   // ( and [ open at the current token

// lex_class: flag bits and handler indices.
.const LXC_ID   = $80                    // letter, digit or underscore
.const LXC_HEX  = $40                    // 0-9 A-F
.const LXC_CODE = $3F
.const LXH_EOF     = 0
.const LXH_PANIC   = 1
.const LXH_NEWLINE = 2
.const LXH_STRING  = 3
.const LXH_COMMENT = 4
.const LXH_LETTER  = 5
.const LXH_DIGIT   = 6
.const LXH_DOT     = 7
.const LEX_NH      = 8                   // codes >= LEX_NH are LEX_NH + a token kind

// The token numbering the code below computes with.
.errorif H_PTR != 0 || O_LEN != 0, "lexer_init reads H_PTR / O_LEN at offset 0"
.errorif TK_EOF != 0, "_lh_eof emits X = 0"
.errorif (TK_LPAREN & 1) != 0 || TK_RPAREN != TK_LPAREN + 1 || TK_LBRACK != TK_LPAREN + 2 || TK_RBRACK != TK_LPAREN + 3 || TK_COMMA != TK_RBRACK + 1, "bracket kinds: open = even, close = odd, below TK_COMMA"
.errorif TK_DOT >= TK_PLUS || TK_ASSIGN + LEX_NH > LXC_CODE, "punctuation kinds below TK_PLUS, every kind fits the class code"
.errorif TK_LE != TK_LT + 1 || TK_GE != TK_GT + 1, "<= and >= follow < and >"
.const TK_AUG = TK_AUGASS_BASE - TK_PLUS
.errorif TK_MINUSEQ != TK_MINUS + TK_AUG || TK_STAREQ != TK_STAR + TK_AUG || TK_SLASHEQ != TK_SLASH + TK_AUG || TK_DSLASHEQ != TK_DSLASH + TK_AUG || TK_PERCENTEQ != TK_PERCENT + TK_AUG || TK_POWEREQ != TK_POWER + TK_AUG, "augmented kinds = plain kind + TK_AUG"
.errorif TK_LSHIFTEQ != TK_LSHIFT + TK_AUG || TK_RSHIFTEQ != TK_RSHIFT + TK_AUG || TK_AMPEQ != TK_AMP + TK_AUG || TK_BANGEQ != TK_BANG + TK_AUG || TK_CARETEQ != TK_CARET + TK_AUG, "augmented kinds = plain kind + TK_AUG"
.errorif TK_STAR >= TK_LT || TK_CARET >= TK_LT || TK_ASSIGN <= TK_GT, "_lop_eq: arithmetic kinds below TK_LT"

// -----------------------------------------------------------------------------
// lexer_init — start lexing a source string.
//   in:   RS top = source TYPE_STR handle. NOT consumed: the caller keeps it on
//         RS as the GC root for as long as the lexer reads it.
//   out:  LEX_* state set; the first token is lexed.
// A short string there becomes an object first (str_box_rs: may collect).
// Clobbers A, X, Y, W0, W2, W3, RV, GC_DEST.
// -----------------------------------------------------------------------------
lexer_init:
    jsr str_box_rs               // (the pointers below need an object)
    ldy #1
    lda (RSP),y
    sta LEX_SRC_HANDLE+1
    dey
    lda (RSP),y
    sta LEX_SRC_HANDLE
    // LEX_END = the source's data block for a moment (Y = 0 = H_PTR).
    lda (LEX_SRC_HANDLE),y
    sta LEX_END
    iny
    lda (LEX_SRC_HANDLE),y
    sta LEX_END+1
    // LEX_PTR = block + O_HEADER: the first payload byte.
    clc
    lda LEX_END
    adc #O_HEADER
    sta LEX_PTR
    lda LEX_END+1
    adc #0
    sta LEX_PTR+1
    // LEX_END = LEX_PTR + O_LEN.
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
    // Indent state: one level, column 0. No bracket open.
    lda #0
    sta LEX_INDENT_TARGET
    sta LEX_INDENT_CURRENT
    sta indent_depth
    sta indent_stack
    sta lex_pdepth
    beq lexer_next               // always: lex the first token

// -----------------------------------------------------------------------------
// lexer_advance — the current token must be of kind A (else ERR_SYNTAX);
// then lexer_next.
// lexer_next — scan the next token into LEX_TOKEN_KIND / START / END.
// Leaf. Clobbers A, X, Y; W0-W3 and B0-B7 are not touched.
// -----------------------------------------------------------------------------
lexer_advance:
    cmp LEX_TOKEN_KIND
    beq lexer_next
    jmp panic_syntax             // not the token the grammar wants here
lexer_next:
    // At the end of the source every open block closes: target depth 0.
    jsr _lex_cur
    tax                          // X = the char at LEX_PTR until dispatch
    bne !+
    stx LEX_INDENT_TARGET
    stx indent_depth
!:
    // Pending INDENT / DEDENT tokens come first, one per call.
    lda LEX_INDENT_CURRENT
    cmp LEX_INDENT_TARGET
    beq _ln_match
    bcs !dedent+
    inc LEX_INDENT_CURRENT
    lda #TK_INDENT
    bne _ln_emit_empty           // always
!dedent:
    dec LEX_INDENT_CURRENT
    lda #TK_DEDENT
_ln_emit_empty:
    jsr _lex_mark_start
    jmp _lex_emit                // an empty span at LEX_PTR

_lex_panic:
    jmp panic_lex

_ln_match:
    txa
!sp:
    cmp #' '                     // tabs are not white space: they panic below
    bne !tok+
    jsr _lex_next_char
    jmp !sp-
!tok:
    jsr _lex_mark_start          // keeps A
    tax
    bmi _lex_panic               // bytes >= $80 are illegal in source
    lda lex_class,x
    and #LXC_CODE
    cmp #LEX_NH
    bcs !kind+
    tay
    lda lex_h_hi,y
    pha
    lda lex_h_lo,y
    pha
    rts                          // -> handler, X = the char; the handler's own
                                 //    rts returns to lexer_next's caller
!kind:
    sbc #LEX_NH                  // A = the token kind
    cmp #TK_PLUS
    bcs _lh_op
    cmp #TK_COMMA
    bcs _lex_emit_adv            // , : ;
    // ( ) [ ] also keep lex_pdepth, the count of brackets open at the current
    // token: inside brackets a line end is white space (_lh_newline).
    tay
    lsr
    tya
    bcs !close+
    inc lex_pdepth
    bcc _lex_emit_adv            // always
!close:
    dec lex_pdepth
    bcs _lex_emit_adv            // always

// -----------------------------------------------------------------------------
// _lh_op — an operator char: + - % & ! ^ * / < > =
//   in:  A = the kind of the bare operator, X = the char.
// Forms, all derived from the token numbering (see the .errorifs above):
//   op=     augmented kind (plain + TK_AUG); <= >= are plain + 1; == is TK_EQ
//           (so != is the OR-assignment)
//   <>      TK_NEQ, the one pair of two different chars
//   opop    ** // << >> only — any other doubled char is two tokens
//   opop=   the doubled kind + TK_AUG
// -----------------------------------------------------------------------------
_lh_op:
    sta LEX_TOKEN_KIND
    stx LEX_TOKEN_END            // scratch: the operator char
    jsr _lex_next_char           // keeps X
    cmp #'='
    beq _lop_eq
    cmp LEX_TOKEN_END
    beq !same+
    cmp #'>'
    bne _lex_finish
    cpx #'<'
    bne _lex_finish
    lda #TK_NEQ
    bne _lex_emit_adv            // always
!same:
    ldx #3
!f:
    lda _lop_dbl_from,x
    cmp LEX_TOKEN_KIND
    beq !dbl+
    dex
    bpl !f-
    bmi _lex_finish              // always: no doubled form
!dbl:
    lda _lop_dbl_to,x
    sta LEX_TOKEN_KIND
    jsr _lex_next_char
    cmp #'='
    bne _lex_finish
_lop_aug:
    lda LEX_TOKEN_KIND
    clc
    adc #TK_AUG
    bne _lex_emit_adv            // always
_lop_eq:
    lda LEX_TOKEN_KIND
    cmp #TK_ASSIGN
    beq !eqeq+
    cmp #TK_LT
    bcc _lop_aug
    adc #0                       // C = 1: < > become <= >=
    bne _lex_emit_adv            // always
!eqeq:
    lda #TK_EQ
    // falls through

// _lex_emit_adv — A = token kind; consume the char at LEX_PTR first.
// _lex_emit     — A = token kind; the token ends at LEX_PTR.
// _lex_finish   — LEX_TOKEN_END = LEX_PTR.
_lex_emit_adv:
    inc LEX_PTR
    bne _lex_emit
    inc LEX_PTR+1
_lex_emit:
    sta LEX_TOKEN_KIND
_lex_finish:
    lda LEX_PTR
    sta LEX_TOKEN_END
    lda LEX_PTR+1
    sta LEX_TOKEN_END+1
    rts

_lop_dbl_from: .byte TK_STAR,  TK_SLASH,  TK_LT,     TK_GT
_lop_dbl_to:   .byte TK_POWER, TK_DSLASH, TK_LSHIFT, TK_RSHIFT

// -----------------------------------------------------------------------------
// _lh_eof — the source ended (X = 0): TK_EOF, and every open block unwinds
// through DEDENTs on the following calls.
// -----------------------------------------------------------------------------
_lh_eof:
    stx LEX_INDENT_TARGET
    stx indent_depth
    txa                          // TK_EOF
    beq _lex_emit                // always

// -----------------------------------------------------------------------------
// The scanning primitives.
//
// _lex_next_char — LEX_PTR += 1, then _lex_cur.
// _lex_cur       — A = the byte at LEX_PTR, or 0 when LEX_PTR == LEX_END.
//                  Z follows A. X is preserved; Y is not.
// _lex_mark_start — LEX_TOKEN_START = LEX_PTR. Keeps A and X.
// -----------------------------------------------------------------------------
_lex_next_char:
    inc LEX_PTR
    bne _lex_cur
    inc LEX_PTR+1
_lex_cur:
    lda LEX_PTR
    cmp LEX_END
    bne !fetch+
    lda LEX_PTR+1
    eor LEX_END+1
    beq !done+                   // at the end: A = 0
!fetch:
    ldy #0
    lda (LEX_PTR),y
!done:
    rts

_lex_mark_start:
    ldy LEX_PTR
    sty LEX_TOKEN_START
    ldy LEX_PTR+1
    sty LEX_TOKEN_START+1
    rts

// -----------------------------------------------------------------------------
// _lh_comment — '#' to the end of the line; the line end then counts as an
// ordinary NEWLINE.
// _lh_newline — TK_NEWLINE. Scans on to the first line with content (blank and
// comment-only lines are transparent) and turns its column into the indent
// target, so the INDENT / DEDENT tokens follow on the next calls. The cursor is
// left on that line's first char. A source that ends first counts as a line at
// column 0: every block unwinds.
// -----------------------------------------------------------------------------
_lh_comment:
    jsr _lex_skip_line
    tay
    beq _ln_nl_end
_lh_newline:
    // Inside brackets — a call, a subscript, a tuple, a list or dict
    // literal (lex_pdepth) — a line end is white space: no token, and the
    // next line's indentation means nothing.
    lda lex_pdepth
    beq !+
    jsr _lex_next_line
    jmp lexer_next
!:
    jsr _lex_next_line           // X = column of the next content line
    bne _ln_nl_set
_ln_nl_end:
    tax                          // 0
_ln_nl_set:
    jsr _lex_set_indent_target
    lda #TK_NEWLINE
    bne _lex_emit                // always

// _lex_next_line — LEX_PTR is on a line end (LF or CR; a CR LF pair is a line
// end and a blank line). Consume it and every blank or comment-only line after.
//   out: X = leading spaces of the first line with content, A = its first char;
//        A = 0 (Z = 1) when the source ended first.
_lex_next_line:
    ldx #0
    jsr _lex_next_char
!col:
    cmp #' '
    bne !first+
    inx
    jsr _lex_next_char
    bne !col-
!first:
    cmp #$0A
    beq _lex_next_line
    cmp #$0D
    beq _lex_next_line
    cmp #'#'
    bne !done+
    jsr _lex_skip_line
    tay
    bne _lex_next_line
!done:
    tay                          // Z from A
    rts

// _lex_skip_line — step over the char at LEX_PTR and on to the line end.
//   out: A = the LF / CR found, or 0 at the end of the source. Z is NOT valid.
_lex_skip_line:
    jsr _lex_next_char
    beq !done+
    cmp #$0A
    beq !done+
    cmp #$0D
    bne _lex_skip_line
!done:
    rts

// -----------------------------------------------------------------------------
// _lex_skip_text — from the char at LEX_PTR (a line's first: never the end
// of the source) to the end of the logical line: the first line end with no
// `(` or `[` open. Text only — brackets are counted, strings (with their
// `\` escapes) and comments stepped over, so a bracket inside either does
// not count.
//   out: A = that line end (LEX_PTR is on it), or 0 at the end of the source.
//        Z is NOT valid.
//   clobbers: X (the brackets open), Y, LEX_TOKEN_END (a string's quote).
// What the lexer itself would refuse is taken as it comes — a string ends at
// its line's end at the latest, any other control char is a char like the
// rest — with one exception: a source that ends with a bracket open is ERR_LEX. Without
// that an unclosed `[` in an arm that is not taken would quietly swallow the
// rest of the program (and so would a closer that opens nothing: the count
// goes below zero and never comes back).
// Letters, digits and spaces — most of any text — take two or three
// compares each: skipping a block this way costs 3-15 % more than the plain
// run to the line end it replaced.
// -----------------------------------------------------------------------------
_lex_skip_text:
    ldx #0
    jsr _lex_cur
    bne _lsk_test                // always
_lsk_open:
    inx
    .byte $24                    // BIT zp: skip the dex
_lsk_close:
    dex
_lsk_next:
    jsr _lex_next_char
_lsk_test:
    beq _lsk_end
    cmp #$2A
    bcc _lsk_low
    cmp #$5B                     // [
    bcc _lsk_next                // digits, capitals, most operators
    beq _lsk_open
    cmp #$5D                     // ]
    beq _lsk_close
    bne _lsk_next                // always
_lsk_low:
    cmp #$20
    beq _lsk_next
    cmp #$0A
    beq _lsk_eol
    cmp #$0D
    beq _lsk_eol
    cmp #$28                     // (
    beq _lsk_open
    cmp #$29                     // )
    beq _lsk_close
    cmp #$23                     // #
    beq _lsk_comment
    cmp #$22                     // "
    beq _lsk_string
    cmp #$27                     // '
    bne _lsk_next
_lsk_string:
    sta LEX_TOKEN_END            // the quote that ends it
!scan:
    jsr _lex_next_char
    beq _lsk_end
    cmp LEX_TOKEN_END
    beq _lsk_next
    cmp #$0A
    beq _lsk_eol                 // not closed on its line
    cmp #$0D
    beq _lsk_eol
    cmp #$5C                     // `\`: whatever follows is no quote
    bne !scan-
    jsr _lex_next_char
    bne !scan-
_lsk_end:
    txa                          // A = 0 — unless a bracket is still open
    bne _lex_panic2
    rts
_lsk_comment:
    jsr _lex_skip_line           // A = the line end, or 0
    tay
    beq _lsk_end
_lsk_eol:
    cpx #0
    bne _lsk_next                // inside brackets: white space
    rts

// -----------------------------------------------------------------------------
// _lex_set_indent_target — turn a column into a depth.
//   in:  X = column of the line that follows.
//   out: indent_depth = LEX_INDENT_TARGET = X = the new depth.
// Levels whose column is greater are popped; if the remaining top is smaller
// than the column, the column is pushed as a new level. (A dedent to a column
// between two levels therefore opens a level instead of being an error.)
// More than INDENT_STACK_MAX levels: ERR_LEX. Uses LEX_TOKEN_END as scratch.
// -----------------------------------------------------------------------------
_lex_set_indent_target:
    stx LEX_TOKEN_END
    ldx indent_depth
!walk:
    lda indent_stack,x
    cmp LEX_TOKEN_END
    bcc !push+                   // this level is shallower: the column is new
    beq !set+                    // exact
    dex
    bpl !walk-                   // always: indent_stack[0] = 0 stops the walk
!push:
    inx
    cpx #INDENT_STACK_MAX
    bcs _lex_panic2
    lda LEX_TOKEN_END
    sta indent_stack,x
!set:
    stx indent_depth
    stx LEX_INDENT_TARGET
    rts

// -----------------------------------------------------------------------------
// lexer_skip_block — skip a whole indented block as text.
//   in:  the current token is the TK_INDENT that opens the block.
//   out: the lexer is where token-by-token skipping to the matching DEDENT
//        would have left it: that DEDENT consumed, the token after it current.
// A block is its logical lines for as long as they start at its depth or
// deeper; they are measured, not tokenized. (What is skipped is therefore
// not checked for lexical errors.) A logical line ends at the first line end
// outside brackets, as it does for lexer_next: _lex_skip_text.
// Leaf. Clobbers A, X, Y.
// -----------------------------------------------------------------------------
lexer_skip_block:
    jsr _lex_skip_text           // the whole of this logical line
    tay
    beq !end+
    jsr _lex_next_line           // X = column of the next content line
    bne !set+
!end:
    tax                          // the source ended: column 0
!set:
    jsr _lex_set_indent_target   // X = its depth
    cpx LEX_INDENT_CURRENT
    bcs lexer_skip_block         // as deep as the block or deeper: inside it
    dec LEX_INDENT_CURRENT       // the block's own DEDENT
    jmp lexer_next

_lex_panic2:
    jmp panic_lex

// -----------------------------------------------------------------------------
// _lh_dot — '.' before a digit starts a float; otherwise TK_DOT.
// -----------------------------------------------------------------------------
_lh_dot:
    jsr _lex_next_char
    cmp #'0'
    bcc !plain+
    cmp #'9'+1
    bcc _lflt_frac_cur
!plain:
    lda #TK_DOT
    jmp _lex_emit

// -----------------------------------------------------------------------------
// _lh_digit — a number. X = its first digit.
//   0X..          TK_HEX, hex digits 0-9 A-F
//   0B..          TK_BIN, 0 and 1
//   digits        TK_INT
//   digits [. [digits]] [E [+-] digits]   TK_FLOAT_LIT when there is a '.' or
//                 an exponent. An exponent follows a digit, never the bare
//                 dot, and needs at least one digit of its own (else ERR_LEX);
//                 its E is the keyboard's, $45 — the case is not folded
// -----------------------------------------------------------------------------
_lh_digit:
    jsr _lex_next_char
    cpx #'0'
    bne _ldig_dec
    cmp #$58                     // 'X'
    beq _ldig_hex
    cmp #$42                     // 'B'
    beq _ldig_bin
_ldig_dec:
    jsr _lex_digits
    cmp #'.'
    beq _lflt_frac
    cmp #$45                     // 'E'
    beq _lflt_exp
    lda #TK_INT
    jmp _lex_emit

_lflt_frac:
    jsr _lex_next_char           // past the '.'
    cmp #'0'
    bcc _lflt_done               // "1." — an 'E' right after the dot is not
    cmp #'9'+1                   // an exponent: `1.E` is 1. and the name E
    bcs _lflt_done
_lflt_frac_cur:
    jsr _lex_digits
    cmp #$45                     // 'E'
    bne _lflt_done
_lflt_exp:
    jsr _lex_next_char           // past the 'E'
    cmp #'+'
    beq !sign+
    cmp #'-'
    bne !digit+
!sign:
    jsr _lex_next_char
!digit:
    cmp #'0'
    bcc _lex_panic2
    cmp #'9'+1
    bcs _lex_panic2
    jsr _lex_digits
_lflt_done:
    lda #TK_FLOAT_LIT
    jmp _lex_emit

_ldig_hex:
    jsr _lex_hexchar             // past the 'X': at least one digit
!:
    jsr _lex_next_char
    tax
    bmi !done+
    lda lex_class,x
    and #LXC_HEX
    bne !-
!done:
    lda #TK_HEX
    jmp _lex_emit

_ldig_bin:
    jsr _lex_next_char           // past the 'B': at least one digit
    and #$FE
    cmp #'0'
    bne _lex_panic3
!:
    jsr _lex_next_char
    and #$FE
    cmp #'0'
    beq !-
    lda #TK_BIN
    jmp _lex_emit

// _lex_digits — skip a run of decimal digits.
//   in:  A = the char at LEX_PTR.   out: A = the first char that is no digit
//   (0 at the end of the source).
_lex_digits:
    cmp #'0'
    bcc !done+
    cmp #'9'+1
    bcs !done+
    jsr _lex_next_char
    bne _lex_digits
!done:
    rts

// -----------------------------------------------------------------------------
// _lh_string — a string literal between matching " or '. X = the quote.
// The token span excludes both quotes; the cursor ends past the closing one.
// Escapes are checked here and decoded by lexer_get_token_as_string:
// \N \T \R \\ \" \' \0 \XNN. A string does not span lines.
// -----------------------------------------------------------------------------
_lh_string:
    stx LEX_TOKEN_END            // scratch: the quote char
    jsr _lex_next_char           // past the opening quote
    jsr _lex_mark_start
    tax                          // Z from the char
!chk:
    beq _lex_panic3              // unterminated
    cmp #$0A
    beq _lex_panic3
    cmp #$0D
    beq _lex_panic3
    cmp LEX_TOKEN_END
    beq !close+
    cmp #$5C                     // '\'
    bne !next+
    jsr _lex_next_char           // the escape char
    jsr _lex_esc_find
    txa
    bne !next+
    jsr _lex_hexchar             // \X: two hex digits
    jsr _lex_hexchar
!next:
    jsr _lex_next_char
    jmp !chk-
!close:
    lda #TK_STR
    jsr _lex_emit                // the span ends before the closing quote
    jmp _lex_next_char           // step past it

// _lex_hexchar — the next char must be a hex digit.
_lex_hexchar:
    jsr _lex_next_char
    tax
    bmi _lex_panic3
    lda lex_class,x
    and #LXC_HEX
    beq _lex_panic3
    rts

// _lex_esc_find — X = index of escape char A in _lex_esc_chr (0 = \X), ERR_LEX
// when there is no such escape. _lex_esc_val is the byte each one stands for.
// The letters are the keyboard's ($41-$5A), like every letter of the language.
_lex_esc_find:
    ldx #7
!:
    cmp _lex_esc_chr,x
    beq !found+
    dex
    bpl !-
_lex_panic3:
    jmp panic_lex
!found:
    rts

_lex_esc_chr: .byte $58, $4E, $54, $52, $5C, $22, $27, $30   // X N T R \ " ' 0
_lex_esc_val: .byte $00, $0A, $09, $0D, $5C, $22, $27, $00

// -----------------------------------------------------------------------------
// _lh_letter — an identifier: a run of letters, digits and underscores, which
// is then looked up among the keywords.
//
// The keyword table (kw_idx / kw_tab, generated by tools/build_tst.py into
// tst_builtins.asm) is bucketed by first letter. A one-char name and a name
// whose first letter starts no keyword — about half of all names — are done
// here; the others take name_scan1 (builtins.asm) over that letter's bucket:
// three records on average, most of them rejected by their length byte.
// name_scan works in NAME_TAB and its own patched operands, so the W/B file
// stays untouched.
// -----------------------------------------------------------------------------
_lh_letter:
    jsr _lex_next_char
    tax
    bmi !end+
    lda lex_class,x
    bmi _lh_letter               // LXC_ID
!end:
    jsr _lex_finish
    sec
    lda LEX_TOKEN_END
    sbc LEX_TOKEN_START
    tax                          // X = length (low byte)
    lda LEX_TOKEN_END+1
    sbc LEX_TOKEN_START+1
    bne !name+                   // 256 chars or more
    cpx #2
    bcc !name+                   // one char
    ldy #0
    lda (LEX_TOKEN_START),y
    sbc #$41                     // C = 1 from the cpx: 'A' -> 0
    cmp #kw_tab - kw_idx
    bcs !name+                   // `_`, or a letter past the last bucket
    tay
    lda kw_idx,y                 // the bucket's offset from kw_idx
    beq !name+                   // no keyword starts with this letter
    clc
    adc #<kw_idx
    sta NAME_TAB
    lda #>kw_idx
    adc #0
    sta NAME_TAB+1
    ldy #LEX_TOKEN_START
    jsr name_scan1               // A = the kind (Z clear), or 0
    bne !kind+
!name:
    lda #TK_NAME
!kind:
    sta LEX_TOKEN_KIND
    rts

// -----------------------------------------------------------------------------
// lex_class — one byte per source char $00-$7F: LXC_ID | LXC_HEX | code.
// code < LEX_NH is an index into lex_h_lo/hi; otherwise it is LEX_NH + the
// kind of the token the char is, or begins (see lexer_next).
// -----------------------------------------------------------------------------
.function lexClass(c) {
    .var v = LXH_PANIC
    .if (c == $00) { .eval v = LXH_EOF }
    .if (c == $0A || c == $0D) { .eval v = LXH_NEWLINE }
    .if (c == $21) { .eval v = LEX_NH + TK_BANG }
    .if (c == $22 || c == $27) { .eval v = LXH_STRING }
    .if (c == $23) { .eval v = LXH_COMMENT }
    .if (c == $2E) { .eval v = LXH_DOT }
    .if (c >= $30 && c <= $39) { .eval v = LXH_DIGIT | LXC_ID | LXC_HEX }
    .if ((c >= $41 && c <= $5A) || c == $5F) { .eval v = LXH_LETTER | LXC_ID }
    .if (c >= $41 && c <= $46) { .eval v = v | LXC_HEX }
    .if (c == $25) { .eval v = LEX_NH + TK_PERCENT }
    .if (c == $26) { .eval v = LEX_NH + TK_AMP }
    .if (c == $28) { .eval v = LEX_NH + TK_LPAREN }
    .if (c == $29) { .eval v = LEX_NH + TK_RPAREN }
    .if (c == $2A) { .eval v = LEX_NH + TK_STAR }
    .if (c == $2B) { .eval v = LEX_NH + TK_PLUS }
    .if (c == $2C) { .eval v = LEX_NH + TK_COMMA }
    .if (c == $2D) { .eval v = LEX_NH + TK_MINUS }
    .if (c == $2F) { .eval v = LEX_NH + TK_SLASH }
    .if (c == $3A) { .eval v = LEX_NH + TK_COLON }
    .if (c == $3B) { .eval v = LEX_NH + TK_SEMICOLON }
    .if (c == $3C) { .eval v = LEX_NH + TK_LT }
    .if (c == $3D) { .eval v = LEX_NH + TK_ASSIGN }
    .if (c == $3E) { .eval v = LEX_NH + TK_GT }
    .if (c == $5B) { .eval v = LEX_NH + TK_LBRACK }
    .if (c == $5D) { .eval v = LEX_NH + TK_RBRACK }
    .if (c == $5E) { .eval v = LEX_NH + TK_CARET }
    .return v
}
lex_class:
    .fill 128, lexClass(i)

// Handler addresses, less 1 for the rts dispatch; indexed by LXH_*.
lex_h_lo:
    .byte <(_lh_eof - 1), <(panic_lex - 1), <(_lh_newline - 1), <(_lh_string - 1)
    .byte <(_lh_comment - 1), <(_lh_letter - 1), <(_lh_digit - 1), <(_lh_dot - 1)
lex_h_hi:
    .byte >(_lh_eof - 1), >(panic_lex - 1), >(_lh_newline - 1), >(_lh_string - 1)
    .byte >(_lh_comment - 1), >(_lh_letter - 1), >(_lh_digit - 1), >(_lh_dot - 1)

// -----------------------------------------------------------------------------
// lexer_get_token_as_string — the current token's span as a fresh TYPE_STR.
//   out: RV = the string. For TK_STR the escape sequences are decoded (the
//        span has no quotes); every other kind is copied byte for byte.
//
// No V4' frame and nothing of the W/B file is used: the scratch is ALLOC_SIZE /
// ALLOC_TYPE (free once the allocation is made), GC_DEST and RV2. Clobbers
// A, X, Y and RV2. The one allocation comes first and may compact the heap;
// the `gc_collect` hook rebases the LEX_* pointers, so the span is read from
// them only after it. Nothing allocates after that, so RV needs no rooting
// here — the caller roots it as usual.
// -----------------------------------------------------------------------------
lexer_get_token_as_string:
    // Span length. A pointer difference: compaction does not change it.
    sec
    lda LEX_TOKEN_END
    sbc LEX_TOKEN_START
    sta ALLOC_SIZE
    lda LEX_TOKEN_END+1
    sbc LEX_TOKEN_START+1
    sta ALLOC_SIZE+1
    bne _lgts_alloc
    lda ALLOC_SIZE
    cmp #3
    bcs _lgts_alloc
    // Two characters at most: a short string, unless it is an escape.
    ldy LEX_TOKEN_START
    sty GC_DEST
    ldy LEX_TOKEN_START+1
    sty GC_DEST+1
    jsr str_short
    bcc _lgts_alloc
    ldx LEX_TOKEN_KIND
    cpx #TK_STR
    bne _lgts_short
    ldy ALLOC_SIZE
    beq _lgts_short
    ldy #0
    lda (LEX_TOKEN_START),y
    cmp #$5C                     // (one cannot start at the second)
    beq _lgts_alloc
_lgts_short:
    rts
_lgts_alloc:
    jsr str_alloc                // RV = the string, O_LEN = the span length

    // GC_DEST = its payload.
    ldy #H_PTR
    clc
    lda (RV),y
    adc #O_HEADER
    sta GC_DEST
    iny
    lda (RV),y
    adc #0
    sta GC_DEST+1

    lda LEX_TOKEN_KIND
    cmp #TK_STR
    beq _lgts_walk
    ldx ALLOC_SIZE+1
    bne _lgts_walk               // 256 bytes or more: the general loop
    // A name or a number, the common case: one short copy.
    ldy ALLOC_SIZE
    beq !done+
!:
    dey
    lda (LEX_TOKEN_START),y
    sta (GC_DEST),y
    tya
    bne !-
!done:
    rts

// The general loop: RV2 walks the span up to LEX_TOKEN_END, ALLOC_SIZE counts
// the bytes written (its low byte is the index from GC_DEST, whose high byte
// steps a page at a time). An escape turns 2-4 source bytes into one, so the
// string was allocated at the span's length and gets its real O_LEN at the
// end. Only a TK_STR span can hold a backslash.
_lgts_walk:
    lda LEX_TOKEN_START
    sta RV2
    lda LEX_TOKEN_START+1
    sta RV2+1
    lda #0
    sta ALLOC_SIZE
    sta ALLOC_SIZE+1
_lgts_loop:
    lda RV2
    cmp LEX_TOKEN_END
    bne !+
    lda RV2+1
    cmp LEX_TOKEN_END+1
    beq _lgts_done
!:
    jsr _lgts_get
    cmp #$5C                     // '\'
    bne _lgts_put
    jsr _lgts_get                // the escape char — validated by _lh_string
    jsr _lex_esc_find
    lda _lex_esc_val,x
    dex
    bpl _lgts_put                // every escape but \X (index 0)
    jsr _lgts_nibble
    asl
    asl
    asl
    asl
    sta ALLOC_TYPE               // scratch
    jsr _lgts_nibble
    ora ALLOC_TYPE
_lgts_put:
    ldy ALLOC_SIZE
    sta (GC_DEST),y
    inc ALLOC_SIZE
    bne _lgts_loop
    inc GC_DEST+1
    inc ALLOC_SIZE+1
    bne _lgts_loop               // always (a span is shorter than 64 KB)
_lgts_done:
    ldy #H_PTR+1                 // GC_DEST = the string's block
    lda (RV),y
    sta GC_DEST+1
    dey
    lda (RV),y
    sta GC_DEST
    lda ALLOC_SIZE               // Y = 0 = O_LEN
    sta (GC_DEST),y
    iny
    lda ALLOC_SIZE+1
    sta (GC_DEST),y
    jmp str_norm                 // (escapes: it may have become a short one)
_lgts_rts:
    rts

// _lgts_get — A = the next source byte; RV2 += 1. Keeps X.
_lgts_get:
    ldy #0
    lda (RV2),y
    inc RV2
    bne !+
    inc RV2+1
!:
    rts

// _lgts_nibble — the next source byte as a hex digit: A = 0..15.
_lgts_nibble:
    jsr _lgts_get
    cmp #$41                     // 'A'
    bcc !digit+
    adc #8                       // C = 1: 'A' + 9 has low nibble $A
!digit:
    and #$0F
    rts

// -----------------------------------------------------------------------------
// _lex_to_offsets / _lex_from_offsets — turn the four payload pointers
// LEX_PTR, LEX_END, LEX_TOKEN_START, LEX_TOKEN_END into offsets from the
// source's payload address and back. The address is read from the handle each
// time, so a compaction between the two calls rebases them. A no-op while
// there is no source (LEX_SRC_HANDLE = 0).
//
// Used by gc_collect (around the compaction), by the task switch (a waiting
// task's source may move) and by the snapshot routines below.
// Clobbers A, X, Y.
// -----------------------------------------------------------------------------
_lex_to_offsets:
    lda LEX_SRC_HANDLE
    ora LEX_SRC_HANDLE+1
    beq _lex_rb_done
    ldx #6
!:
    ldy #H_PTR
    sec
    lda LEX_PTR,x
    sbc (LEX_SRC_HANDLE),y
    sta LEX_PTR,x
    iny
    lda LEX_PTR+1,x
    sbc (LEX_SRC_HANDLE),y
    sta LEX_PTR+1,x
    dex
    dex
    bpl !-
_lex_rb_done:
    rts

_lex_from_offsets:
    lda LEX_SRC_HANDLE
    ora LEX_SRC_HANDLE+1
    beq _lex_rb_done
    ldx #6
!:
    ldy #H_PTR
    clc
    lda LEX_PTR,x
    adc (LEX_SRC_HANDLE),y
    sta LEX_PTR,x
    iny
    lda LEX_PTR+1,x
    adc (LEX_SRC_HANDLE),y
    sta LEX_PTR+1,x
    dex
    dex
    bpl !-
    rts

// -----------------------------------------------------------------------------
// Snapshots — the lexer's whole state as one LEX_SNAP_N (31) byte block on FS,
// so a caller can come back to a point in the source even after a compaction
// has moved it: loops (the head is lexed again for every iteration) and calls
// (the caller's position while a function body is lexed).
//
//   (FSP),0..12   LEX_ZP_N bytes from LEX_SRC_HANDLE ($35-$41): the source
//                 handle, the four pointers AS OFFSETS, LEX_TOKEN_KIND,
//                 LEX_INDENT_TARGET, LEX_INDENT_CURRENT
//   (FSP),13..30  LEX_AUX_N bytes from indent_stack: the stack, indent_depth,
//                 lex_pdepth
//
//   lexer_save     push a snapshot
//   lexer_reload   go back to the snapshot on FS top and keep it (loops)
//   lexer_restore  go back and pop it
//   lexer_drop     pop it unused
//
// Leaves: the block stays on FS in the caller's frame. Clobber A, X, Y.
// -----------------------------------------------------------------------------
.label LEX_ZP_N   = LEX_INDENT_CURRENT + 1 - LEX_SRC_HANDLE
.label LEX_AUX_N  = INDENT_STACK_MAX + 2
.label LEX_SNAP_N = LEX_ZP_N + LEX_AUX_N

lexer_save:
    lda #LEX_SNAP_N
    jsr fs_carve                 // the block, or ERR_STACK
    jsr _lex_to_offsets
    ldy #LEX_SNAP_N - 1
!:
    lda indent_stack - LEX_ZP_N,y
    sta (FSP),y
    dey
    cpy #LEX_ZP_N
    bcs !-
!:
    lda LEX_SRC_HANDLE,y
    sta (FSP),y
    dey
    bpl !-
    jmp _lex_from_offsets        // the live cells hold addresses again

lexer_restore:
    jsr lexer_reload
lexer_drop:
    clc
    lda FSP
    adc #LEX_SNAP_N
    sta FSP
    bcc !+
    inc FSP+1
!:
    rts

lexer_reload:
    ldy #LEX_SNAP_N - 1
!:
    lda (FSP),y
    sta indent_stack - LEX_ZP_N,y
    dey
    cpy #LEX_ZP_N
    bcs !-
!:
    lda (FSP),y
    sta LEX_SRC_HANDLE,y
    dey
    bpl !-
    jmp _lex_from_offsets        // offsets -> addresses at the source's
                                 // present place
