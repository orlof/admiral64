// -----------------------------------------------------------------------------
// scope.asm — variable scope primitives.
//
// Variables live in a scope dict held by the CURRENT_SCOPE ZP cell. The
// dict's keys are TYPE_STR (variable names); values are arbitrary handles.
// parser_eval allocates the root scope at start of evaluation, pushes it on
// RS for GC rooting, and caches the handle in CURRENT_SCOPE for fast access
// from scope_find / scope_set. Function calls swap CURRENT_SCOPE for a fresh
// dict and restore on return; ROOT_SCOPE keeps a reference to the REPL
// dict so error_handler can reset CURRENT_SCOPE on panic.
//
// A function call's scope links to ROOT_SCOPE under the key "^" (STR_PARENT),
// which scope_find walks. ("_" is the REPL's last result and the object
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
    lda #SCOPE_CAP0                  // "^", the arguments, a few locals
    jsr dict_alloc_a                 // RV = empty dict
    jsr rs_push_rv                   // RS: [..., old, new]
    jsr rs_dup
    rs_push_const(STR_PARENT)
    rs_push(ROOT_SCOPE)
    jmp dict_set                     // consumes 3 → RS: [..., old, new]

// -----------------------------------------------------------------------------
// scope_get / scope_find — the value bound to a name.
//   scope_get:  in: RS top = the name (TYPE_STR / TYPE_NAME), consumed.
//   scope_find: in: W2 = the name's bytes, B0:B1 = their length — the name
//               need not be an object: nud_name passes the source text.
//   out: RV = value handle. ERR_NAME if the name is bound nowhere.
//   clobbers: A, X, Y, W0..W3, B0..B6, RV2. B7 is not touched.
//
// The search order:
//   1. CURRENT_SCOPE, then each parent — the value of the key "^" (a call's
//      scope links to the task's root scope there) — while that is a dict.
//   2. At the end of that chain the system dict SYS (KROOT_SYS) and its
//      parents, once.
// A name bound to NONE is a hit like any other.
//
// No frame: both run in the register file of the calling V4' body — or of
// `expression`, for nud_name — through dict_chain / dict_find, which compare
// the name's bytes with the stored keys. Nothing allocates. A read of a root-scope
// variable is about 1 000-1 500 cycles; with the frames of scope_get,
// dict_get, the search and one val_cmp per probe it was 5 000-10 000.
// -----------------------------------------------------------------------------
scope_get:
    rs_pop(W0)
    jsr deref_W0_len_b0              // W2 = the name's bytes, B0:B1 = length
scope_find:
    lda #0
    sta B6                           // dict_find: a string key, by its bytes
    lda #$5E                         // "^": a scope's parent link
    sta dict_link
    lda CURRENT_SCOPE
    ldx CURRENT_SCOPE+1
    jsr dict_chain
    bne _sf_hit
    lda KROOTS+2*KROOT_SYS
    ldx KROOTS+2*KROOT_SYS+1
    beq _sf_miss                     // no SYS yet
    jsr dict_chain
    beq _sf_miss
_sf_hit:
    jmp dict_pair_val                // RV = the value
_sf_miss:
    jmp panic_name

// -----------------------------------------------------------------------------
// scope_set — bind a name to a value in the current scope.
//   in:   2 handles on RS — name (deeper), value (top). Both consumed.
//   clobbers: A, X, Y. No frame and no W/B register: RS is turned from
//   [name, value] into [CURRENT_SCOPE, name, value] in place, and dict_set —
//   the one frame of an assignment to a name — does the rest.
// -----------------------------------------------------------------------------
scope_set:
    sec
    lda RSP
    sbc #2
    sta RSP
    bcs !+
    dec RSP+1
!:
    ldy #2
!:
    lda (RSP),y                      // value and name move down one slot
    dey
    dey
    sta (RSP),y
    iny
    iny
    iny
    cpy #6
    bne !-
    dey
    lda CURRENT_SCOPE+1
    sta (RSP),y                      // slot 2 = the scope
    dey
    lda CURRENT_SCOPE
    sta (RSP),y
    jmp dict_set                     // consumes 3
