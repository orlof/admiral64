// -----------------------------------------------------------------------------
// pic.inc — macros for position-independent plugins (PLANS/pic-libraries.md).
//
// A plugin must define `lib_base:` as its first label (the payload start,
// holding the `jsr SYS_LENTER` signature). Every reference to the plugin's
// own bytes goes through one of these; plain `jsr`/`jmp`/`lda label` to an
// internal label is a build error (tools/build_plugin.py diffs three bases
// and refuses any byte that depends on the load address). The payload is
// never pinned: the kernel re-derives its base from the code handle (LH)
// on every trampoline, so it may move under GC while executing.
//
//   lcall(label)     call an internal routine        5 bytes, ~250 cycles
//                    round trip (measured: 252); A X Y P reach the callee
//                    intact and the callee's A X Y P come back intact
//   ljmp(label)      jump to an internal label       5 bytes, ~130 cycles,
//                    preserves A X Y P
//   bra(label)       unconditional short branch      3 bytes (clv + bvc), no
//                    kernel call — use for loops within ±127 bytes
//   scall(SYS_X)     call a GATE-marked (allocating) kernel slot  5 bytes,
//                    ~240 cycles on top of the slot's own.
//                    Mandatory for those slots: a bare jsr would leave an
//                    absolute return address into the payload on the stack.
//   lptr(label, zp)  zp := base + (label - lib_base)   14 bytes; clobbers A, Y, C.
//                    For `lda (zp),y` access to internal constant tables.
//                    Valid until the next allocating call.
//   loff(label)      the 16-bit offset of label (for `.word loff(x)` jump
//                    tables consumed via SYS_LJMP_AX)
//
// FS locals — the plugin's mutable state, since the payload is read-only:
//   locals_alloc(n)  reserve n bytes on FS, SB := their base (entry)
//   locals_free(n)   release them (before the final rts). The dispatcher
//                    restores the caller's SB afterwards.
//   Declare offsets with `.label name = off` and address them via SB:
//   lds/sts/cmps (byte), ldws/stws (word ↔ ZP), cmpws (ZP word == local
//   word → Z), cmpss (local == local → Z), movss (local := local),
//   incws/decws (16-bit ±1), incs (8-bit +1). All clobber Y; the word
//   macros clobber A; cmps/lds/sts leave A as loaded/stored.
// -----------------------------------------------------------------------------
#importonce
#import "defs.asm"
#import "sys.inc"

.macro lcall(target) {
    jsr SYS_LCALL
    .word target - lib_base
}

.macro ljmp(target) {
    jsr SYS_LJMP
    .word target - lib_base
}

.macro bra(target) {
    clv
    bvc target
}

.macro scall(slot) {
    jsr SYS_GATE
    .word slot
}

.macro lptr(target, zp) {
    ldy #H_PTR
    lda (LH),y
    clc
    adc #<(target - lib_base + O_HEADER)
    sta zp
    iny
    lda (LH),y
    adc #>(target - lib_base + O_HEADER)
    sta zp+1
}

.function loff(target) {
    .return target - lib_base
}

// --- FS locals ---------------------------------------------------------------
// One block per call, n <= 255: the dispatcher (_llp_code_call) calls a
// payload only with 257 bytes or more of FS above the guard, so the block is
// carved here with no check.

.macro locals_alloc(n) {
    sec
    lda FSP
    sbc #n
    sta FSP
    sta SB
    lda FSP+1
    sbc #0
    sta FSP+1
    sta SB+1
}

.macro locals_free(n) {
    clc
    lda FSP
    adc #n
    sta FSP
    bcc !+
    inc FSP+1
!:
}

.macro lds(off) {
    ldy #off
    lda (SB),y
}

.macro sts(off) {
    ldy #off
    sta (SB),y
}

.macro cmps(off) {
    ldy #off
    cmp (SB),y
}

.macro incs(off) {
    ldy #off
    lda (SB),y
    clc
    adc #1
    sta (SB),y
}

.macro ldws(off, zp) {
    ldy #off
    lda (SB),y
    sta zp
    iny
    lda (SB),y
    sta zp+1
}

.macro stws(zp, off) {
    ldy #off
    lda zp
    sta (SB),y
    iny
    lda zp+1
    sta (SB),y
}

// Z = 1 iff the ZP word equals the local word.
.macro cmpws(zp, off) {
    ldy #off
    lda zp
    cmp (SB),y
    bne !+
    iny
    lda zp+1
    cmp (SB),y
!:
}

// Z = 1 iff two local words are equal.
.macro cmpss(off1, off2) {
    ldy #off1
    lda (SB),y
    ldy #off2
    cmp (SB),y
    bne !+
    ldy #off1+1
    lda (SB),y
    ldy #off2+1
    cmp (SB),y
!:
}

// local word dst := local word src
.macro movss(src, dst) {
    ldy #src
    lda (SB),y
    ldy #dst
    sta (SB),y
    ldy #src+1
    lda (SB),y
    ldy #dst+1
    sta (SB),y
}

.macro incws(off) {
    ldy #off
    lda (SB),y
    clc
    adc #1
    sta (SB),y
    bcc !+
    iny
    lda (SB),y
    adc #0
    sta (SB),y
!:
}

.macro decws(off) {
    ldy #off
    lda (SB),y
    sec
    sbc #1
    sta (SB),y
    bcs !+
    iny
    lda (SB),y
    sbc #0
    sta (SB),y
!:
}
