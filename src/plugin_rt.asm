// -----------------------------------------------------------------------------
// plugin_rt.asm — kernel-side runtime for TYPE_CODE payloads (PIC plugins).
//
// Every TYPE_CODE payload — a CODE() blob, an A.GO() product or a
// build_plugin.py image — is position-independent and read-only
// (PLANS/pic-libraries.md). Layout:
//   +0  jsr SYS_LENTER       signature probed by the dispatcher
//   +3  entry
//
// NOTHING IS PINNED. The payload may be moved by GC compaction while the
// plugin is executing (its own allocation, or another task's while it waits
// in SYS_KBD_GETCHAR). That is safe because no absolute payload address ever
// survives across a call that may allocate:
//   - LH holds the code HANDLE, not the base. Every trampoline reads
//     (LH)->H_PTR anew; base = H_PTR + O_HEADER.
//   - lcall() and the GATE leave a payload-RELATIVE return address plus the
//     address of sys_lret; the callee's plain `rts` lands in sys_lret, which
//     rebases it against the current H_PTR and returns.
//   - A bare `jsr SYS_X` would push an absolute return address, so slots that
//     may allocate are GATE-marked in sys.inc and must be called through
//     `scall()` (= jsr SYS_GATE ; .word SYS_X). Non-allocating slots keep the
//     cheap bare jsr: without allocation there is no GC and no move.
// What a plugin derives itself (lptr results, W0 = entry) is valid only until
// its next allocating call — the same rule as for any heap payload pointer.
// The dispatcher saves/restores the caller's LH and SB on FS, so plugins may
// call plugins; a suspended task's HW-stack image holds only offsets and
// kernel addresses, so another task's compaction cannot break it.
//
// How the trampolines work. None of them moves a byte on the HW stack: the
// caller's A, X, Y and P are parked in zero page (PIC_A.., defs.asm — a
// trampoline has no yield point and the IRQ uses none of them), the return
// address is rewritten where it lies ($0101,x / $0102,x after `tsx`), and the
// way out is `rts` through an address on the stack (_pic_out). The +1s come
// from the carry: with O_HEADER = 2,
//     target - 1     = offset + H_PTR + 1        one add with C set
//     kept on stack  = (ret + 1) - H_PTR         one subtract (ret + 1 = the
//                                                operand's address)
//     sys_lret       = kept + H_PTR' + 1         one add with C set; the
//                                                `rts` adds the last 1 → ret + 3
// A round trip lcall + rts costs ~250 cycles, a gated call ~240 on top of
// the slot's own, ljmp ~130 (tests/test_plugin_pic.py pins the bounds).
//
// sys_lenter — in: HW stack holds base+2 (the signature jsr's return addr).
//   out: W0 = base+3 (the "W0 = your code's first byte" convention CODE()
//   blobs rely on), continues at base+3. Clobbers A, X.
// -----------------------------------------------------------------------------
#importonce
#import "defs.asm"
#import "sys.inc"

.errorif O_HEADER != 2 || H_PTR != 0, "plugin_rt.asm: the carry arithmetic assumes O_HEADER = 2 and H_PTR = 0"

sys_lenter:
    tsx
    sec                             // W0 = ret + 1 = entry
    lda $0101,x
    adc #0
    sta W0
    lda $0102,x
    adc #0
    sta W0+1
    rts

// -----------------------------------------------------------------------------
// sys_ljmp_ax — `jmp SYS_LJMP_AX` with A/X = lo/hi of (target - lib_base).
//   For computed dispatch (jump tables of `.word loff(label)`).
//   Clobbers A, Y, C, PIC_LO; X preserved.
// -----------------------------------------------------------------------------
sys_ljmp_ax:
    ldy #H_PTR
    sec                             // target - 1 = offset + H_PTR + 1
    adc (LH),y
    sta PIC_LO
    iny
    txa
    adc (LH),y
    pha
    lda PIC_LO
    pha
    rts

// -----------------------------------------------------------------------------
// sys_lcall — `jsr SYS_LCALL ; .word target - lib_base` (pic.inc lcall()).
//   Calls base+off. A, X, Y and P (including C) reach the callee untouched.
//   The callee sees the HW stack as [ret_hi' ret_lo' lret_hi lret_lo]: its
//   `rts` enters sys_lret, which returns past the inline operand in the
//   payload's CURRENT location.
// sys_gate  — `jsr SYS_GATE ; .word SYS_X` (pic.inc scall()). Same frame,
//   absolute kernel target: for GATE-marked (allocating) slots.
// One body: the carry says which, from the php to the branch that asks.
// -----------------------------------------------------------------------------
sys_gate:
    php
    sec
    .byte $2C                       // bit abs: over the php / clc (C stays)
sys_lcall:
    php
    clc
    sta PIC_A
    stx PIC_X
    sty PIC_Y
    pla
    sta PIC_P
    tsx                             // $0101,x / $0102,x = ret = &operand - 1
    inc $0101,x
    bne !+
    inc $0102,x
!:
    lda $0101,x                     // PIC_TGT = &operand
    sta PIC_TGT
    lda $0102,x
    sta PIC_TGT+1
    lda #>(sys_lret-1)              // the callee's return address
    pha
    lda #<(sys_lret-1)
    pha
    ldy #0
    bcs _pic_gate
    sec                             // target - 1 = offset + H_PTR + 1
    lda (PIC_TGT),y
    adc (LH),y
    sta PIC_LO
    iny
    lda (PIC_TGT),y
    adc (LH),y
_pic_push:
    pha                             // stack: ret, lret - 1, target - 1
    lda PIC_LO
    pha
    ldy #H_PTR                      // ret := (ret + 1) - H_PTR, in place
    sec
    lda PIC_TGT
    sbc (LH),y
    sta $0101,x
    iny
    lda PIC_TGT+1
    sbc (LH),y
    sta $0102,x
    bcs _pic_out                    // (always: the operand lies above H_PTR)
_pic_gate:
    lda (PIC_TGT),y                 // target - 1 = the slot's address - 1
    sbc #1                          // (C = 1)
    sta PIC_LO
    iny
    lda (PIC_TGT),y
    sbc #0
    bcs _pic_push                   // (always)

// -----------------------------------------------------------------------------
// sys_ljmp — `jsr SYS_LJMP ; .word target - lib_base` (pic.inc ljmp()).
//   Jumps to base+off, dropping the jsr's return address: the HW stack is as
//   it was before the jsr. Preserves A, X, Y, P. The offset takes the return
//   address's place and sys_lret's rebase does the rest.
// -----------------------------------------------------------------------------
sys_ljmp:
    php
    sta PIC_A
    stx PIC_X
    sty PIC_Y
    pla
    sta PIC_P
    tsx
    lda $0101,x                     // PIC_TGT = ret = &operand - 1
    sta PIC_TGT
    lda $0102,x
    sta PIC_TGT+1
    ldy #1
    lda (PIC_TGT),y
    sta $0101,x
    iny
    lda (PIC_TGT),y
    sta $0102,x
    jmp _pic_rebase

// sys_lret — reached by the callee's `rts`. Stack: what _pic_push kept of
//   the return address. Returns there with A, X, Y, P (the callee's results)
//   preserved.
sys_lret:
    php
    sta PIC_A
    stx PIC_X
    sty PIC_Y
    pla
    sta PIC_P
    tsx
_pic_rebase:
    ldy #H_PTR                      // + H_PTR + 1, in place
    sec
    lda (LH),y
    adc $0101,x
    sta $0101,x
    iny
    lda (LH),y
    adc $0102,x
    sta $0102,x
_pic_out:
    lda PIC_P                       // P last, after the loads
    pha
    lda PIC_A
    ldx PIC_X
    ldy PIC_Y
    plp
    rts
