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
// plugin is executing (its own allocation, or — once a plugin can yield —
// another task's). That is safe because no absolute payload address ever
// survives across a call that may allocate:
//   - LH holds the code HANDLE, not the base. Every trampoline re-derives
//     base = (LH)->H_PTR + O_HEADER (_pic_base).
//   - lcall() and the GATE push a payload-RELATIVE return offset plus the
//     address of sys_lret; the callee's plain `rts` lands in sys_lret, which
//     rebases the offset against the current H_PTR and jumps.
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
// sys_lenter — in: HW stack holds base+2 (the signature jsr's return addr).
//   out: W0 = base+3 (the "W0 = your code's first byte" convention CODE()
//   blobs rely on), continues at base+3. Clobbers A, X, Y.
// -----------------------------------------------------------------------------
#importonce
#import "defs.asm"
#import "sys.inc"

sys_lenter:
    pla                             // ret lo (= base+2)
    tax
    pla                             // ret hi
    tay
    pha                             // put it back: `rts` lands at ret+1 = base+3
    txa
    pha
    clc                             // W0 = ret + 1 = entry
    txa
    adc #1
    sta W0
    tya
    adc #0
    sta W0+1
    rts

// _pic_base — PIC_BASE = (LH)->H_PTR + O_HEADER. Clobbers A, Y, C.
_pic_base:
    ldy #H_PTR
    lda (LH),y
    clc
    adc #O_HEADER
    sta PIC_BASE
    iny
    lda (LH),y
    adc #0
    sta PIC_BASE+1
    rts

// -----------------------------------------------------------------------------
// sys_lcall — `jsr SYS_LCALL ; .word target - lib_base` (pic.inc lcall()).
//   Calls base+off. A, X, Y and P (including C) reach the callee untouched.
//   The callee sees the HW stack as [ret_off_hi ret_off_lo lret_hi lret_lo]:
//   its `rts` enters sys_lret, which returns past the inline operand in the
//   payload's CURRENT location. Clobbers PIC_TGT, PIC_BASE.
// sys_gate  — `jsr SYS_GATE ; .word SYS_X` (pic.inc scall()). Same frame,
//   absolute kernel target: for GATE-marked (allocating) slots.
// -----------------------------------------------------------------------------
sys_lcall:
    php                             // stack: ret_hi ret_lo P A X Y
    pha
    txa
    pha
    tya
    pha
    jsr _pic_base
    tsx                             // $0105,x = ret_lo, $0106,x = ret_hi
    lda $0105,x                     // PIC_TGT = ret = &operand - 1
    sta PIC_TGT
    lda $0106,x
    sta PIC_TGT+1
    ldy #1                          // push target = base + operand
    lda (PIC_TGT),y
    clc
    adc PIC_BASE
    pha
    iny
    lda (PIC_TGT),y
    adc PIC_BASE+1
    pha
    jmp _call_tail

sys_gate:
    php
    pha
    txa
    pha
    tya
    pha
    jsr _pic_base
    tsx
    lda $0105,x
    sta PIC_TGT
    lda $0106,x
    sta PIC_TGT+1
    ldy #1                          // push target = operand (kernel address)
    lda (PIC_TGT),y
    pha
    iny
    lda (PIC_TGT),y
    pha

_call_tail:
    // stack: ret_hi ret_lo P A X Y tgt_lo tgt_hi; X still indexes ret.
    // Replace ret with its payload-relative return offset: (ret + 3) - base.
    sec
    lda PIC_TGT
    sbc PIC_BASE
    sta PIC_TGT
    lda PIC_TGT+1
    sbc PIC_BASE+1
    sta PIC_TGT+1
    clc
    lda PIC_TGT
    adc #3
    sta $0105,x
    lda PIC_TGT+1
    adc #0
    sta $0106,x
    pla                             // PIC_TGT = target
    sta PIC_TGT+1
    pla
    sta PIC_TGT
    pla                             // Y, X back
    tay
    pla
    tax
    pla                             // A, P parked in PIC_BASE (dead now)
    sta PIC_BASE
    pla
    sta PIC_BASE+1
    lda #>(sys_lret-1)              // stack: off_hi off_lo → push lret
    pha
    lda #<(sys_lret-1)
    pha
    lda PIC_BASE+1                  // restore P last, after A is loaded
    pha
    lda PIC_BASE
    plp
    jmp (PIC_TGT)

// sys_lret — reached by the callee's `rts`. Stack: [off_hi off_lo].
//   Jumps to base+off with A, X, Y, P (the callee's results) preserved.
sys_lret:
    php                             // stack: off_hi off_lo P A X Y
    pha
    txa
    pha
    tya
    pha
    jsr _pic_base
    tsx
    clc
    lda $0105,x
    adc PIC_BASE
    sta PIC_TGT
    lda $0106,x
    adc PIC_BASE+1
    sta PIC_TGT+1
    jmp _drop2_restore_jump

// -----------------------------------------------------------------------------
// sys_ljmp — `jsr SYS_LJMP ; .word target - lib_base` (pic.inc ljmp()).
//   Jumps to base+off, dropping the jsr's return address: the HW stack is as
//   it was before the jsr. Preserves A, X, Y, P.
// -----------------------------------------------------------------------------
sys_ljmp:
    php                             // stack: ret_hi ret_lo P A X Y
    pha
    txa
    pha
    tya
    pha
    jsr _pic_base
    tsx
    lda $0105,x
    sta PIC_TGT
    lda $0106,x
    sta PIC_TGT+1
    ldy #1
    lda (PIC_TGT),y
    clc
    adc PIC_BASE
    pha
    iny
    lda (PIC_TGT),y
    adc PIC_BASE+1
    sta PIC_TGT+1
    pla
    sta PIC_TGT
_drop2_restore_jump:
    // Drop the 2 bytes under the saved registers (slide P A X Y up), then
    // restore and jump. X = SP snapshot with $0105/$0106,x = the 2 bytes.
    lda $0104,x
    sta $0106,x
    lda $0103,x
    sta $0105,x
    lda $0102,x
    sta $0104,x
    lda $0101,x
    sta $0103,x
    inx
    inx
    txs
    pla
    tay
    pla
    tax
    pla
    plp
    jmp (PIC_TGT)

// -----------------------------------------------------------------------------
// sys_ljmp_ax — `jmp SYS_LJMP_AX` with A/X = lo/hi of (target - lib_base).
//   For computed dispatch (jump tables of `.word loff(label)`).
//   Clobbers A, Y, C, PIC_TGT, PIC_BASE; X preserved.
// -----------------------------------------------------------------------------
sys_ljmp_ax:
    pha
    txa
    pha
    jsr _pic_base
    pla
    tax
    pla
    clc
    adc PIC_BASE
    sta PIC_TGT
    txa
    adc PIC_BASE+1
    sta PIC_TGT+1
    jmp (PIC_TGT)

// Reserved-slot target: a plugin built against a newer sys.inc jumped into
// a slot this kernel doesn't implement (or the retired v2 SYS_RELOC slot).
sys_unimpl:
    jmp panic_type
