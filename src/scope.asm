// -----------------------------------------------------------------------------
// scope.asm — variable scope primitives.
//
// Variables live in a scope dict held by the CURRENT_SCOPE ZP cell. The
// dict's keys are TYPE_STR (variable names); values are arbitrary handles.
// parser_eval allocates the root scope at start of evaluation, pushes it on
// RS for GC rooting, and caches the handle in CURRENT_SCOPE for fast access
// from scope_get / scope_set. Function calls swap CURRENT_SCOPE for a fresh
// dict and restore on return; ROOT_SCOPE keeps a reference to the REPL
// dict so error_handler can reset CURRENT_SCOPE on panic.
//
// A function call's scope links to ROOT_SCOPE under the key "^" (STR_PARENT),
// which scope_get walks. ("_" is the REPL's last result and the object
// prototype link; it is not a scope link.)
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "sys.inc"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"

// -----------------------------------------------------------------------------
// sys_dict — W0 = the system dict SYS (KROOT_SYS), created on first use with
// SYS["SYS"] = SYS. Lazy so a bare boot leaves the heap empty; shell_main
// calls it so the name SYS exists at the prompt. May GC. Clobbers A, X, Y, RV.
// -----------------------------------------------------------------------------
sys_dict:
    lda KROOTS+2*KROOT_SYS+1
    bne _sd_have
    jsr dict_alloc                   // RV = empty dict
    lda RV
    sta KROOTS+2*KROOT_SYS           // rooted from here on
    lda RV+1
    sta KROOTS+2*KROOT_SYS+1
    jsr rs_push_rv                   // RS: [SYS]
    rs_push_const(STR_SYS)           // RS: [SYS, "SYS"]
    jsr rs_push_rv                   // RS: [SYS, "SYS", SYS]
    jsr dict_set                     // consumes 3
_sd_have:
    lda KROOTS+2*KROOT_SYS
    sta W0
    lda KROOTS+2*KROOT_SYS+1
    sta W0+1
    rts

// -----------------------------------------------------------------------------
// scope_new_root — a fresh empty root scope: CURRENT_SCOPE = ROOT_SCOPE = new
// dict, pushed on RS (the caller's GC root for it), METHOD_RECEIVER cleared.
// Shared by parser_eval and shell_main (SPAWN builds its scope into the new
// task's saved registers instead). Clobbers A, X, Y, RV.
// -----------------------------------------------------------------------------
scope_new_root:
    jsr dict_alloc                   // RV = empty dict
    lda RV
    sta CURRENT_SCOPE
    sta ROOT_SCOPE
    lda RV+1
    sta CURRENT_SCOPE+1
    sta ROOT_SCOPE+1
    lda #0
    sta METHOD_RECEIVER
    sta METHOD_RECEIVER+1
    jmp rs_push_rv

// -----------------------------------------------------------------------------
// scope_push_child — a fresh scope whose parent ("^") is ROOT_SCOPE: a
// function call's or the shell's. Pushes the current scope, then the new
// one, on RS (RS: [..., old_scope, new_scope]); CURRENT_SCOPE is left for
// the caller to switch (a call binds its kwargs in the caller's scope
// first). Plain subroutine for V4' bodies and the shell runner. Clobbers
// A, X, Y, W0, RV. May GC (everything it holds is on RS).
// -----------------------------------------------------------------------------
scope_push_child:
    lda CURRENT_SCOPE
    sta W0
    lda CURRENT_SCOPE+1
    sta W0+1
    rs_push(W0)                      // RS: [..., old_scope]
    jsr dict_alloc                   // RV = empty dict
    jsr rs_push_rv                   // RS: [..., old, new]
    rs_peek(W0)
    rs_push(W0)
    rs_push_const(STR_PARENT)
    rs_push(ROOT_SCOPE)
    jmp dict_set                     // consumes 3 → RS: [..., old, new]

// -----------------------------------------------------------------------------
// scope_get — look up a name, walking the scope's parent chain.
//   in:   1 handle on RS = name (TYPE_STR).
//   out:  RV = value handle.
//
// Algorithm:
//   1. Start at CURRENT_SCOPE (the current scope; "global" is a misnomer
//      since it's actually the innermost scope in our flat naming).
//   2. dict_get(scope, name); if found (RV != NONE), return.
//   3. Otherwise dict_get(scope, "^") for parent link (STR_PARENT).
//   4. At the end of the chain, once: the system dict SYS (KROOT_SYS).
//      - If that returns NONE → name not anywhere in the chain → panic.
//      - Else → parent becomes the new current scope; loop.
//
// **Caveat**: NONE-as-stored-value is indistinguishable from "key absent" in
// our dict layer. Storing None into a variable will then read as "missing"
// and trigger walk + panic. Documented limitation; a future `dict_lookup`
// that returns a found-flag separately would fix it.
// V4' wrapper.
// -----------------------------------------------------------------------------
scope_get:
    preamble_args(1, 0)

    rs_pop(W0)                       // W0 = name (caller's arg, consumed)
    lda #0
    sta B0                           // B0 = SYS searched yet?
    lda CURRENT_SCOPE
    sta W1
    lda CURRENT_SCOPE+1
    sta W1+1                          // W1 = current scope walker

_sg_loop:
    rs_push(W1)
    rs_push(W0)
    jsr dict_get                     // RV = value or MISSING; consumes 2

    lda RV
    cmp #<MISSING
    bne _sg_done                     // hit (a NONE value included)
    lda RV+1
    cmp #>MISSING
    bne _sg_done

    // Miss — try parent via the "^" key (STR_PARENT).
    rs_push(W1)
    rs_push_const(STR_PARENT)
    jsr dict_get                     // RV = parent dict or MISSING

    lda RV
    cmp #<MISSING
    bne _sg_have_parent
    lda RV+1
    cmp #>MISSING
    bne _sg_have_parent

    // End of the chain → the implicit last scope SYS, searched once (a flag,
    // not an address check: a "^" stored into SYS must not loop us back).
_sg_sys:
    lda B0
    bne _sg_miss
    inc B0
    lda KROOTS+2*KROOT_SYS+1
    beq _sg_miss                     // no SYS (never a handle in page 0)
    sta W1+1
    lda KROOTS+2*KROOT_SYS
    sta W1
    jmp _sg_loop
_sg_miss:
    jmp panic_name

_sg_have_parent:
    lda RV
    sta W1
    lda RV+1
    sta W1+1
    // Defensive: no identifier can bind "^", but a subscript can
    // (`LOCALS()["^"] = 5`). Following a non-dict would make dict_get
    // dereference it as a dict and crash: treat it as "no parent".
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_DICT
    beq _sg_loop
    jmp _sg_sys

_sg_done:
    jmp postamble

// -----------------------------------------------------------------------------
// scope_set — bind a name to a value in the current scope.
//   in:   2 handles on RS — name (deeper), value (top).
//   out:  RV unchanged. dict_set has the side effect; both args consumed.
// V4' wrapper.
// -----------------------------------------------------------------------------
scope_set:
    preamble_args(2, 0)

    // RS at entry: [name, value]. dict_set wants [dict, key, value]. So we
    // need to insert global_dict UNDER name. Pop both, push dict, push back.
    rs_pop(W1)                       // W1 = value; RS: [name]
    rs_pop(W0)                       // W0 = name;  RS: []
    rs_push(CURRENT_SCOPE)            // RS: [global_dict]
    rs_push(W0)                      // RS: [global_dict, name]
    rs_push(W1)                      // RS: [global_dict, name, value]
    jsr dict_set                     // consumes 3 args

    jmp postamble
