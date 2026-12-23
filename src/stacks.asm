// -----------------------------------------------------------------------------
// Software stacks: frame stack (FS) and root stack (RS).
//
// Both stacks:
//   - Grow DOWN (high → low addresses).
//   - Pointer = top of stack (the most recently pushed word).
//   - Empty: pointer = region-end (one past the highest usable byte).
//   - 16-bit ZP pointer (FSP / RSP), accessed via (zp),y.
//
// Frame stack (FS):
//   - Holds per-routine preamble frames (saved regs, target pointers, saved
//     caller's FP), any caller-pushed non-handle args above those frames, and
//     any body-level fs_push scratch below.
//   - FSP moves on every fs_push/fs_pop.
//   - FP is distinct from FSP — it's the STABLE base of the current routine's
//     frame, set once by preamble and not moved during the body. Bodies access
//     saved regs via (FP, 0..15) and non-handle args via (FP, 22..).
//   - Not GC-visible.
//
// Root stack (RS): live handle pointers only — linearly scanned by GC.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"

// --- Stack regions ----------------------------------------------------------
// There is no fixed stack region: every task's FS and RS live in its task
// block (defs.asm TB_*; task.asm task_boot0 / builtin_spawn set FSP/FP/RSP
// from the block). FSP, RSP and FP are declared in defs.asm as ZP pointers.

// -----------------------------------------------------------------------------
// Root-stack macros — inline expansion for push/pop/peek. `src`/`dst` is a ZP
// word address (e.g. W0, RV).
// -----------------------------------------------------------------------------

// rs_push: dispatch to a shared subroutine for the common ZP-word sources
// (W0, W1, W2, W3, RV). Each call site shrinks from ~17 bytes inline to 3
// bytes (`jsr rs_push_xxx`). Unusual sources (absolute addresses like
// CURRENT_SCOPE) fall through to inline expansion.
.macro rs_push(src) {
    .if (src == W0)      { jsr rs_push_w0 }
    else .if (src == W1) { jsr rs_push_w1 }
    else .if (src == W2) { jsr rs_push_w2 }
    else .if (src == W3) { jsr rs_push_w3 }
    else .if (src == RV) { jsr rs_push_rv }
    else {
        // any other ZP word (CURRENT_SCOPE, ROOT_SCOPE, ...): 5 bytes
        .if (src > $FE) .error "rs_push: source must be a zero-page word"
        ldy #src
        jsr rs_push_zy
    }
}

// rs_pop: dispatch to a per-target subroutine; same pattern as rs_push.
.macro rs_pop(dst) {
    .if (dst == W0)      { jsr rs_pop_w0 }
    else .if (dst == W1) { jsr rs_pop_w1 }
    else .if (dst == W3) { jsr rs_pop_w3 }
    else .if (dst == RV) { jsr rs_pop_rv }
    else {
        ldy #0
        lda (RSP),y
        sta dst
        iny
        lda (RSP),y
        sta dst+1
        clc
        lda RSP
        adc #2
        sta RSP
        bcc !+
        inc RSP+1
    !:
    }
}

// Read top (or offset-from-top) of RS into `dst` without modifying RSP.
// offset=0 is top; offset=1 is one word below top, etc.
.macro rs_peek(dst) {
    .if (dst == W0)      { jsr rs_peek_w0 }
    else .if (dst == W1) { jsr rs_peek_w1 }
    else .if (dst == W3) { jsr rs_peek_w3 }
    else .if (dst == RV) { jsr rs_peek_rv }
    else {
        ldy #0
        lda (RSP),y
        sta dst
        iny
        lda (RSP),y
        sta dst+1
    }
}

.macro rs_peek_at(dst, offset) {
    .if (offset == 0 && (dst == W0 || dst == W1 || dst == W3 || dst == RV)) {
        rs_peek(dst)              // 3 bytes instead of 5
    }
    else .if (dst == W0)      { ldy #offset*2; jsr rs_peek_at_w0 }
    else .if (dst == W1) { ldy #offset*2; jsr rs_peek_at_w1 }
    else {
        ldy #offset*2
        lda (RSP),y
        sta dst
        iny
        lda (RSP),y
        sta dst+1
    }
}

// Drop N words from RS without reading them.
.macro rs_drop(n) {
    .if (n == 1) { jsr _rs_inc_rsp }
    else {
        clc
        lda RSP
        adc #n*2
        sta RSP
        bcc !+
        inc RSP+1
    !:
    }
}

// Push a 16-bit immediate (e.g. a static-handle label) onto RS. Compiles to
// LDA #<addr / LDX #>addr / JSR rs_push_const_ax — 7 bytes per site, vs the
// 22-byte inline version. Useful for static constants (NONE, STR_*) where we
// don't want to burn a ZP slot staging the address first.
.macro rs_push_const(addr) {
    lda #<addr
    ldx #>addr
    jsr rs_push_const_ax
}

// -----------------------------------------------------------------------------
// Frame-stack macros — push/pop/peek via FSP (not FP).
// -----------------------------------------------------------------------------

.macro fs_push(src) {
    .if (src == W0)      { jsr fs_push_w0 }
    else .if (src == W2) { jsr fs_push_w2 }
    else .if (src == W3) { jsr fs_push_w3 }
    else {
        .if (src > $FE) .error "fs_push: source must be a zero-page word"
        ldy #src
        jsr fs_push_zy
    }
}

// fs_pop(dst): 5 bytes — `ldy #dst / jsr fs_pop_zy`. dst is any ZP word.
// Clobbers A, Y (exit Y = 1); preserves X.
.macro fs_pop(dst) {
    .if (dst > $FE) .error "fs_pop: destination must be a zero-page word"
    ldy #dst
    jsr fs_pop_zy
}

// Read non-handle arg from the caller's FS slot. Caller-pushed args live
// immediately above this routine's 22-byte frame, starting at offset 22.
// depth=0 is the topmost (most recently pushed) arg.
.macro fs_peek_arg(dst, depth) {
    ldy #22 + depth*2
    lda (FP),y
    sta dst
    iny
    lda (FP),y
    sta dst+1
}

// -----------------------------------------------------------------------------
// Byte-oriented FS operations. Unlike fs_push / fs_pop (which move words),
// these move a single byte per call — useful when you need to buffer scratch
// bytes (e.g. the digit reversal buffer in int_to_str).
//
// Interleaving a run of fs_push_byte with normal V4' sub-calls is safe:
// sub-routines' preamble frames are carved BELOW the current FSP, and their
// postamble restores FSP exactly. Byte data above that point is preserved.
//
// Contract:
//   fs_push_byte — in A = byte; out nothing. Clobbers Y.
//   fs_pop_byte  — in nothing; out A = popped byte. Clobbers Y.
// -----------------------------------------------------------------------------

.macro fs_push_byte() {
    pha                      // save byte while we decrement FSP
    lda FSP
    bne !+
    dec FSP+1
!:
    dec FSP
    pla
    ldy #0
    sta (FSP),y
}

.macro fs_pop_byte() {
    ldy #0
    lda (FSP),y              // A = popped byte
    inc FSP
    bne !+
    inc FSP+1
!:
}

// Subroutine forms of the byte push/pop. Useful where a routine pushes/pops
// many bytes in a loop and the macro's ~10-byte expansion per site adds up
// (lexer_save/restore in particular). Same contracts as the macros, plus an
// rts at the end.
fs_push_byte_call:
    pha
    lda FSP
    bne !+
    dec FSP+1
!:
    dec FSP
    pla
    ldy #0
    sta (FSP),y
    rts

fs_pop_byte_call:
    ldy #0
    lda (FSP),y
    inc FSP
    bne !+
    inc FSP+1
!:
    rts

// -----------------------------------------------------------------------------
// Callable wrappers — used both by the Python test harness and by the
// `rs_push` macro itself, which compiles `rs_push(W0)` etc. into a 3-byte
// JSR to one of these. Each body is the inline rs_push expansion + RTS;
// they MUST stay byte-for-byte equivalent to the macro's else-branch fallback.
// -----------------------------------------------------------------------------
// rs_push_{w0..w3,rv} — a BIT-skip ($2C) chain selects the ZP source in Y and
// falls into rs_push_zy, which shares the tail of rs_push_const_ax. X is never
// touched on this path, so the macro contract (clobbers A/Y, preserves X)
// holds. Exit: Y = 1. The most frequent sources sit last in the chain.
rs_push_w2:
    ldy #W2
    .byte $2C
rs_push_w3:
    ldy #W3
    .byte $2C
rs_push_w1:
    ldy #W1
    .byte $2C
rs_push_w0:
    ldy #W0
    .byte $2C
rs_push_rv:
    ldy #RV
// rs_push_zy — push the ZP word at address Y (any ZP word: `ldy #CURRENT_SCOPE`).
rs_push_zy:
    lda $0000,y
    pha                       // lo on the HW stack
    lda $0001,y               // A = hi
    .byte $2C                 // BIT abs — skips the `pha / txa` below
// rs_push_const_ax — push the word A (lo) / X (hi). Clobbers A, Y; X unchanged.
rs_push_const_ax:
    pha
    txa
    tay                       // Y = hi while A works on RSP
    sec
    lda RSP
    sbc #2
    sta RSP
    bcs !+
    dec RSP+1
!:
    tya
    ldy #1
    sta (RSP),y
    pla
    dey
    sta (RSP),y
    iny                       // exit Y = 1 (as the old inline expansion left it)
    rts

// -----------------------------------------------------------------------------
// fs_push_{w0,w2,w3} — JSR-callable wrappers behind the fs_push(src) macro.
// W0/W3 entries load A/X and tail-jump into the W2 fall-through, so all
// three share one copy of the FSP-decrement and the (FSP)-write.
// -----------------------------------------------------------------------------
fs_push_w0:
    ldy #W0
    .byte $2C
fs_push_w3:
    ldy #W3
    .byte $2C
fs_push_w2:
    ldy #W2
// fs_push_zy — push the ZP word at address Y (the fs_push macro's fallback).
// Clobbers A, Y (exit Y = 0); preserves X.
fs_push_zy:
    lda $0000,y
    pha                       // lo on the HW stack
    lda $0001,y               // A = hi
    .byte $2C                 // BIT abs — skips the `pha / txa` below
_fs_push_ax:                  // in: A = lo, X = hi (X unchanged)
    pha
    txa
    tay                       // Y = hi while A works on FSP
    sec
    lda FSP
    sbc #2
    sta FSP
    bcs !+
    dec FSP+1
!:
    tya
    ldy #1
    sta (FSP),y
    pla
    dey
    sta (FSP),y
    rts

// fs_pop_zy — pop the top FS word into the ZP word at address Y (the fs_pop
// macro). Self-modifying: the two `sta zp` operands are patched per call —
// safe, nothing preempts inside a statement and the IRQ never pops FS.
// Clobbers A, Y (exit Y = 1); preserves X.
fs_pop_zy:
    sty _fpz_lo+1
    iny
    sty _fpz_hi+1
    ldy #0
    lda (FSP),y
_fpz_lo:
    sta $00
    iny
    lda (FSP),y
_fpz_hi:
    sta $00
    clc
    lda FSP
    adc #2
    sta FSP
    bcc !+
    inc FSP+1
!:
    rts

// rs_pop_{w0..w3,rv} — peek into target, then bump RSP by 2 via the shared
// _rs_inc_rsp tail. rs_peek_* preserves X, _rs_inc_rsp preserves X, so the
// macro contract (clobbers A/Y, preserves X) is intact.
rs_pop_w0:
    jsr rs_peek_w0
    jmp _rs_inc_rsp
rs_pop_w1:
    jsr rs_peek_w1
    jmp _rs_inc_rsp
rs_pop_w3:
    jsr rs_peek_w3
    jmp _rs_inc_rsp
rs_pop_rv:
    jsr rs_peek_rv
_rs_inc_rsp:
    clc
    lda RSP
    adc #2
    sta RSP
    bcc !+
    inc RSP+1
!:
    rts

// rs_drop2 — drop two words from RS. Clobbers A only.
rs_drop2:
    jsr _rs_inc_rsp
    jmp _rs_inc_rsp

rs_peek_w3:
    ldy #0
    lda (RSP),y
    sta W3
    iny
    lda (RSP),y
    sta W3+1
    rts

rs_peek_rv:
    ldy #0
    lda (RSP),y
    sta RV
    iny
    lda (RSP),y
    sta RV+1
    rts

// rs_peek_at_xx — caller has loaded Y = offset*2 (typically the macro
// stages it). Reads the word at (RSP + Y) into the named ZP target.
rs_peek_w0:
    ldy #0                    // falls through
rs_peek_at_w0:
    lda (RSP),y
    sta W0
    iny
    lda (RSP),y
    sta W0+1
    rts

// rs_dup / rs_over — push a copy of RS top / of RS[1]. W0 = the handle.
rs_over:
    ldy #2
    .byte $2C                 // BIT abs: skip the ldy #0
rs_dup:
    ldy #0
    jsr rs_peek_at_w0
    jmp rs_push_w0

// rs0_deref_w2 / rs1_deref_w2 — W0 = RS top / RS[1], then deref_W0_to_W2
// (W2 = payload, A:X = length).
rs1_deref_w2:
    ldy #2
    .byte $2C
rs0_deref_w2:
    ldy #0
    jsr rs_peek_at_w0
    jmp deref_W0_to_W2

// rs_peek2_w0_w1 — the two operands of a binary routine: W0 = RS[1] (the
// deeper one), W1 = RS top.
rs_peek2_w0_w1:
    ldy #2
    jsr rs_peek_at_w0
    // fall through
rs_peek_w1:
    ldy #0                    // falls through
rs_peek_at_w1:
    lda (RSP),y
    sta W1
    iny
    lda (RSP),y
    sta W1+1
    rts

// arg_get_xx — caller has staged Y = i*2; reads (W3,Y) into target ZP word.
// arg0_w0_deref — common header for builtins that read arg 0 into W0 and
// immediately deref to W2. Tail-jumps to deref_W0_to_W2 so its A:X = O_LEN
// return propagates to the original caller. Saves 5 bytes per use vs the
// inline `arg_get(0, W0) ; jsr deref_W0_to_W2` pair.
arg0_w0_deref:
    ldy #ARGV_Y0
    jsr arg_get_w0
    jmp deref_W0_to_W2

// arg0_w0_push — read arg 0 into W0 and push it onto RS. Tail-jumps to
// rs_push_w0. Saves 5 bytes per use vs `arg_get(0, W0) ; rs_push(W0)`.
arg0_w0_push:
    ldy #ARGV_Y0
    jsr arg_get_w0
    jmp rs_push_w0

arg_get_w0:
    lda (W3),y
    sta W0
    iny
    lda (W3),y
    sta W0+1
    rts

arg_get_w1:
    lda (W3),y
    sta W1
    iny
    lda (W3),y
    sta W1+1
    rts

arg_get_w2:
    lda (W3),y
    sta W2
    iny
    lda (W3),y
    sta W2+1
    rts

arg_get_rv:
    lda (W3),y
    sta RV
    iny
    lda (W3),y
    sta RV+1
    rts

// rs_push_const_ax — caller passes the constant in A=lo, X=hi.

// inc_w2_w / inc_w3_w — 16-bit increment helpers. Replace the 6-byte
// `inc Wn ; bne !+ ; inc Wn+1 ; !:` inline pattern with `jsr inc_wN_w`
// (3 bytes). Preserves all flags after exit (rts after inc clears N/Z if
// W2+1 changed; callers should not rely on flags). Clobbers nothing else.
inc_w2_w:
    inc W2
    bne !+
    inc W2+1
!:
    rts
inc_w3_w:
    inc W3
    bne !+
    inc W3+1
!:
    rts

// dec_b01_w — 16-bit decrement of B0:B1. Replaces inline 8-byte
// `lda B0 ; bne !+ ; dec B1 ; !: ; dec B0` with a 3-byte JSR.
// Caller follows with `lda B0 ; ora B1 ; bne loop` if loop continues.
dec_b01_w:
    lda B0
    bne !+
    dec B1
!:
    dec B0
    rts
