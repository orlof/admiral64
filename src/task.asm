// -----------------------------------------------------------------------------
// task.asm — preemptive multitasking core: context switch + N-task lifecycle.
//
// PLANS/multitasking.md, milestone B. A task is an interpreter execution
// context. Per-task (swapped on a switch): the software stacks FS/RS, the
// zero-page register file ($02-$1F, $31-$47 — FSP/RSP/FP, RV/RV2, W0-W3/
// B0-B7, LEX_*, SCREEN_ROW/COL, CURRENT_SCOPE/ROOT_SCOPE, METHOD_RECEIVER),
// and the 6510 hardware stack (page $01), copy-swapped through a per-task
// buffer. SHARED (never swapped): the heap allocator + GC ($20-$30, $48),
// WM_FLAGS, STOP_REQUESTED — one heap, one screen. Scopes are per-task.
//
// Scheduling: cooperative via YIELD(), plus preemption — the jiffy IRQ sets
// TASK_SWITCH_PENDING and parser_stmt switches at the next statement boundary
// (GC-safe: live state is on FS/RS there, transient ZP is idle).
//
// Memory: every task owns one task block (defs.asm TB_* / TASK_BLOCK_SIZE)
// carved from the handle end of the heap — NEXT_HANDLE -= size — so it sits
// above everything gc_compact moves and needs no handle, no flag and no
// special case in the collector. Task 0's block (bigger stacks) is carved
// once at boot by task_boot0; SPAWN takes a runtime block from the free
// list (tb_free, link in the block's first two bytes) or carves a new one
// (gc_collect retry once, then ERR_OOM); task_exit returns it to the list
// once the dying task's stacks are no longer in use. Block layout (images
// first so the offsets are the same for every block):
//   +$000  HW-stack image (256)      +$100  ZP file (53 of 64)
//   +$140  lexer indent state (17/20) +$154  line editor (72)
//   +$19C  current window handle     +$1A0  FS, then RS (sizes per block type)
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "sys.inc"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"



// ZP save block: two ranges, $02-$1F (30 B) then $31-$47 (23 B) = 53 B.
.const ZPS_R1_LO = $02
.const ZPS_R1_HI = $20               // exclusive
.const ZPS_R2_LO = $31
.const ZPS_R2_HI = $48               // exclusive
.const ZPS_N     = (ZPS_R1_HI - ZPS_R1_LO) + (ZPS_R2_HI - ZPS_R2_LO)   // 53

// Per-task scalars.
ts_cur:      .byte 0
ts_target:   .byte 0
ts_sp_tmp:   .byte 0
ts_y_tmp:    .byte 0                 // _ts_runnable: caller's Y (ts_pick_next's loop counter)
_bsp_slot:   .byte 0
_tgma_i:     .byte 0
_tex_dying:  .byte 0
t_state:     .fill MAX_TASKS, 0      // 0 = free, 1 = active
t_hwsp:      .fill MAX_TASKS, 0
t_func_lo:   .fill MAX_TASKS, 0
t_func_hi:   .fill MAX_TASKS, 0
t_blk_lo:    .fill MAX_TASKS, 0      // task block base (see header)
t_blk_hi:    .fill MAX_TASKS, 0
// Shell-restart guard, per task (see repl_try_shell): set when a panic
// restarts SHELL, cleared when THAT task reaches an interactive key wait.
// A single global byte let any other task's key wait defeat the guard.
t_shell_retry: .fill MAX_TASKS, 0
// Channels (PLANS/multitasking.md ch. 9). t_wait = list handle the task is
// blocked on in RECV (0 = not waiting); t_wake = jiffies left in SLEEP (the
// IRQ counts it down; 0 = awake); t_res = the task's result channel (a list
// SPAWN returned to the parent; task_bootstrap appends the body's value).
// ts_pick_next skips a task whose t_wake != 0 or whose t_wait list is empty.
// t_wait/t_res are GC roots (task_gc_mark_all).
t_wait_lo:   .fill MAX_TASKS, 0
t_wait_hi:   .fill MAX_TASKS, 0
t_wake_lo:   .fill MAX_TASKS, 0
t_wake_hi:   .fill MAX_TASKS, 0
t_res_lo:    .fill MAX_TASKS, 0
t_res_hi:    .fill MAX_TASKS, 0
// Fullscreen desktop (EDIT): 2 = the task holds one (WM_FLAGS bit 1 while it
// runs, set at switch-in), 0 = none. See wmcore.asm "desktops".
t_desk:      .fill MAX_TASKS, 0
// Free runtime task blocks (LIFO; link = first word of the block). 0 = none.
tb_free:     .word 0
// FS floor of the RUNNING task (t_blk + TB_STACKS): preamble's overflow
// guard compares FP against it. Set by task_boot0 and ts_load_target_zp.
fs_floor:    .word 0

// Line-editor image: repl_line_buf (64 B, at $033C) followed by the 7-byte
// scalar block (repl_ledit_scalars). 72 B at TB_LEDIT.
.const T_LEDIT_BUF_N = 64
.const T_LEDIT_SCAL_N = 7        // = REPL_LEDIT_N (repl.asm); kept in sync

// -----------------------------------------------------------------------------
// _tb_ptr — $4C/$4D (WM_SCR_PTR, transient scratch outside the saved ZP
// ranges) = t_blk[X] + A:Y (lo:hi offset). Leaf; preserves X.
// -----------------------------------------------------------------------------
_tb_ptr:
    clc
    adc t_blk_lo,x
    sta $4C
    tya
    adc t_blk_hi,x
    sta $4D
    rts

// -----------------------------------------------------------------------------
// _tb_end — W0 = end of task X's RS (A = 0) or FS (A = 1): block base + the
// size that depends on the block type (task 0 has the bigger stacks).
// Leaf; clobbers A, Y; preserves X.
// -----------------------------------------------------------------------------
_tb_end:
    tay
    cpx #0
    bne !+
    iny
    iny
!:
    lda t_blk_lo,x
    clc
    adc _tb_end_lo,y
    sta W0
    lda t_blk_hi,x
    adc _tb_end_hi,y
    sta W0+1
    rts
_tb_end_lo: .byte <TASK_BLOCK_SIZE, <(TB_STACKS + TB_FS_SIZE), <TASK0_BLOCK_SIZE, <(TB_STACKS + TASK0_FS_SIZE)
_tb_end_hi: .byte >TASK_BLOCK_SIZE, >(TB_STACKS + TB_FS_SIZE), >TASK0_BLOCK_SIZE, >(TB_STACKS + TASK0_FS_SIZE)

// -----------------------------------------------------------------------------
// _tb_carve — carve a block of W1 bytes from the handle end: NEXT_HANDLE -=
// W1; t_blk[X] = NEXT_HANDLE. No room check (callers do it). Leaf.
// -----------------------------------------------------------------------------
_tb_carve:
    sec
    lda NEXT_HANDLE
    sbc W1
    sta NEXT_HANDLE
    sta t_blk_lo,x
    lda NEXT_HANDLE+1
    sbc W1+1
    sta NEXT_HANDLE+1
    sta t_blk_hi,x
    rts

// -----------------------------------------------------------------------------
// task_boot0 — boot (right after alloc_init, before the first V4' call):
// carve task 0's block from the fresh heap and point FSP/FP/RSP at its
// empty stacks. Never freed.
// -----------------------------------------------------------------------------
task_boot0:
    lda #<TASK0_BLOCK_SIZE
    sta W1
    lda #>TASK0_BLOCK_SIZE
    sta W1+1
    ldx #0
    jsr _tb_carve
    jsr _tb_set_floor
    lda #1
    jsr _tb_end                      // W0 = FS end
    lda W0
    sta FSP
    sta FP
    lda W0+1
    sta FSP+1
    sta FP+1
    lda #0
    jsr _tb_end                      // W0 = RS end
    lda W0
    sta RSP
    lda W0+1
    sta RSP+1
    rts

// _tb_set_floor — fs_floor = t_blk[X] + TB_STACKS. Leaf; preserves X.
_tb_set_floor:
    lda t_blk_lo,x
    clc
    adc #<TB_STACKS
    sta fs_floor
    lda t_blk_hi,x
    adc #>TB_STACKS
    sta fs_floor+1
    rts

// -----------------------------------------------------------------------------
// task_get_wmcur — W0 = task X's current-window handle: live wm_cur_h for
// the running task, the block-saved copy for a suspended one. Clobbers A, Y,
// $4C/$4D.
// -----------------------------------------------------------------------------
task_get_wmcur:
    cpx ts_cur
    bne _tgw_saved
    lda wm_cur_h
    sta W0
    lda wm_cur_h+1
    sta W0+1
    rts
_tgw_saved:
    lda #<TB_WMCUR
    ldy #>TB_WMCUR
    jsr _tb_ptr
    ldy #0
    lda ($4C),y
    sta W0
    iny
    lda ($4C),y
    sta W0+1
    rts

// Preemption flag: set by the IRQ, checked (and cleared) at parser_stmt.
TASK_SWITCH_PENDING: .byte 0
// Ticks left in the current slice (defs.asm TASK_SLICE_TICKS; IRQ counts down).
TASK_TICKS:          .byte 0

// Keyboard focus: the task index whose kbd_getchar/GETC may read keys. Other
// tasks' input waits (yields) until focused. Cycled by the CTRL+C= chord
// via the IRQ. CBM_LAST latches the chord level for edge detection.
TASK_FOCUS: .byte 0
CBM_LAST:   .byte 0
// RUN/STOP level seen by the previous IRQ tick (edge detection: a press
// requests one break, STOP_REQUESTED; a release withdraws the request).
STOP_LAST:  .byte 0
// Desktops (wmcore.asm): DESK_VIS = the task whose fullscreen desktop shows,
// $FF = the window desktop. DESK0_FOCUS = the focus to give back when the
// window desktop returns. DESK_REDRAW = the shown fullscreen desktop must
// repaint itself (kbd_getchar hands its owner a 0 "key").
DESK_VIS:    .byte $FF
DESK0_FOCUS: .byte 0
DESK_REDRAW: .byte 0
// WM_REFRESH_PENDING ($02A7, sys.inc WM_PENDING_ADDR): 1 = window gone, 2 =
// focus changed (the plugin raises the focused window) -> the WM plugin's
// REFRESH repaints. Defined in wmcore.asm.

// -----------------------------------------------------------------------------
// task_init — boot: task 0 = the running REPL; others free.
// -----------------------------------------------------------------------------
task_init:
    lda #0
    sta ts_cur
    sta TASK_SWITCH_PENDING
    sta TASK_FOCUS
    sta CBM_LAST
    sta STOP_LAST
    sta STOP_REQUESTED
    sta DESK_REDRAW
    sta WM_REFRESH_PENDING
    sta wm_cur_h                     // fullscreen (fixed RAM: not in the PRG image)
    sta wm_cur_h+1
    ldx #2*KROOT_COUNT-1
!:
    sta KROOTS,x                     // root slots empty (fixed RAM too)
    dex
    bpl !-
    lda #$FF
    sta DESK_VIS                     // the window desktop is showing
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS
    ldx #MAX_TASKS-1
    lda #0
    sta tb_free
    sta tb_free+1
_ti_clear:
    sta t_state,x
    sta t_desk,x
    sta t_shell_retry,x
    sta t_wait_lo,x
    sta t_wait_hi,x
    sta t_wake_lo,x
    sta t_wake_hi,x
    sta t_res_lo,x
    sta t_res_hi,x
    dex
    bpl _ti_clear
    lda #1
    sta t_state+0
    rts

// sys_task_cur — SYS_TASK_CUR: A = the running task's index (the WM plugin
// stamps it into a new window as its owner, "O"). Leaf.
sys_task_cur:
    lda ts_cur
    rts

// -----------------------------------------------------------------------------
// task_break_if_focused — the caller saw STOP_REQUESTED's bit 7 (RUN/STOP
// pressed): break (ERR_BREAK) only if the running task has the keyboard
// focus. The request is global, so without this whichever task reached a
// statement boundary first died, regardless of the window selected with
// CTRL+C=. A background task runs on and the request stays pending until
// the focused task's next statement (or a release withdraws it). Returns
// with A clobbered, X/Y kept when the task is not focused. Leaf.
// -----------------------------------------------------------------------------
task_break_if_focused:
    lda ts_cur
    cmp TASK_FOCUS
    bne !+
    jmp panic_break
!:
    rts

// -----------------------------------------------------------------------------
// task_focus_next — advance keyboard focus to the next active task (wraps)
// that is not on a fullscreen desktop of its own; the current one only if
// there is no other; $FF (nobody) if there is none at all — say the REPL is
// in EDIT and its desktop is hidden. Works from TASK_FOCUS = $FF too.
// Byte-only, IRQ-safe. Leaf.
// -----------------------------------------------------------------------------
task_focus_next:
    ldx TASK_FOCUS
    ldy #MAX_TASKS
_tfn_loop:
    inx
    cpx #MAX_TASKS
    bcc !+
    ldx #0
!:
    lda t_state,x
    beq _tfn_next
    lda t_desk,x                     // on its own fullscreen desktop
    beq _tfn_done
_tfn_next:
    dey
    bne _tfn_loop
    ldx #$FF                         // none: nobody reads keys
_tfn_done:
    stx TASK_FOCUS
    rts

// -----------------------------------------------------------------------------
// ts_pick_next — X = next RUNNABLE task after ts_cur (round-robin), or ts_cur
// if there is none. Runnable = active, not sleeping (t_wake = 0) and not
// blocked in RECV on an empty list (t_wait = 0 or its O_LEN != 0). The
// running task is visited last, so a blocked caller keeps spinning in its
// RECV/SLEEP loop only when nobody else can run. Clobbers A,X,Y,$4C-$4F.
// -----------------------------------------------------------------------------
ts_pick_next:
    ldx ts_cur
    ldy #MAX_TASKS
_tpn_loop:
    inx
    cpx #MAX_TASKS
    bcc !+
    ldx #0
!:
    lda t_state,x
    beq _tpn_next
    jsr _ts_runnable
    bne _tpn_done
_tpn_next:
    dey
    bne _tpn_loop
    ldx ts_cur                       // nobody else runnable
_tpn_done:
    rts

// _ts_runnable — A != 0 (Z clear) if task X may run (see ts_pick_next).
// Preserves X and Y: Y is ts_pick_next's loop counter, and clobbering it
// (O_LEN = 0 → Y = 1) made the scan stop at the first RECV-blocked task, so
// a runnable task behind it in slot order never ran — a fed worker never
// woke, and a task exiting with a blocked neighbour hung in task_exit.
// A pending RUN/STOP wakes the focused task whatever it waits on (SLEEP,
// RECV): its wait loop then sees the request and takes the break.
_ts_runnable:
    bit STOP_REQUESTED
    bpl !+
    cpx TASK_FOCUS
    beq _tsr_rts
!:
    lda t_wake_lo,x
    ora t_wake_hi,x
    bne _tsr_no                      // sleeping
    lda t_wait_lo,x
    sta $4E
    ora t_wait_hi,x
    beq _tsr_rts                     // not waiting → runnable
    lda t_wait_hi,x
    sta $4F
    sty ts_y_tmp
    ldy #H_PTR
    lda ($4E),y
    sta $4C
    iny
    lda ($4E),y
    sta $4D
    ldy #O_LEN
    lda ($4C),y
    iny
    ora ($4C),y                      // A = O_LEN lo|hi: non-empty → runnable
    ldy ts_y_tmp
    cmp #0                           // Z from A again (ldy took it from Y)
    rts
_tsr_no:
    lda #0
    rts
_tsr_rts:
    lda #1
    rts

// -----------------------------------------------------------------------------
// ts_save_cur_zp / ts_load_target_zp — copy the 53-byte ZP register file to/
// from a task's save block. Run before the critical section (jsr-clean). Both
// use $4C/$4D (WM_SCR_PTR, transient scratch) as the block pointer — it is
// outside the saved ranges, so saving/restoring never clobbers a live cell
// ($08/$09 is SB, a per-task plugin register, and must round-trip intact).
// -----------------------------------------------------------------------------
ts_save_cur_zp:
    // The four LEX_* payload pointers are absolute addresses into the source
    // string. Another task's compaction may move that string while this one
    // sleeps, so they are saved as OFFSETS (same trick gc_collect uses for
    // the running task) and rebased from the handle on restore.
    lda LEX_SRC_HANDLE
    ora LEX_SRC_HANDLE+1
    beq !+
    jsr _lex_load_base
    jsr _lex_to_offsets
!:
    ldx ts_cur
    lda #<TB_ZPSAVE
    ldy #>TB_ZPSAVE
    jsr _tb_ptr
    ldy #0
    ldx #ZPS_R1_LO
_tscz_r1:
    lda $00,x
    sta ($4C),y
    inx
    iny
    cpx #ZPS_R1_HI
    bne _tscz_r1
    ldx #ZPS_R2_LO
_tscz_r2:
    lda $00,x
    sta ($4C),y
    inx
    iny
    cpx #ZPS_R2_HI
    bne _tscz_r2
    // indent_stack(16)+indent_depth(1) -> block TB_INDENT
    ldx ts_cur
    lda #<TB_INDENT
    ldy #>TB_INDENT
    jsr _tb_ptr
    ldy #16
_tscz_ind:
    lda indent_stack,y               // indent_depth = indent_stack+16
    sta ($4C),y
    dey
    bpl _tscz_ind
    // line editor: repl_line_buf(64) + repl_ledit_scalars(7) -> block TB_LEDIT
    ldx ts_cur
    lda #<TB_LEDIT
    ldy #>TB_LEDIT
    jsr _tb_ptr
    ldy #T_LEDIT_BUF_N - 1
_tscz_lbuf:
    lda repl_line_buf,y
    sta ($4C),y
    dey
    bpl _tscz_lbuf
    // advance pointer past the 64-byte line buffer, then copy the 7 scalars
    lda $4C
    clc
    adc #T_LEDIT_BUF_N
    sta $4C
    bcc !+
    inc $4D
!:
    ldy #T_LEDIT_SCAL_N - 1
_tscz_lsc:
    lda repl_ledit_scalars,y
    sta ($4C),y
    dey
    bpl _tscz_lsc
    // save current-window handle -> block TB_WMCUR
    ldx ts_cur
    lda #<TB_WMCUR
    ldy #>TB_WMCUR
    jsr _tb_ptr
    ldy #0
    lda wm_cur_h
    sta ($4C),y
    iny
    lda wm_cur_h+1
    sta ($4C),y
    rts

ts_load_target_zp:
    // The incoming task starts a full slice: a yield (GETIN poll, RECV,
    // SLEEP) hands over the rest of the outgoing one, not its leftovers.
    // (task_switch and task_exit both come through here.)
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS
    lda #0
    sta TASK_SWITCH_PENDING
    ldx ts_target
    lda #<TB_ZPSAVE
    ldy #>TB_ZPSAVE
    jsr _tb_ptr
    ldy #0
    ldx #ZPS_R1_LO
_tltz_r1:
    lda (WM_SCR_PTR),y
    sta $00,x
    inx
    iny
    cpx #ZPS_R1_HI
    bne _tltz_r1
    ldx #ZPS_R2_LO
_tltz_r2:
    lda (WM_SCR_PTR),y
    sta $00,x
    inx
    iny
    cpx #ZPS_R2_HI
    bne _tltz_r2
    // LEX_* were saved as offsets: rebase against the source's CURRENT
    // payload address (it may have been compacted while we slept).
    lda LEX_SRC_HANDLE
    ora LEX_SRC_HANDLE+1
    beq !+
    jsr _lex_load_base
    jsr _lex_from_offsets
!:
    // block TB_INDENT -> indent_stack(16)+indent_depth(1)
    ldx ts_target
    lda #<TB_INDENT
    ldy #>TB_INDENT
    jsr _tb_ptr
    ldy #16
_tltz_ind:
    lda (WM_SCR_PTR),y
    sta indent_stack,y
    dey
    bpl _tltz_ind
    // block TB_LEDIT -> repl_line_buf(64) + repl_ledit_scalars(7)
    ldx ts_target
    lda #<TB_LEDIT
    ldy #>TB_LEDIT
    jsr _tb_ptr
    ldy #T_LEDIT_BUF_N - 1
_tltz_lbuf:
    lda (WM_SCR_PTR),y
    sta repl_line_buf,y
    dey
    bpl _tltz_lbuf
    lda WM_SCR_PTR
    clc
    adc #T_LEDIT_BUF_N
    sta WM_SCR_PTR
    bcc !+
    inc WM_SCR_PTR+1
!:
    ldy #T_LEDIT_SCAL_N - 1
_tltz_lsc:
    lda (WM_SCR_PTR),y
    sta repl_ledit_scalars,y
    dey
    bpl _tltz_lsc
    // restore current-window handle and re-derive buf/geometry from it
    ldx ts_target
    jsr _tb_set_floor                // preamble guard follows the target
    lda #<TB_WMCUR
    ldy #>TB_WMCUR
    jsr _tb_ptr
    ldy #0
    lda ($4C),y
    sta wm_cur_h
    iny
    lda ($4C),y
    sta wm_cur_h+1
    // WM_FLAGS bit 1 = this task owns the shown-or-hidden fullscreen desktop
    // (raw screen writes). Bit 2 is the IRQ's, hence the sei.
    ldx ts_target
    php
    sei
    lda WM_FLAGS
    and #$FF-2
    ora t_desk,x
    sta WM_FLAGS
    plp
    jmp wm_reactivate                // (rts from there)

// -----------------------------------------------------------------------------
// task_switch — round-robin to the next active task; no-op if alone. The HW-
// stack swap is a jsr/push/pull-free critical section; the image pointers
// ($4C/$4D for the saver, $4E/$4F for the loader — both transient WM
// scratch) are computed before the swap so no block is page-aligned.
// -----------------------------------------------------------------------------
task_switch:
    jsr ts_pick_next
    cpx ts_cur
    bne !+
    rts
!:
    stx ts_target
    jsr ts_save_cur_zp
    jsr ts_load_target_zp

    // Image pointers: $4C/$4D = hwbuf[cur], $4E/$4F = hwbuf[target].
    ldx ts_cur
    lda t_blk_lo,x
    sta $4C
    lda t_blk_hi,x
    sta $4D
    ldx ts_target
    lda t_blk_lo,x
    sta $4E
    lda t_blk_hi,x
    sta $4F

    // --- critical section: no jsr / push / pull until the rts ---
    // IRQ-off: a timer IRQ mid-swap would push onto the stack we are copying.
    sei
    tsx
    stx ts_sp_tmp
    txa
    ldy ts_cur
    sta t_hwsp,y
    ldy ts_sp_tmp
_tsw_sv:
    iny
    beq _tsw_sv_done
    lda $0100,y
    sta ($4C),y                      // hwbuf[cur][y]
    jmp _tsw_sv
_tsw_sv_done:

    ldx ts_target
    lda t_hwsp,x
    // S = target SP BEFORE the image is written: an NMI (RESTORE) is not
    // masked by sei and pushes at S; with S still the old task's it could
    // land inside the bytes being restored.
    tax
    txs
    tay
_tsw_ld:
    iny
    beq _tsw_ld_done
_tsw_ld_ld:
    lda ($4E),y                      // hwbuf[target][y]
    sta $0100,y
    jmp _tsw_ld
_tsw_ld_done:

    lda ts_target
    sta ts_cur
    cli
    rts

// -----------------------------------------------------------------------------
// task_bootstrap — first entry of a fresh task: run its body (a callable
// TYPE_STR rooted on the task RS) via parser_exec, then exit.
// -----------------------------------------------------------------------------
task_bootstrap:
    ldx ts_cur
    lda t_func_lo,x
    sta W0
    lda t_func_hi,x
    sta W0+1
    rs_push(W0)
    jsr parser_exec                  // RV = body value (RETURN ends it)
    // Deliver it to the result channel SPAWN handed the parent: RECV(T)
    // is the join. Still on this task's stacks, so both are GC-rooted via
    // RS during the append. A task that panics exits via error_handler,
    // which sends -ERROR_CODE instead (admiral.asm).
    ldx ts_cur
    lda t_res_lo,x
    sta W0
    lda t_res_hi,x
    sta W0+1
    rs_push(W0)
    rs_push(RV)
    jsr list_append
    // fall into task_exit

// -----------------------------------------------------------------------------
// task_exit — free the current task and switch to another active one. Does NOT
// save the dying task. Task 0 (the REPL) never exits. The task's current
// window (unless ROOT) is removed from WINDOWS first — its handle lives in
// the dying scope, so nothing else could ever close it.
// -----------------------------------------------------------------------------
task_exit:
    jsr desk_release                 // drop its fullscreen desktop (if any)
    jsr wm_task_release              // close the task's window (if any)
    ldx ts_cur
    stx _tex_dying
    lda #0
    sta t_state,x
    jsr ts_pick_next                 // X = another active task (task 0 at worst)
    stx ts_target
    // If the dying task held focus, pass it on (window desktop tasks only).
    lda ts_cur
    cmp TASK_FOCUS
    bne !+
    jsr task_focus_next
    lda #2                           // focus changed: raise its window too
    sta WM_REFRESH_PENDING
!:
    jsr ts_load_target_zp
    ldx ts_target
    lda t_blk_lo,x
    sta $4E
    lda t_blk_hi,x
    sta $4F
    sei
    lda t_hwsp,x
    tax
    txs                              // S = target SP first (see task_switch)
    tay
_tex_loop:
    iny
    beq _tex_done
_tex_ld:
    lda ($4E),y                      // hwbuf[target][y]
    sta $0100,y
    jmp _tex_loop
_tex_done:
    lda ts_target
    sta ts_cur
    cli
    // Now running on the target's stacks: recycle the dying task's block
    // (link = its first word; the HW image never uses $0100/$0101).
    ldx _tex_dying
    lda t_blk_lo,x
    sta $4C
    lda t_blk_hi,x
    sta $4D
    ldy #0
    lda tb_free
    sta ($4C),y
    iny
    lda tb_free+1
    sta ($4C),y
    lda $4C
    sta tb_free
    lda $4D
    sta tb_free+1
    rts

// -----------------------------------------------------------------------------
// task_gc_mark_all — mark the RS roots of every active task. Running task uses
// its live RSP; suspended tasks use the RSP saved in their ZP block (offset 2
// = where $04 lands). FS is not GC-scanned. Clobbers A,X,Y,W0,W1,$0A,$0B.
// -----------------------------------------------------------------------------
task_gc_mark_all:
    lda #0
    sta _tgma_i
_tgma_loop:
    ldx _tgma_i
    lda t_state,x
    beq _tgma_next
    lda #0
    jsr _tb_end                      // W0 = RS end
    lda W0
    sta $0A
    lda W0+1
    sta $0B
    cpx ts_cur
    bne _tgma_saved
    lda RSP
    sta W0
    lda RSP+1
    sta W0+1
    jmp _tgma_walk
_tgma_saved:
    lda #<(TB_ZPSAVE + 2)            // saved RSP ($04 = ZP file offset 2)
    ldy #>(TB_ZPSAVE + 2)
    jsr _tb_ptr
    ldy #0
    lda ($4C),y
    sta W0
    iny
    lda ($4C),y
    sta W0+1
_tgma_walk:
    jsr gc_mark_rs_range
    ldx _tgma_i
    lda t_wait_lo,x
    sta W1
    lda t_wait_hi,x
    sta W1+1
    jsr _tgma_gray_w1
    lda t_res_lo,x
    sta W1
    lda t_res_hi,x
    sta W1+1
    jsr _tgma_gray_w1
    // A suspended task's current window (block TB_WMCUR): it may be the
    // only reference left once another task CLOSEd the window. The running
    // task's live wm_cur_h is kroots_mark's; its block copy is stale.
    cpx ts_cur
    beq _tgma_next
    lda #<TB_WMCUR
    ldy #>TB_WMCUR
    jsr _tb_ptr
    ldy #0
    lda ($4C),y
    sta W1
    iny
    lda ($4C),y
    sta W1+1
    jsr _tgma_gray_w1                // 0 = fullscreen: nothing to gray
_tgma_next:
    inc _tgma_i
    lda _tgma_i
    cmp #MAX_TASKS
    bne _tgma_loop
    rts
// _tgma_gray_w1 — gray the handle in W1 unless it is 0. Preserves X.
_tgma_gray_w1:
    lda W1
    ora W1+1
    beq _tgg_rts
    ldy #H_FLAGS
    lda (W1),y
    ora #FLAG_MARKED|FLAG_GRAY
    sta (W1),y
_tgg_rts:
    rts

// -----------------------------------------------------------------------------
// task_set_others_root_window — set the saved current-window of every active
// task EXCEPT the running one to the ROOT handle (A:X). Called from wm_start:
// tasks that were fullscreen default to the ROOT console once the WM starts.
// -----------------------------------------------------------------------------
task_set_others_root_window:
    sta _tsorw_lo
    stx _tsorw_hi
    ldx #0
_tsorw_loop:
    cpx ts_cur
    beq _tsorw_next
    lda t_state,x
    beq _tsorw_next
    lda #<TB_WMCUR
    ldy #>TB_WMCUR
    jsr _tb_ptr
    ldy #0
    lda _tsorw_lo
    sta ($4C),y
    iny
    lda _tsorw_hi
    sta ($4C),y
_tsorw_next:
    inx
    cpx #MAX_TASKS
    bne _tsorw_loop
    rts
_tsorw_lo: .byte 0
_tsorw_hi: .byte 0

// =============================================================================
// Builtins.
// =============================================================================

// --- YIELD() → NONE — cooperative switch to the next active task ------------
builtin_yield:
    preamble_call(0, 0)
    jsr task_switch
    jmp postamble_return_none

// --- SPAWN(body [, env]) → result channel — start `body` (a callable
// TYPE_STR) as a task. `env` (TYPE_DICT) becomes the task's ROOT_SCOPE as
// is — the parent keeps its reference, so every value in it is shared (any
// mutable one is a channel). Returns a fresh list to which task_bootstrap
// appends the body's value: RECV(T) joins the task.
builtin_spawn:
    preamble_call(1, 2)
    arg_get(0, W0)                   // W0 = body handle
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    beq !+
    jmp panic_type
!:
    // Optional ENV: read it now (W3 = args payload is a raw pointer that a
    // GC below would stale); the handle itself stays valid, rooted by the
    // args tuple on the caller RS.
    lda #0
    sta _bsp_env
    sta _bsp_env+1
    lda B7
    cmp #2
    bne _bsp_no_env
    arg_get(1, W1)
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_DICT
    beq !+
    jmp panic_type
!:
    lda W1
    sta _bsp_env
    lda W1+1
    sta _bsp_env+1
_bsp_no_env:
    // Find a free slot (1..MAX_TASKS-1).
    ldx #1
_bsp_find:
    lda t_state,x
    beq _bsp_got
    inx
    cpx #MAX_TASKS
    bcc _bsp_find
    jmp panic_task                   // all task slots busy
_bsp_got:
    stx _bsp_slot
    lda W0
    sta t_func_lo,x
    lda W0+1
    sta t_func_hi,x

    // Task block: free list first, else carve from the handle end (one
    // gc_collect retry, then ERR_OOM). gc_collect clobbers W0-W3; the body
    // is rooted via the args tuple on the caller RS and saved in t_func.
    lda tb_free
    ora tb_free+1
    beq _bsp_carve
    lda tb_free
    sta t_blk_lo,x
    sta W2
    lda tb_free+1
    sta t_blk_hi,x
    sta W2+1
    ldy #0
    lda (W2),y
    sta tb_free
    iny
    lda (W2),y
    sta tb_free+1
    jmp _bsp_have_blk
_bsp_carve:
    lda #0
    sta ALLOC_GC_TRIED
_bsp_carve_chk:
    sec
    lda NEXT_HANDLE
    sbc NEXT_DATA
    sta W2
    lda NEXT_HANDLE+1
    sbc NEXT_DATA+1
    sta W2+1
    sec
    lda W2
    sbc #<TASK_BLOCK_SIZE
    lda W2+1
    sbc #>TASK_BLOCK_SIZE
    bcs _bsp_carve_ok
    lda ALLOC_GC_TRIED
    beq !+
    jmp panic_oom
!:
    inc ALLOC_GC_TRIED
    jsr gc_collect
    jmp _bsp_carve_chk
_bsp_carve_ok:
    lda #<TASK_BLOCK_SIZE
    sta W1
    lda #>TASK_BLOCK_SIZE
    sta W1+1
    ldx _bsp_slot
    jsr _tb_carve
_bsp_have_blk:

    // Result channel: an empty list, rooted on the caller RS until the
    // slot goes active (t_res is only a root for active tasks).
    lda #0
    jsr list_alloc                   // RV = result list
    rs_push(RV)
    ldx _bsp_slot
    lda RV
    sta t_res_lo,x
    lda RV+1
    sta t_res_hi,x
    lda #0
    sta t_wait_lo,x
    sta t_wait_hi,x
    sta t_wake_lo,x
    sta t_wake_hi,x

    // Scope: ENV as given, else a fresh dict (may GC; body rooted via the
    // args tuple on the caller RS).
    lda _bsp_env
    ora _bsp_env+1
    beq _bsp_new_scope
    lda _bsp_env
    sta RV
    lda _bsp_env+1
    sta RV+1
    jmp _bsp_have_scope
_bsp_new_scope:
    jsr dict_alloc                   // RV = scope
_bsp_have_scope:

    ldx _bsp_slot
    // Root [body, scope] at the task RS bottom: [end-4]=body, [end-2]=scope.
    lda #0
    jsr _tb_end                      // W0 = RS end
    lda W0
    sec
    sbc #4
    sta W2
    lda W0+1
    sbc #0
    sta W2+1
    ldy #0
    lda t_func_lo,x
    sta (W2),y
    iny
    lda t_func_hi,x
    sta (W2),y
    iny
    lda RV
    sta (W2),y
    iny
    lda RV+1
    sta (W2),y

    // Zero the task's ZP-save block.
    lda #<TB_ZPSAVE
    ldy #>TB_ZPSAVE
    jsr _tb_ptr
    lda $4C
    sta W3
    lda $4D
    sta W3+1                         // W3 = zpsave base
    ldy #ZPS_N-1
    lda #0
_bsp_zero:
    sta (W3),y
    dey
    bpl _bsp_zero

    // Seed fields (W3 = zpsave base; W2 = RS end - 4; W0 = FS end).
    lda #1
    jsr _tb_end                      // W0 = FS end
    ldy #0                           // FSP ($02, off 0) = fs_end
    lda W0
    sta (W3),y
    iny
    lda W0+1
    sta (W3),y
    iny                              // RSP ($04, off 2) = rs_end - 4
    lda W2
    sta (W3),y
    iny
    lda W2+1
    sta (W3),y
    iny                              // FP ($06, off 4) = fs_end
    lda W0
    sta (W3),y
    iny
    lda W0+1
    sta (W3),y
    ldy #12                          // RV ($0E, off 12) = NONE
    lda #<NONE
    sta (W3),y
    iny
    lda #>NONE
    sta (W3),y
    ldy #47                          // CURRENT_SCOPE ($42, off 47) = scope
    lda RV
    sta (W3),y
    iny
    lda RV+1
    sta (W3),y
    iny                              // ROOT_SCOPE ($44, off 49) = scope
    lda RV
    sta (W3),y
    iny
    lda RV+1
    sta (W3),y

    // Prime the HW image to enter task_bootstrap on first switch-to:
    // hwbuf[$FE:$FF] = (task_bootstrap-1), hwsp = $FD.
    lda t_blk_lo,x
    sta W2
    lda t_blk_hi,x
    sta W2+1                         // W2 = hwbuf (TB_HWBUF = 0)
    ldy #$FE
    lda #<(task_bootstrap-1)
    sta (W2),y
    iny
    lda #>(task_bootstrap-1)
    sta (W2),y
    lda #$FD
    sta t_hwsp,x

    // Default current window: the ROOT console if the WM is running, else
    // fullscreen (0). The task can open its own window with WINDOW().
    lda #<TB_WMCUR
    ldy #>TB_WMCUR
    jsr _tb_ptr
    ldy #0
    lda WM_FLAGS
    lsr
    bcc _bsp_win0
    lda KROOTS+2*KROOT_ROOT
    sta ($4C),y
    iny
    lda KROOTS+2*KROOT_ROOT+1
    sta ($4C),y
    jmp _bsp_win_done
_bsp_win0:
    lda #0
    sta ($4C),y
    iny
    sta ($4C),y
_bsp_win_done:

    // Clean lexer indent state for the fresh task: all zero (depth 0,
    // stack[0]=0). parser_exec/lexer_init will set it up on entry.
    lda #<TB_INDENT
    ldy #>TB_INDENT
    jsr _tb_ptr
    ldy #16
    lda #0
_bsp_ind:
    sta ($4C),y
    dey
    bpl _bsp_ind

    lda #1
    sta t_state,x
    jmp postamble_pop_rv             // RV = result channel
_bsp_env: .word 0

// --- SEND(Q, X) → NONE — Q.APPEND(X); Q must be a list -----------------------
builtin_send:
    jsr preamble_call_2_2_w0_w1
    jsr _chan_check_w0
    rs_push(W0)
    rs_push(W1)
    jsr list_append
    jmp postamble_return_none

// _chan_check_w0 — ERR_TYPE unless W0 is a TYPE_LIST.
_chan_check_w0:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_LIST
    beq _cc_ok
    jmp panic_type
_cc_ok:
    rts

// --- RECV(Q) → Q.POP(0), blocking while Q is empty ---------------------------
// While blocked the task is marked waiting on Q (t_wait) so ts_pick_next
// skips it until some task appends; with nobody else runnable the loop
// spins here (task_switch is a no-op). RUN/STOP breaks out — otherwise a
// shell RECV with no sender would hang the machine. The mark is cleared
// before every look so a panic never leaves it behind. W0 survives the
// switch (ZP file is per task); W2 is reloaded after it.
builtin_recv:
    jsr preamble_call_1_1_w0
    jsr _chan_check_w0
_brecv_loop:
    ldx ts_cur
    lda #0
    sta t_wait_lo,x
    sta t_wait_hi,x
    ldy #H_PTR
    lda (W0),y
    sta W2
    iny
    lda (W0),y
    sta W2+1
    ldy #O_LEN
    lda (W2),y
    iny
    ora (W2),y
    bne _brecv_pop
    bit STOP_REQUESTED
    bpl !+
    jsr task_break_if_focused        // X kept
!:
    lda W0
    sta t_wait_lo,x
    lda W0+1
    sta t_wait_hi,x
    jsr task_switch
    jmp _brecv_loop
_brecv_pop:
    rs_push(W0)
    jsr _fs_push_zero
    jsr list_get                     // RV = Q[0]
    rs_push(RV)                      // keep it rooted across the delete
    rs_push(W0)
    jsr _fs_push_zero
    jsr list_del                     // Q.DEL(0)
    jmp postamble_pop_rv

_fs_push_zero:
    lda #0
    tax
    jmp _fs_push_ax

// --- SLEEP(N) → NONE — block for N jiffies (1/60 s); the IRQ counts down ----
// N is taken as a 16-bit count (low word of the int). SLEEP(0) just yields.
builtin_sleep:
    jsr preamble_call_1_1_w0
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    beq !+
    jmp panic_type
!:
    ldx ts_cur
    ldy #H_PTR
    lda (W0),y
    sta t_wake_lo,x
    iny
    lda (W0),y
    sta t_wake_hi,x
_bsl_loop:
    jsr task_switch
    ldx ts_cur
    lda t_wake_lo,x
    ora t_wake_hi,x
    beq _bsl_done
    bit STOP_REQUESTED
    bpl _bsl_loop
    lda ts_cur
    cmp TASK_FOCUS
    bne _bsl_loop                    // not focused: the break is not ours
    lda #0
    sta t_wake_lo,x
    sta t_wake_hi,x
    jmp panic_break
_bsl_done:
    jmp postamble_return_none
