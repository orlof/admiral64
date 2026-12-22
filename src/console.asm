// -----------------------------------------------------------------------------
// console.asm — consoles: one fullscreen text console per task.
//
// Console N belongs to task N (so MAX_TASKS of them, no heap object naming
// them). A task gets one with CONSOLE() (con_open; EDIT calls the same
// through SYS_CONSOLE) and loses it when it exits. The console is a
// 25x40 cell image: the VIC screen ($0400) while it is the shown one
// (CON_ON), else the owner's 1000-byte TYPE_STR buffer (t_scr[N], a GC
// root through task_gc_mark_all). Switching (con_service) copies $0400
// into the old owner's buffer and the new owner's buffer into $0400, then
// refills colour RAM (it is global).
//
// Routing: t_out[x] = the console task x prints on — its own once it owns
// one, else the one inherited from its parent at SPAWN (task 0 owns console
// 0 from boot; its buffer is allocated by the first CONSOLE() anywhere).
// screen.asm reads t_out/t_scr/CON_ON on every row access, so nothing
// here caches a raw pointer.
//
// Keyboard: the owner of CON_VIS (the console the user asked for) is the
// only task that reads keys (kbd_getchar, KEY()). The IRQ's CTRL+C= chord
// moves CON_VIS to the next owner (con_next: bytes only); the copy
// happens at the next task_switch, i.e. a statement boundary, a key wait,
// RECV, SLEEP or YIELD — never inside the IRQ.
//
// Invariants: task 0 is always an active owner; for x != 0, t_scr[x] != 0
// iff t_out[x] == x; CON_VIS names an active owner; t_out[x] names an
// active owner or 0; hidden ⇒ buffered (t_out[cur] != CON_ON ⇒ the
// buffer exists). CON_ON may name a dead task for a moment (its t_scr is 0,
// so the save copy is skipped).
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// -----------------------------------------------------------------------------
// con_next — CON_VIS := the next active owner after it (wraps; task 0
// guarantees termination). Bytes only: called from the IRQ. Clobbers A, X.
// -----------------------------------------------------------------------------
con_next:
    ldx CON_VIS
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
    stx CON_VIS
    rts

// -----------------------------------------------------------------------------
// con_buf_x — W2 = the payload of task X's console buffer (must exist).
// Leaf; clobbers A, Y; preserves X.
// -----------------------------------------------------------------------------
con_buf_x:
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
// con_alloc_x — allocate task X's 1000-byte console buffer unless it has
// one. May GC (str_alloc). Preserves X.
// -----------------------------------------------------------------------------
con_alloc_x:
    lda t_scr_hi,x
    bne _da_rts
    txa
    pha
    lda #<CON_BUF_SIZE
    sta ALLOC_SIZE
    lda #>CON_BUF_SIZE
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
// con_service — make $0400 show CON_VIS. Fast rts when it already does.
// Otherwise: $0400 → buf[CON_ON] (when that owner still has a buffer),
// CON_ON := CON_VIS, buf[CON_ON] → $0400, colour fill. Never allocates
// (con_open allocated both buffers up front), so no GC can run between
// taking a raw pointer and using it. V4' so the caller's W/B file survives.
// Called first thing in task_switch and from con_open / task_exit.
// -----------------------------------------------------------------------------
con_service:
    lda CON_VIS
    cmp CON_ON
    bne _ds_go
    rts
_ds_go:
    preamble_args(0, 0)
    ldx CON_ON
    lda t_scr_hi,x
    beq _ds_load                     // dead owner: nothing to save into
    jsr con_buf_x
    lda W2
    sta GC_DEST
    lda W2+1
    sta GC_DEST+1
    lda #<SCREEN_BASE
    sta W2
    lda #>SCREEN_BASE
    sta W2+1
    jsr _ds_copy                     // $0400 → buf[CON_ON]
_ds_load:
    ldx CON_VIS                      // read once: the IRQ may move it again
    stx CON_ON
    jsr con_buf_x
    lda #<SCREEN_BASE
    sta GC_DEST
    lda #>SCREEN_BASE
    sta GC_DEST+1
    jsr _ds_copy                     // buf[CON_ON] → $0400
    jsr screen_color_fill
    jmp postamble
_ds_copy:
    lda #<CON_BUF_SIZE
    sta W3
    lda #>CON_BUF_SIZE
    sta W3+1
    jmp mem_copy_down                // gc.asm: (W2) → (GC_DEST), W3 bytes

// -----------------------------------------------------------------------------
// con_close_x — task X is exiting: its console (if it owns one) goes away.
// Drops the buffer, sends every task that printed on it to console 0 and,
// when it was the one on screen, shows the next owner at once. Called by
// task_exit after t_state[X] = 0 (so con_next skips X).
// -----------------------------------------------------------------------------
con_close_x:
    lda #0
    sta t_scr_lo,x
    sta t_scr_hi,x
    ldy #MAX_TASKS-1
_dc_out:
    txa
    cmp t_out,y
    bne !+
    lda #0
    sta t_out,y                      // printed on the dying console → 0
!:
    dey
    bpl _dc_out
    cpx CON_VIS
    bne !+
    jsr con_next                     // X = dying: skipped (t_state = 0)
!:
    jmp con_service

// -----------------------------------------------------------------------------
// con_open — the running task gets its own console and it is shown, blank,
// cursor at 0,0. No-op when it already owns one. SYS_CONSOLE (GATE) and the
// body of CONSOLE(). Both buffers are allocated before anything else
// changes, so an ERR_OOM leaves no owner without a buffer.
// -----------------------------------------------------------------------------
con_open:
    ldx ts_cur
    txa
    cmp t_out,x
    beq _do_rts                      // already an owner
    jsr con_alloc_x                  // ours
    ldx #0
    jsr con_alloc_x                  // console 0's, if not yet (hidden ⇒ buffered)
    ldx ts_cur
    txa
    sta t_out,x
    stx CON_VIS
    jsr con_service
    jmp screen_clear
_do_rts:
    rts

// --- CONSOLE() → NONE ---------------------------------------------------------
builtin_console:
    jsr preamble_call_0_0
    jsr con_open
    jmp postamble_return_none
