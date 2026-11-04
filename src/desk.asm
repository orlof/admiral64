// -----------------------------------------------------------------------------
// desk.asm — desktops: one fullscreen virtual console per task.
//
// Desktop N belongs to task N (so MAX_TASKS of them, no heap object naming
// them). A task gets one with DESKTOP() (desk_open; EDIT calls the same
// through SYS_DESKTOP) and loses it when it exits. The desktop is a
// 25x40 cell image: the VIC screen ($0400) while it is the shown one
// (DESK_ON), else the owner's 1000-byte TYPE_STR buffer (t_scr[N], a GC
// root through task_gc_mark_all). Switching (desk_service) copies $0400
// into the old owner's buffer and the new owner's buffer into $0400, then
// refills colour RAM (it is global).
//
// Routing: t_out[x] = the desktop task x prints on — its own once it owns
// one, else the one inherited from its parent at SPAWN (task 0 owns desktop
// 0 from boot; its buffer is allocated by the first DESKTOP() anywhere).
// screen.asm reads t_out/t_scr/DESK_ON on every row access, so nothing
// here caches a raw pointer.
//
// Keyboard: the owner of DESK_VIS (the desktop the user asked for) is the
// only task that reads keys (kbd_getchar, KEY()). The IRQ's CTRL+C= chord
// moves DESK_VIS to the next owner (desk_next: bytes only); the copy
// happens at the next task_switch, i.e. a statement boundary, a key wait,
// RECV, SLEEP or YIELD — never inside the IRQ.
//
// Invariants: task 0 is always an active owner; for x != 0, t_scr[x] != 0
// iff t_out[x] == x; DESK_VIS names an active owner; t_out[x] names an
// active owner or 0; hidden ⇒ buffered (t_out[cur] != DESK_ON ⇒ the
// buffer exists). DESK_ON may name a dead task for a moment (its t_scr is 0,
// so the save copy is skipped).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// -----------------------------------------------------------------------------
// desk_next — DESK_VIS := the next active owner after it (wraps; task 0
// guarantees termination). Bytes only: called from the IRQ. Clobbers A, X.
// -----------------------------------------------------------------------------
desk_next:
    ldx DESK_VIS
_dn_step:
    inx
    cpx #MAX_TASKS
    bcc _dn_chk
    ldx #0
_dn_chk:
    lda t_state,x
    beq _dn_step
    txa
    cmp t_out,x                      // owner?
    bne _dn_step
    stx DESK_VIS
    rts

// -----------------------------------------------------------------------------
// desk_buf_x — W2 = the payload of task X's desktop buffer (must exist).
// Leaf; clobbers A, Y; preserves X.
// -----------------------------------------------------------------------------
desk_buf_x:
    lda t_scr_lo,x
    sta W2
    lda t_scr_hi,x
    sta W2+1
    ldy #H_PTR
    lda (W2),y
    pha
    iny
    lda (W2),y
    sta W2+1
    pla
    clc
    adc #O_HEADER
    sta W2
    bcc !+
    inc W2+1
!:
    rts

// -----------------------------------------------------------------------------
// desk_alloc_x — allocate task X's 1000-byte desktop buffer unless it has
// one. May GC (str_alloc). Preserves X.
// -----------------------------------------------------------------------------
desk_alloc_x:
    lda t_scr_hi,x
    bne _da_rts
    txa
    pha
    lda #<DESK_BUF_SIZE
    sta ALLOC_SIZE
    lda #>DESK_BUF_SIZE
    sta ALLOC_SIZE+1
    jsr str_alloc                    // RV = buffer
    pla
    tax
    lda RV
    sta t_scr_lo,x
    lda RV+1
    sta t_scr_hi,x
_da_rts:
    rts

// -----------------------------------------------------------------------------
// desk_service — make $0400 show DESK_VIS. Fast rts when it already does.
// Otherwise: $0400 → buf[DESK_ON] (when that owner still has a buffer),
// DESK_ON := DESK_VIS, buf[DESK_ON] → $0400, colour fill. Never allocates
// (desk_open allocated both buffers up front), so no GC can run between
// taking a raw pointer and using it. V4' so the caller's W/B file survives.
// Called first thing in task_switch and from desk_open / task_exit.
// -----------------------------------------------------------------------------
desk_service:
    lda DESK_VIS
    cmp DESK_ON
    bne _ds_go
    rts
_ds_go:
    preamble_args(0, 0)
    ldx DESK_ON
    lda t_scr_hi,x
    beq _ds_load                     // dead owner: nothing to save into
    jsr desk_buf_x
    lda W2
    sta GC_DEST
    lda W2+1
    sta GC_DEST+1
    lda #<SCREEN_BASE
    sta W2
    lda #>SCREEN_BASE
    sta W2+1
    jsr _ds_copy                     // $0400 → buf[DESK_ON]
_ds_load:
    ldx DESK_VIS                     // read once: the IRQ may move it again
    stx DESK_ON
    jsr desk_buf_x
    lda #<SCREEN_BASE
    sta GC_DEST
    lda #>SCREEN_BASE
    sta GC_DEST+1
    jsr _ds_copy                     // buf[DESK_ON] → $0400
    jsr screen_color_fill
    jmp postamble
_ds_copy:
    lda #<DESK_BUF_SIZE
    sta W3
    lda #>DESK_BUF_SIZE
    sta W3+1
    jmp mem_copy_down                // gc.asm: (W2) → (GC_DEST), W3 bytes

// -----------------------------------------------------------------------------
// desk_open — the running task gets its own desktop and it is shown, blank,
// cursor at 0,0. No-op when it already owns one. SYS_DESKTOP (GATE) and the
// body of DESKTOP(). Both buffers are allocated before anything else
// changes, so an ERR_OOM leaves no owner without a buffer.
// -----------------------------------------------------------------------------
desk_open:
    ldx ts_cur
    txa
    cmp t_out,x
    beq _do_rts                      // already an owner
    jsr desk_alloc_x                 // ours
    ldx #0
    jsr desk_alloc_x                 // desktop 0's, if not yet (hidden ⇒ buffered)
    ldx ts_cur
    txa
    sta t_out,x
    stx DESK_VIS
    jsr desk_service
    jmp screen_clear
_do_rts:
    rts

// --- DESKTOP() → NONE ---------------------------------------------------------
builtin_desktop:
    preamble_call(0, 0)
    jsr desk_open
    jmp postamble_return_none
