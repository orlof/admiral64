// -----------------------------------------------------------------------------
// parser — Pratt-style expression parser/evaluator.
//
// Per the architecture decision (see PLANS/stages-7-10.md): there is NO AST.
// NUDs and LEDs evaluate immediately, returning value handles. Loops re-parse
// their body via lexer save/restore. Functions store source-as-strings and
// re-lex on each call.
//
// Token-kind dispatch uses three parallel byte tables indexed by TK_*:
//   nud_lo / nud_hi  — prefix-form handler (literals, unary ops, parens)
//   led_lo / led_hi  — infix-form handler (binary ops, call, subscript)
//   lbp              — left-binding power; 0 = terminator (don't bind)
//
// Self-modifying JSR is used at the dispatch site (4 bytes saved vs. an
// indirect-via-ZP call helper). Handlers are V4' routines that consume
// args via RS and return values in RV.
//
// Initial Stage 8a milestone: TK_INT NUD + TK_PLUS LED + parser_eval entry.
// Expand from here.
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
// Every level is EVEN: bit 0 of the rbp a caller hands to `expression` (B7)
// means "I force the result to a value at once". An odd rbp binds exactly
// like the even one below it (a LED runs while lbp > rbp, and no lbp is odd),
// and nud_name reads it to return a name's value instead of a lazy TYPE_NAME
// when no LED takes the name. expr_value and infix_eval set the bit;
// `lbp - 1` — the right-associative rbp — has it too, and infixr_eval forces.
// -----------------------------------------------------------------------------
.const LBP_TERM    = 0       // EOF, NEWLINE, RPAREN, etc. — no infix binding
.const LBP_ASSIGN  = 2       // = and augmented (right-assoc, lowest binder)
.const LBP_COMMA   = 4       // tuple constructor — binds tighter than `=` so
                             // `a, b = c, d` parses as `(a, b) = (c, d)`
.const LBP_OR      = 6       // or
.const LBP_AND     = 8       // and
.const LBP_CMP     = 10      // < <= > >= == != is `is not`
.const LBP_BITOR   = 12      // |
.const LBP_BITXOR  = 14      // ^
.const LBP_BITAND  = 16      // &
.const LBP_SHIFT   = 18      // << >>
.const LBP_PLUS    = 20      // + -
.const LBP_TIMES   = 22      // * / // %
.const LBP_UNARY   = 24      // unary -, +, ~, not (NUD recursion floor)
.const LBP_POWER   = 26      // ** (right-assoc)
.const LBP_INDEX   = 28      // a[i], f(x), a.b (binds even tighter than unary)
.const LBP_FORCE   = 1       // rbp bit 0: the caller forces the result
.errorif ((LBP_ASSIGN | LBP_COMMA | LBP_OR | LBP_AND | LBP_CMP | LBP_BITOR | LBP_BITXOR | LBP_BITAND | LBP_SHIFT | LBP_PLUS | LBP_TIMES | LBP_UNARY | LBP_POWER | LBP_INDEX) & LBP_FORCE) != 0, "LBP levels must be even"
.const LBP_DICT    = $80     // lbp_table flag: `<` `>` `<<` `>>` — no binding
                             // power directly inside a dict literal (_lbp_cur)

// -----------------------------------------------------------------------------
// parser_eval — top-level entry: lex + parse + evaluate a TYPE_STR source.
//   in:   1 handle on RS = TYPE_STR source.
//   out:  RV = handle of the LAST expression's value, or NONE for empty
//         source. Multiple newline-separated statements are evaluated in
//         order; the result of the last one is returned.
//
// Sets up a fresh root scope (TYPE_DICT) at start. Both source and scope
// are RS-rooted for the duration of the body so neither is reaped by GC
// triggered by intermediate allocations.
// V4' wrapper.
// -----------------------------------------------------------------------------
parser_eval:
    preamble_args(1, 0)

    // Source is on RS top from the caller. lexer_init reads it without
    // consuming (preamble_args(0, 0) — see lexer.asm).
    jsr lexer_init

    // Allocate the program's root scope and push it on RS as the second
    // root. Cache the handle in BOTH CURRENT_SCOPE (current) and ROOT_SCOPE
    // (immutable parent target). Function calls below will swap CURRENT_SCOPE
    // but always use ROOT_SCOPE as the new local scope's parent.
    jsr scope_new_root            // RS: [source, root_scope]

    // Free-function builtins are resolved through `builtin_lookup`'s
    // generated name table (Admiral-style). No scope registration needed.

    // Default result if source is empty: NONE.
    lda #<NONE
    sta RV
    lda #>NONE
    sta RV+1

_pe_loop:
    // Skip leading NEWLINE / INDENT / DEDENT tokens between statements.
    // (At top level, INDENT/DEDENT shouldn't appear in well-formed source,
    // but tolerate them for robustness — Stage 8b's suite parser will
    // care more.)
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    beq _pe_advance
    cmp #TK_INDENT
    beq _pe_advance
    cmp #TK_DEDENT
    beq _pe_advance
    cmp #TK_EOF
    beq _pe_done

    // Parse one statement (dispatches keywords / expression-as-statement).
    jsr parser_stmt
    jmp _pe_loop

_pe_advance:
    jsr lexer_next
    jmp _pe_loop

_pe_done:
    jmp postamble

// -----------------------------------------------------------------------------
// parser_exec — like parser_eval, but reuses an already-set-up scope owned
// by the caller. Used by the REPL so user-defined names persist across
// successive `print x` / `x = …` turns.
//
// Caller contract (REPL):
//   1. Has allocated a TYPE_DICT and rs_push'd it as a permanent root.
//   2. Has set CURRENT_SCOPE / ROOT_SCOPE to that handle.
//   3. rs_push'd the source TYPE_STR for this turn.
//   4. jsr parser_exec.
//
// On return, the source has been consumed; the scope handle is still on RS
// (rooted by the REPL across turns). RV holds the last statement's value or
// NONE.
// V4' wrapper.
// -----------------------------------------------------------------------------
parser_exec:
    preamble_args(1, 0)

    jsr lexer_init                  // reads RS top = source

    lda #0
    sta METHOD_RECEIVER
    sta METHOD_RECEIVER+1

    lda #<NONE
    sta RV
    lda #>NONE
    sta RV+1

_pex_loop:
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    beq _pex_advance
    cmp #TK_INDENT
    beq _pex_advance
    cmp #TK_DEDENT
    beq _pex_advance
    cmp #TK_EOF
    beq _pex_done

    jsr parser_stmt
    jsr ctrl_unwrap_rv              // RETURN ends the body; RV = its value
    bcc _pex_loop
    jmp postamble

_pex_advance:
    jsr lexer_next
    jmp _pex_loop

_pex_done:
    jmp postamble

// -----------------------------------------------------------------------------
// ctrl_unwrap_rv — RV = a statement's result. Plain value → C=0, RV intact.
// TYPE_CTRL return (O_LEN=2) → RV = the returned value, C=1. TYPE_CTRL
// break/continue (O_LEN=0) outside any loop → ERR_LEX. Shared by function
// bodies (_llp_str_call) and parser_exec (REPL turns, EXEC, task bodies —
// so a task's RETURN reaches its result channel). Clobbers A,Y,W0,W2.
// -----------------------------------------------------------------------------
ctrl_unwrap_rv:
    jsr rv_to_w0
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_CTRL
    beq !+
    clc
    rts
!:
    jsr block_w0_to_w2           // W2 = block; A = O_LEN low, Y = 0
    cmp #2
    beq !+
    jmp panic_lex                   // stray break/continue
!:
    ldy #O_HEADER
    lda (W2),y
    sta RV
    iny
    lda (W2),y
    sta RV+1
    sec
    rts

// -----------------------------------------------------------------------------
// parser_stmt — parse one statement. Pure trampoline: indexes the std_lo /
// std_hi tables by the current token kind and tail-jumps via the rts trick
// to the matching `stmt_*` routine. Mirrors the lexer's handler dispatch
// (`lexer_next`) and Admiral's STD-table pattern (parser.dasm16:1).
//
// **Not V4'-wrapped.** Each `stmt_*` handler is itself V4' and does its
// own preamble/postamble; its rts returns directly to parser_stmt's caller.
// Total dispatch overhead: 9 bytes regardless of how many statement kinds
// we add.
// -----------------------------------------------------------------------------
parser_stmt:
    // Break requests (RUN/STOP on this task's console, KILL) are polled at
    // every statement boundary: t_brk[ts_cur] set → ERR_BREAK lands in the
    // panic chain (panic_break consumes the request) and the REPL recovers
    // via the existing snapshot. Long inner loops in builtins won't break
    // here — they don't re-enter parser_stmt — but tight user-level loops
    // do every iteration.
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
    ldx LEX_TOKEN_KIND
    cpx #TK_IF
    bcs !+
    ldx #TK_ELIF                   // below the keywords: an expression statement
!:
    lda std_hi,x
    pha
    lda std_lo,x
    pha
    rts                            // → handler (table holds label-1)

// -----------------------------------------------------------------------------
// The statement handlers below run with NO frame ("statement context"): the
// callers of parser_stmt — parser_eval, parser_exec, parser_suite and a
// function body's loop — keep nothing in W0..W3 / B0..B7 across it, and a
// handler leaves RS and FS as it found them. A statement that nests (a
// suite) goes through parser_suite, which is V4'. The loops (stmt_while,
// stmt_for) and the rare ones (del, import, print, cls) keep their frames.
//
// stmt_expression — default STD: evaluate an expression statement. It is
// expr_value_0 itself.
// -----------------------------------------------------------------------------
.label stmt_expression = expr_value_0

// -----------------------------------------------------------------------------
// stmt_pass — `pass` keyword. Consume token; return NONE.
// -----------------------------------------------------------------------------
stmt_pass:
    jsr lexer_next
    jmp rv_none

// -----------------------------------------------------------------------------
// stmt_break / stmt_continue — consume the keyword; return the CTRL sentinel.
// -----------------------------------------------------------------------------
stmt_break:
    jsr lexer_next
    lda #<CTRL_BREAK
    ldx #>CTRL_BREAK
    jmp _rv_set_ax

stmt_continue:
    jsr lexer_next
    lda #<CTRL_CONTINUE
    ldx #>CTRL_CONTINUE
    jmp _rv_set_ax

// -----------------------------------------------------------------------------
// stmt_return — `return [expr]`. Allocates a TYPE_CTRL handle with O_LEN=2
// whose payload holds the return-value handle (or NONE if no expression).
//
// Distinguishing CTRL_BREAK / CTRL_CONTINUE / CTRL_RETURN at runtime: the
// break/continue statics have O_LEN=0; return handles have O_LEN=2 with a
// value handle in the payload. Callers (call dispatcher) check O_LEN.
// -----------------------------------------------------------------------------
stmt_return:
    jsr lexer_next                  // consume `return`

    // No-value variant: `return` followed by NEWLINE / DEDENT / EOF.
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    beq _sret_no_value
    cmp #TK_DEDENT
    beq _sret_no_value
    cmp #TK_EOF
    beq _sret_no_value

    jsr expr_value_0  // force to a concrete value
    jmp _sret_have_value

_sret_no_value:
    lda #<NONE
    sta RV
    lda #>NONE
    sta RV+1

_sret_have_value:
    // Wrap RV in a TYPE_CTRL handle. Root the value first since alloc may GC.
    rs_push(RV)
    lda #2
    sta ALLOC_SIZE
    lda #0
    sta ALLOC_SIZE+1
    lda #TYPE_CTRL
    sta ALLOC_TYPE
    jsr alloc                       // RV = new TYPE_CTRL handle

    // Write payload[0..1] = the saved value (pop from RS).
    rs_pop(W1)
    jsr deref_RV_to_W2
    ldy #0
    lda W1
    sta (W2),y
    iny
    lda W1+1
    sta (W2),y
    rts

// -----------------------------------------------------------------------------
// stmt_del — `del NAME` or `del NAME[expr]`.
//   Plain `del NAME`: removes the binding from the current scope dict
//   (CURRENT_SCOPE). Subsequent reads of NAME walk the parent chain.
//   `del NAME[expr]`: scope_get(NAME) → container, then remove `expr` from
//   it. LIST → array_del at integer index. DICT → binary-search the key,
//   then array_del. Other types (TUPLE etc.) panic ERR_TYPE.
// Missing key/name → ERR_LEX.
// V4' wrapper. RV = NONE on success.
// -----------------------------------------------------------------------------
stmt_del:
    preamble_args(0, 0)
    jsr lexer_next                  // consume `del`

    lda LEX_TOKEN_KIND
    cmp #TK_NAME
    beq _sd_have_name
    jmp panic_lex
_sd_have_name:
    jsr lexer_get_token_as_string   // RV = name TYPE_STR
    rs_push(RV)                     // RS: [name]
    jsr lexer_next                  // consume name

    // Branch: subscript form `del NAME[...]` or plain `del NAME`?
    lda LEX_TOKEN_KIND
    cmp #TK_LBRACK
    beq _sd_subscript

    // Plain `del NAME`: bin-search CURRENT_SCOPE for the name handle, then
    // array_del that slot. Name is currently at RS top.
    rs_pop(W1)                      // W1 = name; RS: []
    rs_push(CURRENT_SCOPE)           // RS: [scope_dict]
    rs_peek(W0)                     // W0 = scope_dict
    jsr dict_search                 // A = hit/miss; RV = index on hit
    bne _sd_remove
    // Miss → name not bound in current scope.
    jmp panic_name

_sd_subscript:
    jsr scope_get                   // consumes name; RV = container

    lda #TK_LBRACK
    jsr lexer_advance               // consume `[`

    rs_push(RV)                     // RS: [container]
    jsr expr_value_comma  // force index/key

    lda #TK_RBRACK
    jsr lexer_advance               // consume `]`

    // Dispatch on container type.
    jsr rs_peek_w0_type
    cmp #TYPE_LIST
    beq _sd_list_del
    cmp #TYPE_DICT
    beq _sd_dict_del
    jmp panic_type

_sd_list_del:
    // W0 = container (peeked above), RV = index: an INT, counted from the
    // end when negative, checked against the length (ERR_INDEX).
    lda RV
    sta W1
    lda RV+1
    sta W1+1
    jsr array_index                  // B5:B6 = index
    fs_push(B5)
    jsr array_del                   // consumes container + index
    jmp _sd_done

_sd_dict_del:
    // Find key index via binary search.
    rs_peek(W0)                     // dict
    lda RV
    sta W1
    lda RV+1
    sta W1+1                        // W1 = key
    jsr dict_search                 // A = 1 hit / 0 miss; RV = index on hit
    bne _sd_remove
    jmp panic_index                 // no such key
_sd_remove:
    // RS top = the dict (a scope is one too), RV = the entry's index.
    fs_push(RV)
    jsr array_del                   // consumes dict + index
    // fall through

_sd_done:
    jmp postamble_return_none

// -----------------------------------------------------------------------------
// parser_suite — parse the body of a block.
//   Block form: INDENT stmt* DEDENT — runs each statement until matching
//   DEDENT (or EOF), consumes the DEDENT.
//   Inline form: a single simple statement on the same line as the header
//   colon, e.g. `for x in [1,2,3]: print x`. Caller has consumed the `:`
//   (and any newline if a block follows). If the next token is not INDENT
//   we take the inline path — parse one statement and return.
// V4' wrapper. RV is the value of the LAST statement in the suite (mostly
// for symmetry — control-flow contexts ignore it).
// -----------------------------------------------------------------------------
parser_suite:
    preamble_args(0, 0)
    lda LEX_TOKEN_KIND
    cmp #TK_INDENT
    beq _psu_block
    // Inline body — one simple statement, then return.
    jsr parser_stmt
    jmp postamble

_psu_block:
    jsr lexer_next                  // consume INDENT

_psu_loop:
    lda LEX_TOKEN_KIND
    cmp #TK_DEDENT
    beq _psu_done
    cmp #TK_EOF
    beq _psu_done_no_dedent
    cmp #TK_NEWLINE
    bne _psu_stmt
    jsr lexer_next                  // skip blank line in body
    jmp _psu_loop

_psu_stmt:
    jsr parser_stmt                 // RV = stmt result (might be a CTRL sentinel)

    // If RV is TYPE_CTRL, exit suite early — caller (loop / if) handles.
    // Save RV before any further allocation could clobber it.
    lda RV
    sta W2                           // W2 = RV (preserved across this block)
    lda RV+1
    sta W2+1
    ldy #H_TYPE
    lda (W2),y
    cmp #TYPE_CTRL
    beq _psu_skip_rest

    // Consume trailing NEWLINE if present.
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    bne _psu_loop
    jsr lexer_next
    jmp _psu_loop

_psu_skip_rest:
    // Control sentinel hit. Skip remaining suite tokens up to and including
    // the matching DEDENT (initial depth = 1, since INDENT was consumed at
    // top). RV must be preserved.
    lda #1
    sta B5                           // B5 = nesting depth (we're inside)
_psu_sk_loop:
    lda LEX_TOKEN_KIND
    cmp #TK_EOF
    beq _psu_sk_restore_rv
    cmp #TK_INDENT
    beq _psu_sk_indent
    cmp #TK_DEDENT
    beq _psu_sk_dedent
    jsr lexer_next
    jmp _psu_sk_loop
_psu_sk_indent:
    inc B5
    jsr lexer_next
    jmp _psu_sk_loop
_psu_sk_dedent:
    dec B5
    jsr lexer_next
    lda B5
    bne _psu_sk_loop
_psu_sk_restore_rv:
    // Re-establish RV from W2 (in case anything in the loop touched it).
    lda W2
    sta RV
    lda W2+1
    sta RV+1
    jmp postamble                    // skip the regular DEDENT-consume

_psu_done:
    jsr lexer_next                  // consume DEDENT
_psu_done_no_dedent:
    jmp postamble

// -----------------------------------------------------------------------------
// skip_suite — advance the lexer past a suite without evaluating it: the
// untaken arms of `if`/`elif`/`else`, a loop's body when it ends.
//
// A block (the current token is its INDENT) is skipped as text by the lexer,
// up to and including its closing DEDENT. An inline body is skipped token by
// token up to (not including) the statement-ending NEWLINE / EOF — where a
// normal parser_stmt run on it would leave the lexer.
// Leaf: W0-W3 and B0-B7 are not touched. Clobbers A, X, Y.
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

// -----------------------------------------------------------------------------
// stmt_if — `if cond: body [elif cond: body]* [else: body]`.
// Uses `branch_taken` (B7) to ensure exactly one body runs. Statement
// context, no frame.
// -----------------------------------------------------------------------------
stmt_if:
    jsr lexer_next                  // consume `if`
    lda #0
    sta B7                          // B7 = "branch_taken": the one register
                                    // that survives expr_sub / skip_expr_a
                                    // (and parser_suite, which is V4')

_sif_main_clause:
    // Just consumed `if` or `elif`. Once a branch has been taken (B7 != 0)
    // a later arm's condition is only SKIPPED: `expression` evaluates as it
    // parses (calls, operators), so running it would execute side effects
    // and raise errors of an arm that is not selected. The skip paths
    // (skip_expression, skip_suite) leave RV alone, so the taken body's
    // result — possibly a control sentinel — survives to the end of the chain.
    lda B7
    beq !+
    lda #0
    jsr skip_expr_a
    jmp _sif_cond_parsed
!:
    lda #0
    jsr expr_sub_value              // RV = condition value
_sif_cond_parsed:

    lda #TK_COLON
    jsr lexer_advance               // consume `:`

    // Optional NEWLINE before the suite.
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    bne _sif_no_nl1
    jsr lexer_next
_sif_no_nl1:

    // Earlier branch already taken? Skip this body unconditionally.
    lda B7
    bne _sif_skip

    // Test truthy(cond).
    jsr rv_to_w0
    jsr val_truthy
    beq _sif_skip

    // Truthy: run the suite, mark branch taken.
    jsr parser_suite
    inc B7
    bne _sif_check_more             // always

_sif_skip:
    jsr skip_suite

_sif_check_more:
    // After the suite, look for `elif` / `else`. NEWLINEs between blocks
    // are consumed by parser_suite's DEDENT-trailing logic, but a stray
    // one might appear; skip it.
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    bne _sif_check_kw
    jsr lexer_next
    jmp _sif_check_more
_sif_check_kw:
    cmp #TK_ELIF
    bne _sif_check_else
    jsr lexer_next                  // consume `elif`
    jmp _sif_main_clause
_sif_check_else:
    cmp #TK_ELSE
    bne _sif_done
    jsr lexer_next                  // consume `else`
    lda #TK_COLON
    jsr lexer_advance
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    bne _sif_no_nl2
    jsr lexer_next
_sif_no_nl2:
    lda B7
    bne _sif_skip_else
    jsr parser_suite
    jmp _sif_done
_sif_skip_else:
    jsr skip_suite

_sif_done:
    // Propagate body's RV if it's a control sentinel (break/continue need
    // to bubble up through if-statements). Otherwise return NONE — `if` is
    // a statement, not an expression.
    jsr rv_to_w0
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_CTRL
    beq _sif_propagate
    jmp rv_none
_sif_propagate:
    rts

// -----------------------------------------------------------------------------
// stmt_while — `while cond: body`. Re-evaluates cond each iteration via
// lexer save/restore; the cond expression and body source are re-lexed
// each pass.
// -----------------------------------------------------------------------------
stmt_while:
    preamble_args(0, 0)
    jsr lexer_next                  // consume `while`

    jsr lexer_save                  // the cond position: a snapshot on FS,
                                    // kept until the loop ends
_swh_loop:
    // Eval cond.
    jsr expr_value_0  // RV = cond value

    lda #TK_COLON
    jsr lexer_advance               // consume `:`
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    bne _swh_no_nl
    jsr lexer_next
_swh_no_nl:

    // Test truthy.
    jsr rv_to_w0
    jsr val_truthy
    beq _swh_exit

    // Truthy: run body.
    jsr parser_suite                // RV = result or CTRL sentinel

    // Check for break / continue.
    jsr rv_to_w0
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_CTRL
    bne _swh_iterate                // not control → normal iteration

    // CTRL sentinel — distinguish BREAK / CONTINUE / RETURN by handle identity.
    // BREAK and CONTINUE are static singletons; anything else with TYPE_CTRL
    // is a RETURN sentinel (wrapping a value with O_LEN=2) and must propagate
    // up unchanged so the enclosing function call frame can unwrap it.
    lda RV
    cmp #<CTRL_BREAK
    bne _swh_check_continue
    lda RV+1
    cmp #>CTRL_BREAK
    bne _swh_check_continue
    // CTRL_BREAK: pop save, exit loop, RV → NONE via _swh_done.
    jsr lexer_drop
    jmp _swh_done

_swh_check_continue:
    lda RV
    cmp #<CTRL_CONTINUE
    bne _swh_propagate
    lda RV+1
    cmp #>CTRL_CONTINUE
    beq _swh_iterate
    // CTRL_CONTINUE: rewind to cond, re-iterate.

_swh_propagate:
    // RETURN (or any other unrecognised CTRL): drop the lexer save and exit
    // with RV still holding the sentinel so it bubbles up.
    jsr lexer_drop
    jmp postamble

_swh_iterate:
    // Normal completion: rewind to cond, re-iterate.
    jsr lexer_reload
    jmp _swh_loop

_swh_exit:
    // Falsy: discard save, skip body.
    jsr lexer_drop
    jsr skip_suite

_swh_done:
    jmp postamble_return_none

// -----------------------------------------------------------------------------
// stmt_for — `for VAR in EXPR: body`. EXPR may be LIST / TUPLE / DICT.
// LIST/TUPLE iterate by integer index 0..len-1, binding VAR to each element.
// DICT iterates over keys (Python convention): for each entry tuple
// [key, value] in the payload, VAR is bound to `key`.
//
// RS layout maintained throughout: [..., var_name, container]. Both are
// rooted (var_name is a TYPE_STR, container is a LIST / TUPLE / DICT).
//
// Index counter is 16-bit in B5 (lo) + B7 (hi). Containers can have up to
// 65535 elements, and `range(N)` for any N>255 is a common case.
// B4 selects iteration mode (0=LIST/TUPLE, 1=DICT, 2=STR).
// B6 is a "body_entered" flag (1 once parser_suite has run, so _sfor_done
// knows whether the lexer is past the body or still at its start).
// -----------------------------------------------------------------------------
stmt_for:
    preamble_args(0, 0)
    jsr lexer_next                  // consume `for`

    jsr parse_for_target            // RV = TYPE_NAME or TYPE_TUPLE of targets
    rs_push(RV)                     // RS: [..., target]

_sfor_target_ready:
    lda #TK_IN
    jsr lexer_advance               // consume `in`

    // Container expression.
    jsr expr_value_0  // RV = forced container value
    rs_push(RV)                     // RS top = container

    // Detect container kind for the loop body. B4 selects iter mode:
    //   0 = LIST/TUPLE — element is the slot value.
    //   1 = DICT       — element is the (key, value) entry tuple (bind whole).
    //   2 = STR        — fetch payload byte and alloc a fresh 1-char STR.
    lda #0
    sta B4
    ldy #H_TYPE
    lda (RV),y
    cmp #TYPE_DICT
    bne _sfor_check_str
    lda #1
    sta B4
    jmp _sfor_kind_done
_sfor_check_str:
    cmp #TYPE_STR
    bne !+
    lda #2
    sta B4
    bne _sfor_kind_done             // always
!:
    cmp #TYPE_LIST
    beq _sfor_kind_done
    cmp #TYPE_TUPLE
    beq _sfor_kind_done
    jmp panic_type                  // nothing else can be iterated
_sfor_kind_done:

    lda #TK_COLON
    jsr lexer_advance
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    bne _sfor_no_nl
    jsr lexer_next
_sfor_no_nl:

    // Save lexer state at start of body so each iteration re-lexes.
    jsr lexer_save

    // Counters: B5:B7 = 16-bit index, B6 = "body_entered" flag (so we know
    // whether the lexer is currently past-body vs at-body-start when exiting).
    lda #0
    sta B5
    sta B6
    sta B7

_sfor_loop:
    // Bounds check: if index >= len(container), exit. Read O_LEN as 16-bit
    // directly from the container (array_len would only return the low byte
    // and stop us at iteration 244 for range(500)).
    rs_peek_at(W0, 0)               // W0 = container handle
    jsr deref_W0_to_W2              // A:X = O_LEN
    cpx B7
    bcc !exit+                      // hi(len) < hi(idx) → exit
    bne _sfor_in_bounds             // hi(len) > hi(idx) → continue
    cmp B5
    bcc !exit+                      // lo(len) < lo(idx) → exit
    bne _sfor_in_bounds             // lo(len) > lo(idx) → continue
!exit:
    jmp _sfor_done                  // len == idx → exit
_sfor_in_bounds:

    // Dispatch on container kind (B4).
    lda B4
    cmp #2
    beq _sfor_str_iter

    // LIST / TUPLE / DICT path: container[index]. The index was just
    // checked against O_LEN, so the unchecked leaf will do — no frame.
    // For dicts, the element is the (key, value) entry tuple — `assign` will
    // unpack it into a tuple-LHS target or bind it whole to a single name.
    lda B5
    ldx B7
    jsr array_at_w                  // A:X = element (W0 = container)
    jsr _rv_set_ax
    jmp _sfor_bind

_sfor_str_iter:
    // String iteration: fetch container.payload[B7:B5] (one byte), then alloc
    // a fresh 1-char TYPE_STR with that byte as the payload. The container is
    // RS-rooted so it survives any GC the alloc triggers. W2 is mutated as a
    // scratch ptr; not reused after the read.
    rs_peek_at(W0, 0)
    jsr deref_W0_to_W2              // W2 = container payload
    clc
    lda W2
    adc B5
    sta W2
    lda W2+1
    adc B7
    sta W2+1
    ldy #0
    lda (W2),y
    pha                             // save char across alloc

    lda #1
    sta ALLOC_SIZE
    lda #0
    sta ALLOC_SIZE+1
    jsr alloc_str                       // RV = new 1-byte TYPE_STR; O_LEN = 1.

    ldy #H_PTR
    lda (RV),y
    sta W3
    iny
    lda (RV),y
    sta W3+1
    ldy #O_HEADER
    pla
    sta (W3),y                      // payload[0] = char

_sfor_bind:

    // assign(target, RV) — handles single-name (TYPE_NAME → scope_set) and
    // tuple-LHS (TYPE_TUPLE → recursive arity-checked unpack) uniformly.
    // Target is at RS slot 1 (container is at slot 0).
    jsr rs_over  // W0 = target (TYPE_NAME or TYPE_TUPLE)
    rs_push(RV)
    jsr assign                      // consumes 2

    // Back to the body position; the snapshot stays for the next iteration.
    jsr lexer_reload

    // Run body.
    lda #1
    sta B6                          // mark body entered (lexer will end past body)
    jsr parser_suite                // RV = result or CTRL sentinel

    // Check for break/continue.
    jsr rv_to_w0
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_CTRL
    bne _sfor_step

    // Distinguish BREAK / CONTINUE / RETURN by handle identity. BREAK and
    // CONTINUE are static singletons; anything else with TYPE_CTRL is a
    // RETURN sentinel that must propagate up unchanged.
    lda RV
    cmp #<CTRL_BREAK
    bne _sfor_check_continue
    lda RV+1
    cmp #>CTRL_BREAK
    beq _sfor_done
    // CTRL_BREAK: exit loop normally.

_sfor_check_continue:
    lda RV
    cmp #<CTRL_CONTINUE
    bne _sfor_propagate
    lda RV+1
    cmp #>CTRL_CONTINUE
    beq _sfor_step
    // CTRL_CONTINUE: step to next iter.

_sfor_propagate:
    // RETURN (or any other unrecognised CTRL): drop the lexer save and exit
    // with RV still holding the sentinel.
    jsr lexer_drop
    jmp postamble

_sfor_step:
    inc B5
    bne !next+
    inc B7
!next:
    jmp _sfor_loop

_sfor_done:
    jsr lexer_drop                  // pop the active save
    lda B6
    bne _sfor_done_post_body        // we entered body → lexer past body
    jsr skip_suite                  // never entered → still at body start

_sfor_done_post_body:
    jmp postamble_return_none

// -----------------------------------------------------------------------------
// parse_for_target — parse a `for` loop's lvalue target. Recognizes
// comma-separated atoms; each atom is either TK_NAME or `( inner )`.
// Returns RV = TYPE_NAME (single) or TYPE_TUPLE (multi). Stops at TK_IN /
// TK_RPAREN / TK_COLON. Cannot reuse `expression` because TK_IN binds as a
// LED (membership test) at any usable rbp.
// V4'.
// -----------------------------------------------------------------------------
parse_for_target:
    preamble_args(0, 0)

    jsr parse_for_atom              // RV = first atom (NAME or nested TUPLE)
    rs_push(RV)
    lda #1
    sta B0                          // B0 = atom count

_pft_loop:
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _pft_done
    jsr lexer_next                  // consume `,`
    jsr parse_for_atom
    rs_push(RV)
    inc B0
    jmp _pft_loop

_pft_done:
    lda B0
    cmp #1
    bne _pft_build_tuple

    // Single atom — RV already holds it (last assignment from parse_for_atom).
    jmp postamble_peek_rv           // re-load (defensive: postamble preserves RV
                                    //  but rs_pop would shift RSP)

_pft_build_tuple:
    // Allocate a tuple of size B0 with the atoms as payload.
    lda B0
    ldx #TYPE_TUPLE
    jsr _array_alloc_init           // RV = tuple, payload zeroed
    rs_push(RV)                     // root for the fill loop
    jsr rv_to_w0

    lda #0
    sta B1
_pft_pack:
    lda B1
    cmp B0
    beq _pft_packed
    sec
    lda B0
    sbc B1                          // depth = N - i (tuple at depth 0)
    asl
    tay
    jsr rs_peek_at_w1               // W1 = atom[i]
    lda B1
    jsr tuple_set_leaf
    inc B1
    jmp _pft_pack
_pft_packed:
    // RV still = tuple; postamble preserves it and sweeps RS roots.
    jmp postamble

// -----------------------------------------------------------------------------
// parse_for_atom — single target atom: TK_NAME → TYPE_NAME, or `( inner )`
// → recursive parse_for_target inside parens.
// V4'.
// -----------------------------------------------------------------------------
parse_for_atom:
    preamble_args(0, 0)

    lda LEX_TOKEN_KIND
    cmp #TK_NAME
    beq _pfa_name
    cmp #TK_LPAREN
    beq _pfa_paren
    jmp panic_lex

_pfa_name:
    jsr lexer_get_token_as_string   // RV = TYPE_STR (mutate to TYPE_NAME below)
    ldy #H_TYPE
    lda #TYPE_NAME
    sta (RV),y
    jmp _lex_next_post

_pfa_paren:
    jsr lexer_next                  // consume `(`
    jsr parse_for_target            // RV = inner target
    lda #TK_RPAREN
    jsr lexer_advance               // consume `)`
    jmp postamble

// -----------------------------------------------------------------------------
// stmt_cls — `cls` keyword. Clears the screen and homes the cursor; returns
// NONE. Same effect as `cls()` but without the no-op parens — chosen as a
// statement keyword (like `print`) because it's the most-used REPL command.
// -----------------------------------------------------------------------------
stmt_cls:
    preamble_args(0, 0)
    jsr lexer_next                  // consume `cls`
    jsr screen_clear
    jmp postamble_return_none

// -----------------------------------------------------------------------------
// stmt_import — `import expr`: the library file named by expr (a STR) is
// loaded into the system dict SYS (KROOT_SYS) under that name, unless SYS
// already holds it. Every scope sees SYS (scope_find), so `IMPORT "EDIT"` then
// `EDIT(...)` works in any task, and all tasks share one copy. One
// statement, so check + load + store are atomic against task switches.
// -----------------------------------------------------------------------------
stmt_import:
    preamble_args(0, 0)
    jsr lexer_next                  // consume `import`
    jsr expr_value_0  // RV = name
    jsr rs_push_rv                  // RS: [name]
    jsr import_rs
    jmp postamble_return_none

// -----------------------------------------------------------------------------
// import_rs — IMPORT's body, shared with the boot path (shell_main): load the
// library named by the TYPE_STR on RS into SYS unless it is there already.
//   in:  1 handle on RS = name (consumed).  out: RV = NONE. May GC.
// V4' wrapper.
// -----------------------------------------------------------------------------
import_rs:
    preamble_args(1, 0)             // RS: [name] (rooted across sys_dict)
    jsr sys_dict                    // W0 = SYS
    rs_pop(RV)                      // RV = name
    rs_push(W0)                     // RS: [SYS]
    jsr rs_push_rv                  // RS: [SYS, name]
    rs_push(W0)
    jsr rs_push_rv                  // RS: [SYS, name, SYS, name]
    jsr dict_get                    // consumes 2; RV = value or MISSING
    lda RV
    cmp #<MISSING
    bne _ir_done
    lda RV+1
    cmp #>MISSING
    bne _ir_done                    // already imported
    rs_peek(W0)                     // W0 = name
    jsr load_w0                     // RV = the library (may GC; all rooted)
    jsr rs_push_rv                  // RS: [SYS, name, lib]
    jsr dict_set                    // consumes 3
_ir_done:
    jmp postamble_return_none

// -----------------------------------------------------------------------------
// stmt_print — `print [expr [, expr]*]`. Evaluates each comma-separated
// argument left-to-right, prints them with a single space between, then
// emits a trailing newline. Returns NONE. Mirrors DCPU's `std_print` shape
// (`print 1, 2` → "1 2") rather than printing the comma-built tuple's repr.
//
// Top-level commas are kept as loop separators by passing rbp = LBP_COMMA
// to expression(), which makes the comma LED stop binding (lbp == rbp →
// done). Parenthesized tuples like `print (1, 2)` are unaffected: nud_lparen
// handles the inner commas itself, so expression() returns one tuple value
// that we render via the normal tuple repr path.
// -----------------------------------------------------------------------------
stmt_print:
    preamble_args(0, 0)
    jsr lexer_next                  // consume `print`

_sp_loop:
    // End-of-statement → emit trailing newline and exit.
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    beq _sp_done
    cmp #TK_EOF
    beq _sp_done

    // Parse + print one argument.
    jsr expr_value_comma  // RV = forced value
    rs_push(RV)
    jsr print_value                 // consumes 1 arg

    // Comma → emit a separator space and parse the next argument.
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _sp_done
    jsr lexer_next                  // consume `,`
    // BASIC-style trailing comma: `PRINT X,` suppresses the newline (and
    // the separator space) — lets code place text without the implicit
    // newline scrolling the bottom row.
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    beq _sp_no_nl
    cmp #TK_EOF
    beq _sp_no_nl
    lda #$20                         // PETSCII space
    jsr screen_put_char
    jmp _sp_loop

_sp_done:
    lda #$0D
    jsr screen_put_char             // newline
_sp_no_nl:
    jmp postamble_return_none

// -----------------------------------------------------------------------------
// expression — Pratt's expression(rbp). Dispatches NUD then loops on LED.
//   in:   B7 = rbp (right-binding power; 0 for top-level)
//   out:  RV = value handle of the parsed expression.
//
// Three ways in:
//
//   expression   a V4' frame around expr_a: for a caller that keeps
//                registers of its own across the call (led_comma).
//   expr_a       the parser itself, with no frame (A = rbp). It — and every
//                NUD and LED it dispatches — works in the register file of
//                whoever called it: W0..W3 and B0..B7 are scratch, RS comes
//                back as it was. expr_value* are expr_a with the result
//                forced.
//   expr_sub     expr_a for a caller that keeps B7 (A = rbp): B7 waits on
//                the HW stack meanwhile. stmt_if and the call paths keep a
//                flag / a counter there, led_lbrack its rbp.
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

expression:
    preamble_args(0, 0)
    lda B7
    jsr expr_a
    jmp postamble

// skip_expr_a — skip_expression with the rbp in A, from expression context
// or from a body that keeps something in B7: B7 comes back as it was.
skip_expr_a:
    ldx B7
    sta B7
    txa
    pha
    jsr skip_expression
    pla
    sta B7
    rts

// -----------------------------------------------------------------------------
// skip_expression — consume tokens spanning one expression at the given rbp,
// without evaluating any of them. Used by led_and / led_or to short-circuit
// the RHS while keeping the lexer position correct.
//
// in:  B7 = rbp (right-binding power; same convention as expression).
// out: lexer advanced past the expression. RV unchanged.
//
// Algorithm: state machine with paren/bracket/curly depth tracking.
//   - NUD phase: consume any prefix unaries (+ - not ~), then consume the
//     base value (atom, open-group → balanced skip, or `<` → dict literal).
//   - LED phase: while lbp[current] > rbp at depth 0, consume the LED
//     trigger and re-enter NUD phase. `(` and `[` as LEDs (call / subscript)
//     descend into balanced-skip; `.` consumes the following NAME.
//
// Limitations: does NOT recognize `name = rhs`, `obj.name = rhs`, or
// `obj[i] = rhs` as expression forms. These bind only as the syntax of
// nud_name / led_dot / led_lbrack and would parse as their assignment forms
// during normal evaluation. In skip mode the `=` token has lbp=0 and would
// terminate the skip. For our use (RHS of `and`/`or`) this is fine: Python
// rejects `x and y = 5`, and `(y = 5)` is correctly handled by the depth
// tracker because the `=` is inside parens.
// V4'.
// -----------------------------------------------------------------------------
skip_expression:
    preamble_args(0, 0)

    lda B7
    sta B6                            // B6 = our rbp (preserved across skip)
    lda #0
    sta B5                            // B5 = depth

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
    beq _skipe_eat_prefix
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
    cpx #TK_LCURLY
    beq _skipe_open
    // Plain atom: NAME, INT, FLOAT, STR, TRUE, FALSE, NONE_KW, etc.
    jsr lexer_next
    jmp _skipe_after

_skipe_open:
    inc B5
    jsr lexer_next
    // fall into _skipe_inside

    // ----- balanced-skip while depth > 0 -----
_skipe_inside:
    ldx LEX_TOKEN_KIND
    cpx #TK_EOF
    beq _skipe_done                   // malformed — bail
    cpx #TK_LPAREN
    beq _skipe_inside_open
    cpx #TK_LBRACK
    beq _skipe_inside_open
    cpx #TK_LCURLY
    beq _skipe_inside_open
    cpx #TK_RPAREN
    beq _skipe_inside_close
    cpx #TK_RBRACK
    beq _skipe_inside_close
    cpx #TK_RCURLY
    beq _skipe_inside_close
    jsr lexer_next
    jmp _skipe_inside
_skipe_inside_open:
    inc B5
    jsr lexer_next
    jmp _skipe_inside
_skipe_inside_close:
    dec B5
    jsr lexer_next
    lda B5
    bne _skipe_inside
    // depth back to 0 — return to LED phase.
    // fall into _skipe_after

    // ----- LED phase: terminator check + dispatch -----
_skipe_after:
    jsr _lbp_cur                  // X = token kind, A = its lbp
    cmp B6
    bcc _skipe_done
    beq _skipe_done
    cpx #TK_LPAREN
    beq _skipe_open                   // call: balanced ( ... )
    cpx #TK_LBRACK
    beq _skipe_open                   // subscript / slice: balanced [ ... ]
    cpx #TK_DOT
    beq _skipe_dot
    // Ordinary infix: consume op token, parse next operand.
    jsr lexer_next
    jmp _skipe_prefix

_skipe_dot:
    jsr lexer_next                    // consume `.`
    lda LEX_TOKEN_KIND
    cmp #TK_NAME
    bne _skipe_done                   // malformed — bail
    jsr lexer_next                    // consume NAME
    jmp _skipe_after

_skipe_done:
    jmp postamble

    // ----- dict literal: `<` [key `:` value {`,` key `:` value}] `>` -----
    // Mirrors nud_dict_lt: keys and values are skipped as expressions (rbp
    // LBP_COMMA) with the literal's level set, so its own `>` ends a value
    // while a comparison inside brackets does not.
_skipe_dict:
    lda lex_dict_lvl
    sta B4                            // outer literal's level
    ldx lex_pdepth
    inx
    stx lex_dict_lvl
    jsr lexer_next                    // consume `<`
_skipe_dict_loop:
    jsr _skip_layout
    jsr _dict_split_rshift
    lda LEX_TOKEN_KIND
    cmp #TK_EOF
    beq _skipe_dict_end               // malformed — bail
    cmp #TK_GT
    beq _skipe_dict_close
    cmp #TK_COLON
    beq _skipe_dict_sep
    cmp #TK_COMMA
    beq _skipe_dict_sep
    lda #LBP_COMMA
    sta B7
    jsr skip_expression               // a key or a value (eats >= 1 token)
    jmp _skipe_dict_loop
_skipe_dict_sep:
    jsr lexer_next
    jmp _skipe_dict_loop
_skipe_dict_close:
    jsr lexer_next                    // consume `>`
_skipe_dict_end:
    lda B4
    sta lex_dict_lvl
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
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    beq _skl_eat
    cmp #TK_INDENT
    beq _skl_eat
    cmp #TK_DEDENT
    beq _skl_eat
    rts
_skl_eat:
    jsr lexer_next
    jmp _skip_layout

// -----------------------------------------------------------------------------
// cast_common_number_type — promote two RS-top numeric handles to a common
// type. Accepts INT, BOOL (treated as 1-byte int), or FLOAT. Any other
// operand type panics with ERR_TYPE — type-correctness is the caller's
// problem to dispatch around BEFORE calling here.
//
//   in:  RS [a, b] — top is b.
//   out: RS [a', b'] — both same numeric type; possibly new handles.
//
// **Leaf helper, NOT V4'-wrapped.** Calls int_to_float (V4', preserves W/B
// of its caller) but doesn't preserve W/B itself. That's fine: every LED
// using this calls it just before the type dispatch, so no W/B state is
// expected to survive across.
// -----------------------------------------------------------------------------
cast_common_number_type:
    jsr rs_peek2_w0_w1            // a

    // Validate `a`. INT/BOOL → int-side. FLOAT → float-side. Else panic.
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    beq _ccnt_a_int
    cmp #TYPE_BOOL
    beq _ccnt_a_int
    cmp #TYPE_FLOAT
    beq _ccnt_a_float
    jmp _ccnt_type_error

_ccnt_a_int:
    // a is int-shaped. Validate b.
    lda (W1),y
    cmp #TYPE_INT
    beq _ccnt_done                // both int-shaped — no cast
    cmp #TYPE_BOOL
    beq _ccnt_done
    cmp #TYPE_FLOAT
    bne _ccnt_type_error

_ccnt_promote_a:
    // a int-ish, b FLOAT → promote a.
    rs_pop(W1)                    // pop b → W1; RS: [a]
    jsr int_to_float              // consumes top (a); RV = a_float; RS: []
    rs_push(RV)                   // RS: [a_float]
    jmp rs_push_w1                // RS: [a_float, b]

_ccnt_a_float:
    // a is FLOAT. Validate b.
    lda (W1),y
    cmp #TYPE_FLOAT
    beq _ccnt_done                // both FLOAT — no cast
    cmp #TYPE_INT
    beq _ccnt_promote_b
    cmp #TYPE_BOOL
    bne _ccnt_type_error

_ccnt_promote_b:
    // a FLOAT, b int-ish → promote b. b is on top; int_to_float consumes it.
    jsr int_to_float              // RV = b_float; RS: [a]
    rs_push(RV)                   // RS: [a, b_float]
_ccnt_done:
    rts

_ccnt_type_error:
    jmp panic_type

// -----------------------------------------------------------------------------
// cast_common_number_type_optional — like cast_common_number_type, but
// returns without modification (and without panicking) when either operand
// is non-numeric. Used by `<` `<=` `>` `>=` `==` `!=`: val_cmp can compare
// any pair of types (falling back to type-tag order on mismatch and to
// element-wise val_cmp on tuples/lists/dicts), so we only need the
// int↔float coercion when both sides are actually numeric.
// -----------------------------------------------------------------------------
cast_common_number_type_optional:
    jsr rs_peek2_w0_w1
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    beq _ccnto_a_num
    cmp #TYPE_BOOL
    beq _ccnto_a_num
    cmp #TYPE_FLOAT
    beq _ccnto_a_num
    rts                          // a non-numeric → no cast, no panic
_ccnto_a_num:
    lda (W1),y
    cmp #TYPE_INT
    beq _ccnto_delegate
    cmp #TYPE_BOOL
    beq _ccnto_delegate
    cmp #TYPE_FLOAT
    beq _ccnto_delegate
    rts                          // a numeric, b non-numeric → leave as-is
_ccnto_delegate:
    jmp cast_common_number_type

// -----------------------------------------------------------------------------
// infix_eval — shared prologue for every binary LED. Reads the current
// token's LBP from the lbp_table (so we don't hardcode `lda #LBP_PLUS` in
// each LED), advances past the operator, parses+evaluates the RHS, and
// leaves both operands on RS in [LHS, RHS] order.
//
//   in:   RS top = LHS (already pushed by caller). LEX_* at the operator.
//   out:  RS top = RHS, slot 1 = LHS — both values. RV = the RHS.
//
// Expression context (see `expression`): no frame; W0..W3 / B0..B6 do not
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
    rs_peek_at(W0, 1)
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
// Leaf helpers, NOT V4'-wrapped — _str_w0 (in builtins.asm) IS V4'-wrapped
// and saves W/B around the recursive builtin_str. The few register reads
// here happen before that call so we don't depend on register survival.
_lp_coerce_rhs:
    rs_peek(W0)                       // W0 = RHS
    jsr _str_w0                       // RV = str(RHS); RS unchanged net
    rs_pop(W1)                        // discard old RHS handle
    jmp rs_push_rv                    // push coerced; RS: [LHS, str(RHS)]
_lp_coerce_lhs:
    rs_peek_at(W0, 1)                 // W0 = LHS
    jsr _str_w0                       // RV = str(LHS); RS unchanged net
    rs_pop(W1)                        // RHS off the top, hold in W1
    rs_pop(W0)                        // discard old LHS
    rs_push(RV)                       // push coerced LHS
    jmp rs_push_w1                    // restore RHS on top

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
//   `(expr)`      → grouping (just return expr)
//   `(expr,)`     → 1-tuple
//   `(a, b, ...)` → tuple
//
// Trick (mirrors Admiral): build the result as a TYPE_LIST via list_append
// — same payload shape as TYPE_TUPLE — then mutate H_TYPE to TYPE_TUPLE at
// the end. Avoids needing a "tuple grow" primitive.
// Expression context, no frame: `(A+B)*C` costs none. The accumulator of a
// tuple lives on RS.
// -----------------------------------------------------------------------------
nud_lparen:
    jsr lexer_next                // consume '('
    jsr _skip_layout              // newlines OK after `(`

    // Empty `()` → empty tuple.
    lda LEX_TOKEN_KIND
    cmp #TK_RPAREN
    bne _nlp_first
    jsr lexer_next
    lda #0
    jmp tuple_alloc

_nlp_first:
    // Parse first expression at rbp=LBP_COMMA so the comma operator doesn't
    // bind here — we handle commas explicitly below. Elements are kept LAZY
    // (NAME / REF / SUB) so the resulting tuple can serve as either a value
    // (eval forces in-place via _ev_tuple) or an LHS pattern (assign recurses).
    lda #LBP_COMMA
    jsr expr_a                    // RV = first element (lazy ok)
    jsr _skip_layout              // newlines OK before `,` / `)`

    // Next token decides: `)` → grouping; `,` → tuple build.
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    beq _nlp_tuple_mode
    // Grouping — consume `)` and return RV unchanged.
    lda #TK_RPAREN
    jmp lexer_advance

_nlp_tuple_mode:
    // Build a list accumulator with the first element, then loop.
    rs_push(RV)                   // RS: [first]
    lda #0
    jsr list_alloc                // RV = empty list
    // Re-arrange to RS: [list], with first element appended.
    rs_pop(W0)                    // W0 = first; RS: []
    rs_push(RV)                   // RS: [list]
    rs_peek(W1)                   // W1 = list
    rs_push(W1)                   // RS: [list, list]
    rs_push(W0)                   // RS: [list, list, first]
    jsr list_append               // → RS: [list]

_nlp_tloop:
    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _nlp_tclose
    jsr lexer_next                // consume ','
    jsr _skip_layout              // newlines OK after `,`
    // Trailing comma `(a, b,)` is allowed.
    lda LEX_TOKEN_KIND
    cmp #TK_RPAREN
    beq _nlp_tclose
    lda #LBP_COMMA
    jsr expr_a                    // RV = next element (lazy ok — see _nlp_first)
    jsr _skip_layout              // newlines OK before `,` / `)`
    jsr rs_dup  // RS: [list, list]
    rs_push(RV)                   // RS: [list, list, element]
    jsr list_append               // → RS: [list]
    jmp _nlp_tloop

_nlp_tclose:
    lda #TK_RPAREN
    jsr lexer_advance
    // Mutate type tag list → tuple. Same payload layout, no realloc needed.
    rs_peek(W0)
    ldy #H_TYPE
    lda #TYPE_TUPLE
    sta (W0),y
    jmp rs_pop_rv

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
// keys/values, `expression` gives `<` `>` `<<` `>>` no binding power while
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
// INTs are compared by val_cmp's own frameless front.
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
    jsr cast_common_number_type_optional  // promote int↔float; pass through others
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
    jsr rv_to_w0
    jsr val_truthy                // A = 1 / 0
    eor #1
    jmp rv_bool_a

// -----------------------------------------------------------------------------
// led_and / led_or — boolean conjunction / disjunction with Python-style
// short-circuit. The truthiness of LHS is checked BEFORE RHS is parsed; if
// the result is fully determined by LHS, the RHS tokens are skipped (no
// allocation, no calls, no scope writes) via skip_expression.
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
    // For STR membership the needle must also be a TYPE_STR. (Python rejects
    // `1 in "abc"` with TypeError; we follow.)
    rs_peek_at(W0, 1)
    ldy #H_TYPE                       // rs_peek_at clobbered Y
    lda (W0),y
    cmp #TYPE_STR
    bne _lin_type
    // Full-range search: start=0:0, end=$FFFF (sentinel → haystack_len).
    lda #0
    sta B4
    sta B5
    lda #$FF
    sta B6
    sta B7
    jsr str_find_pos                  // consumes 2; RV = position word or $FFFF
    lda RV
    and RV+1
    eor #$FF                          // 0 = not found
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
    jsr lexer_advance                 // consume ']' (anything else: ERR_LEX)
    jmp rs_pop_rv                     // RV = the assembled list

// -----------------------------------------------------------------------------
// led_lparen — `(` as an LED: the LHS is being called.
//
// Built-in functions and methods are NOT first-class values in admiral.
// `nud_name` resolves a builtin's name when it sees the `(` after it and
// hands the impl address over in BUILTIN_FN; `led_dot` dispatches a method
// itself. The callable runtime values are TYPE_STR (a body re-lexed in a
// fresh scope) and TYPE_CODE. Anything else under `(` is a type error.
// -----------------------------------------------------------------------------
led_lparen:
    // LHS dispatch:
    //   TYPE_BUILTIN → BUILTIN_FN from nud_name: a builtin's impl address
    //   TYPE_STR     → body re-lexed in a fresh scope (kwargs)
    //   TYPE_NAME    → a lazy name (`(F)(X)`): builtin table, then its value
    //   TYPE_CODE    → JSR into the byte payload (6 positional args max)
    //   anything else → ERR_TYPE
    // A builtin — the common call — needs no frame: _call_dispatch leaves RS
    // and FS as it found them, and the registers are free here.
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
    preamble_args(1, 0)             // LHS on RS (STR / CODE / NAME)
    jsr rs_peek_w0_type
    cmp #TYPE_STR
    beq _llp_str_prefix
    cmp #TYPE_NAME
    beq _llp_name_call
    cmp #TYPE_CODE
    beq _llp_code_call
    jmp panic_type

_llp_name_call:
    // A lazy name (`(F)(X)`: nud_name hands over a value or BUILTIN_FN).
    // Free-function builtin: try the name table. On hit, drop the name from RS
    // and tail into _call_dispatch (which handles `(`-paren-onward).
    jsr try_builtin_lookup          // A=1 hit (W3=impl_addr, name popped); A=0 miss
    cmp #0
    beq _llp_name_miss
    jsr _call_dispatch              // METHOD_RECEIVER == 0 → free function
    jmp postamble
_llp_name_miss:
    // Not a known builtin — try evaluating the name (in case the user bound
    // a TYPE_STR lambda or a TYPE_CODE handle to it). On a value, dispatch
    // by its actual type.
    jsr eval                        // consumes 1; RV = bound value
    rs_push(RV)                     // RS: [..., value]
    jsr rs_peek_w0_type
    cmp #TYPE_STR
    beq _llp_str_prefix
    cmp #TYPE_CODE
    beq _llp_code_call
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
    // clear, a subsequent `_call_dispatch` (e.g. a `RANGE(...)` call after a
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
    txa
    jsr fs_push_byte_call           // FS: [v2flag]
    fs_push(W0)                     // FS: [v2flag, code handle]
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
    sta W2
    lda W0+1
    sta W2+1
    lda #0
    sta W3
    sta W3+1
    jmp postamble_set_rv_int32

// =============================================================================
// _call_dispatch — helper invoked by `led_lparen` (free-function builtins)
// and `led_dot` (method builtins) after either has resolved the name to an
// impl address. No frame: it clobbers W's/B's freely — B7 included (the arg
// counter) — which is what expression context allows a handler; RS and FS
// are left as they were found.
//
//   in:  W3 = impl address.
//        METHOD_RECEIVER = obj for method calls, 0 for free functions.
//        Lexer positioned at TK_LPAREN.
//        RS = [...] (caller has already consumed the name and any obj LHS;
//                    no callable value sits on RS — _call_dispatch builds
//                    the args tuple and JSRs the impl directly).
//   out: RV = result of impl.
//        RS unchanged from entry.
//        FS unchanged from entry.
//        METHOD_RECEIVER cleared.
//
// Body parses positional args, packs them into a TYPE_TUPLE per V2 calling
// convention (with `me` prepended at slot 0 for methods), then SMC-JSRs to
// the impl. The impl is V4' and consumes the tuple via its own preamble.
//
// Nesting safety: the impl address is fs_push'd on entry so a nested
// `_call_dispatch` invocation (e.g. from a nested arg expression like
// `len(range(n))`) can run without disturbing our pending dispatch.
// =============================================================================
_call_dispatch:
    fs_push(W3)                     // survive nested arg-eval
    jsr lexer_next                  // consume `(`

    lda METHOD_RECEIVER
    sta W0
    lda METHOD_RECEIVER+1
    sta W0+1
    rs_push(W0)                     // RS: [..., me_or_0]
    lda #0
    sta METHOD_RECEIVER
    sta METHOD_RECEIVER+1

    lda #0
    sta B7                          // B7 = arg count while the args are
                                    // parsed (expr_sub keeps B7, nothing else)

    lda LEX_TOKEN_KIND
    cmp #TK_RPAREN
    beq _cd_args_done

_cd_arg_loop:
    jsr expr_sub_value_comma        // RV = forced value
    rs_push(RV)
    inc B7

    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    bne _cd_args_done
    jsr lexer_next
    jmp _cd_arg_loop

_cd_args_done:
    lda B7
    sta B0                          // B0 = arg count
    lda #TK_RPAREN
    jsr lexer_advance

    // --- Pack args into TYPE_TUPLE -------------------------------------------
    // RS now: [..., me_or_0, arg1..argN]. me_or_0 at byte offset 2*B0 from RSP.

    // Read me_or_0 into B2:B3.
    lda B0
    asl
    tay
    lda (RSP),y
    sta B2
    iny
    lda (RSP),y
    sta B3

    // B1 = tuple size: B0 + 1 if method, else B0.
    lda B2
    ora B3
    beq _cd_no_me
    lda B0
    clc
    adc #1
    sta B1
    jmp _cd_have_size
_cd_no_me:
    lda B0
    sta B1

_cd_have_size:
    lda B1
    jsr tuple_alloc                 // RV = tuple
    rs_push(RV)                     // RS: [..., me, args, tuple]

    jsr rv_to_w0

    // For method calls, copy me into slot 0.
    lda B2
    ora B3
    beq _cd_no_me_copy
    lda B2
    sta W1
    lda B3
    sta W1+1
    lda #0
    jsr tuple_set_leaf
_cd_no_me_copy:

    // Copy args into tuple. B5 counts down from B0 to 1; src offset 2*B5
    // (above tuple), dest slot = B1 - B5.
    lda B0
    sta B5
    beq _cd_args_copied
_cd_arg_copy_loop:
    lda B5
    asl
    tay
    lda (RSP),y
    sta W1
    iny
    lda (RSP),y
    sta W1+1

    sec
    lda B1
    sbc B5
    jsr tuple_set_leaf

    dec B5
    bne _cd_arg_copy_loop
_cd_args_copied:

    // Collapse RS: pop tuple, drop (B0+1) words, push tuple.
    rs_pop(W1)
    lda B0
    clc
    adc #1
    asl
    clc
    adc RSP
    sta RSP
    bcc !skip+
    inc RSP+1
!skip:
    rs_push(W1)                     // RS: [..., tuple]

    // --- SMC JSR to impl ----------------------------------------------------
    fs_pop(W3)
    lda W3
    sta _cd_jsr+1
    lda W3+1
    sta _cd_jsr+2
_cd_jsr:
    jmp $0000                       // → impl (consumes tuple via its preamble); RV = result

// --- TYPE_STR: kwargs, body re-lex in fresh scope ---------------------------
//
// Algorithm:
//   1. Save current CURRENT_SCOPE on RS (root).
//   2. Allocate new scope dict, set CURRENT_SCOPE.
//   3. Parse `(name=value, ...)`, scope_set each name→value (now into new scope).
//   4. Save outer lexer state on FS.
//   5. Push body string handle on RS, lexer_init on it.
//   6. Run statement loop until EOF or CTRL_RETURN.
//   7. If CTRL_RETURN, extract its payload as the call's result.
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
    jmp panic_lex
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

    // Default RV = NONE (in case body has no return).
    lda #<NONE
    sta RV
    lda #>NONE
    sta RV+1

_llp_s_stmt_loop:
    lda LEX_TOKEN_KIND
    cmp #TK_NEWLINE
    beq _llp_s_advance
    cmp #TK_INDENT
    beq _llp_s_advance
    cmp #TK_DEDENT
    beq _llp_s_advance
    cmp #TK_EOF
    beq _llp_s_done

    jsr parser_stmt                 // RV = stmt result
    jsr ctrl_unwrap_rv              // RETURN → RV = value, C=1
    bcc _llp_s_stmt_loop
    jmp _llp_s_done

_llp_s_advance:
    jsr lexer_next
    jmp _llp_s_stmt_loop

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
//   - `a[i]` that may be a target (_want_lazy: `=`, `op=`, a tuple item, the
//     end of an unforced expression) gives TYPE_SUB(container, index), which
//     `assign` writes through and `eval` reads — so `(a, lst[0]) = (...)`
//     works like any other target.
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
    // Build TYPE_SUB(container, index).
    rs_push(RV)                       // RS: [..., container, index]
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
//   else    TYPE_REF(obj, name) for `assign` (`o.a = v`, `o.a += 1`,
//           `(a, o.x) = ...`).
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
    lda LEX_TOKEN_KIND
    cmp #TK_NAME
    beq !+
    jmp panic_lex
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
    cmp #TYPE_DICT
    beq _ldot_dict_method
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

_ldot_dict_method:
    // The user's attribute chain first: RV = the value, which the LED loop
    // hands to led_lparen (a TYPE_STR function, or ERR_TYPE there). The
    // lookup keeps the name (W2, B0:B1) for the method table.
    jsr dict_attr
    bne _ldot_rts
    ldx #<dict_methods
    ldy #>dict_methods

_ldot_builtin_method:
    // X:Y = the receiver type's method table (the name tables of
    // tst_builtins.asm), W2 / B0:B1 = the name. A method table is one
    // bucket of whole names: method_lookup takes the name one byte early
    // and one byte longer (255 + 1 = 0 matches no record).
    stx NAME_TAB
    sty NAME_TAB+1
    lda B1
    bne _ldot_no_method             // 256 characters: no method
    lda W2
    bne !+
    dec W2+1
!:
    dec W2
    ldx B0
    inx
    jsr method_lookup               // W3 = impl address
    beq _ldot_no_method
    jmp _call_dispatch              // METHOD_RECEIVER already set above
_ldot_rts:
    rts

// -----------------------------------------------------------------------------
// nud_float — parse a TK_FLOAT_LIT span into a TYPE_FLOAT handle.
// Materializes the span as a TYPE_STR (via lexer_get_token_as_string), then
// delegates to str_to_float (which wraps BASIC ROM's FIN).
// -----------------------------------------------------------------------------
nud_float:
    preamble_args(0, 0)
    jsr lexer_get_token_as_string  // RV = TYPE_STR for the span
    rs_push(RV)                     // arg for str_to_float
    jsr str_to_float                // RV = TYPE_FLOAT
    jsr lexer_next                  // advance past the float token
    jmp postamble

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
// No frame: this runs in `expression`'s register file, where only B7 (the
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
// yet gets its object and takes dict_set.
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
    jsr expr_value_0             // RV = the value (rbp 0: commas → a tuple)
_nn_as_store:
    jsr rs_push_rv               // RS: [value]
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
    lda CURRENT_SCOPE
    sta W0
    lda CURRENT_SCOPE+1
    sta W0+1
    jsr dict_find                // keeps W2, B0, B1
    beq _nn_as_new
    jsr dict_pair                // W3 = the pair object
    jsr rs_pop_w0                // the value
    ldy #O_HEADER + 2*DICT_VAL
    jsr _ds_put
    jmp rv_none                  // an assignment has no value
_nn_as_new:
    jsr _nn_lazy                 // RV = the name object ([value] is rooted)
    jsr rs_pop_w0                // nothing allocates until it is back on RS
    rs_push(CURRENT_SCOPE)
    jsr rs_push_rv
    jsr rs_push_w0               // RS: [scope, name, value]
    jsr dict_set
    jmp rv_none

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
// led_assign — TK_ASSIGN binary LED. Right-associative.
//   in:  RS top = LHS (lazy: TYPE_NAME / TYPE_REF / TYPE_SUB / TYPE_TUPLE).
//        Lexer at TK_ASSIGN.
//   out: RV = NONE_HANDLE (assignment is a statement; produces no value).
//        Side effect: writes RHS value to LHS via `assign`.
// Expression context, no frame.
// -----------------------------------------------------------------------------
led_assign:
    jsr lexer_next                  // consume `=`
    jsr expr_value_0                // rbp = 0 — the RHS picks up commas (a
                                    // tuple is forced in place)

    rs_push(RV)                     // RS: [..., LHS_lazy, value]
    jsr assign                      // consumes 2; RV unspecified
    jmp rv_none

// -----------------------------------------------------------------------------
// led_augass — TK_AUGASS_* (`+=`, `-=`, ...). Right-associative.
//   in:  RS top = LHS (lazy). Lexer at the augass token.
//   out: RV = NONE_HANDLE.
//
// Strategy:
//   1. Duplicate LHS_lazy onto RS so the binary-op LED can consume one copy.
//   2. SMC-JSR through augass_lo/hi to the matching led_<op> (e.g. led_plus).
//      led_<op>'s preamble consumes the dup, infix_eval evals it, parses RHS,
//      evals RHS, op_routine produces RV = result. RS top is back to LHS_lazy.
//   3. Push RV, jsr assign — writes result to the lazy target.
// Expression context, no frame.
// -----------------------------------------------------------------------------
led_augass:
    // SMC the trampoline before lexer_next consumes the augass token. (A
    // nested `op=` in the RHS patches it again — after this one has jumped.)
    ldx LEX_TOKEN_KIND
    lda augass_lo,x
    sta _laa_jsr+1
    lda augass_hi,x
    sta _laa_jsr+2

    jsr rs_dup  // RS: [..., LHS_lazy, LHS_lazy]
_laa_jsr:
    jsr $0000                       // → led_plus / led_minus / etc.
                                    // Consumes 1, parses RHS, RV = result.
                                    // RS now: [..., LHS_lazy].

    rs_push(RV)                     // RS: [..., LHS_lazy, result]
    jsr assign                      // consumes 2
    jmp rv_none

// -----------------------------------------------------------------------------
// led_comma — TK_COMMA binary LED. Builds a TYPE_TUPLE of comma-separated
// items, starting from LHS (already on RS). Items are KEPT LAZY — they get
// evaluated by `eval(TYPE_TUPLE)` only when used as a value (e.g. RHS of
// assignment). As an LHS pattern, the lazy items are walked recursively by
// `assign`.
//
//   in:  RS top = first item (lazy). Lexer at TK_COMMA.
//   out: RV = TYPE_TUPLE handle. RS swept by V4' postamble.
//
// Trailing comma is allowed: `a, b,` ends the tuple at 2 items.
// Inside container literals (parens / brackets / braces) and call-arg lists
// the surrounding NUD/LED parses each item at rbp = LBP_COMMA, so this LED
// is bypassed there — only top-level statement commas reach this routine.
// V4'.
// -----------------------------------------------------------------------------
led_comma:
    preamble_args(1, 0)             // RS: [..., first_item]

    lda #1
    sta B0                          // B0 = item count

_lc_loop:
    jsr lexer_next                  // consume `,`

    // Trailing comma: if next token has no NUD, stop (e.g. `)`, `]`, EOF).
    ldx LEX_TOKEN_KIND
    lda nud_lo,x
    cmp #<nud_recover
    bne _lc_has_expr
    lda nud_hi,x
    cmp #>nud_recover
    beq _lc_break

_lc_has_expr:
    lda #LBP_COMMA                  // rbp = LBP_COMMA — next `,` won't recurse
    sta B7
    jsr expression                  // RV = next item (lazy)
    rs_push(RV)
    inc B0

    lda LEX_TOKEN_KIND
    cmp #TK_COMMA
    beq _lc_loop

_lc_break:
    // Allocate TYPE_TUPLE of size B0. _array_alloc_init may GC; items on RS
    // are roots (V4' frame + body's pushes).
    lda B0
    ldx #TYPE_TUPLE
    jsr _array_alloc_init           // RV = tuple handle, payload zeroed

    // Push tuple as root before touching its payload.
    rs_push(RV)                     // RS: [..., item0, .., itemN-1, tuple]
    jsr rv_to_w0

    // Fill tuple[i] = item[i]. item[i] sits at RS depth (B0 - i); top is tuple
    // at depth 0, RS[depth*2] = byte offset.
    lda #0
    sta B1                          // B1 = i

_lc_fill:
    lda B1
    cmp B0
    beq _lc_filled

    sec
    lda B0
    sbc B1                          // A = B0 - i (depth in words)
    asl                             // Y = byte offset
    tay
    jsr rs_peek_at_w1               // W1 = RS[depth] = item[i]

    lda B1
    jsr tuple_set_leaf              // W0=tuple, W1=item, A=index

    inc B1
    jmp _lc_fill

_lc_filled:
    // RV still = tuple (set by _array_alloc_init; postamble preserves RV).
    jmp postamble

// -----------------------------------------------------------------------------
// nud_str — a TK_STR span as a TYPE_STR handle, escapes decoded
// (lexer_get_token_as_string). No frame, like nud_name.
// -----------------------------------------------------------------------------
nud_str:
    jsr lexer_get_token_as_string  // RV = TYPE_STR handle
    jmp lexer_next                  // advance past the string token

// -----------------------------------------------------------------------------
// nud_recover / led_recover — fallback handler for token kinds with no
// registered NUD/LED. Panics with ERR_LEX (we share the lex panic for now).
// Stage 8 will distinguish PARSE errors from LEX errors when it grows a
// proper recovery story.
// -----------------------------------------------------------------------------
nud_recover:
led_recover:
    jmp panic_lex

// -----------------------------------------------------------------------------
// Token-kind dispatch tables. Indexed by TK_* (0..127).
// Default rows: NUD/LED → recover, LBP = 0.
// Register entries via the macros below to keep the table source-of-truth
// inline and easy to scan.
//
// Layout: 76 entries × 7 bytes = 532 bytes total (including STD pair).
//
// Tables are written linearly using `.fill N, default` for runs of defaults
// and explicit `.byte` for per-kind exceptions. Kick Assembler can't patch
// already-emitted bytes via `* = addr`, so the entire table is built in one
// forward pass.
// -----------------------------------------------------------------------------
.const TK_TABLE_SIZE = $4E    // TK_IMPORT + 1 = 78

// _lex_next_post — `jsr lexer_next ; jmp postamble` shortcut. Saves 3 bytes
// per use across the parser sites that consume one token then return.
_lex_next_post:                              // shared tail (do not inline)
    jsr lexer_next                           // [helper body — distinct comment]
    jmp postamble

// --- nud_lo / nud_hi ---------------------------------------------------------
// Active NUDs: literals (INT/HEX/BIN/STR/TRUE/FALSE/NONE), unary +/-,
// parenthesized expressions.
// Token-id contiguity: TK_INT=4..TK_NAME=9 (literals), TK_LPAREN=10,
// TK_PLUS=21, TK_MINUS=22, TK_TRUE=72, TK_FALSE=73, TK_NONE_KW=74.

// Macro for parallel lo/hi byte. Given a label `name`, expand to the
// matching low or high byte at table-build time. Simplifies long fills.
nud_lo:
    .fill TK_INT, <nud_recover                 // 0..3  EOF/NEWLINE/INDENT/DEDENT
    .byte <nud_int                              // 4  TK_INT
    .byte <nud_hex                              // 5  TK_HEX
    .byte <nud_bin                              // 6  TK_BIN
    .byte <nud_float                            // 7  TK_FLOAT_LIT
    .byte <nud_str                              // 8  TK_STR
    .byte <nud_name                             // 9  TK_NAME
    .byte <nud_lparen                           // 10 TK_LPAREN
    .byte <nud_recover                          // 11 TK_RPAREN
    .byte <nud_lbrack                           // 12 TK_LBRACK (list literal)
    .byte <nud_recover                          // 13 TK_RBRACK
    .byte <nud_recover                          // 14 TK_LCURLY (no longer dict — use `<...>`)
    .fill TK_PLUS - 15, <nud_recover            // 15..TK_PLUS-1
    .byte <nud_plus                             // 21 TK_PLUS
    .byte <nud_minus                            // 22 TK_MINUS
    .fill TK_TILDE - TK_MINUS - 1, <nud_recover // 23..32
    .byte <nud_tilde                            // 33 TK_TILDE
    .byte <nud_dict_lt                          // 34 TK_LT (dict literal `<...>`)
    .fill TK_NOT - TK_TILDE - 2, <nud_recover   // 35..69
    .byte <nud_not                              // TK_NOT (=$46 = 70)
    .byte <nud_recover                          // TK_IS — LED only
    .byte <nud_true                             // TK_TRUE
    .byte <nud_false                            // TK_FALSE
    .byte <nud_none                             // TK_NONE_KW
    .byte <nud_recover                          // TK_PRINT (statement only)
    .byte <nud_recover                          // TK_CLS (statement only)
    .byte <nud_recover                          // TK_IMPORT (statement only)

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
    .byte >nud_recover
    .byte >nud_recover                          // 14 TK_LCURLY (no longer dict)
    .fill TK_PLUS - 15, >nud_recover
    .byte >nud_plus
    .byte >nud_minus
    .fill TK_TILDE - TK_MINUS - 1, >nud_recover
    .byte >nud_tilde
    .byte >nud_dict_lt                          // 34 TK_LT
    .fill TK_NOT - TK_TILDE - 2, >nud_recover
    .byte >nud_not
    .byte >nud_recover
    .byte >nud_true
    .byte >nud_false
    .byte >nud_none
    .byte >nud_recover                          // TK_PRINT (statement only)
    .byte >nud_recover                          // TK_CLS (statement only)
    .byte >nud_recover                          // TK_IMPORT (statement only)

// --- led_lo / led_hi ---------------------------------------------------------
// Active LEDs: binary + - * / // %, comparisons < <= > >= == !=.
// Token IDs: TK_PLUS=21, TK_MINUS=22, TK_STAR=23, TK_SLASH=24, TK_DSLASH=25,
// TK_PERCENT=26; TK_LT=34, TK_LE=35, TK_GT=36, TK_GE=37, TK_EQ=38, TK_NEQ=39.
// Entries exist only for TK_LPAREN..TK_IS: every token outside that range has
// LBP_TERM (0) in lbp_table, so `expression` never indexes the LED tables
// with it. `led_lo` / `led_hi` are the virtual token-0 bases.
.label led_lo = _led_lo_data - TK_LPAREN
.label led_hi = _led_hi_data - TK_LPAREN
_led_lo_data:
    .byte <led_lparen                              // 10 TK_LPAREN (call)
    .byte <led_recover                             // 11 TK_RPAREN
    .byte <led_lbrack                              // 12 TK_LBRACK (subscription)
    .byte <led_recover                             // 13 TK_RBRACK
    .byte <led_recover                             // 14 TK_LCURLY
    .byte <led_recover                             // 15 TK_RCURLY
    .byte <led_comma                               // 16 TK_COMMA
    .byte <led_recover                             // 17 TK_COLON
    .byte <led_recover                             // 18 TK_SEMICOLON
    .byte <led_dot                                 // 19 TK_DOT (attr access)
    .fill TK_PLUS - TK_DOT - 1, <led_recover       // 20..TK_PLUS-1
    .byte <led_plus                                // 21 TK_PLUS
    .byte <led_minus                               // 22 TK_MINUS
    .byte <led_star                                // 23 TK_STAR
    .byte <led_slash                               // 24 TK_SLASH
    .byte <led_dslash                              // 25 TK_DSLASH
    .byte <led_percent                             // 26 TK_PERCENT
    .byte <led_power                               // 27 TK_POWER
    .byte <led_lshift                              // 28 TK_LSHIFT
    .byte <led_rshift                              // 29 TK_RSHIFT
    .byte <led_amp                                 // 30 TK_AMP
    .byte <led_pipe                                // 31 TK_PIPE
    .byte <led_caret                               // 32 TK_CARET
    .byte <led_recover                             // 33 TK_TILDE (NUD only)
    .byte <led_lt                                  // 34 TK_LT
    .byte <led_le                                  // 35 TK_LE
    .byte <led_gt                                  // 36 TK_GT
    .byte <led_ge                                  // 37 TK_GE
    .byte <led_eq                                  // 38 TK_EQ
    .byte <led_neq                                 // 39 TK_NEQ
    .byte <led_assign                              // $28 TK_ASSIGN
    .fill TK_AUGASS_LAST - TK_AUGASS_BASE + 1, <led_augass // $29..$34 TK_AUGASS_*
    .fill TK_IN - TK_AUGASS_LAST - 1, <led_recover         // $35..$39 keywords (NUDs only)
    .byte <led_in                                  // $3A TK_IN (binary `in`)
    .fill TK_AND - TK_IN - 1, <led_recover         // $3B..$43
    .byte <led_and                                 // $44 TK_AND
    .byte <led_or                                  // 69 TK_OR
    .byte <led_recover                             // 70 TK_NOT (NUD only)
    .byte <led_is                                  // 71 TK_IS

_led_hi_data:
    .byte >led_lparen                              // 10 TK_LPAREN
    .byte >led_recover                             // 11 TK_RPAREN
    .byte >led_lbrack                              // 12 TK_LBRACK
    .byte >led_recover                             // 13 TK_RBRACK
    .byte >led_recover                             // 14 TK_LCURLY
    .byte >led_recover                             // 15 TK_RCURLY
    .byte >led_comma                               // 16 TK_COMMA
    .byte >led_recover                             // 17 TK_COLON
    .byte >led_recover                             // 18 TK_SEMICOLON
    .byte >led_dot                                 // 19 TK_DOT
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
    .byte >led_recover                             // 33 TK_TILDE
    .byte >led_lt
    .byte >led_le
    .byte >led_gt
    .byte >led_ge
    .byte >led_eq
    .byte >led_neq
    .byte >led_assign                              // $28 TK_ASSIGN
    .fill TK_AUGASS_LAST - TK_AUGASS_BASE + 1, >led_augass // $29..$34 TK_AUGASS_*
    .fill TK_IN - TK_AUGASS_LAST - 1, >led_recover         // $35..$39 keywords (NUDs only)
    .byte >led_in
    .fill TK_AND - TK_IN - 1, >led_recover
    .byte >led_and
    .byte >led_or
    .byte >led_recover
    .byte >led_is

// --- lbp_table ---------------------------------------------------------------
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
    .byte LBP_SHIFT | LBP_DICT                     // 28 TK_LSHIFT
    .byte LBP_SHIFT | LBP_DICT                     // 29 TK_RSHIFT
    .byte LBP_BITAND                               // 30 TK_AMP
    .byte LBP_BITOR                                // 31 TK_PIPE
    .byte LBP_BITXOR                               // 32 TK_CARET
    .byte LBP_TERM                                 // 33 TK_TILDE
    .byte LBP_CMP | LBP_DICT                       // TK_LT
    .byte LBP_CMP                                  // TK_LE
    .byte LBP_CMP | LBP_DICT                       // TK_GT
    .byte LBP_CMP                                  // TK_GE
    .byte LBP_CMP                                  // TK_EQ
    .byte LBP_CMP                                  // TK_NEQ
    .byte LBP_ASSIGN                               // $28 TK_ASSIGN
    .fill TK_AUGASS_LAST - TK_AUGASS_BASE + 1, LBP_ASSIGN  // $29..$34 TK_AUGASS
    .fill TK_IN - TK_AUGASS_LAST - 1, LBP_TERM             // $35..$39 keywords
    .byte LBP_CMP                                  // $3A TK_IN — binary membership
    .fill TK_AND - TK_IN - 1, LBP_TERM
    .byte LBP_AND                                  // $44 TK_AND
    .byte LBP_OR                                   // TK_OR
    .byte LBP_TERM                                 // TK_NOT (NUD only)
    .byte LBP_CMP                                  // TK_IS
    .fill TK_TABLE_SIZE - TK_IS - 1, LBP_TERM

// --- std_lo / std_hi (statement dispatch) -----------------------------------
// Indexed by TK_*. Default = `stmt_expression - 1` (parser_stmt's rts trick
// adds 1). Specific keywords override:
//   TK_IF, TK_WHILE, TK_FOR, TK_BREAK, TK_CONTINUE, TK_PASS, TK_PRINT.
//
// Token-id positions (for the layout below):
//   TK_IF=$35  TK_ELIF=$36  TK_ELSE=$37  TK_WHILE=$38  TK_FOR=$39  TK_IN=$3A
//   TK_BREAK=$3B  TK_CONTINUE=$3C  TK_PASS=$3D  ...  TK_PRINT=$4B

// --- augass → led ----------------------------------------------------------
// `x op= rhs` dispatches through the binary op's own LED. The augmented
// tokens run in the same order as the binary ones, so led_augass indexes
// led_lo/led_hi with a constant offset — no table of its own.
.if (TK_CARETEQ - TK_PLUSEQ != TK_CARET - TK_PLUS) .error "augass tokens must mirror TK_PLUS..TK_CARET"
.label augass_lo = led_lo - (TK_AUGASS_BASE - TK_PLUS)
.label augass_hi = led_hi - (TK_AUGASS_BASE - TK_PLUS)

// Only TK_IF..TK_IMPORT are stored: parser_stmt sends every lower token to
// the TK_ELIF entry (stmt_expression).
.label std_lo = _std_lo_data - TK_IF
.label std_hi = _std_hi_data - TK_IF
_std_lo_data:
    .byte <(stmt_if - 1)                            // $35 TK_IF
    .byte <(stmt_expression - 1)                    // $36 TK_ELIF
    .byte <(stmt_expression - 1)                    // $37 TK_ELSE
    .byte <(stmt_while - 1)                         // $38 TK_WHILE
    .byte <(stmt_for - 1)                           // $39 TK_FOR
    .byte <(stmt_expression - 1)                    // $3A TK_IN
    .byte <(stmt_break - 1)                         // $3B TK_BREAK
    .byte <(stmt_continue - 1)                      // $3C TK_CONTINUE
    .byte <(stmt_pass - 1)                          // $3D TK_PASS
    .byte <(stmt_return - 1)                        // $3E TK_RETURN
    .fill TK_DEL - TK_RETURN - 1, <(stmt_expression - 1)   // $3F..$42 (try/except/finally/raise)
    .byte <(stmt_del - 1)                                  // $43 TK_DEL
    .fill TK_PRINT - TK_DEL - 1, <(stmt_expression - 1)    // $44..$4A
    .byte <(stmt_print - 1)                         // $4B TK_PRINT
    .byte <(stmt_cls - 1)                           // $4C TK_CLS
    .byte <(stmt_import - 1)                        // $4D TK_IMPORT

_std_hi_data:
    .byte >(stmt_if - 1)
    .byte >(stmt_expression - 1)
    .byte >(stmt_expression - 1)
    .byte >(stmt_while - 1)
    .byte >(stmt_for - 1)
    .byte >(stmt_expression - 1)
    .byte >(stmt_break - 1)
    .byte >(stmt_continue - 1)
    .byte >(stmt_pass - 1)
    .byte >(stmt_return - 1)
    .fill TK_DEL - TK_RETURN - 1, >(stmt_expression - 1)
    .byte >(stmt_del - 1)
    .fill TK_PRINT - TK_DEL - 1, >(stmt_expression - 1)
    .byte >(stmt_print - 1)
    .byte >(stmt_cls - 1)                           // $4C TK_CLS
    .byte >(stmt_import - 1)                        // $4D TK_IMPORT
