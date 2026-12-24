// -----------------------------------------------------------------------------
// Software stacks: frame stack (FS) and root stack (RS).
//
// Both stacks:
//   - Grow DOWN (high → low addresses).
//   - Pointer = top of stack (the most recently pushed word).
//   - Empty: pointer = region-end (one past the highest usable byte).
//   - 16-bit ZP pointer (FSP / RSP), accessed via (zp),y.
//
// Frame stack (FS): everything that is not a handle — the V4' frames
//   (preamble.asm), the lexer's snapshots, the HW-stack spill of a function
//   call, a plugin's locals, and the odd word a routine parks across a call
//   (fs_push / fs_pop). Not GC-visible.
//   FP is the base of the current frame: set by preamble, not moved by the
//   body, and what postamble finds the frame by — so a body may leave FSP
//   anywhere below it. Only preamble / postamble read through FP.
//   Room in bulk comes from fs_carve (preamble.asm), which holds the guard.
//
// Root stack (RS): live handle pointers only — linearly scanned by GC.
//
// The push / pop / peek routines are called directly (`jsr rs_push_w0`) or
// through the macros below, which pick the routine for a ZP word and fall
// back to a generic one. All of them clobber A and Y and keep X.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"

// --- Stack regions ----------------------------------------------------------
// There is no fixed stack region: each task's FS and RS are its block in the
// task area (defs.asm TA_*; task.asm task_boot0 / task_boot1 set FSP/FP/RSP
// from the block). FSP, RSP and FP are declared in defs.asm as ZP pointers.

// -----------------------------------------------------------------------------
// Root-stack macros. `src` / `dst` is a ZP word (W0, RV, CURRENT_SCOPE, ...).
// -----------------------------------------------------------------------------

// rs_push: 3 bytes (`jsr rs_push_xx`) for W0..W3 and RV, 5 for any other ZP
// word (`ldy #src / jsr rs_push_zy`).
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

// rs_pop: 3 bytes for W0, W1, W3 and RV; inline (17 bytes) for anything else.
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

// rs_peek: RS top into `dst`, RSP unchanged.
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

// rs_peek_at: the word `offset` words below the top (0 = the top) into `dst`.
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

// Drop N words from RS without reading them. Clobbers A only.
.macro rs_drop(n) {
    .if (n == 1)      { jsr _rs_inc_rsp }
    else .if (n == 2) { jsr rs_drop2 }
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

// Push a 16-bit immediate (a static handle: NONE, STR_*) onto RS: 7 bytes,
// no ZP word staged.
.macro rs_push_const(addr) {
    lda #<addr
    ldx #>addr
    jsr rs_push_const_ax
}

// -----------------------------------------------------------------------------
// Frame-stack macros: a ZP word parked on FS across a call. 5 bytes each
// (`ldy #zp / jsr fs_push_zy`); they come in pairs inside one routine and are
// not checked against fs_floor one by one (FS_MARGIN, preamble.asm).
// -----------------------------------------------------------------------------
.macro fs_push(src) {
    .if (src > $FE) .error "fs_push: source must be a zero-page word"
    ldy #src
    jsr fs_push_zy
}

// Clobbers A, Y (exit Y = 1); preserves X.
.macro fs_pop(dst) {
    .if (dst > $FE) .error "fs_pop: destination must be a zero-page word"
    ldy #dst
    jsr fs_pop_zy
}

// -----------------------------------------------------------------------------
// The routines behind the macros (and called by name all over the kernel).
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
    iny                       // exit Y = 1
    rts

// fs_push_zy — push the ZP word at address Y on FS (the fs_push macro).
// Clobbers A, Y (exit Y = 0); preserves X.
fs_push_zy:
    sec
    lda FSP
    sbc #2
    sta FSP
    bcs !+
    dec FSP+1
!:
    lda $0000,y
    pha                       // lo waits while Y becomes the index
    lda $0001,y
    ldy #1
    sta (FSP),y
    pla
    dey
    sta (FSP),y
    rts

// fs_pop_zy — pop the top FS word into the ZP word at address Y (the fs_pop
// macro). Self-modifying: the two `sta zp` operands are patched per call —
// safe, a task switch happens at a yield point only and the interrupt
// handlers never touch FS.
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

// rs_pop_{w0,w1,w3,rv} — peek into target, then bump RSP by 2 via the shared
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

// rs_peek_at_w0 / _w1 — Y = 2 * the word's depth (the rs_peek_at macro stages
// it): the word at (RSP),Y into W0 / W1.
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

// -----------------------------------------------------------------------------
// 16-bit counters of the copy and scan loops (not stack routines: they sit
// here as the smallest shared helpers of the register file).
// inc_w2_w — W2 += 1. dec_b01_w — B0:B1 -= 1; the caller tests `lda B0 / ora
// B1` itself. A 3-byte `jsr` for 6 / 8 bytes inline; flags mean nothing.
// -----------------------------------------------------------------------------
inc_w2_w:
    inc W2
    bne !+
    inc W2+1
!:
    rts

dec_b01_w:
    lda B0
    bne !+
    dec B1
!:
    dec B0
    rts
