// -----------------------------------------------------------------------------
// parser — statement parser and Pratt-style expression parser/evaluator.
//
// There is NO AST: NUDs and LEDs evaluate as they parse and return value
// handles. Loops re-parse their body via lexer save/reload; functions are
// strings, lexed again on every call.
//
// Token-kind dispatch uses parallel byte tables indexed by TK_* (at the end of
// this file; the keyword numbering in defs.asm keeps them short):
//   nud_lo / nud_hi  — prefix-form handler (literals, unary ops, parens)
//   led_lo / led_hi  — infix-form handler (binary ops, call, subscript)
//   lbp_table        — left-binding power; 0 = terminator (does not bind)
//   std_lo / std_hi  — statement handler
//
// Nothing here builds a V4' frame except a user-function / TYPE_CODE call
// (led_lparen): the expression handlers run in "expression context" (see
// expr_a), the statements in "statement context" (see parser_stmt).
//
// Control flow (BREAK / CONTINUE / RETURN) is the byte FLOW, not a value:
// a statement that sets it stops every enclosing suite at once, and the loop
// or the call it belongs to takes it back (see FLOW in defs.asm).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "sys.inc"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"
#import "int_util.asm"

// -----------------------------------------------------------------------------
// LBP precedence levels. Higher binds tighter; the order is Python's.
//
// Every level is EVEN: bit 0 of the rbp a caller hands to expr_a (B7) means
// "I force the result to a value at once". An odd rbp binds exactly like the
// even one below it (a LED runs while lbp > rbp, and no lbp is odd), and
// nud_name reads it to return a name's value instead of a lazy TYPE_NAME when
// no LED takes the name. expr_value and infix_eval set the bit; `lbp - 1` —
// the right-associative rbp — has it too, and infixr_eval forces.
//
// Two rbps lie below LBP_ASSIGN, so an assignment binds under both: 0 (a
// statement, an argument, an item) and LBP_RHS, the right-hand side of an
// assignment. An assignment parsed at LBP_RHS returns its value — `A = B = 1`
// — and NONE anywhere else, so that a statement `A = 1` has no value. A
// condition (IF / ELIF / WHILE) is parsed at LBP_ASSIGN itself: `IF A = 1:`
// is a syntax error, not an assignment.
// -----------------------------------------------------------------------------
.const LBP_TERM    = 0       // EOF, NEWLINE, RPAREN, etc. — no infix binding
.const LBP_RHS     = 2       // no token's: the rbp of an assignment's RHS
.const LBP_ASSIGN  = 4       // = and augmented (right-assoc, lowest binder)
.const LBP_COMMA   = 6       // tuple constructor — binds tighter than `=` so
                             // `a, b = c, d` parses as `(a, b) = (c, d)`
.const LBP_OR      = 8       // or
.const LBP_AND     = 10      // and
.const LBP_CMP     = 12      // < <= > >= == != in `not in` is `is not`
.const LBP_BITOR   = 14      // |
.const LBP_BITXOR  = 16      // ^
.const LBP_BITAND  = 18      // &
.const LBP_SHIFT   = 20      // << >>
.const LBP_PLUS    = 22      // + -
.const LBP_TIMES   = 24      // * / // %
.const LBP_UNARY   = 26      // unary -, +, ~, not (NUD recursion floor)
.const LBP_POWER   = 28      // ** (right-assoc)
.const LBP_INDEX   = 30      // a[i], f(x), a.b (binds even tighter than unary)
.const LBP_FORCE   = 1       // rbp bit 0: the caller forces the result
.errorif ((LBP_RHS | LBP_ASSIGN | LBP_COMMA | LBP_OR | LBP_AND | LBP_CMP | LBP_BITOR | LBP_BITXOR | LBP_BITAND | LBP_SHIFT | LBP_PLUS | LBP_TIMES | LBP_UNARY | LBP_POWER | LBP_INDEX) & LBP_FORCE) != 0, "LBP levels must be even"
.const LBP_DICT    = $80     // lbp_table flag: `<` `>` `<<` `>>` — no binding
                             // power directly inside a dict literal (_lbp_cur)

// -----------------------------------------------------------------------------
// parser_exec — lex + parse + run a TYPE_STR source in the scope the caller
// has set up (CURRENT_SCOPE / ROOT_SCOPE, rooted by the caller): a shell turn,
// EXEC, a task body.
//   in:   1 handle on RS = the source (consumed).
//   out:  RV = the value of the last statement, or of the RETURN that ended
//         the source; NONE for an empty one.
// V4' wrapper: the callers keep registers.
// -----------------------------------------------------------------------------
parser_exec:
    preamble_args(1, 0)
    jsr lexer_init                  // reads RS top = source
    lda #0
    sta METHOD_RECEIVER
    sta METHOD_RECEIVER+1
    jsr run_stmts
    jmp postamble

// -----------------------------------------------------------------------------
// run_stmts — the statements of the lexer's source, up to its end or a RETURN:
// the body of parser_exec and of a function call (_llp_str_call).
//   out: RV = the last statement's value / the RETURN's value / NONE.
// A BREAK or CONTINUE that reaches this level belongs to no loop: ERR_SYNTAX.
// No frame: W0..W3 / B0..B7 are clobbered.
// -----------------------------------------------------------------------------
run_stmts:
    .errorif TK_EOF != 0 || TK_DEDENT != TK_INT - 1, "run_stmts: EOF is 0, the layout tokens lie below TK_INT"
    jsr rv_none
_rst_loop:
    lda LEX_TOKEN_KIND
    beq _rst_done                   // TK_EOF
    cmp #TK_INT
    bcc _rst_eat                    // NEWLINE / INDENT / DEDENT between statements
    cmp #TK_SEMICOLON
    beq _rst_eat
    jsr parser_stmt
    lda FLOW
    beq _rst_loop
    ldx #0
    stx FLOW
    asl                             // C = FLOW_RETURN
    bcc _rst_stray
_rst_done:
    rts
_rst_eat:
    jsr lexer_next
    jmp _rst_loop
_rst_stray:
    jmp panic_syntax                // BREAK / CONTINUE outside a loop

// -----------------------------------------------------------------------------
// parser_stmt — one statement.
//
// "Statement context": the handlers run with no frame. The callers —
// run_stmts and parser_suite — keep nothing in W0..W3 / B0..B7 across a
// statement, and a handler leaves RS and FS as it found them. RV = the
// statement's value (NONE for everything but an expression statement and
// RETURN); FLOW says whether it was a BREAK / CONTINUE / RETURN.
//
// A simple statement must end where it ends (stmt_end): `A=1 B=2` and
// `DEL L[0][1] X` are errors, not two statements. The compound ones (IF,
// WHILE, FOR) end with their suite.
// -----------------------------------------------------------------------------
parser_stmt:
    // Break requests (RUN/STOP on this task's console) are polled at every
    // statement boundary: t_brk[ts_cur] set → ERR_BREAK.
    jsr task_brk_check
    // Preemption: the IRQ sets TASK_SWITCH_PENDING; switch here, at a
    // statement boundary, where live state is on FS/RS (GC-safe) and the
    // shared allocator ZP is idle. Cleared before the switch so the running
    // task doesn't immediately re-trip on resume.
    lda TASK_SWITCH_PENDING
    beq !nopre+
    lda #0
    sta TASK_SWITCH_PENDING
    jsr task_switch
!nopre:
    .errorif TK_WHILE != TK_IF + 1 || TK_FOR != TK_IF + 2 || TK_BREAK != TK_IF + 3, "parser_stmt: the compound statements are the first three"
    ldx LEX_TOKEN_KIND
    cpx #TK_IF
    bcc _pst_expr                   // no statement keyword: an expression
    cpx #TK_BREAK
    bcc _pst_go                     // IF / WHILE / FOR
    lda #>(stmt_end - 1)
    pha
    lda #<(stmt_end - 1)
    pha                             // a simple statement returns into stmt_end
_pst_go:
    lda std_hi,x
    pha
    lda std_lo,x
    pha
    rts                             // → handler (the table holds label - 1)
_pst_expr:
    jsr expr_value_0                // the expression statement
// stmt_end — the current token must end a simple statement. Keeps RV.
stmt_end:
    jsr at_stmt_end
    bcs _ase_rts
    jmp panic_syntax

// at_stmt_end — C = 1 if the current token ends a simple statement: the end
// of the line or of the source, `;`, or the ELIF / ELSE of a one-line IF.
// Clobbers A only.
at_stmt_end:
    lda LEX_TOKEN_KIND
    cmp #TK_INT
    bcc _ase_yes                    // EOF / NEWLINE / INDENT / DEDENT
    cmp #TK_SEMICOLON
    beq _ase_rts                    // (C = 1 after an equal compare)
    cmp #TK_ELIF
    beq _ase_rts
    cmp #TK_ELSE
    beq _ase_rts
    clc
    rts
_ase_yes:
    sec
_ase_rts:
    rts

// -----------------------------------------------------------------------------
// stmt_pass — `pass`.
// stmt_break / stmt_continue — set FLOW; the suites above stop, the loop
// takes it (_loop_flow).
// -----------------------------------------------------------------------------
stmt_break:
    lda #FLOW_BREAK
    .byte $2C                       // BIT abs: skip the next lda
stmt_continue:
    lda #FLOW_CONTINUE
    sta FLOW
stmt_pass:
    jsr lexer_next
    jmp rv_none

// -----------------------------------------------------------------------------
// stmt_return — `return [expr]`: RV = the value (NONE without one), FLOW =
// FLOW_RETURN. Nothing is allocated: the value travels in RV through the
// suites and loops — none of which allocates on the way out — to run_stmts.
// -----------------------------------------------------------------------------
stmt_return:
    jsr lexer_next                  // consume `return`
    jsr rv_none
    jsr at_stmt_end
    bcs !+
    lda #LBP_ASSIGN                 // `RETURN A = 5` is ERR_SYNTAX, like a
    jsr expr_value                  // condition: `=` does not bind here
!:
    lda #FLOW_RETURN
    sta FLOW
    rts

// -----------------------------------------------------------------------------
// stmt_del — `del target`: the target is any expression that could be
// assigned to, parsed like one and left lazy:
//   NAME          the binding goes from the current scope (ERR_NAME if the
//                 name is not bound there)
//   obj.attr      the entry goes from the dict obj (ERR_INDEX if absent)
//   c[i]          a list element (ERR_INDEX outside the list) or a dict
//                 entry (ERR_INDEX if absent)
// so `DEL O.A`, `DEL L[0][1]` and `DEL O.ITEMS[K]` work. Anything else is
// ERR_TYPE. Nothing below allocates, so the lazy target needs no root.
// -----------------------------------------------------------------------------
stmt_del:
    jsr lexer_next                  // consume `del`
    lda #LBP_COMMA
    jsr expr_a                      // RV = the target, still lazy
    jsr rv_to_w0
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_NAME
    beq _sd_name
    sta B0
    cmp #TYPE_REF
    beq !+
    cmp #TYPE_SUB
    bne _sd_type
!:
    jsr _pair_unpack                // W0 = container, W1 = key / index
    jsr rs_push_w0                  // RS: [container] — array_del takes it
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_DICT
    beq _sd_dict
    cmp #TYPE_LIST
    bne _sd_type
    lda B0
    cmp #TYPE_SUB
    bne _sd_type                    // `DEL L.X`
    jsr array_index                 // B5:B6 = the index (INT, in range)
    fs_push(B5)
    jmp _sd_del
_sd_type:
    jmp panic_type

_sd_name:
    lda W0
    sta W1
    lda W0+1
    sta W1+1                        // W1 = the key: the name
    rs_push(CURRENT_SCOPE)
    jsr rs_peek_w0                  // W0 = the scope
    jsr dict_search                 // A = hit, RV = the entry's index
    bne _sd_found
    jmp panic_name
_sd_dict:
    jsr dict_search
    bne _sd_found
    jmp panic_index                 // no such key
_sd_found:
    fs_push(RV)
_sd_del:
    jsr array_del                   // consumes the container and the index
    jmp rv_none

// -----------------------------------------------------------------------------
// parser_suite — run the body of a compound statement.
//   Block form: INDENT stmt* DEDENT — every statement up to the matching
//   DEDENT (or EOF), and the DEDENT.
//   Inline form: the simple statements on the header's own line, separated
//   by `;` — `for x in l: a(x); b(x)`. The caller has consumed the `:` (and
//   the NEWLINE before a block).
//   out: RV = the last statement's value. FLOW != 0: a BREAK / CONTINUE /
//        RETURN stopped the suite where it stood — the lexer is somewhere
//        inside the body, and whoever takes the FLOW puts it right (a loop
//        goes back to its snapshot, a call drops the source).
// Statement context, no frame: W0..W3 / B0..B7 are clobbered.
// -----------------------------------------------------------------------------
parser_suite:
    lda LEX_TOKEN_KIND
    cmp #TK_INDENT
    beq _psu_block
_psu_inline:
    jsr parser_stmt
    lda FLOW
    bne _psu_rts
    lda LEX_TOKEN_KIND
    cmp #TK_SEMICOLON
    bne _psu_rts
    jsr lexer_next                  // `;`
    jsr at_stmt_end
    bcc _psu_inline                 // another statement on the line
_psu_rts:
    rts

_psu_block:
    jsr lexer_next                  // consume INDENT
_psu_loop:
    lda LEX_TOKEN_KIND
    beq _psu_rts                    // EOF: no DEDENT to take
    cmp #TK_DEDENT
    beq _psu_end
    cmp #TK_NEWLINE
    beq _psu_eat                    // a blank line
    cmp #TK_SEMICOLON
    beq _psu_eat
    jsr parser_stmt
    lda FLOW
    beq _psu_loop
    rts
_psu_eat:
    jsr lexer_next
    jmp _psu_loop
_psu_end:
    jmp lexer_next                  // consume DEDENT

// -----------------------------------------------------------------------------
// skip_suite — advance the lexer past a suite without evaluating it: the
// untaken arms of `if`/`elif`/`else`, a loop's body when it ends.
//
// A block (the current token is its INDENT) is skipped as text by the lexer,
// up to and including its closing DEDENT. An inline body is skipped token by
// token up to (not including) the statement-ending NEWLINE / EOF — where a
// normal parser_stmt run on it would leave the lexer.
// Leaf: W0-W3 and B0-B7 are not touched. Clobbers A, X, Y. Keeps RV.
// -----------------------------------------------------------------------------
skip_suite:
    lda LEX_TOKEN_KIND
    cmp #TK_INDENT
    bne _ssu_inline
    jmp lexer_skip_block
_ssu_next:
    jsr lexer_next
    lda LEX_TOKEN_KIND
_ssu_inline:
    cmp #TK_NEWLINE
    beq _ssu_done
    cmp #TK_EOF
    bne _ssu_next
_ssu_done:
    rts

// _colon — the `:` that ends a compound statement's header (else ERR_SYNTAX)
// and the NEWLINE before a block. Keeps RV and the W/B file.
_colon:
    lda #TK_COLON
    jsr lexer_advance
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    bne !+
    jmp lexer_next
!:
    rts

// _loop_flow — what a loop's body left in FLOW; a BREAK or CONTINUE is taken
// (FLOW = 0), a RETURN stays for the call.
//   out: Z = 1: next iteration (nothing, or CONTINUE)
//        N = 1: RETURN — leave the loop with FLOW and RV as they are
//        else:  BREAK
_loop_flow:
    .errorif FLOW_RETURN != $80 || (FLOW_CONTINUE & FLOW_BREAK) != 0, "_loop_flow: RETURN is bit 7, CONTINUE has no bit of BREAK"
    lda FLOW
    bmi !+
    ldx #0
    stx FLOW
    and #FLOW_BREAK
!:
    rts

// -----------------------------------------------------------------------------
// stmt_if — `if cond: body [elif cond: body]* [else: body]`.
// B7 = "an arm has run" while the conditions are parsed (expr_sub_value and
// skip_expr_a keep it; a suite does not, and need not: the flag is set after
// the one suite that runs). Statement context, no frame.
//
// Once an arm has run, a later arm's condition is only SKIPPED: an expression
// evaluates as it parses (calls, operators), so running it would execute side
// effects and raise errors of an arm that is not selected.
//
// A condition (here and in `while`) is parsed at LBP_ASSIGN: `=` does not
// bind, so `IF A = 1:` is ERR_SYNTAX at the `:` check, not an assignment.
// -----------------------------------------------------------------------------
stmt_if:
    lda #0
    sta B7
_sif_arm:
    jsr lexer_next                  // consume `if` / `elif`
    lda B7
    beq !+
    lda #LBP_ASSIGN
    jsr skip_expr_a
    jsr _colon
    jmp _sif_skip
!:
    lda #LBP_ASSIGN
    jsr expr_sub_value              // RV = the condition
    jsr _colon
    jsr rv_to_w0
    jsr val_truthy
    beq _sif_skip
    jsr parser_suite
    lda FLOW
    bne _sif_rts                    // BREAK / CONTINUE / RETURN: stop here
    lda #1
    sta B7
    bne _sif_more                   // always
_sif_skip:
    jsr skip_suite
_sif_more:
    // ELIF / ELSE follow the suite, after the NEWLINE of an inline one.
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    bne !+
    jsr lexer_next
    jmp _sif_more
!:
    cmp #TK_ELIF
    beq _sif_arm
    cmp #TK_ELSE
    bne _sif_none
    jsr lexer_next                  // consume `else`
    jsr _colon
    lda B7
    bne _sif_skip_else
    jsr parser_suite
    lda FLOW
    bne _sif_rts
    beq _sif_none                   // always
_sif_skip_else:
    jsr skip_suite
_sif_none:
    jmp rv_none                     // `if` is a statement: no value
_sif_rts:
    rts

// -----------------------------------------------------------------------------
// stmt_while — `while cond: body`. The condition's place is a lexer snapshot
// on FS; every iteration goes back to it, so condition and body are lexed
// again each time. Statement context, no frame — and no frame per iteration.
// -----------------------------------------------------------------------------
stmt_while:
    jsr lexer_next                  // consume `while`
    jsr lexer_save                  // the condition's place, until the loop ends
_swh_loop:
    lda #LBP_ASSIGN
    jsr expr_value                  // RV = the condition
    jsr _colon
    jsr rv_to_w0
    jsr val_truthy
    beq _swh_end
    jsr parser_suite
    jsr _loop_flow
    beq _swh_again
    bmi _swh_return
    // BREAK: back to the condition, which is skipped like the body after it.
    jsr lexer_reload
    lda #LBP_ASSIGN
    jsr skip_expr_a
    jsr _colon
_swh_end:
    jsr lexer_drop
    jsr skip_suite
    jmp rv_none
_swh_again:
    jsr lexer_reload
    jmp _swh_loop
_swh_return:
    jmp lexer_drop                  // RV = the value, FLOW stays

// -----------------------------------------------------------------------------
// stmt_for — two loops:
//   `for TARGET in EXPR: body`                       over a container
//   `for TARGET = START to END [step STEP]: body`    counting (_sft, below)
//
// EXPR is a LIST / TUPLE / DICT / STR:
// a list or tuple gives its elements, a dict its (key, value) entries — so
// `for k, v in d` unpacks —, a string its characters as 1-char strings.
// TARGET is anything `assign` takes: a name, `o.a`, `c[i]`, or a tuple of
// those, with or without parentheses.
//
// RS: [.., target, container] for the whole loop. B5:B7 = the 16-bit index;
// it waits on the HW stack while the target is bound and the body runs. The length is read again on
// every iteration (the body, or another task, may change the container).
// The snapshot on FS is the body's place. Statement context, no frame.
// -----------------------------------------------------------------------------
stmt_for:
    jsr lexer_next                  // consume `for`
    jsr parse_for_target            // RV = the target(s), lazy
    jsr rs_push_rv                  // RS: [target]
    lda LEX_TOKEN_KIND
    cmp #TK_ASSIGN
    bne !+
    jmp _sft                        // `for T = A to B`
!:
    lda #TK_IN
    jsr lexer_advance               // consume `in`
    jsr expr_value_0                // RV = the container
    jsr rs_push_rv                  // RS: [target, container]
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_DICT
    beq !+
    jsr _is_seq_type                // STR / LIST / TUPLE
    beq !+
    jmp panic_type                  // nothing else can be iterated
!:
    jsr _colon
    jsr lexer_save                  // the body's place

    lda #0
    sta B5
    sta B7
_sfor_loop:
    jsr rs_peek_w0                  // W0 = the container
    jsr deref_W0_to_W2              // W2 = payload, A:X = O_LEN
    cpx B7
    bcc _sfor_end                   // hi(len) < hi(index)
    bne !+
    cmp B5
    bcc _sfor_end
    beq _sfor_end                   // len <= index: done
!:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    bne _sfor_elem
    // A string: the byte at the index as a fresh 1-char string (read before
    // the allocation, so no pointer has to survive it).
    clc
    lda W2
    adc B5
    sta W2
    lda W2+1
    adc B7
    sta W2+1
    ldy #0
    lda (W2),y
    sta B0
    jsr str_alloc_1_b0              // RV = the 1-char STR
    jmp _sfor_bind
_sfor_elem:
    lda B5
    ldx B7
    jsr array_at_w                  // A:X = the element (index checked above)
    jsr _rv_set_ax
_sfor_bind:
    lda B5
    pha
    lda B7
    pha                             // the index: off the W/B file from here
    jsr rs_over                     // RS: [target, container, target]
    jsr rs_push_rv
    jsr assign_x                    // consumes 2; a bound name costs no frame
    jsr lexer_reload                // back to the body
    jsr parser_suite
    pla
    sta B7
    pla
    sta B5
    jsr _loop_flow
    bne _sfor_stop
    inc B5
    bne _sfor_loop
    inc B7
    jmp _sfor_loop
_sfor_stop:
    bmi _sfor_return
_sfor_end:
    // Exhausted, or BREAK: from the body's start, skip it.
    jsr lexer_restore
    jsr skip_suite
    jsr rs_drop2
    jmp rv_none
_sfor_return:
    jsr lexer_drop
    jmp rs_drop2                    // RV = the value, FLOW stays

// -----------------------------------------------------------------------------
// `for TARGET = START to END [step STEP]: body` — the counting loop.
//
//   TARGET = START
//   while TARGET has not passed END (which is itself in):   up for a STEP
//       body                                                >= 0, down for a
//       TARGET = TARGET + STEP                              negative one
//
// The target is the counter: it is read back after the body, so a body that
// assigns to it moves the loop, and after the loop it holds the first value
// past END. START, END and STEP are INTs (BOOL counts as 1 / 0), each
// evaluated once, in that order — START is assigned before END is parsed.
// STEP 0 does not move by itself. The sum wraps at 32 bits like any other.
// TARGET is one target (a name, `o.a`, `c[i]`); a tuple is ERR_TYPE in the
// first assignment.
//
// RS: [target, end, step] for the whole loop; nothing waits on the HW stack.
// Statement context, no frame.
// -----------------------------------------------------------------------------
_sft:
    jsr lexer_next                  // consume `=`
    jsr _sft_int                    // RV = START
    jsr rs_dup                      // RS: [target, target]
    jsr rs_push_rv
    jsr assign_x                    // RS: [target]
    lda #TK_TO
    jsr lexer_advance
    jsr _sft_int                    // RV = END
    jsr rs_push_rv                  // RS: [target, end]
    lda LEX_TOKEN_KIND
    cmp #TK_STEP
    beq _sft_step
    lda #<INT_1
    ldx #>INT_1
    jsr _rv_set_ax
    bne _sft_have                   // always: a static's high byte
_sft_step:
    jsr lexer_next
    jsr _sft_int                    // RV = STEP
_sft_have:
    jsr rs_push_rv                  // RS: [target, end, step]
    jsr _colon
    jsr lexer_save                  // the body's place
    jsr _sft_cur                    // RV = the target's value: START

// RV = the target's value. Past END, in the direction of STEP?
_sft_test:
    jsr rs_push_rv
_sft_test_rs:                       // ... or that value on RS top
    jsr _sft_pick4                  // RS: [target, end, step, value, end]
    jsr val_cmp                     // A = $FF / 0 / 1: value < / == / > END
    tax
    beq _sft_body                   // END itself is in
    jsr rs_peek_w0                  // the step: an inline INT, its sign in the
    ldy #H_SIZE + 1                 // top byte (a BOOL static has a 0 there)
    txa
    eor (W0),y
    bpl _sft_out                    // above END going up / below going down
                                    // (N = 0: taken as a BREAK — the end)
_sft_body:
    jsr lexer_reload                // back to the body
    jsr parser_suite
    jsr _loop_flow
    bne _sft_out                    // BREAK, or RETURN (N = 1)

    // TARGET = TARGET + STEP. A name bound in the current scope — the usual
    // counter — is read from its entry and the sum goes back into the same
    // entry: one search, no frame. The sum allocates, so the scope's block
    // is looked up again after it; the entry's index stays what it was.
    ldy #4
    jsr rs_peek_at_w0               // W0 = the target
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_NAME
    bne _sft_any
    jsr name_find                   // RV = its entry, W1 = the scope's block
    beq _sft_any                    // not bound here: eval says what it is
    lda RV
    pha
    lda RV+1
    pha
    jsr dict_pair_val               // RV = the counter now: the body may have
    jsr rs_push_rv                  //   assigned it
    jsr rs_over                     // RS: [target, end, step, value, step]
    jsr int_add                     // RV = the next value (ERR_TYPE unless INT)
    jsr rs_push_rv
    jsr rs_dup                      // RS: [target, end, step, next, next]
    pla
    sta RV+1
    pla
    sta RV
    ldy #H_PTR
    lda (CURRENT_SCOPE),y
    sta W1
    iny
    lda (CURRENT_SCOPE),y
    sta W1+1
    jsr pair_put_rs                 // the entry's value = next
    jmp _sft_test_rs

    // Any other target (`o.a`, `c[i]`, a name of an outer scope): eval reads
    // it, assign_x writes it.
_sft_any:
    jsr _sft_cur                    // RV = the target's value
    jsr rs_push_rv
    jsr rs_over                     // RS: [target, end, step, value, step]
    jsr int_add
    jsr rs_push_rv
    ldy #6
    jsr rs_peek_at_w0
    jsr rs_push_w0
    jsr rs_over                     // RS: [target, end, step, next, target, next]
    jsr assign_x                    // RS: [target, end, step, next]
    jmp _sft_test_rs

// The loop is over; the flags are _loop_flow's. The IN loop's exits do the
// rest once the step is off RS.
_sft_out:
    php
    jsr _rs_inc_rsp                 // RS: [target, end]
    plp
    jmp _sfor_stop

// _sft_int — one expression of the header: RV = its value, an INT (or BOOL).
_sft_int:
    jsr expr_value_0
    jsr rv_to_w0
    jmp int_load_a                  // the type check; keeps RV

// _sft_cur — RV = the value of the target, RS[2].
// _sft_pick4 — push RS[2]. W0 = it.
_sft_cur:
    jsr _sft_pick4
    jmp eval
_sft_pick4:
    ldy #4
    jsr rs_peek_at_w0
    jmp rs_push_w0

// -----------------------------------------------------------------------------
// parse_for_target — a `for` loop's target: comma-separated assignable
// expressions, each parsed at LBP_CMP so that `in` ends it (`in` binds at
// LBP_CMP as the membership operator) and left lazy.
//   out: RV = the target (TYPE_NAME / TYPE_REF / TYPE_SUB), or a tuple of
//        them for more than one.
// No frame; B7 counts (expr_sub keeps it).
// -----------------------------------------------------------------------------
parse_for_target:
    lda #0
    sta B7
_pft_loop:
    lda #LBP_CMP
    jsr expr_sub                    // RV = one target, lazy
    jsr _item_push
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne !+
    jsr lexer_next
    jmp _pft_loop
!:
    lda B7
    cmp #1
    bne !+
    jmp rs_pop_rv                   // a single target
!:
    jmp _tuple_lazy                 // RV = the tuple of the B7 targets

// -----------------------------------------------------------------------------
// stmt_cls — `cls`: clear the screen, home the cursor.
// -----------------------------------------------------------------------------
stmt_cls:
    jsr lexer_next                  // consume `cls`
    jsr screen_clear
    jmp rv_none

// -----------------------------------------------------------------------------
// stmt_import — `import expr`: the library file named by expr (a STR) is
// loaded into the system dict SYS (KROOT_SYS) under that name, unless SYS
// already holds it. Every scope sees SYS (scope_find), so `IMPORT "EDIT"` then
// `EDIT(...)` works in any task, and all tasks share one copy. One
// statement, so check + load + store are atomic against task switches.
// -----------------------------------------------------------------------------
stmt_import:
    jsr lexer_next                  // consume `import`
    jsr expr_value_0                // RV = name
    jsr rs_push_rv                  // RS: [name]
    // fall through: import_rs returns NONE

// -----------------------------------------------------------------------------
// import_rs — IMPORT's body, shared with the boot path (shell_main): load the
// library named by the TYPE_STR on RS into SYS unless it is there already.
// import_force_rs — load it even then (shell_run: a shell that will not run).
//   in:  1 handle on RS = name (consumed).  out: RV = NONE. May GC.
// V4' wrapper.
// -----------------------------------------------------------------------------
import_rs:
    lda #0
_ir_in:
    preamble_args(1, 0)             // RS: [name] (rooted across sys_dict)
    sta B7                          // != 0: load whatever SYS holds
    jsr sys_dict                    // W0 = SYS
    rs_pop(RV)                      // RV = name
    rs_push(W0)                     // RS: [SYS]
    jsr rs_push_rv                  // RS: [SYS, name]
    rs_push(W0)
    jsr rs_push_rv                  // RS: [SYS, name, SYS, name]
    jsr dict_get                    // consumes 2; RV = value or MISSING
    lda B7
    bne _ir_load
    lda RV
    cmp #<MISSING
    bne _ir_done
    lda RV+1
    cmp #>MISSING
    bne _ir_done                    // already imported
_ir_load:
    rs_peek(W0)                     // W0 = name
    jsr load_w0                     // RV = the library (may GC; all rooted)
    jsr rs_push_rv                  // RS: [SYS, name, lib]
    jsr dict_set                    // consumes 3
_ir_done:
    jmp postamble_return_none
import_force_rs:
    lda #1
    bne _ir_in                      // (always)

// -----------------------------------------------------------------------------
// stmt_print — `print [expr [, expr]*]`. Evaluates each comma-separated
// argument left-to-right, prints them with a single space between, then
// emits a trailing newline. `print 1, 2` → "1 2", not the tuple's repr: the
// arguments are parsed at LBP_COMMA, so the comma LED does not bind.
// BASIC-style trailing comma: `PRINT X,` suppresses the newline (and the
// separator space).
// -----------------------------------------------------------------------------
stmt_print:
    jsr lexer_next                  // consume `print`
_sp_loop:
    jsr at_stmt_end
    bcs _sp_nl
    jsr expr_value_comma            // RV = the value
    jsr rs_push_rv
    jsr print_value                 // consumes 1
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _sp_nl
    jsr lexer_next                  // consume `,`
    jsr at_stmt_end
    bcs _sp_done                    // a trailing comma: no newline
    lda #$20                        // PETSCII space
    jsr screen_put_char
    jmp _sp_loop
_sp_nl:
    lda #$0D
    jsr screen_put_char             // newline
_sp_done:
    jmp rv_none

// -----------------------------------------------------------------------------
// The expression parser: Pratt's expression(rbp) — the NUD of the current
// token, then LEDs while the next token binds tighter than the rbp.
//
// Two ways in:
//
//   expr_a       the parser itself, with no frame (A = rbp). It — and every
//                NUD and LED it dispatches — works in the register file of
//                whoever called it: W0..W3 and B0..B7 are scratch, RS comes
//                back as it was. expr_value* are expr_a with the result
//                forced.
//   expr_sub     expr_a for a caller that keeps B7 (A = rbp): B7 waits on
//                the HW stack meanwhile. stmt_if, led_comma and the call
//                paths keep a flag / a counter there, led_lbrack its rbp.
//
// The NUD / LED contract ("expression context"): entered with B7 = the rbp of
// the expression being parsed; W0..W3 and B0..B6 are free but survive no
// nested expression (B7 does, through expr_sub); a NUD leaves RS as it found
// it, a LED consumes the left operand on RS top; the result is in RV. On
// return even B7 may be gone — expr_a keeps the rbp on the HW stack.
// A handler may still build a frame of its own (led_lparen does).
// -----------------------------------------------------------------------------
// expr_value / expr_sub_value — one expression, forced to a value.
//   in:  A = rbp (the fixed entries use LBP_COMMA / 0).
//   out: RV = the value (a lazy NAME / REF / SUB is evaluated).
// The rbp goes out with LBP_FORCE set, so a name or a subscript that ends the
// expression comes back as its value and eval_rv has nothing left to do.
// expr_value* run the parser in the CALLER's register file — W0..W3 and
// B0..B7 are all clobbered: for a caller that keeps nothing there.
// expr_sub_value keeps B7 (see expr_sub).
expr_value_comma:
    lda #LBP_COMMA
    .byte $2C
expr_value_0:
    lda #0
expr_value:
    ora #LBP_FORCE
// expr_a — one expression: the NUD of the current token, then LEDs while
// the next token binds tighter than the rbp.
//   in:  A = rbp; bit LBP_FORCE: the result is forced to a value (eval_rv).
//   out: RV = the result. W0..W3 / B0..B7 are clobbered.
// The rbp waits on the HW stack and is put back in B7 before every handler.
// Expression nesting is HW-stack nesting, so the depth is checked here: no
// frame (and no FS guard) is involved any more.
expr_a:
    .errorif LBP_FORCE != 1, "expr_a: LBP_FORCE is shifted out as bit 0"
    pha
    sta B7
    tsx
    cpx #HW_STACK_MIN
    bcc _expr_deep

    // --- NUD phase ---
    ldx LEX_TOKEN_KIND
    cpx #TK_NONE_KW + 1
    bcs _expr_nonud               // a keyword that starts no expression
    lda nud_lo,x
    sta _expr_nud_jsr+1
    lda nud_hi,x
    sta _expr_nud_jsr+2
_expr_nud_jsr:
    jsr $0000                     // → NUD; returns RV = value
    // Note: NUD is responsible for advancing the lexer past its trigger
    // token. After return, LEX_TOKEN_* points at the *next* token.

_expr_loop:
    // --- LED loop: while lbp[current] > rbp, dispatch LED. ---
    pla
    pha
    sta B7
    jsr _lbp_cur                  // X = token kind, A = its lbp
    cmp B7
    bcc _expr_done                // lbp < rbp → done
    beq _expr_done                // lbp == rbp → done (left-assoc; LED uses rbp=lbp)

    // Push current LHS (RV) on RS so the LED can consume it.
    rs_push(RV)
    lda led_lo,x
    sta _expr_led_jsr+1
    lda led_hi,x
    sta _expr_led_jsr+2
_expr_led_jsr:
    jsr $0000                     // → LED; consumes RS top, returns RV
    jmp _expr_loop

_expr_done:
    pla
    lsr                           // C = LBP_FORCE
    bcc _expr_rts
    jmp eval_rv                   // RV = value
_expr_deep:
    jmp panic_stack
_expr_nonud:
    jmp panic_syntax

// expr_sub* — expr_a for a caller that keeps something in B7 (a counter, a
// flag, the rbp it still needs): B7 comes back as it was.
expr_sub_value_comma:
    lda #LBP_COMMA
expr_sub_value:
    ora #LBP_FORCE
expr_sub:
    tax
    lda B7
    pha
    txa
    jsr expr_a
    pla
    sta B7
_expr_rts:
    rts

// _lbp_cur — left binding power of the current token.
//   out: X = LEX_TOKEN_KIND, A = lbp (flags are NOT set from A).
//   clobbers: Y.
// `<` `>` `<<` `>>` are marked LBP_DICT in lbp_table: directly inside a dict
// literal (bracket depth lex_pdepth == the literal's own, lex_dict_lvl - 1)
// they bind nothing, so `>` ends a value instead of comparing. Anywhere
// deeper — `(1<2)`, `F(A>B)`, `[X>>1]`, a function body — they are the usual
// operators. Both bytes are lexer state: saved by lexer_save, reset by
// lexer_init, so neither a call nor an error can leave them stale.
_lbp_cur:
    ldx LEX_TOKEN_KIND
    lda lbp_table,x
    bpl !+
    and #$FF - LBP_DICT
    ldy lex_dict_lvl
    dey
    cpy lex_pdepth
    bne !+
    lda #LBP_TERM
!:
    rts

// _want_lazy — after an operand that can be an assignment target (a name,
// `o.a`, `c[i]`): must it stay a lazy object, or is it only read?
//   in:  B7 = the rbp of the expression the operand is in; the lexer is past
//        the operand.
//   out: C = 1 lazy, C = 0 a value will do. X = LEX_TOKEN_KIND.
//
//   `=` `+=` ...            lazy: the target of the assignment.
//   a LED takes it (lbp > rbp):
//       `,`                 lazy: an item of a tuple that may be a target
//                           (`A, B = 1, 2`); eval forces a value tuple later.
//       any other LED       a value: every other LED forces its left operand
//                           first thing anyway.
//   the expression ends:    a value if the caller forces the result (rbp bit
//                           LBP_FORCE), lazy if not (an item of `(A, B)`).
_want_lazy:
    .errorif TK_AUGASS_BASE != TK_ASSIGN + 1, "_want_lazy: `=` and the augmented assignments must be one token range"
    ldx LEX_TOKEN_KIND
    cpx #TK_ASSIGN
    bcc !+
    cpx #TK_AUGASS_LAST + 1
    bcc _wl_lazy                 // an assignment target
!:
    jsr _lbp_cur                 // A = lbp, X = kind
    cmp B7
    bcc _wl_ends
    beq _wl_ends
    cpx #TK_COMMA
    beq _wl_lazy
    clc
    rts
_wl_ends:
    lda B7
    eor #LBP_FORCE
    lsr                          // C = 1: not forced
    rts
_wl_lazy:
    sec
    rts

// -----------------------------------------------------------------------------
// skip_expr_a — consume the tokens of one expression at the given rbp without
// evaluating any of them: the RHS of a short-circuited `and` / `or`, the
// condition of an `elif` after the arm that ran, a `while` condition on BREAK.
//
//   in:  A = rbp (the same convention as expr_a).
//   out: the lexer is past the expression. RV is unchanged.
//   clobbers: A, X, Y, B5, B6 — B7 and the rest of the W/B file are kept.
// No frame; nothing allocates. A dict literal nests on the HW stack.
//
// A state machine with bracket depth:
//   - NUD phase: consume any prefix unaries (+ - not ~), then the base value
//     (an atom, an open bracket → balanced skip, or `<` → dict literal).
//   - LED phase: while lbp[current] > rbp at depth 0, consume the operator
//     and go back to the NUD phase. `(` and `[` as LEDs (call / subscript)
//     are skipped balanced; `.` takes the following name.
//
// Nothing is skipped below LBP_ASSIGN (a condition, an operand), so an
// assignment never has to be: `=` ends the skip like any terminator.
// -----------------------------------------------------------------------------
skip_expr_a:
    sta B6                            // B6 = the rbp
    lda #0
    sta B5                            // B5 = bracket depth

    // ----- NUD phase: prefix unaries -----
_skipe_prefix:
    ldx LEX_TOKEN_KIND
    cpx #TK_PLUS
    beq _skipe_eat_prefix
    cpx #TK_MINUS
    beq _skipe_eat_prefix
    cpx #TK_NOT
    beq _skipe_eat_prefix
    cpx #TK_TILDE
    bne _skipe_atom
_skipe_eat_prefix:
    jsr lexer_next
    jmp _skipe_prefix

    // ----- NUD phase: base value -----
_skipe_atom:
    cpx #TK_LT
    beq _skipe_dict                   // `<` where a value starts: dict literal
    cpx #TK_LPAREN
    beq _skipe_open
    cpx #TK_LBRACK
    beq _skipe_open
    // Plain atom: NAME, INT, FLOAT, STR, TRUE, FALSE, NONE, ...
    jsr lexer_next
    jmp _skipe_after

_skipe_open:
    inc B5
    jsr lexer_next
    // fall into _skipe_inside

    // ----- balanced skip while depth > 0 -----
_skipe_inside:
    .errorif TK_RPAREN != TK_LPAREN + 1 || TK_LBRACK != TK_LPAREN + 2 || TK_RBRACK != TK_LPAREN + 3, "skip_expr_a: ( ) [ ] are four consecutive kinds, open = even"
    lda LEX_TOKEN_KIND
    beq _skipe_done                   // EOF: malformed — bail
    sec
    sbc #TK_LPAREN
    cmp #4
    bcs _skipe_eat                    // no bracket
    lsr                               // C = 1: a closing one
    bcs !+
    inc B5
    bne _skipe_eat                    // always
!:
    dec B5
    jsr lexer_next
    lda B5
    bne _skipe_inside
    beq _skipe_after                  // depth back to 0: the LED phase
_skipe_eat:
    jsr lexer_next
    jmp _skipe_inside

    // ----- LED phase: terminator check + dispatch -----
_skipe_after:
    jsr _lbp_cur                      // X = token kind, A = its lbp
    cmp B6
    bcc _skipe_done
    beq _skipe_done
    cpx #TK_LPAREN
    beq _skipe_open                   // call: balanced ( ... )
    cpx #TK_LBRACK
    beq _skipe_open                   // subscript / slice: balanced [ ... ]
    cpx #TK_DOT
    beq _skipe_dot
    cpx #TK_NOT
    bne !+
    jsr lexer_next                    // `not in`: two tokens, one operator
!:
    // Ordinary infix: consume the operator, then the next operand.
    jsr lexer_next
    jmp _skipe_prefix

_skipe_dot:
    jsr lexer_next                    // consume `.`
    jsr lexer_next                    // and the attribute's name
    jmp _skipe_after

_skipe_done:
    rts

    // ----- dict literal: `<` [key `:` value {`,` key `:` value}] `>` -----
    // Mirrors nud_dict_lt: keys and values are skipped as expressions (rbp
    // LBP_COMMA) with the literal's level set, so its own `>` ends a value
    // while a comparison inside brackets does not. The outer level and our
    // rbp wait on the HW stack.
_skipe_dict:
    lda B6
    pha
    lda lex_dict_lvl
    pha
    ldx lex_pdepth
    inx
    stx lex_dict_lvl
    jsr lexer_next                    // consume `<`
_skipe_dict_loop:
    jsr _skip_layout
    jsr _dict_split_rshift
    lda LEX_TOKEN_KIND
    beq _skipe_dict_end               // EOF: malformed — bail
    cmp #TK_GT
    beq _skipe_dict_close
    cmp #TK_COLON
    beq _skipe_dict_sep
    cmp #TK_COMMA
    beq _skipe_dict_sep
    lda #LBP_COMMA
    jsr skip_expr_a                   // a key or a value (eats >= 1 token)
    jmp _skipe_dict_loop
_skipe_dict_sep:
    jsr lexer_next
    jmp _skipe_dict_loop
_skipe_dict_close:
    jsr lexer_next                    // consume `>`
_skipe_dict_end:
    pla
    sta lex_dict_lvl
    pla
    sta B6
    lda #0
    sta B5
    jmp _skipe_after

// -----------------------------------------------------------------------------
// _skip_layout — consume any TK_NEWLINE / TK_INDENT / TK_DEDENT tokens at the
// current position. Used inside literal bodies (`[...]`, `{...}`, `(...)`) so
// they may span multiple physical lines. The lexer doesn't track bracket
// depth itself, so we make layout transparent at known boundaries (after the
// open, before the close, around `,` and `:`).
//
// Leaf helper — does not preserve W/B (calls only V4'-wrapped lexer_next,
// which does its own save/restore). Uses A as scratch.
// -----------------------------------------------------------------------------
_skip_layout:
    .errorif TK_EOF != 0 || TK_DEDENT != TK_INT - 1, "_skip_layout: EOF is 0, the layout tokens lie below TK_INT"
    lda LEX_TOKEN_KIND
    beq !+                           // EOF stays
    cmp #TK_INT
    bcs !+
    jsr lexer_next
    jmp _skip_layout
!:
    rts

// -----------------------------------------------------------------------------
// cast_common_number_type — promote two RS-top numeric handles to a common
// type for arithmetic. Accepts INT, BOOL (an integer: 1 / 0) or FLOAT; any
// other operand is ERR_TYPE — an operator that takes other types (`+` `*`
// `%`) dispatches around this BEFORE calling here.
//
//   in:  RS [a, b] — top is b.
//   out: RS [a', b'] — both integers (INT / BOOL), or both FLOAT; the one
//        that was converted is a new handle.
//
// No frame; clobbers W0, W1 (int_to_float is V4' and keeps the rest).
// The comparisons do not come here: val_cmp compares numbers of different
// types itself, without making an object.
// -----------------------------------------------------------------------------
cast_common_number_type:
    jsr rs_peek2_w0_w1
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    bne !+
    cmp (W1),y
    beq _ccnt_done                // two INTs, the usual pair: nothing to do
!:
    lda (W1),y
    jsr is_num_type
    bne _ccnt_type_error
    lda (W0),y
    jsr is_num_type
    bne _ccnt_type_error
    cmp #TYPE_FLOAT
    beq _ccnt_a_float
    lda (W1),y
    cmp #TYPE_FLOAT
    bne _ccnt_done                // two integers — no cast
    // a is an integer, b a FLOAT → promote a.
    rs_pop(W1)                    // pop b → W1; RS: [a]
    jsr int_to_float              // consumes a; RV = a as a FLOAT
    jsr rs_push_rv                // RS: [a_float]
    jmp rs_push_w1                // RS: [a_float, b]
_ccnt_a_float:
    lda (W1),y
    cmp #TYPE_FLOAT
    beq _ccnt_done                // two FLOATs — no cast
    jsr int_to_float              // b is on top: consumed; RV = b as a FLOAT
    jmp rs_push_rv                // RS: [a, b_float]
_ccnt_done:
    rts
_ccnt_type_error:
    jmp panic_type

// -----------------------------------------------------------------------------
// infix_eval — shared prologue for every binary LED. Reads the current
// token's LBP from the lbp_table (so we don't hardcode `lda #LBP_PLUS` in
// each LED), advances past the operator, parses+evaluates the RHS, and
// leaves both operands on RS in [LHS, RHS] order.
//
//   in:   RS top = LHS (already pushed by caller). LEX_* at the operator.
//   out:  RS top = RHS, slot 1 = LHS — both values. RV = the RHS.
//
// Expression context (see expr_a): no frame; W0..W3 / B0..B6 do not
// survive the RHS, and neither does B7. The RHS is parsed by expr_a directly,
// so an operator chain of any length builds no frame of its own.
//
// infixr_eval — the right-associative variant (`**`): the RHS at LBP - 1.
// -----------------------------------------------------------------------------
infixr_eval:
    jsr _infix_lhs
    sec
    sbc #1                            // odd: LBP_FORCE is in it
    bne _infix_rhs                    // always (no lbp is 1)
infix_eval:
    jsr _infix_lhs
_infix_rhs:
    pha
    jsr lexer_next                    // consume the operator token
    pla
    jsr expr_value                    // RV = RHS value
    jmp rs_push_rv                    // RS: [..., LHS_v, RHS_v]

// Force LHS (lazy NAME/REF/SUB → value; eval is idempotent on values) and
// return A = the operator's lbp.
_infix_lhs:
    jsr eval                          // consumes RS top (lazy LHS), RV = value
    rs_push(RV)                       // RS: [..., LHS_v]
    jmp _lbp_cur                      // X = token kind, A = its lbp

// -----------------------------------------------------------------------------
// The operator LEDs. Each runs in expression context and ends in the op
// routine, which consumes both operands from RS and returns RV.
//
// led_binop  — integer-only operators (`& | ^ << >>`).
// led_arith  — type-promoting: after infix_eval both operands are cast to a
//              common numeric type (INT or FLOAT), then `int_op` or
//              `float_op` runs. led_arith_r is the right-associative `**`.
// -----------------------------------------------------------------------------
.macro led_binop(op_routine) {
    jsr infix_eval                    // RS: [LHS, RHS]
    jmp op_routine                    // consumes both, RV = result
}

.macro led_arith(int_op, float_op) {
    jsr infix_eval
    jsr _arith_cast                   // Z = 1: both FLOAT now
    beq !float+
    jmp int_op
!float:
    jmp float_op
}

.macro led_arith_r(int_op, float_op) {
    jsr infixr_eval
    jsr _arith_cast
    beq !float+
    jmp int_op
!float:
    jmp float_op
}

// _arith_cast — RS [a, b] → the same two as one numeric type (ERR_TYPE if
// either is not a number). out: Z = 1 if they are FLOATs, Z = 0 for INTs.
_arith_cast:
    jsr cast_common_number_type
    jsr rs_peek_w0_type
    cmp #TYPE_FLOAT
    rts

// -----------------------------------------------------------------------------
// nud_int / nud_hex / nud_bin — the current TK_INT / TK_HEX / TK_BIN span
// (the latter two include the "0x" / "0b" prefix) as a TYPE_INT handle.
// No frame: the parse routines work in B0..B5 / W2 / W3 of the expression
// context. The lexer is advanced before returning.
// -----------------------------------------------------------------------------
nud_int:
    jsr _lex_span_w0
    jsr int_parse_dec             // RV = handle
    jmp lexer_next                // advance past the int token

nud_hex:
    jsr _lex_span_w0
    jsr int_parse_hex
    jmp lexer_next

nud_bin:
    jsr _lex_span_w0
    jsr int_parse_bin
    jmp lexer_next

// W0 = LEX_TOKEN_START; A = the token's length (literals don't span 256 bytes).
_lex_span_w0:
    lda LEX_TOKEN_START
    sta W0
    lda LEX_TOKEN_START+1
    sta W0+1
    sec
    lda LEX_TOKEN_END
    sbc LEX_TOKEN_START
    rts

// -----------------------------------------------------------------------------
// Binary arithmetic LEDs — each is one macro line. infix_eval reads the
// per-token LBP, parses+evaluates the RHS, and leaves [LHS, RHS] on RS.
// `/` and `//` both currently map to integer division; when TYPE_FLOAT
// participates, `/` will switch to float division.
// -----------------------------------------------------------------------------
// led_plus dispatches by operand types:
//   - If EITHER side is STR, the result is STR concatenation. The non-STR
//     side (if any) is auto-coerced via builtin_str — this is the "anything
//     + str → str(anything) ++ str" rule, deliberately Option B (BASIC-style)
//     to keep user code short on a 64K box. Symmetric: STR + INT, INT + STR,
//     STR + LIST, LIST + STR all work.
//   - LIST + LIST and TUPLE + TUPLE go straight to array_merge.
//   - Numeric operands (INT/BOOL/FLOAT, any combination) take the
//     cast-and-arith path.
//   - Anything else surfaces as ERR_TYPE via array_merge or
//     cast_common_number_type.
led_plus:
    jsr infix_eval                    // RS: [LHS, RHS]; RV = RHS
    ldy #H_TYPE
    lda (RV),y
    sta B1                            // B1 = RHS type tag
    rs_peek_at(W0, 1)                 // (inline: `+` is the hottest operator)
    ldy #H_TYPE
    lda (W0),y                        // A = LHS type tag

    // STR involved on either side?
    cmp #TYPE_STR
    beq _lp_lhs_str
    ldx B1
    cpx #TYPE_STR
    beq _lp_rhs_str_only

    // Neither side is STR. LIST/TUPLE go straight to merge.
    cmp #TYPE_LIST
    beq _lp_merge
    cmp #TYPE_TUPLE
    beq _lp_merge

    // Numeric.
    jsr _arith_cast
    beq _lp_float
    jmp int_add
_lp_float:
    jmp float_add

_lp_lhs_str:
    // LHS is STR. If RHS is too, byte-concat. Otherwise coerce RHS in place
    // via str(), then merge.
    lda B1
    cmp #TYPE_STR
    beq _lp_merge
    jsr _lp_coerce_rhs
    jmp _lp_merge
_lp_rhs_str_only:
    // RHS is STR but LHS isn't (we'd have taken _lp_lhs_str otherwise).
    jsr _lp_coerce_lhs
    // falls through into _lp_merge

_lp_merge:
    jmp array_merge


// _lp_coerce_rhs — RS [LHS, RHS_nonstr] → RS [LHS, str(RHS)].
// _lp_coerce_lhs — RS [LHS_nonstr, RHS] → RS [str(LHS), RHS].
//
// Both helpers leave RS net-shape unchanged (one slot replaced) and produce
// no return value of their own — caller falls through to array_merge.
//
// Leaf helpers: val_str (print.asm) takes the value on RS top and leaves it
// there; it runs in this expression's register file.
_lp_coerce_rhs:
    jsr val_str                       // RV = str(RHS)
    jsr _rs_inc_rsp                   // the old RHS off
    jmp rs_push_rv                    // RS: [LHS, str(RHS)]
_lp_coerce_lhs:
    jsr rs_over                       // RS: [LHS, RHS, LHS]
    jsr val_str                       // RV = str(LHS)
    jsr _rs_inc_rsp                   // RS: [LHS, RHS]
    jsr rs_pop_w1                     // W1 = RHS
    jsr _rs_inc_rsp                   // the old LHS off
    jsr rs_push_rv                    // RS: [str(LHS)]
    jmp rs_push_w1                    // RS: [str(LHS), RHS]

led_minus:
    led_arith(int_sub, float_sub)

// led_star dispatches by operand types. Numeric × numeric uses cast+arith.
// container × INT, INT × container both delegate to array_repeat (with a
// swap when the container is on the right). Container × container is
// rejected by array_repeat's n-type check.
led_star:
    jsr infix_eval                    // RS: [LHS, RHS]
    jsr rs_peek2_w0_w1
    ldy #H_TYPE
    lda (W0),y
    jsr _is_seq_type
    beq _ls_repeat                    // LHS is the container
    lda (W1),y
    jsr _is_seq_type
    beq _ls_swap_repeat               // RHS is: swap it to the deeper slot

    // Numeric path.
    jsr _arith_cast
    beq _ls_float
    jmp int_mul
_ls_float:
    jmp float_mul

_ls_swap_repeat:
    rs_pop(W1)                        // top: was b
    rs_pop(W0)                        // below: was a
    rs_push(W1)
    rs_push(W0)
_ls_repeat:
    jmp array_repeat

// Z = 1 if the type tag in A is STR / LIST / TUPLE. Keeps A, X, Y.
_is_seq_type:
    cmp #TYPE_STR
    beq !+
    cmp #TYPE_LIST
    beq !+
    cmp #TYPE_TUPLE
!:
    rts

led_slash:
    led_arith(int_div, float_div)
led_dslash:
    led_arith(int_div, float_floordiv)   // int floor-div / Python-style float //
led_percent:
    led_arith(int_mod, float_mod)        // float `%` is Python a - floor(a/b)*b
led_power:
    led_arith_r(int_pow, float_pow)      // right-assoc; FPWRT for float operands
led_amp:
    led_binop(int_bitwise_and)
led_pipe:
    led_binop(int_bitwise_or)
led_caret:
    led_binop(int_bitwise_xor)
led_lshift:
    led_binop(int_lshift)
led_rshift:
    led_binop(int_rshift)

// -----------------------------------------------------------------------------
// nud_minus / nud_plus — unary - and +. Parse operand at LBP_UNARY (binds
// tighter than * / so `-2*3` is `(-2)*3`). Unary `+` is the identity; we
// just return the operand value untouched.
// -----------------------------------------------------------------------------
nud_minus:
    jsr lexer_next
    lda #LBP_UNARY
    jsr expr_value                    // RV = the operand's value
    jsr rs_push_rv
    // Dispatch on operand type. INT/BOOL → int_negate; FLOAT → float_neg;
    // anything else panics ERR_TYPE. Either consumes the operand.
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_FLOAT
    beq _nm_float
    cmp #TYPE_INT
    beq _nm_int
    cmp #TYPE_BOOL
    beq _nm_int
    jmp panic_type
_nm_int:
    jmp int_negate
_nm_float:
    jmp float_neg

nud_plus:
    jsr lexer_next
    lda #LBP_UNARY
    jmp expr_value                    // the operand's value, as it is

// -----------------------------------------------------------------------------
// nud_lparen — `(...)` overload:
//   `()`          → empty tuple
//   `(expr)`      → grouping (just return expr, lazy if it is)
//   `(expr,)`     → 1-tuple
//   `(a, b, ...)` → tuple
//
// The items of a tuple are kept LAZY (NAME / REF / SUB) and the tuple is
// marked FLAG_LAZY, so it can serve as a value (eval forces it in place) or
// as a target pattern (assign walks it) — exactly like led_comma's.
// Expression context, no frame: `(A+B)*C` costs none. The items wait on RS,
// B7 counts them (expr_sub keeps it).
// -----------------------------------------------------------------------------
nud_lparen:
    jsr lexer_next                // consume '('
    jsr _skip_layout              // newlines OK after `(`
    lda #0
    sta B7                        // B7 = items on RS
    lda LEX_TOKEN_KIND
    cmp #TK_RPAREN
    beq _nlp_close                // `()`
    lda #LBP_COMMA                // the comma is ours, not led_comma's
    jsr expr_sub                  // RV = the first item (lazy ok)
    jsr _skip_layout              // newlines OK before `,` / `)`
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    beq _nlp_item
    lda #TK_RPAREN                // grouping: RV as it is
    jmp lexer_advance
_nlp_next:
    lda #LBP_COMMA
    jsr expr_sub
    jsr _skip_layout
_nlp_item:
    jsr _item_push
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _nlp_close
    jsr lexer_next                // consume ','
    jsr _skip_layout              // newlines OK after `,`
    lda LEX_TOKEN_KIND
    cmp #TK_RPAREN
    bne _nlp_next                 // (a trailing comma is allowed)
_nlp_close:
    lda #TK_RPAREN
    jsr lexer_advance
    jmp _tuple_lazy               // RV = the tuple of the B7 items

// _item_push — RV is one more item of a sequence being collected on RS:
// push it and count it in B7 (ERR_STACK at 256, or when RS runs out: this
// is where it grows by the item, so this is where it is guarded).
_item_push:
    jsr rs_push_rv
    inc B7
    bne !+
    jmp panic_stack
!:
    jmp rs_check                    // ERR_STACK when RS is nearly full

// -----------------------------------------------------------------------------
// nud_dict_lt — dict literal `<key: value, ...>`.  `<>` is an empty dict.
//
// We use angle brackets, NOT curly braces, because the C64 character ROM has
// no `{` `}` glyphs in either charset (PETSCII $7B and $7D map to graphic
// blocks). Source-level `{...}` is no longer accepted; `<...>` is THE dict
// syntax. Repr also emits `<...>`.
//
// Ambiguity with comparison `<` `>`: the parser dispatches based on
// position. In nud position (no left operand) `<` opens a dict literal; in
// led position `<` is the less-than comparison.
//
// To prevent `>` from being parsed as comparison while we're reading dict
// keys/values, expr_a gives `<` `>` `<<` `>>` no binding power while
// the bracket depth is the literal's own (_lbp_cur). A comparison or shift
// inside a value therefore needs brackets of some kind: `<a: (1<2)>`,
// `<a: f(1<2)>`, `<a: [x>>1]>`.
//
// Nested dicts: the lexer would otherwise greedily coalesce `>>` into
// TK_RSHIFT and `<<` into TK_LSHIFT. At each point in nud_dict_lt where we
// expect a `>`, we call _dict_split_rshift to split the paired token in
// place: replace TK_RSHIFT with TK_GT and back LEX_PTR up by 1 so the
// leftover char re-lexes on the next advance.
// -----------------------------------------------------------------------------
// _dict_split_rshift — if current token is TK_RSHIFT (`>>`), shrink it to a
// single TK_GT. (`>=` is left alone: `<k: a>=b>` is a comparison, so a
// literal directly followed by `==` needs a space: `<1:2> == d`.) LEX_PTR is reset to point at the second `>` so the next
// lexer_next picks it up. Preserves all registers; never panics.
_dict_split_rshift:
    lda LEX_TOKEN_KIND
    cmp #TK_RSHIFT
    bne !done+
    lda #TK_GT
    sta LEX_TOKEN_KIND
    clc
    lda LEX_TOKEN_START
    adc #1
    sta LEX_TOKEN_END
    sta LEX_PTR
    lda LEX_TOKEN_START+1
    adc #0
    sta LEX_TOKEN_END+1
    sta LEX_PTR+1
!done:
    rts

nud_dict_lt:

    // From here on `<` `>` `<<` `>>` at this bracket depth are ours (see
    // _lbp_cur). The outer literal's level waits on the HW stack. The current
    // token is the opening `<`, so lex_pdepth is exact (no bracket lookahead).
    lda lex_dict_lvl
    pha
    ldx lex_pdepth
    inx
    stx lex_dict_lvl

    jsr lexer_next                // consume '<'
    jsr _skip_layout              // newlines OK after open
    jsr dict_alloc                // RV = empty dict
    rs_push(RV)                   // RS: [dict]

    jsr _dict_split_rshift        // `>>` → `>` if empty-dict close stuck
    lda LEX_TOKEN_KIND
    cmp #TK_GT
    bne _ndc_loop
    jsr lexer_next                // empty `<>`
    rs_pop(RV)
    jmp _ndc_restore_and_return

_ndc_loop:
    // Push a dict copy so dict_set's 3-arg consume leaves the persistent
    // reference (RS slot 1) intact for the next iteration.
    jsr rs_dup  // RS: [dict, dict_copy]

    // Parse key — rbp=LBP_COMMA so `,` doesn't bind here.
    jsr expr_value_comma          // force key to value
    jsr _skip_layout              // newlines OK before `:`
    rs_push(RV)                   // RS: [dict, dict_copy, key]

    lda #TK_COLON
    jsr lexer_advance
    jsr _skip_layout              // newlines OK after `:`

    // Parse value.
    jsr expr_value_comma          // force value
    jsr _skip_layout              // newlines OK before `,` / `>`
    rs_push(RV)                   // RS: [dict, dict_copy, key, value]

    jsr dict_set                  // consumes 3 → RS: [dict]

    jsr _dict_split_rshift        // `>>` after value → `>` close + leftover `>`
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _ndc_close
    jsr lexer_next                // consume ','
    jsr _skip_layout              // newlines OK after `,`
    jsr _dict_split_rshift        // `>>` after `,` → close
    // Trailing comma `<a: 1,>` is allowed.
    lda LEX_TOKEN_KIND
    cmp #TK_GT
    bne _ndc_loop

_ndc_close:
    lda #TK_GT
    jsr lexer_advance
    rs_pop(RV)

_ndc_restore_and_return:
    pla
    sta lex_dict_lvl
    rts

// -----------------------------------------------------------------------------
// Comparison LEDs — <, <=, >, >=, ==, !=. One body: the entry loads the mask
// of the val_cmp results that mean TRUE (lt = 1, eq = 2, gt = 4), which waits
// on the HW stack while the RHS is parsed. Expression context, no frame; two
// INTs are compared by val_cmp's own frameless front, and numbers of
// different types by value (`1 == 1.0`, `TRUE == 1`, `2 < 2.5`), also there.
// -----------------------------------------------------------------------------
led_lt:
    lda #1
    .byte $2C                         // BIT abs: skip the next lda
led_le:
    lda #1 | 2
    .byte $2C
led_gt:
    lda #4
    .byte $2C
led_ge:
    lda #2 | 4
    .byte $2C
led_eq:
    lda #2
    .byte $2C
led_neq:
    lda #1 | 4
    pha
    jsr infix_eval                    // RS: [LHS, RHS]
    // Comparisons do not chain: `A < B < C` would compare the truth value of
    // `A < B` with C. A second operator of this level is ERR_SYNTAX.
    jsr _lbp_cur
    cmp #LBP_CMP
    beq _cmp_chain
    jsr val_cmp                       // A = $FF / $00 / $01; consumes both
    tax
    inx                               // X = 0 / 1 / 2 for lt / eq / gt
    pla
    and _cmp_bits,x
    // fall through: RV = TRUE if the result's bit is in the mask

// rv_bool_a — RV = TRUE if A != 0, FALSE if A == 0.
// rv_true / rv_false — RV = that constant. Clobber A, X.
rv_bool_a:
    tax
    beq rv_false
rv_true:
    lda #<TRUE
    ldx #>TRUE
    bne _rv_set_ax                    // always
rv_false:
    lda #<FALSE
    ldx #>FALSE
_rv_set_ax:
    sta RV
    stx RV+1
    rts

_cmp_bits:
    .byte 1, 2, 4
_cmp_chain:
    jmp panic_syntax

// -----------------------------------------------------------------------------
// Boolean / None literal NUDs. Each just sets RV to the static singleton
// handle and advances past its token. No frame.
// -----------------------------------------------------------------------------
nud_true:
    jsr rv_true
    jmp lexer_next

nud_false:
    jsr rv_false
    jmp lexer_next

nud_none:
    jsr rv_none
    jmp lexer_next

rv_none:
    lda #<NONE
    ldx #>NONE
    bne _rv_set_ax                    // always

// -----------------------------------------------------------------------------
// nud_tilde — prefix bitwise NOT `~x`.
// -----------------------------------------------------------------------------
nud_tilde:
    jsr lexer_next                // consume '~'
    lda #LBP_UNARY
    jsr expr_value                // RV = forced operand
    jsr rs_push_rv
    jmp int_bitwise_not           // consumes it; RV = ~x

// -----------------------------------------------------------------------------
// nud_not — prefix `not`. Recurses at LBP_AND so `not 1 < 2` parses as
// `not (1 < 2)` (cmp binds tighter) and `x and not y` as `x and (not y)`
// (and exits at its own LBP).
// -----------------------------------------------------------------------------
nud_not:
    jsr lexer_next                // consume `not`
    lda #LBP_AND
    jsr expr_value                // RV = forced value
// _rv_not — RV = TRUE if RV is falsy, else FALSE.
_rv_not:
    jsr rv_to_w0
    jsr val_truthy                // A = 1 / 0
    eor #1
    jmp rv_bool_a

// -----------------------------------------------------------------------------
// led_not — `not` after an operand: `x not in c`, the only thing it can be.
// It binds like `in`.
// -----------------------------------------------------------------------------
led_not:
    jsr lexer_next                // consume `not`
    lda LEX_TOKEN_KIND
    cmp #TK_IN
    beq !+
    jmp panic_syntax
!:
    jsr led_in                    // RV = TRUE / FALSE
    jmp _rv_not

// -----------------------------------------------------------------------------
// led_and / led_or — boolean conjunction / disjunction with Python-style
// short-circuit. The truthiness of LHS is checked BEFORE RHS is parsed; if
// the result is fully determined by LHS, the RHS tokens are skipped (no
// allocation, no calls, no scope writes) via skip_expr_a.
//
// Result rule (matches Python on already-evaluated operands):
//   x and y  →  x if not truthy(x) else y
//   x or  y  →  x if     truthy(x) else y
//
// Expression context, no frame. The LHS value is only in RV while the RHS is
// skipped (the skip allocates nothing and leaves RV alone).
// -----------------------------------------------------------------------------
led_and:
    jsr _led_bool_lhs                 // Z = 1: LHS falsy
    beq _land_short
    lda #LBP_AND
    jmp expr_value                    // LHS truthy → the RHS, forced
_land_short:
    lda #LBP_AND
    jmp skip_expr_a                   // LHS falsy → skip RHS, return LHS

led_or:
    jsr _led_bool_lhs
    bne _lor_short
    lda #LBP_OR
    jmp expr_value                    // LHS falsy → the RHS, forced
_lor_short:
    lda #LBP_OR
    jmp skip_expr_a                   // LHS truthy → skip RHS, return LHS

// Consume the operator, force the LHS (RS top → RV); A / Z = its truthiness.
_led_bool_lhs:
    jsr lexer_next
    jsr eval                          // consumes 1; RV = forced LHS
    jsr rv_to_w0
    jmp val_truthy

// -----------------------------------------------------------------------------
// led_is — handle identity `a is b` and `a is not b`.
// Doesn't fit the led_binop / led_cmp shape because the `not` token after
// `is` is parser-level state, not part of the lexer's token stream.
// -----------------------------------------------------------------------------
led_is:
    jsr lexer_next                    // consume `is`

    // Force LHS to a real handle (lazy NAME(a) handle != value handle).
    jsr eval
    jsr rs_push_rv                    // RS: [LHS]

    lda LEX_TOKEN_KIND
    cmp #TK_NOT
    bne _lis_is
    jsr lexer_next                    // consume `not`
    lda #0
    .byte $2C                         // BIT abs: skip the lda
_lis_is:
    lda #1
    pha                               // 1 = `is`, 0 = `is not` (waits out the RHS)
    lda #LBP_CMP
    jsr expr_value                    // RV = forced RHS handle

    // Handle-pointer compare: LHS (popped) vs RV. B0 = 1 if they differ.
    jsr rs_pop_w0
    ldx #0
    lda W0
    cmp RV
    bne _lis_diff
    lda W0+1
    cmp RV+1
    beq _lis_same
_lis_diff:
    inx
_lis_same:
    stx B0
    pla
    eor B0                            // `is`: TRUE iff the same; `is not`: iff not
    jmp rv_bool_a

// -----------------------------------------------------------------------------
// led_in — `x in container`. Membership test. Dispatches on the RHS
// (container) type:
//   STR   → str_search (substring; LHS must also be STR)
//   LIST  → array_find (val_eq scan)
//   TUPLE → array_find
//   DICT  → dict_search (key membership)
// Returns the TRUE / FALSE static handle. Expression context, no frame.
// -----------------------------------------------------------------------------
led_in:
    jsr infix_eval                    // RS: [LHS, RHS]

    jsr rs_peek_w0_type                       // W0 = RHS = container
    cmp #TYPE_STR
    beq _lin_str
    cmp #TYPE_LIST
    beq _lin_seq
    cmp #TYPE_TUPLE
    beq _lin_seq
    cmp #TYPE_DICT
    beq _lin_dict
_lin_type:
    jmp panic_type

_lin_str:
    // The needle must be a string too (Python rejects `1 in "abc"` with
    // TypeError; we follow: str_pair). Nothing allocates: both come off RS.
    jsr rs_pop_w0                     // the haystack
    jsr rs_pop_w1                     // the needle
    jsr str_pair
    sec                               // an empty string is in every string
    beq !+
    jsr str_scan                      // C = 1: found
!:
    lda #0
    rol
    jmp rv_bool_a

_lin_seq:
    jsr array_find                    // consumes 2; A = 1 / 0
    jmp rv_bool_a

_lin_dict:
    // dict_search takes W0 = dict, W1 = key and leaves RS alone.
    rs_peek_at(W0, 0)                 // dict (top)
    rs_peek_at(W1, 1)                 // key
    jsr dict_search                   // A = 1 (hit) or 0 (miss)
    tax
    jsr rs_drop2
    txa
    jmp rv_bool_a

// -----------------------------------------------------------------------------
// nud_lbrack — list literal `[a, b, c]`. Handles empty `[]` too.
// Expression context, no frame: the list being built is on RS.
// -----------------------------------------------------------------------------
nud_lbrack:
    jsr lexer_next                    // consume '['
    jsr _skip_layout                  // newlines OK after `[`
    lda #0
    jsr list_alloc                    // RV = empty list
    rs_push(RV)                       // root + accumulator: RS top = list

    lda LEX_TOKEN_KIND
    cmp #TK_RBRACK
    beq _nlb_done                     // empty list

_nlb_loop:
    // Parse element expression at LBP_COMMA so `,` doesn't bind to led_comma.
    jsr expr_value_comma              // RV = element value
    jsr _skip_layout                  // newlines OK before `,` / `]`

    // Append: list_append wants RS [list, child]. We have [list]; push a
    // duplicate, then the child.
    jsr rs_dup
    rs_push(RV)
    jsr list_append                   // consumes 2 args; original list (RS slot) untouched

    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _nlb_done
    jsr lexer_next                    // consume ','
    jsr _skip_layout                  // newlines OK after `,`
    // Accept trailing comma: `[1, 2,]` → list of [1, 2].
    lda LEX_TOKEN_KIND
    cmp #TK_RBRACK
    bne _nlb_loop

_nlb_done:
    lda #TK_RBRACK
    jsr lexer_advance                 // consume ']' (anything else: ERR_SYNTAX)
    jmp rs_pop_rv                     // RV = the assembled list

// -----------------------------------------------------------------------------
// led_lparen — `(` as an LED: the LHS is being called.
//
// Built-in functions and methods are NOT first-class values in admiral.
// `nud_name` resolves a builtin's name when it sees the `(` after it and
// hands the impl address over in BUILTIN_FN; `led_dot` dispatches a method
// itself. The callable runtime values are TYPE_STR (a body re-lexed in a
// fresh scope) and TYPE_CODE. Anything else under `(` is a type error.
//
//   BUILTIN_FN   from nud_name: a builtin's impl address
//   TYPE_STR     the body, lexed again in a scope of its own (keyword args)
//   TYPE_CODE    JSR into the payload (6 positional args at most)
//   a lazy one   NAME / REF / SUB — the callee was parenthesised: `(F)(X)`,
//                `(O.F)(X)`, `(L[0])(X)` — is read like any operand, and
//                its value is called. (So `(LEN)(X)` is ERR_NAME: a builtin
//                is a name before `(`, not a value. And `(O.F)()` is a plain
//                call: only `O.F()` binds ME.)
// A builtin — the common call — needs no frame: _call_dispatch leaves RS
// and FS as it found them, and the registers are free here.
// -----------------------------------------------------------------------------
led_lparen:
    jsr rs_peek_w0_type
    cmp #TYPE_BUILTIN
    bne _llp_framed
    // nud_name found the name in the builtin table: W0 = BUILTIN_FN, whose
    // H_PTR is the impl address. Off RS at once — it is no object.
    lda BUILTIN_FN + H_PTR
    sta W3
    lda BUILTIN_FN + H_PTR + 1
    sta W3+1
    jsr rs_pop_w0
    jmp _call_dispatch              // METHOD_RECEIVER == 0 → free function

_llp_framed:
    preamble_args(1, 0)             // the callee on RS
    jsr eval                        // consumes it; RV = its value
    jsr rs_push_rv                  // RS: [callee] — the frame's argument again
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_CODE
    beq _llp_code_call
    cmp #TYPE_STR
    beq _llp_str_prefix
    jmp panic_type

_llp_str_prefix:
    jsr lexer_next                  // consume `(`

    // Snapshot METHOD_RECEIVER (set by led_dot for `dict.attr(...)` where
    // attr is a user-stored TYPE_STR lambda). Push as me_or_0 root + clear ZP.
    lda METHOD_RECEIVER
    sta W0
    lda METHOD_RECEIVER+1
    sta W0+1
    rs_push(W0)                     // RS: [LHS, me]
    lda #0
    sta METHOD_RECEIVER
    sta METHOD_RECEIVER+1

    jmp _llp_str_call

// --- TYPE_CODE: positional, JSR into payload, up to 6 args -----------------
// RS at entry: [LHS = code handle]. led_lparen is V4'-wrapped so the
// postamble unwinds RS to just past LHS automatically.
//
// Layout: consume `(`, parse up to 6 positional args (each evaluated and
// pushed on RS), then marshal handles into W1 / W2 / W3 / B0:B1 / B2:B3 /
// B4:B5 — slot for arg I is at ZP $12 + 2*(I-1). W0 carries the code's own
// payload base (for `JMP (zp)` style loops in big extensions). The 16-bit
// value the routine leaves in W0 becomes a non-negative inline-int result.
//
// GC safety: arg evaluation may allocate (and thus may compact), so the
// SMC JSR target is patched AFTER all args are parsed. Between the patch
// and the JSR, only memory copies happen — no alloc, no GC.
_llp_code_call:
    jsr lexer_next                  // consume `(`

    // Clear METHOD_RECEIVER. led_dot sets it when the LHS was reached via
    // `obj.method`; _llp_str_prefix snapshots+clears it for STR lambdas and
    // _call_dispatch does the same for free/method builtins, but the
    // TYPE_CODE path used to leak the stale value forward. Without this
    // clear, a subsequent `_call_dispatch` (e.g. a `LEN(...)` call after a
    // wrapper-method body that ended with `ME._XXX(...)`) reads stale
    // METHOD_RECEIVER, prepends a phantom `me` arg, and the target builtin
    // panics ERR_ARITY one over its real arg count.
    lda #0
    sta METHOD_RECEIVER
    sta METHOD_RECEIVER+1

    sta B7                          // B7 = arg count while the args are
                                    // parsed (expr_sub keeps B7, nothing else)

    lda LEX_TOKEN_KIND
    cmp #TK_RPAREN
    beq _llcc_args_done

_llcc_arg_loop:
    lda B7
    cmp #6
    bcs _llcc_arity_err
    jsr expr_sub_value_comma
    rs_push(RV)
    inc B7
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _llcc_args_done
    jsr lexer_next
    jmp _llcc_arg_loop

_llcc_arity_err:
    jmp panic_arity

_llcc_args_done:
    lda B7
    sta B6                          // B6 = arg count (the TYPE_CODE ABI)
    lda #TK_RPAREN
    jsr lexer_advance

    // Deref LHS (at RS offset 2*B6) to get the payload base; SMC the JSR.
    lda B6
    asl
    tay
    lda (RSP),y
    sta W0
    iny
    lda (RSP),y
    sta W0+1
    jsr deref_W0_to_W2              // W2 = payload base
    lda W2
    sta _llcc_jsr+1
    lda W2+1
    sta _llcc_jsr+2

    // Unified TYPE_CODE ABI: every payload must begin `jsr SYS_LENTER`
    // (plugin_rt.asm) — CODE() frames blobs this way and build_plugin.py
    // frames plugin images this way. Anything else is stale pre-PIC data →
    // a clear ERR_TYPE beats a jump into unframed bytes. Nothing is pinned:
    // the payload may move while executing (see plugin_rt.asm).
    ldy #0
    lda (W2),y
    cmp #$20                        // JSR opcode
    bne _llcc_sig_fail
    iny
    lda (W2),y
    cmp #<SYS_LENTER
    bne _llcc_sig_fail
    iny
    lda (W2),y
    cmp #>SYS_LENTER
    beq _llcc_sig_ok
_llcc_sig_fail:
    jmp _llcc_bad_sig
_llcc_sig_ok:
    fs_push(W0)                     // FS: [code handle]
    fs_push(LH)                     // FS: [.., caller's LH, caller's SB] — a
    fs_push(SB)                     // payload called from inside another
                                    // plugin must not clobber its registers
    lda W0                          // LH = this code's handle (W0 = handle;
    sta LH                          // deref_W0_to_W2 above left it intact)
    lda W0+1
    sta LH+1

    // Marshal: arg I at RS offset 2*(N-I), into ZP slot $12+2*(I-1).
    // X = $12-relative slot offset (starts at 2*(N-1), -=2 per iter).
    // Y = RS offset (starts at 0, +=2 per iter).
    lda B6
    beq _llcc_marshal_done
    sec
    sbc #1
    asl
    tax
    ldy #0
_llcc_marshal_loop:
    lda (RSP),y
    sta $12,x
    iny
    lda (RSP),y
    sta $13,x
    iny
    dex
    dex
    bpl _llcc_marshal_loop
_llcc_marshal_done:

    // W0 = code base (re-read from the SMC slot we just patched).
    lda _llcc_jsr+1
    sta W0
    lda _llcc_jsr+2
    sta W0+1
_llcc_jsr:
    jsr $0000                       // → code; out: W0 = result (see probe above)

    php                             // preserve the callee's carry (the
                                    // return convention) across the FS pops
    fs_pop(SB)                      // restore the caller's SB, LH
    fs_pop(LH)
    fs_pop(W2)                      // drop the code handle (clobbers C — hence php)
    plp
    bcc _llcc_wrap_int              // C clear → W0 = 16-bit int

    // C set → W0 is a handle. Validate the type tag before trusting it:
    // a routine that forgot `clc` hands us garbage — panic loudly instead
    // of feeding a bogus root to the GC.
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT                   // $20 = lowest value type tag
    bcc _llcc_bad_ret
    cmp #TYPE_CODE+1                // $2D = highest
    bcs _llcc_bad_ret
    lda W0
    sta RV
    lda W0+1
    sta RV+1
    jmp postamble

_llcc_bad_sig:
_llcc_bad_ret:
    jmp panic_type

_llcc_wrap_int:
    // Wrap W0 (zero-extended) into an inline int.
    lda W0
    ldx W0+1
    jmp postamble_set_rv_uint16

// =============================================================================
// _call_dispatch — call a builtin: `led_lparen` (free functions) and
// `led_dot` (methods) come here once they have the impl address. No frame: it
// clobbers W's/B's freely — B7 included (the arg counter) — which is what
// expression context allows a handler; RS and FS are left as they were found.
//
//   in:  W3 = impl address.
//        METHOD_RECEIVER = obj for method calls, 0 for free functions.
//        Lexer positioned at TK_LPAREN.
//   out: RV = result of impl. RS, FS unchanged. METHOD_RECEIVER cleared.
//
// The positional arguments are evaluated onto RS — after the receiver, which
// is argument 0 of a method — and stay there: the impl's preamble_call makes
// them the RS args of its frame (ARGC = how many) and reads them in place.
// No tuple, no copy.
//
// Nesting safety: the impl address waits on FS, so a nested call in an
// argument (`len(str(n))`) does not disturb this one.
// =============================================================================
_call_dispatch:
    fs_push(W3)                     // survive nested arg-eval
    jsr lexer_next                  // consume `(`

    lda #0
    sta B7                          // B7 = arg count while the args are
                                    // parsed (expr_sub keeps B7, nothing else)
    lda METHOD_RECEIVER
    ora METHOD_RECEIVER+1
    beq _cd_args
    rs_push(METHOD_RECEIVER)        // RS: [me]: argument 0
    inc B7
    lda #0
    sta METHOD_RECEIVER
    sta METHOD_RECEIVER+1
_cd_args:
    lda LEX_TOKEN_KIND
    cmp #TK_RPAREN
    beq _cd_args_done
_cd_arg_loop:
    jsr expr_sub_value_comma        // RV = forced value
    jsr _item_push
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _cd_args_done
    jsr lexer_next
    jmp _cd_arg_loop

_cd_args_done:
    lda #TK_RPAREN
    jsr lexer_advance
    fs_pop(W3)
    lda W3
    sta _cd_jmp+1
    lda W3+1
    sta _cd_jmp+2
    lda B7
    bmi _cd_arity                   // a frame takes 127 RS args at most
    sta ARGC
_cd_jmp:
    jmp $0000                       // → impl: takes the args off RS; RV = result
_cd_arity:
    jmp panic_arity

// --- TYPE_STR: kwargs, body re-lex in fresh scope ---------------------------
//
// Algorithm:
//   1. Save current CURRENT_SCOPE on RS (root).
//   2. Allocate new scope dict, set CURRENT_SCOPE.
//   3. Parse `(name=value, ...)`, scope_set each name→value (now into new scope).
//   4. Save outer lexer state on FS.
//   5. Push body string handle on RS, lexer_init on it.
//   6. Run the statements (run_stmts) until EOF or a RETURN.
//   7. RV is the call's result either way: RETURN's value, else the last
//      statement's.
//   8. Pop body-handle copy. lexer_restore. Restore CURRENT_SCOPE.
//
// RS layout during body execution:
//   [..., LHS, old_scope, new_scope, body_handle_for_lexer]
_llp_str_call:
    // Save the current scope and make the call's own (parent "^" = root).
    jsr scope_push_child            // RS: [LHS, old_scope, new_scope]

    // Parse kwargs in CALLER's scope (CURRENT_SCOPE unchanged), pushing each
    // (name, value) pair on RS for later binding. The count is in B7 while
    // the values are parsed (expr_sub keeps B7, nothing else), then in B0.
    lda #0
    sta B7

    lda LEX_TOKEN_KIND
    cmp #TK_RPAREN
    beq _llp_s_args_done

_llp_s_arg_loop:
    lda LEX_TOKEN_KIND
    cmp #TK_NAME
    beq _llp_s_have_name
    jmp panic_syntax                // a function takes keyword arguments only
_llp_s_have_name:
    jsr lexer_get_token_as_string   // RV = name TYPE_STR
    rs_push(RV)                     // RS: [..., new, ..., name]
    jsr lexer_next                  // consume name
    lda #TK_ASSIGN
    jsr lexer_advance               // consume `=`
    jsr expr_sub_value_comma        // force kwarg value
    rs_push(RV)                     // RS: [..., new, ..., name, value]
    inc B7

    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _llp_s_args_done
    jsr lexer_next
    jmp _llp_s_arg_loop

_llp_s_args_done:
    lda B7
    sta B0                          // B0 = kwarg count
    lda #TK_RPAREN
    jsr lexer_advance               // consume `)`

    // All kwargs evaluated. Switch CURRENT_SCOPE = new_scope. With B0 kwargs
    // (2 words each) plus the unchanged me push, new_scope is at slot index
    // 2*B0 from RS top; byte offset = 4*B0.
    lda B0
    asl
    asl
    tay
    lda (RSP),y
    sta CURRENT_SCOPE
    iny
    lda (RSP),y
    sta CURRENT_SCOPE+1

    // Bind: call scope_set B0 times. Each call consumes the (name, value)
    // pair on top — pushes were name-then-value, so RS top = value, slot 1
    // = name, exactly what scope_set expects.
_llp_s_bind_loop:
    lda B0
    beq _llp_s_bind_done
    jsr scope_set
    dec B0
    jmp _llp_s_bind_loop
_llp_s_bind_done:

    // If the call was via `obj.method(...)`, bind `me` → obj. me is at RS
    // slot 2 (slot 0 = new, slot 1 = old, slot 2 = me, slot 3 = LHS).
    rs_peek_at(W0, 2)
    lda W0
    ora W0+1
    beq _llp_s_no_me                // me == 0 → not a method call
    rs_push_const(STR_ME)
    rs_push(W0)
    jsr scope_set
_llp_s_no_me:

    // Every nested call is one more level of the interpreter on the HW
    // stack (the expression handlers build no frames), and 256 bytes are
    // soon gone in a recursion. Once the stack is past HW_SPILL its contents
    // move to FS for the time of the body, which starts on an empty stack:
    // the depth of a recursion is bounded by FS alone. FS: [.., bytes, n].
    // (RS takes a few words per level too: its guard is polled here.)
    jsr rs_check
    lda #0
    tsx
    cpx #HW_SPILL
    bcs _llp_s_nospill
    txa
    eor #$FF                        // n = $FF - S: the bytes in use
    sta B0
    sec
    lda FSP
    sbc B0
    sta FSP
    bcs !+
    dec FSP+1
!:
    jsr fs_check                    // ERR_STACK below fs_floor
    ldy #0
!:
    inx
    lda $0100,x
    sta (FSP),y
    iny
    cpx #$FF
    bne !-
    txs                             // S = $FF
    lda B0
_llp_s_nospill:
    jsr fs_push_byte_call

    // Save outer lexer state onto FS (a LEX_SNAP_N byte snapshot).
    jsr lexer_save

    // Re-init lexer on the body string. RS state at this point is
    // [LHS, me, old, new] — slot 0 (top) = new, slot 1 = old, slot 2 = me,
    // slot 3 = LHS. Push a copy of LHS as the new source root.
    rs_peek_at(W0, 3)
    rs_push(W0)                     // RS: [LHS, me, old, new, body_src]
    jsr lexer_init                  // doesn't consume; body_src stays rooted

    jsr run_stmts                   // RV = the body's value (RETURN ends it)

_llp_s_done:
    // Pop body source handle, restore outer lexer.
    rs_drop(1)                       // pop body_src (was rooting source)
    jsr lexer_restore                // pops the snapshot from FS

    // The spilled HW stack comes back to where it was. (FSP is left to the
    // postamble.)
    jsr fs_pop_byte_call             // A = n
    tax
    beq _llp_s_unspilled
    eor #$FF
    tax
    txs                              // S = $FF - n
    ldy #0
!:
    inx
    lda (FSP),y
    sta $0100,x
    iny
    cpx #$FF
    bne !-
_llp_s_unspilled:

    // Pop new_scope, then old_scope into CURRENT_SCOPE.
    rs_drop(1)                       // discard new_scope
    rs_pop(W0)                       // W0 = old_scope
    lda W0
    sta CURRENT_SCOPE
    lda W0+1
    sta CURRENT_SCOPE+1

    jmp postamble                    // postamble cleans LHS off RS

// -----------------------------------------------------------------------------
// led_lbrack — subscription `a[i]` / slice `a[start:stop]`.
//   - a slice is a new STR / LIST / TUPLE (array_slice);
//   - `a[i]` that is only read gives the value at once (sub_read: no lazy
//     object, no allocation for a list, tuple or dict);
//   - `a[i] = expr` is done right here (sub_write), with no lazy object;
//   - any other `a[i]` that may be a target (_want_lazy: `op=`, a tuple item,
//     the end of an unforced expression) gives TYPE_SUB(container, index),
//     which `assign` writes through and `eval` reads — so
//     `(a, lst[0]) = (...)` works like any other target.
// Expression context, no frame.
// -----------------------------------------------------------------------------
led_lbrack:
    // Force LHS — `a[i]` requires a's container value.
    jsr eval                          // consumes 1; RV = forced container
    rs_push(RV)                       // RS: [..., container]

    jsr lexer_next                    // consume '['
    jsr expr_sub_value_comma          // RV = forced index

    // Slice form: `a[start:stop]`?
    lda LEX_TOKEN_KIND
    cmp #TK_COLON
    beq _llb_slice

    lda #TK_RBRACK
    jsr lexer_advance                 // consume ']' (RV is kept)
    jsr _want_lazy
    bcs _llb_lazy
    jsr rs_pop_w0                     // W0 = container
    lda RV
    sta W1
    lda RV+1
    sta W1+1                          // W1 = index
    jmp sub_read

_llb_lazy:
    rs_push(RV)                       // RS: [..., container, index]
    // `c[i] = expr`, when this expression takes the assignment: the value is
    // written straight into the container — no TYPE_SUB, no frame (a dict
    // goes through dict_set's own).
    cpx #TK_ASSIGN
    bne _llb_sub
    lda B7
    cmp #LBP_ASSIGN
    bcs _llb_sub                      // `1 + L[0] = 2`: ERR_TYPE in assign
    jsr lexer_next                    // consume `=`
    lda #LBP_RHS
    jsr expr_sub_value                // RV = the value; B7 is kept
    jsr rs_push_rv                    // RS: [container, index, value]
    lda RV
    pha
    lda RV+1
    pha
    jsr sub_write                     // consumes 3
    pla
    sta W0+1
    pla
    sta W0                            // W0 = the value, for _assign_rv
    jmp _assign_rv
_llb_sub:
    // Any other target (`c[i] += 1`, a tuple item, a `for` target):
    // TYPE_SUB(container, index) for `assign`.
    jmp alloc_sub                     // consumes 2; RV = SUB handle

// Slice form. Entry: RS top = container, RV = start handle, `:` is the
// current token. RS entering array_slice: [container, start, stop (top)].
_llb_slice:
    rs_push(RV)                       // RS: [container, start]
    jsr lexer_next                    // consume ':'
    jsr expr_value_0                  // force stop (e.g. a variable/expression)
    rs_push(RV)                       // RS: [container, start, stop]
    lda #TK_RBRACK
    jsr lexer_advance                 // consume ']'
    jmp array_slice                   // consumes 3; RV = the new STR/LIST/TUPLE

// -----------------------------------------------------------------------------
// led_dot — `obj.attr` and `obj.method(...)`. The token after the name
// decides:
//   `(`     a method call. A dict's own attribute (prototype chain) wins and
//           is returned as the callee for led_lparen, with METHOD_RECEIVER =
//           obj; otherwise the receiver type's method table (dict_methods,
//           str_methods, list_methods) is dispatched right here — methods
//           are no first-class values. A tuple has none: ERR_TYPE.
//   a read  (_want_lazy says a value will do): the attribute's value at
//           once, looked up from the name's bytes in the source — no name
//           string, no lazy object, no frame. NONE when absent; ERR_TYPE
//           when obj is no dict.
//   `=`     `o.a = expr` is done right here (see _ldot_lazy).
//   else    TYPE_REF(obj, name) for `assign` (`o.a += 1`, `(a, o.x) = ...`).
//
// METHOD_RECEIVER is set only when `(` follows immediately, so it can't
// pollute unrelated later call sites.
// Expression context, no frame.
// -----------------------------------------------------------------------------
led_dot:
    // Force LHS — `a.b` requires a's value, not the lazy NAME(a).
    jsr eval                        // consumes 1; RV = forced LHS value
    rs_push(RV)                     // RS: [..., obj]

    jsr lexer_next                  // consume `.`
    // The attribute's name: a name token, or a keyword — after a `.` it is
    // just letters (`O.IN`, `O.PRINT`).
    .errorif TK_IN <= TK_NAME, "led_dot: the keywords are the kinds from TK_IN up"
    lda LEX_TOKEN_KIND
    cmp #TK_NAME
    beq !+
    cmp #TK_IN
    bcs !+
    jmp panic_syntax
!:
    jsr _name_span                  // W2 / B0:B1 = the name; lexer past it
    lda LEX_TOKEN_KIND
    cmp #TK_LPAREN
    beq _ldot_method
    jsr _want_lazy
    bcs _ldot_lazy

    // Read.
    jsr rs_pop_w0                   // W0 = obj
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_DICT
    bne _ldot_no_method             // ERR_TYPE
    jsr dict_attr                   // Z set: absent
    bne _ldot_rts
    jmp rv_none

_ldot_lazy:
    // `obj.attr = expr`, when this expression takes the assignment and obj
    // is a dict: the same store as `NAME = expr` (nud_name), into obj
    // instead of the scope — no name string for an attribute that exists,
    // no TYPE_REF, no frame.
    // Only a dict has attributes to store to — so a TYPE_REF always holds
    // one, and eval reads it along the prototype chain unchecked.
    jsr rs_peek_w0_type
    cmp #TYPE_DICT
    bne _ldot_no_method             // ERR_TYPE
    ldx LEX_TOKEN_KIND
    cpx #TK_ASSIGN
    bne _ldot_ref
    lda B7
    cmp #LBP_ASSIGN
    bcs _ldot_ref                   // `1 + O.A = 2`: ERR_TYPE in assign
    jmp _attr_assign                // RS: [obj]; W2 / B0:B1 = the name; X = `=`
_ldot_ref:
    jsr _span_str                   // RV = the name as a TYPE_STR
    rs_push(RV)                     // RS: [..., obj, name]
    jmp alloc_ref                   // consumes 2; RV = REF handle

_ldot_method:
    // METHOD_RECEIVER = obj: for the builtin method dispatched below, or for
    // led_lparen → _llp_str_call when a dict attribute is the callee. It is
    // a GC root, so obj comes off RS.
    jsr rs_pop_w0
    lda W0
    sta METHOD_RECEIVER
    lda W0+1
    sta METHOD_RECEIVER+1

    ldy #H_TYPE
    lda (W0),y
    ldx #<dict_methods
    ldy #>dict_methods
    cmp #TYPE_DICT
    beq _ldot_builtin_method
    ldx #<str_methods
    ldy #>str_methods
    cmp #TYPE_STR
    beq _ldot_builtin_method
    ldx #<list_methods
    ldy #>list_methods
    cmp #TYPE_LIST
    beq _ldot_builtin_method
_ldot_no_method:
    jmp panic_type

_ldot_builtin_method:
    // X:Y = the receiver type's method table (the name tables of
    // tst_builtins.asm), W2 / B0:B1 = the name. A method table is one
    // bucket of whole names: method_lookup takes the name one byte early
    // and one byte longer (255 + 1 = 0 matches no record).
    stx NAME_TAB
    sty NAME_TAB+1
    lda B1
    bne _ldot_own                   // 256 characters: no method
    lda W2
    bne !+
    dec W2+1
!:
    dec W2
    ldx B0
    inx
    jsr method_lookup               // W3 = impl address
    beq !+
    jmp _call_dispatch              // METHOD_RECEIVER already set above
!:
    inc W2                          // the name again
    bne _ldot_own
    inc W2+1
_ldot_own:
    // No builtin method of that name. A dict's own attribute chain then:
    // RV = the value, which the LED loop hands to led_lparen (a TYPE_STR
    // function, or ERR_TYPE there). The method comes first, as a builtin
    // does before a variable of its name: `O.KEYS()` is the method whatever
    // O holds under "KEYS" (`O.KEYS` without the call reads the entry).
    // (W0 is still the receiver: method_lookup uses no W/B register but W3.)
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_DICT
    bne _ldot_no_method
    jsr dict_attr
    beq _ldot_no_method             // no such attribute either
_ldot_rts:
    rts

// -----------------------------------------------------------------------------
// nud_float — parse a TK_FLOAT_LIT span into a TYPE_FLOAT handle.
// Materializes the span as a TYPE_STR (via lexer_get_token_as_string), then
// delegates to str_to_float (which wraps BASIC ROM's FIN). No frame.
// -----------------------------------------------------------------------------
nud_float:
    jsr lexer_get_token_as_string  // RV = TYPE_STR for the span
    jsr rs_push_rv                  // arg for str_to_float (consumed)
    jsr str_to_float                // RV = TYPE_FLOAT
    jmp lexer_next                  // advance past the float token

// -----------------------------------------------------------------------------
// nud_name — TK_NAME prefix.
//   out: RV = the name's VALUE when it is only read — the usual case —, a
//        lazy TYPE_NAME when it may be an assignment target, or BUILTIN_FN
//        when it is a builtin about to be called.
//
// The name is looked up straight from the source text (scope_find takes the
// bytes of the span): no string is allocated for it and no frame is built.
// What it is depends on the token after it, so the lexer is advanced first
// and _want_lazy decides: a possible assignment target stays lazy, anything
// else is read. Before `(` a builtin's name gives BUILTIN_FN with the impl
// address (led_lparen); any other name its value, which led_lparen calls (a
// string or a code object).
//
// No frame: this runs in expr_a's register file, where only B7 (the
// rbp) is live — W0..W3 and B0..B6 are scratch here. lexer_next, builtin_lookup
// and scope_find allocate nothing, so the pointer into the source holds; the
// lazy path allocates, and re-derives it afterwards.
// -----------------------------------------------------------------------------
nud_name:
    jsr _name_span               // W2 / B0:B1 = the name; lexer past it
    jsr _want_lazy               // C = 1: a target; X = the token kind
    bcs _nn_target
    cpx #TK_LPAREN
    bne _nn_read
    // A call. The builtin table comes first, as it does for a lazy name in
    // led_lparen: a builtin cannot be shadowed by a variable.
    ldx B1
    bne _nn_read                 // 256 characters: not a builtin
    ldx B0
    jsr builtin_lookup           // A = 1: W3 = impl address. Keeps W2, B0.
    beq _nn_read
    lda W3
    sta BUILTIN_FN + H_PTR
    lda W3+1
    sta BUILTIN_FN + H_PTR + 1
    lda #<BUILTIN_FN
    ldx #>BUILTIN_FN
    jmp _rv_set_ax
_nn_read:
    jmp scope_find               // RV = value; ERR_NAME if unbound

// A target. `NAME = expr` and `NAME op= expr` — when this expression takes
// the assignment (rbp below LBP_ASSIGN; led_assign / led_augass would be the
// next LED) — are done right here, with no name object: the name stays in the
// source text. Its place waits on the HW stack as the distance back from
// LEX_END, which neither a compaction (the gc hook rebases LEX_END) nor a
// call in the RHS (lexer_save / lexer_restore) changes. The value goes into
// the pair of the current scope's dict; only a name that is not bound there
// yet gets a key string and takes dict_set. The rbp waits on the HW stack
// too, for the assignment's own value (_assign_rv). `obj.NAME = expr` is the
// same store into another dict (_attr_assign).
_nn_target:
    cpx #TK_ASSIGN
    bcc _nn_to_lazy
    cpx #TK_AUGASS_LAST + 1
    bcs _nn_to_lazy
    lda B7
    cmp #LBP_ASSIGN
    bcc !+                       // `1 + X = 2`: not ours — ERR_TYPE in assign
_nn_to_lazy:
    jmp _nn_lazy
!:
    lda B7
    bpl _name_assign             // always: an rbp is below $80
// _attr_assign — `obj.NAME = expr` (led_dot): the same store into the dict
// on RS top instead of the current scope. `=` only.
//   in:  RS: [obj] (a dict). W2 / B0:B1 = the name in the source text.
//        X = TK_ASSIGN, the current token. B7 = the rbp.
//   out: RV = the assignment's value (_assign_rv); obj is off RS.
_attr_assign:
    lda B7
    ora #$80                     // parked with the rbp: "the dict is on RS"
// _name_assign — `NAME = expr` / `NAME op= expr` into the current scope.
//   in:  W2 / B0:B1 = the name in the source text. X = the assignment
//        token, the current one. A = the rbp (bit 7: see _attr_assign).
_name_assign:
    pha                          // the rbp: decides the assignment's value
    sec
    lda LEX_END
    sbc W2
    pha
    lda LEX_END+1
    sbc W2+1
    pha
    lda B0
    pha
    lda B1
    pha
    cpx #TK_ASSIGN
    beq _nn_as_plain
    // `NAME op= expr`: the name's value is the left operand of led_<op>.
    lda augass_lo,x
    sta _nn_as_jsr+1
    lda augass_hi,x
    sta _nn_as_jsr+2
    jsr scope_find               // RV = the value (ERR_NAME if unbound)
    jsr rs_push_rv
_nn_as_jsr:
    jsr $0000                    // → led_<op>: parses the RHS; RV = result
    jmp _nn_as_store
_nn_as_plain:
    jsr lexer_next               // consume `=`
    lda #LBP_RHS
    jsr expr_value               // RV = the value (commas → a tuple)
_nn_as_store:
    jsr rs_push_rv               // RS: [value] / [obj, value]
    pla
    sta B1
    pla
    sta B0
    pla
    sta W2+1
    pla
    sta W2
    sec
    lda LEX_END
    sbc W2
    sta W2
    lda LEX_END+1
    sbc W2+1
    sta W2+1                     // W2 = the name's bytes
    lda #0
    sta B6                       // dict_find: a string key, by its bytes
    pla
    sta B7                       // B7 = the rbp again (dict_find keeps it)
    bmi _nn_as_obj
    lda CURRENT_SCOPE
    sta W0
    lda CURRENT_SCOPE+1
    sta W0+1                     // W0 = the dict: the scope
    jsr dict_find                // keeps W2, B0, B1
    beq _nn_as_new
    jsr pair_put_rs              // the value into the entry's pair
    jmp _assign_rv
_nn_as_new:
    jsr _span_str                // RV = the name as a string ([value] is
                                 // rooted)
    jsr rs_pop_w0                // nothing allocates until it is back on RS
    rs_push(CURRENT_SCOPE)
_nn_as_set:
    jsr rs_push_rv
    jsr rs_push_w0               // RS: [dict, name, value]
    jsr dict_set                 // V4': W0 and B7 come back
    jmp _assign_rv

// The attribute's turn: RS: [obj, value].
_nn_as_obj:
    and #$7F
    sta B7                       // the plain rbp, for _assign_rv
    ldy #2
    lda (RSP),y
    sta W0
    iny
    lda (RSP),y
    sta W0+1                     // W0 = the dict: obj
    jsr dict_find
    beq _nn_as_attr_new
    jsr pair_put_rs
    jsr rs_pop_w1                // obj: done with
    jmp _assign_rv
_nn_as_attr_new:
    jsr _span_str                // RV = the name ([obj, value] are rooted)
    jsr rs_pop_w0                // RS: [obj]
    jmp _nn_as_set

_nn_lazy:
    // A TYPE_NAME object with the span's bytes: `eval` routes it to
    // scope_find, `assign` to scope_set.
    jsr _span_str
    ldy #H_TYPE
    lda #TYPE_NAME
    sta (RV),y
    rts

// _name_span — the current token (a name) as a span, then lexer_next.
//   out: W2 = its first byte, B0:B1 = its length.
_name_span:
    sec
    lda LEX_TOKEN_END
    sbc LEX_TOKEN_START
    sta B0
    lda LEX_TOKEN_END+1
    sbc LEX_TOKEN_START+1
    sta B1
    lda LEX_TOKEN_START
    sta W2
    lda LEX_TOKEN_START+1
    sta W2+1
    jmp lexer_next

// _span_str — a TYPE_STR with the bytes of a span of the source that lies
// before the current token.
//   in:  W2 = first byte, B0:B1 = length.
//   out: RV = the string. clobbers: A, X, Y, W0, W2, W3, GC_DEST.
// The allocation may compact the heap and move the source, so the span's
// place is kept as its distance back from the current token, which the gc
// hook rebases.
_span_str:
    sec
    lda LEX_TOKEN_START
    sbc W2
    sta W0
    lda LEX_TOKEN_START+1
    sbc W2+1
    sta W0+1
    lda B0
    sta ALLOC_SIZE
    sta W3
    lda B1
    sta ALLOC_SIZE+1
    sta W3+1                     // W3 = length, for the copy
    jsr str_alloc                // RV = the string (W/B are left alone)
    sec
    lda LEX_TOKEN_START
    sbc W0
    sta W2
    lda LEX_TOKEN_START+1
    sbc W0+1
    sta W2+1                     // W2 = the span's bytes again
    ldy #H_PTR
    clc
    lda (RV),y
    adc #O_HEADER
    sta GC_DEST
    iny
    lda (RV),y
    adc #0
    sta GC_DEST+1
    jmp mem_copy_down            // W3 bytes, (W2) → (GC_DEST). RV is kept.

// -----------------------------------------------------------------------------
// led_assign — TK_ASSIGN binary LED. Right-associative: the RHS is parsed at
// LBP_RHS, below `=` itself, so `A = B = 1` is `A = (B = 1)`.
//   in:  RS top = the target (lazy: TYPE_NAME / TYPE_REF / TYPE_SUB, or a
//        tuple of them). Lexer at TK_ASSIGN. B7 = the rbp.
//   out: RV = the assigned value if this assignment is itself the RHS of
//        one, else NONE (_assign_rv). The value is written through `assign`.
// Expression context, no frame.
// -----------------------------------------------------------------------------
led_assign:
    jsr lexer_next                  // consume `=`
    lda #LBP_RHS
    jsr expr_sub_value              // RV = the value (commas → a tuple, forced
                                    // in place); B7 is kept
// RV = the value, RS top = the target, B7 = the assignment's rbp.
_assign_store:
    jsr rs_push_rv                  // RS: [target, value]
    jsr rv_to_w0
    jsr assign                      // consumes 2; keeps the W/B file
// _assign_rv — the value of an assignment as an expression.
//   in:  W0 = the value just assigned, B7 = the rbp the assignment was parsed
//        at.
//   out: RV = the value if that is the RHS of another assignment
//        (`A = B = 1`, `A = B += 1`), else NONE: a statement `A = 1` has no
//        value for the shell to print.
// The value is reachable from its target, and for a tuple target — where it
// is not — nothing allocates before the caller has it on RS.
_assign_rv:
    lda B7
    cmp #LBP_RHS | LBP_FORCE
    beq !+
    jmp rv_none
!:
    lda W0
    ldx W0+1
    jmp _rv_set_ax

// -----------------------------------------------------------------------------
// led_augass — TK_AUGASS_* (`+=`, `-=`, ...). Right-associative.
//   in:  RS top = the target (lazy). Lexer at the augass token. B7 = the rbp.
//   out: RV as led_assign's.
//
// The target is duplicated on RS and the copy handed to the binary
// operator's own LED (augass_lo/hi: the same handler table at an offset),
// which reads it, parses the RHS and computes; the result is then assigned
// to the target. Expression context, no frame; the rbp waits on the HW
// stack.
// -----------------------------------------------------------------------------
led_augass:
    // SMC the trampoline before lexer_next consumes the augass token. (A
    // nested `op=` in the RHS patches it again — after this one has jumped.)
    ldx LEX_TOKEN_KIND
    lda augass_lo,x
    sta _laa_jsr+1
    lda augass_hi,x
    sta _laa_jsr+2
    lda B7
    pha
    jsr rs_dup                      // RS: [target, target]
_laa_jsr:
    jsr $0000                       // → led_plus / led_minus / ...: consumes
                                    // one, parses the RHS; RV = the result
    pla
    sta B7
    jmp _assign_store

// -----------------------------------------------------------------------------
// led_comma — TK_COMMA binary LED: a tuple of comma-separated items, starting
// with the LHS (on RS). The items are KEPT LAZY and the tuple is marked
// FLAG_LAZY: `eval` forces it in place when it is used as a value (the RHS of
// an assignment), `assign` walks it as a pattern when it is a target.
//
//   in:  RS top = first item (lazy). Lexer at TK_COMMA.
//   out: RV = the TYPE_TUPLE; the item is off RS.
//
// Trailing comma is allowed: `a, b,` ends the tuple at 2 items.
// Inside brackets and call-arg lists the surrounding NUD / LED parses each
// item at rbp = LBP_COMMA, so this LED is bypassed there — only top-level
// statement commas reach it.
// Expression context, no frame: the items wait on RS, B7 counts them.
// -----------------------------------------------------------------------------
led_comma:
    lda #1
    sta B7                          // B7 = items on RS
_lc_loop:
    jsr lexer_next                  // consume `,`
    // Trailing comma: the next token starts no expression (`=`, the end of
    // the statement, ...).
    ldx LEX_TOKEN_KIND
    cpx #TK_NONE_KW + 1
    bcs _lc_done
    lda nud_lo,x
    cmp #<nud_recover
    bne !+
    lda nud_hi,x
    cmp #>nud_recover
    beq _lc_done
!:
    lda #LBP_COMMA                  // the next `,` comes back to this loop
    jsr expr_sub                    // RV = the next item, lazy; B7 is kept
    jsr _item_push
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    beq _lc_loop
_lc_done:
// _tuple_lazy — RV = a tuple of the B7 items on RS (taken off), marked as one
// whose items may be lazy (eval_rv).
_tuple_lazy:
    lda B7
    jsr tuple_from_rs
    ldy #H_FLAGS
    lda (RV),y
    ora #FLAG_LAZY
    sta (RV),y
    rts

// -----------------------------------------------------------------------------
// nud_str — a TK_STR span as a TYPE_STR handle, escapes decoded
// (lexer_get_token_as_string). No frame, like nud_name.
// -----------------------------------------------------------------------------
nud_str:
    jsr lexer_get_token_as_string  // RV = TYPE_STR handle
    jmp lexer_next                  // advance past the string token

// -----------------------------------------------------------------------------
// nud_recover / led_recover — fallback handler for token kinds with no
// registered NUD/LED: ERR_SYNTAX.
// -----------------------------------------------------------------------------
nud_recover:
led_recover:
    jmp panic_syntax

// -----------------------------------------------------------------------------
// Token-kind dispatch tables, indexed by TK_*. Each covers only the kinds that
// can reach it — the keyword numbering in defs.asm is laid out for that:
//
//   nud_lo / nud_hi   TK_EOF .. TK_NONE_KW   expr_a sends a later kind (a
//                                            statement keyword) to ERR_SYNTAX
//   led_lo / led_hi   TK_LPAREN .. TK_NOT    every kind outside has LBP_TERM
//   lbp_table         every kind             (_lbp_cur runs several times
//                                            per operand: no bound check)
//   std_lo / std_hi   TK_IF .. TK_IMPORT     parser_stmt takes a lower kind
//                                            as an expression statement
//
// Kick Assembler can't patch already-emitted bytes via `* = addr`, so each
// table is built in one forward pass: `.fill` for runs of defaults, `.byte`
// for the exceptions.
// -----------------------------------------------------------------------------
nud_lo:
    .fill TK_INT, <nud_recover                  // EOF / NEWLINE / INDENT / DEDENT
    .byte <nud_int                              // TK_INT
    .byte <nud_hex                              // TK_HEX
    .byte <nud_bin                              // TK_BIN
    .byte <nud_float                            // TK_FLOAT_LIT
    .byte <nud_str                              // TK_STR
    .byte <nud_name                             // TK_NAME
    .byte <nud_lparen                           // TK_LPAREN
    .byte <nud_recover                          // TK_RPAREN
    .byte <nud_lbrack                           // TK_LBRACK (list literal)
    .fill TK_PLUS - TK_LBRACK - 1, <nud_recover
    .byte <nud_plus                             // TK_PLUS
    .byte <nud_minus                            // TK_MINUS
    .fill TK_TILDE - TK_MINUS - 1, <nud_recover
    .byte <nud_tilde                            // TK_TILDE
    .byte <nud_dict_lt                          // TK_LT (dict literal `<...>`)
    .fill TK_NOT - TK_LT - 1, <nud_recover
    .byte <nud_not                              // TK_NOT
    .byte <nud_true                             // TK_TRUE
    .byte <nud_false                            // TK_FALSE
    .byte <nud_none                             // TK_NONE_KW

nud_hi:
    .fill TK_INT, >nud_recover
    .byte >nud_int
    .byte >nud_hex
    .byte >nud_bin
    .byte >nud_float
    .byte >nud_str
    .byte >nud_name
    .byte >nud_lparen
    .byte >nud_recover
    .byte >nud_lbrack
    .fill TK_PLUS - TK_LBRACK - 1, >nud_recover
    .byte >nud_plus
    .byte >nud_minus
    .fill TK_TILDE - TK_MINUS - 1, >nud_recover
    .byte >nud_tilde
    .byte >nud_dict_lt
    .fill TK_NOT - TK_LT - 1, >nud_recover
    .byte >nud_not
    .byte >nud_true
    .byte >nud_false
    .byte >nud_none
.errorif TK_TRUE != TK_NOT + 1 || TK_FALSE != TK_NOT + 2 || TK_NONE_KW != TK_NOT + 3, "nud tables: NOT TRUE FALSE NONE are the last four kinds"

// led_lo / led_hi are the virtual token-0 bases.
.label led_lo = _led_lo_data - TK_LPAREN
.label led_hi = _led_hi_data - TK_LPAREN
_led_lo_data:
    .byte <led_lparen                              // TK_LPAREN (call)
    .byte <led_recover                             // TK_RPAREN
    .byte <led_lbrack                              // TK_LBRACK (subscription)
    .byte <led_recover                             // TK_RBRACK
    .byte <led_recover                             // TK_LCURLY
    .byte <led_recover                             // TK_RCURLY
    .byte <led_comma                               // TK_COMMA
    .byte <led_recover                             // TK_COLON
    .byte <led_recover                             // TK_SEMICOLON
    .byte <led_dot                                 // TK_DOT (attr access)
    .fill TK_PLUS - TK_DOT - 1, <led_recover
    .byte <led_plus                                // TK_PLUS
    .byte <led_minus                               // TK_MINUS
    .byte <led_star                                // TK_STAR
    .byte <led_slash                               // TK_SLASH
    .byte <led_dslash                              // TK_DSLASH
    .byte <led_percent                             // TK_PERCENT
    .byte <led_power                               // TK_POWER
    .byte <led_lshift                              // TK_LSHIFT
    .byte <led_rshift                              // TK_RSHIFT
    .byte <led_amp                                 // TK_AMP
    .byte <led_pipe                                // TK_PIPE
    .byte <led_caret                               // TK_CARET
    .byte <led_recover                             // TK_TILDE (NUD only)
    .byte <led_lt                                  // TK_LT
    .byte <led_le                                  // TK_LE
    .byte <led_gt                                  // TK_GT
    .byte <led_ge                                  // TK_GE
    .byte <led_eq                                  // TK_EQ
    .byte <led_neq                                 // TK_NEQ
    .byte <led_assign                              // TK_ASSIGN
    .fill TK_AUGASS_LAST - TK_AUGASS_BASE + 1, <led_augass // TK_AUGASS_*
    .byte <led_in                                  // TK_IN (membership)
    .byte <led_and                                 // TK_AND
    .byte <led_or                                  // TK_OR
    .byte <led_is                                  // TK_IS
    .byte <led_not                                 // TK_NOT (`not in`)

_led_hi_data:
    .byte >led_lparen
    .byte >led_recover
    .byte >led_lbrack
    .byte >led_recover
    .byte >led_recover
    .byte >led_recover
    .byte >led_comma
    .byte >led_recover
    .byte >led_recover
    .byte >led_dot
    .fill TK_PLUS - TK_DOT - 1, >led_recover
    .byte >led_plus
    .byte >led_minus
    .byte >led_star
    .byte >led_slash
    .byte >led_dslash
    .byte >led_percent
    .byte >led_power
    .byte >led_lshift
    .byte >led_rshift
    .byte >led_amp
    .byte >led_pipe
    .byte >led_caret
    .byte >led_recover
    .byte >led_lt
    .byte >led_le
    .byte >led_gt
    .byte >led_ge
    .byte >led_eq
    .byte >led_neq
    .byte >led_assign
    .fill TK_AUGASS_LAST - TK_AUGASS_BASE + 1, >led_augass
    .byte >led_in
    .byte >led_and
    .byte >led_or
    .byte >led_is
    .byte >led_not
.errorif TK_IN != TK_AUGASS_LAST + 1 || TK_AND != TK_IN + 1 || TK_OR != TK_IN + 2 || TK_IS != TK_IN + 3 || TK_NOT != TK_IN + 4, "led tables: IN AND OR IS NOT follow the augmented assignments"

lbp_table:
    .fill TK_LPAREN, LBP_TERM
    .byte LBP_INDEX                                // TK_LPAREN (call)
    .byte LBP_TERM                                 // TK_RPAREN
    .byte LBP_INDEX                                // TK_LBRACK (subscription)
    .byte LBP_TERM                                 // TK_RBRACK
    .byte LBP_TERM                                 // TK_LCURLY
    .byte LBP_TERM                                 // TK_RCURLY
    .byte LBP_COMMA                                // TK_COMMA — tuple ctor
    .byte LBP_TERM                                 // TK_COLON
    .byte LBP_TERM                                 // TK_SEMICOLON
    .byte LBP_INDEX                                // TK_DOT (attr access)
    .fill TK_PLUS - TK_DOT - 1, LBP_TERM
    .byte LBP_PLUS                                 // TK_PLUS
    .byte LBP_PLUS                                 // TK_MINUS
    .byte LBP_TIMES                                // TK_STAR
    .byte LBP_TIMES                                // TK_SLASH
    .byte LBP_TIMES                                // TK_DSLASH
    .byte LBP_TIMES                                // TK_PERCENT
    .byte LBP_POWER                                // TK_POWER
    .byte LBP_SHIFT | LBP_DICT                     // TK_LSHIFT
    .byte LBP_SHIFT | LBP_DICT                     // TK_RSHIFT
    .byte LBP_BITAND                               // TK_AMP
    .byte LBP_BITOR                                // TK_PIPE
    .byte LBP_BITXOR                               // TK_CARET
    .byte LBP_TERM                                 // TK_TILDE
    .byte LBP_CMP | LBP_DICT                       // TK_LT
    .byte LBP_CMP                                  // TK_LE
    .byte LBP_CMP | LBP_DICT                       // TK_GT
    .byte LBP_CMP                                  // TK_GE
    .byte LBP_CMP                                  // TK_EQ
    .byte LBP_CMP                                  // TK_NEQ
    .byte LBP_ASSIGN                               // TK_ASSIGN
    .fill TK_AUGASS_LAST - TK_AUGASS_BASE + 1, LBP_ASSIGN  // TK_AUGASS_*
    .byte LBP_CMP                                  // TK_IN — membership
    .byte LBP_AND                                  // TK_AND
    .byte LBP_OR                                   // TK_OR
    .byte LBP_CMP                                  // TK_IS
    .byte LBP_CMP                                  // TK_NOT — `not in`
    .fill TK_IMPORT - TK_NOT, LBP_TERM             // the other keywords
.errorif TK_IMPORT != TK_TABLE_LAST, "lbp_table: TK_IMPORT is the last token kind"

// --- augass → led ----------------------------------------------------------
// `x op= rhs` dispatches through the binary op's own LED. The augmented
// tokens run in the same order as the binary ones, so led_augass indexes
// led_lo/led_hi with a constant offset — no table of its own.
.if (TK_CARETEQ - TK_PLUSEQ != TK_CARET - TK_PLUS) .error "augass tokens must mirror TK_PLUS..TK_CARET"
.label augass_lo = led_lo - (TK_AUGASS_BASE - TK_PLUS)
.label augass_hi = led_hi - (TK_AUGASS_BASE - TK_PLUS)

// --- std_lo / std_hi (statement dispatch) -----------------------------------
// TK_IF .. TK_IMPORT, each entry `handler - 1` (parser_stmt's rts trick).
.label std_lo = _std_lo_data - TK_IF
.label std_hi = _std_hi_data - TK_IF
_std_lo_data:
    .byte <(stmt_if - 1)                            // TK_IF
    .byte <(stmt_while - 1)                         // TK_WHILE
    .byte <(stmt_for - 1)                           // TK_FOR
    .byte <(stmt_break - 1)                         // TK_BREAK
    .byte <(stmt_continue - 1)                      // TK_CONTINUE
    .byte <(stmt_pass - 1)                          // TK_PASS
    .byte <(stmt_return - 1)                        // TK_RETURN
    .byte <(stmt_del - 1)                           // TK_DEL
    .byte <(stmt_print - 1)                         // TK_PRINT
    .byte <(stmt_cls - 1)                           // TK_CLS
    .byte <(stmt_import - 1)                        // TK_IMPORT

_std_hi_data:
    .byte >(stmt_if - 1)
    .byte >(stmt_while - 1)
    .byte >(stmt_for - 1)
    .byte >(stmt_break - 1)
    .byte >(stmt_continue - 1)
    .byte >(stmt_pass - 1)
    .byte >(stmt_return - 1)
    .byte >(stmt_del - 1)
    .byte >(stmt_print - 1)
    .byte >(stmt_cls - 1)
    .byte >(stmt_import - 1)
.errorif TK_IMPORT != TK_IF + 10, "std tables: eleven statement kinds from TK_IF"
