// -----------------------------------------------------------------------------
// task.asm — preemptive multitasking core: context switch + N-task lifecycle.
//
// PLANS/multitasking.md, milestone B. A task is an interpreter execution
// context. Per-task (swapped on a switch): the software stacks FS/RS, the
// zero-page register file ($02-$1F, $31-$47 — FSP/RSP/FP, RV/RV2, W0-W3/
// B0-B7, LEX_*, SCREEN_ROW/COL, CURRENT_SCOPE/ROOT_SCOPE, METHOD_RECEIVER),
// and the 6510 hardware stack (page $01), copy-swapped through a per-task
// buffer. SHARED (never swapped): the heap allocator + GC ($20-$30, $48),
// CON_VIS/CON_ON — one heap, one screen. Scopes are per-task; so is the
// output console (t_out, console.asm).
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
//   +$000  HW-stack image (256)      +$100  ZP file (53)
//   +$135  lexer state (19)          +$148  line editor (71)
//   +$19C  FS, then RS (sizes per block type)
// $100-$18E is the context image: one contiguous area whose content is
// defined by _ts_ctx_tab below.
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
// The per-task tables live in the datasette buffer ($037C-$03C7, right
// after repl_line_buf — tape is never used), not in the PRG image: task_init
// clears them all (except t_blk[0], which task_boot0 set just before), so
// nothing relies on an assembler zero fill. 18 tables x MAX_TASKS + 2 words.
.const T_TABLES = $037C
.label t_state     = T_TABLES + 0*MAX_TASKS   // 0 = free, 1 = active
.label t_hwsp      = T_TABLES + 1*MAX_TASKS
.label t_func_lo   = T_TABLES + 2*MAX_TASKS
.label t_func_hi   = T_TABLES + 3*MAX_TASKS
.label t_blk_lo    = T_TABLES + 4*MAX_TASKS   // task block base (see header)
.label t_blk_hi    = T_TABLES + 5*MAX_TASKS
// Shell-restart guard, per task (see shell_run): set when a panic
// restarts SH, cleared when THAT task reaches an interactive key wait.
// A single global byte let any other task's key wait defeat the guard.
.label t_shell_retry = T_TABLES + 6*MAX_TASKS
// Channels (PLANS/multitasking.md ch. 9). t_wait = list handle the task is
// blocked on in RECV (0 = not waiting); t_wake = jiffies left in SLEEP (the
// IRQ counts it down; 0 = awake); t_res = the task's result channel (a list
// SPAWN returned to the parent; task_bootstrap appends the body's value).
// ts_pick_next skips a task whose t_wake != 0 or whose t_wait list is empty.
// t_wait/t_res are GC roots (task_gc_mark_all).
.label t_wait_lo   = T_TABLES + 7*MAX_TASKS
.label t_wait_hi   = T_TABLES + 8*MAX_TASKS
.label t_wake_lo   = T_TABLES + 9*MAX_TASKS
.label t_wake_hi   = T_TABLES + 10*MAX_TASKS
.label t_res_lo    = T_TABLES + 11*MAX_TASKS
.label t_res_hi    = T_TABLES + 12*MAX_TASKS
// Consoles (console.asm). t_scr = the task's own console buffer (1000-byte
// TYPE_STR; 0 = it owns no console — task 0 owns console 0 regardless and
// gets its buffer with the first CONSOLE() anywhere); a GC root
// (task_gc_mark_all). t_out = the console (task index) the task prints on:
// its own once it owns one, else the parent's at SPAWN. t_brk = break
// request: $80 → ERR_BREAK at the task's next statement boundary or wait
// loop (task_brk_check); set by the IRQ (RUN/STOP, for the shown console's
// owner) and by KILL.
.label t_scr_lo    = T_TABLES + 13*MAX_TASKS
.label t_scr_hi    = T_TABLES + 14*MAX_TASKS
.label t_out       = T_TABLES + 15*MAX_TASKS
.label t_brk       = T_TABLES + 16*MAX_TASKS
// Free runtime task blocks (LIFO; link = first word of the block). 0 = none.
.label tb_free     = T_TABLES + 17*MAX_TASKS
// FS floor of the RUNNING task (t_blk + TB_STACKS): preamble's overflow
// guard compares FP against it. Set by task_boot0 and ts_load_target_zp.
.label fs_floor    = T_TABLES + 17*MAX_TASKS + 2
.const T_TABLES_END = T_TABLES + 17*MAX_TASKS + 4   // $03C8
.errorif indent_stack < T_TABLES_END || indent_stack + LEX_AUX_N > $03FC, "the lexer's indent state (lexer.asm) must follow the task tables inside the datasette buffer"

// Line-editor image: repl_line_buf (64 B, at $033C) followed by the 7-byte
// scalar block (repl_ledit_scalars). 71 B at TB_LEDIT.
.const T_LEDIT_BUF_N = 64
.const T_LEDIT_SCAL_N = 7        // = REPL_LEDIT_N (repl.asm); kept in sync

// -----------------------------------------------------------------------------
// _tb_ptr — TB_PTR ($4D/$4E, transient scratch outside the saved ZP ranges)
// = t_blk[X] + A:Y (lo:hi offset). Leaf; preserves X.
// -----------------------------------------------------------------------------
_tb_ptr:
    clc
    adc t_blk_lo,x
    sta TB_PTR
    tya
    adc t_blk_hi,x
    sta TB_PTR+1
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

// Preemption flag: set by the IRQ, checked (and cleared) at parser_stmt.
TASK_SWITCH_PENDING: .byte 0
// Ticks left in the current slice (defs.asm TASK_SLICE_TICKS; IRQ counts down).
TASK_TICKS:          .byte 0

.label KROOTS_BASE = KROOTS          // (exported for the tests; code uses KROOTS)
// IRQ edge latches: the CTRL+C= chord level (console switch) and the
// RUN/STOP level seen by the previous tick (a press requests one break).
CBM_LAST:   .byte 0
STOP_LAST:  .byte 0

// -----------------------------------------------------------------------------
// task_init — boot: task 0 = the running REPL; others free.
// -----------------------------------------------------------------------------
task_init:
    lda #0
    sta ts_cur
    sta TASK_SWITCH_PENDING
    sta FLOW                         // no BREAK / CONTINUE / RETURN under way
    sta CBM_LAST
    sta STOP_LAST
    sta CON_VIS                      // console 0 (task 0's) is the shown one
    sta CON_ON
    ldx #2*KROOT_COUNT-1
!:
    sta KROOTS,x                     // root slots empty (fixed RAM: not in the PRG image)
    dex
    bpl !-
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS
    // Every per-task table and the free-block list in one sweep — they are
    // one contiguous area. t_blk[0] is kept: task_boot0 set it already.
    lda t_blk_lo
    pha
    lda t_blk_hi
    pha
    lda #0
    ldx #tb_free + 2 - T_TABLES - 1
    .errorif tb_free + 2 - T_TABLES > 128, "task_init: the clear loop ends on bpl"
_ti_clear:
    sta T_TABLES,x
    dex
    bpl _ti_clear
    pla
    sta t_blk_hi
    pla
    sta t_blk_lo
    lda #1
    sta t_state+0
    rts

// sys_task_cur — SYS_TASK_CUR: A = the running task's index. Leaf.
sys_task_cur:
    lda ts_cur
    rts

// -----------------------------------------------------------------------------
// task_brk_check — break (ERR_BREAK) if a request is pending for the running
// task (t_brk: RUN/STOP on its console, or KILL). Polled at every statement
// boundary (parser_stmt) and in the RECV/SLEEP wait loops. The only caller
// of panic_break, which consumes the request. Returns with X = ts_cur, A
// clobbered, Y kept when there is no request. Leaf.
// -----------------------------------------------------------------------------
task_brk_check:
    ldx ts_cur
    lda t_brk,x
    beq !+
    jmp panic_break
!:
    rts

// -----------------------------------------------------------------------------
// ts_pick_next — X = next RUNNABLE task after ts_cur (round-robin), or ts_cur
// if there is none (task_exit, whose ts_cur is dead, asks again until there
// is). Runnable = active, not sleeping (t_wake = 0) and not
// blocked in RECV on an empty list (t_wait = 0 or its O_LEN != 0). The
// running task is visited last, so a blocked caller keeps spinning in its
// RECV/SLEEP loop only when nobody else can run. Clobbers A,X,Y,TB_PTR,TB_PTR2.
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
// A pending break request (t_brk) wakes the task whatever it waits on
// (SLEEP, RECV): its wait loop then sees the request and takes the break.
_ts_runnable:
    lda t_brk,x
    bne _tsr_rts                     // break pending → runnable (Z clear)
    lda t_wake_hi,x                  // high byte first: the IRQ counts the
    ora t_wake_lo,x                  // word down, and lo-then-hi could read
    bne _tsr_no                      // $0100 → $00FF as 0. Sleeping.
    lda t_wait_lo,x
    sta TB_PTR2
    ora t_wait_hi,x
    beq _tsr_rts                     // not waiting → runnable
    lda t_wait_hi,x
    sta TB_PTR2+1
    sty ts_y_tmp
    ldy #H_PTR
    lda (TB_PTR2),y
    sta TB_PTR
    iny
    lda (TB_PTR2),y
    sta TB_PTR+1
    ldy #O_LEN
    lda (TB_PTR),y
    iny
    ora (TB_PTR),y                   // A = O_LEN lo|hi: non-empty → runnable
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
// The task context: everything outside the stacks that belongs to one task
// and lives at a fixed address, so it is copied out to the task's block when
// the task is switched away from and back in when it resumes. `_ts_ctx_tab`
// IS the definition — add a segment here and it is carried along. The image
// is contiguous in the block from TB_ZPSAVE on, in table order.
//
// ($08/$09 is SB, a per-task plugin register, and must round-trip intact.
// TB_PTR is outside every segment, so the copy never clobbers a live cell.)
// -----------------------------------------------------------------------------
_ts_ctx_tab:
    .word ZPS_R1_LO
    .byte ZPS_R1_HI - ZPS_R1_LO      // ZP $02-$1F: stack pointers, W/B file, …
    .word ZPS_R2_LO
    .byte ZPS_R2_HI - ZPS_R2_LO      // ZP $31-$47: RV2, lexer, scopes, …
    .word indent_stack
    .byte LEX_AUX_N                  // the lexer's non-ZP state      (TB_INDENT)
    .word repl_line_buf
    .byte T_LEDIT_BUF_N              // line editor: the line …       (TB_LEDIT)
    .word repl_ledit_scalars
    .byte T_LEDIT_SCAL_N             // … and its 7 scalars
_ts_ctx_tab_end:
.label TB_CTX_N = TB_LEDIT + T_LEDIT_BUF_N + T_LEDIT_SCAL_N - TB_ZPSAVE   // 143
.errorif TB_INDENT != TB_ZPSAVE + ZPS_N, "TB_INDENT must follow the ZP image"
.errorif TB_LEDIT != TB_INDENT + LEX_AUX_N, "TB_LEDIT must follow the lexer image"
.errorif TB_LEDIT + T_LEDIT_BUF_N + T_LEDIT_SCAL_N > TB_STACKS, "context image overruns the stacks"
.errorif TB_LEDIT + T_LEDIT_BUF_N + T_LEDIT_SCAL_N - TB_ZPSAVE > 255, "context image: Y indexes it"

// _ts_ctx — copy the context of task X out to its block (A = 0) or in from
// it (A = $80). Run before the critical section (jsr-clean).
//   clobbers: A, X, Y, TB_PTR.
_ts_ctx:
    sta _tsc_dir
    lda #<TB_ZPSAVE
    ldy #>TB_ZPSAVE
    jsr _tb_ptr                      // TB_PTR = the image
    ldy #0                           // offset into the image
    ldx #0                           // offset into the table
_tsc_seg:
    lda _ts_ctx_tab,x
    sta _tsc_out + 1
    sta _tsc_in + 1
    lda _ts_ctx_tab + 1,x
    sta _tsc_out + 2
    sta _tsc_in + 2
    lda _ts_ctx_tab + 2,x
    sta _tsc_n
    stx _tsc_x
    ldx #0
    bit _tsc_dir
    bmi _tsc_load
_tsc_out:
    lda $FFFF,x                      // (operand patched: the segment)
    sta (TB_PTR),y
    iny
    inx
    cpx _tsc_n
    bne _tsc_out
    beq _tsc_next
_tsc_load:
    lda (TB_PTR),y
_tsc_in:
    sta $FFFF,x                      // (operand patched)
    iny
    inx
    cpx _tsc_n
    bne _tsc_load
_tsc_next:
    ldx _tsc_x
    inx
    inx
    inx
    cpx #_ts_ctx_tab_end - _ts_ctx_tab
    bne _tsc_seg
    rts
_tsc_dir: .byte 0
_tsc_n:   .byte 0
_tsc_x:   .byte 0

// ts_save_cur_zp — context of the running task → its block.
ts_save_cur_zp:
    // The four LEX_* payload pointers are absolute addresses into the source
    // string. Another task's compaction may move that string while this one
    // sleeps, so they are saved as OFFSETS (same trick gc_collect uses for
    // the running task) and rebased from the handle on restore.
    jsr _lex_to_offsets              // no-op without a source
    ldx ts_cur
    lda #0
    beq _ts_ctx                      // (always)

// ts_load_target_zp — context of task ts_target ← its block.
ts_load_target_zp:
    // The incoming task starts a full slice: a yield (GETIN poll, RECV,
    // SLEEP) hands over the rest of the outgoing one, not its leftovers.
    // (task_switch and task_exit both come through here.)
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS
    lda #0
    sta TASK_SWITCH_PENDING
    ldx ts_target
    lda #$80
    jsr _ts_ctx
    // LEX_* were saved as offsets: rebase against the source's CURRENT
    // payload address (it may have been compacted while we slept).
    jsr _lex_from_offsets            // no-op without a source
    ldx ts_target
    jmp _tb_set_floor                // preamble guard follows the target

// -----------------------------------------------------------------------------
// task_switch — serve a pending console switch, then round-robin to the next
// active task; no-op if alone. Every yield point comes through here
// (parser_stmt preemption, kbd_getchar, RECV, SLEEP, YIELD), so the screen
// follows CON_VIS within a statement of the chord. The HW-stack swap is a
// jsr/push/pull-free critical section; the image pointers (TB_PTR for the
// saver, TB_PTR2 for the loader) are computed before the swap so no block
// is page-aligned.
// -----------------------------------------------------------------------------
task_switch:
    jsr con_service
    jsr ts_pick_next
    cpx ts_cur
    bne !+
    rts
!:
    stx ts_target
    jsr ts_save_cur_zp
    jsr ts_load_target_zp

    // Image pointers: TB_PTR = hwbuf[cur], TB_PTR2 = hwbuf[target].
    ldx ts_cur
    lda t_blk_lo,x
    sta TB_PTR
    lda t_blk_hi,x
    sta TB_PTR+1
    jsr _tsw_ptr2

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
    sta (TB_PTR),y                      // hwbuf[cur][y]
    jmp _tsw_sv
_tsw_sv_done:
_tsw_resume:                         // task_exit enters here (IRQs off, TB_PTR2 set)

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
    lda (TB_PTR2),y                      // hwbuf[target][y]
    sta $0100,y
    jmp _tsw_ld
_tsw_ld_done:

    lda ts_target
    sta ts_cur
    cli
    rts

// _tsw_ptr2 — TB_PTR2 = the block (= HW-stack image) of task ts_target.
_tsw_ptr2:
    ldx ts_target
    lda t_blk_lo,x
    sta TB_PTR2
    lda t_blk_hi,x
    sta TB_PTR2+1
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
// task_deliver_rv — EXIT(V) joins here from error_handler with RV = V.
task_deliver_rv:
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
// save the dying task. Task 0 (the REPL) never exits. The task's console
// goes with it: its buffer is dropped (GC frees it), tasks printing on it
// fall back to console 0, and if it was the shown one the next owner's
// console is shown right away (con_service runs on the dying task's FS,
// which is still ours here; the save copy is skipped since t_scr is 0).
// -----------------------------------------------------------------------------
task_exit:
    ldx ts_cur
    stx _tex_dying
    lda #0
    sta t_state,x
    jsr con_close_x                  // console.asm: its console goes with it
    // Recycle the block (link = its first word; the HW image never uses
    // $0100/$0101). We are still running on the stacks inside it, which is
    // fine: nothing can SPAWN into it before the switch below.
    ldx _tex_dying
    lda t_blk_lo,x
    sta TB_PTR
    lda t_blk_hi,x
    sta TB_PTR+1
    ldy #0
    lda tb_free
    sta (TB_PTR),y
    iny
    lda tb_free+1
    sta (TB_PTR),y
    lda TB_PTR
    sta tb_free
    lda TB_PTR+1
    sta tb_free+1
    // Hand over to another task. ts_pick_next answers ts_cur when nobody
    // else can run right now (they all sleep or wait in RECV) — but this
    // task is gone, and "switching" to it would restart it from its stale
    // stack image. Idle here until one wakes: the IRQ counts the sleepers
    // down and latches breaks; task 0 always exists.
_tex_pick:
    jsr ts_pick_next
    cpx _tex_dying
    beq _tex_pick
    stx ts_target
    jsr ts_load_target_zp
    jsr _tsw_ptr2                    // TB_PTR2 = the target's HW image
    sei
    jmp _tsw_resume                  // the loading half of task_switch

// -----------------------------------------------------------------------------
// task_gc_mark_all — mark the roots of every active task (RS, channels,
// console buffer) and the kernel root slots. Running task uses its live
// RSP; suspended tasks use the RSP saved in their ZP block (offset 2 =
// where $04 lands). FS is not GC-scanned. Clobbers A,X,Y,W0,W1,$0A,$0B.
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
    lda (TB_PTR),y
    sta W0
    iny
    lda (TB_PTR),y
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
    lda t_scr_lo,x
    sta W1
    lda t_scr_hi,x
    sta W1+1
    jsr _tgma_gray_w1                // the task's console buffer (0 = none)
_tgma_next:
    inc _tgma_i
    lda _tgma_i
    cmp #MAX_TASKS
    bne _tgma_loop
    // Kernel root slots (KROOTS, sys.inc): SYS and the plugins' handles.
    ldx #2*KROOT_COUNT-2
_tgma_kr:
    lda KROOTS,x
    sta W1
    lda KROOTS+1,x
    sta W1+1
    jsr _tgma_gray_w1
    dex
    dex
    bpl _tgma_kr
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

// =============================================================================
// Builtins.
// =============================================================================

// --- YIELD() → NONE — cooperative switch to the next active task ------------
builtin_yield:
    jsr preamble_call_0_0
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
    // Optional ENV: read it now, while W3 / B7 are still preamble_call's; the
    // handle stays valid, rooted as an argument on the caller RS.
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

    // Task block: the head of the free list; when the list is empty, carve
    // one from the handle end first (one gc_collect retry, then ERR_OOM) and
    // put it on the list. The block STAYS on the list until the task is
    // complete (unlinked just before t_state = 1 below): the allocations in
    // between can panic with ERR_OOM, and a block taken off the list by then
    // would be lost for good. gc_collect clobbers W0-W3; the body is rooted
    // as an argument on the caller RS and saved in t_func.
    lda tb_free+1                    // (no block lives in page 0)
    bne _bsp_have_blk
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
    jsr _tb_carve                    // t_blk[X] = the new block
    lda t_blk_lo,x
    sta tb_free
    sta W2
    lda t_blk_hi,x
    sta tb_free+1
    sta W2+1
    ldy #0                           // its link: the list was empty
    tya
    sta (W2),y
    iny
    sta (W2),y
_bsp_have_blk:
    ldx _bsp_slot
    lda tb_free
    sta t_blk_lo,x
    lda tb_free+1
    sta t_blk_hi,x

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
    sta t_brk,x
    ldy ts_cur
    lda t_out,y
    sta t_out,x                      // prints on the parent's console until CONSOLE()

    // Scope: ENV as given, else a fresh dict (may GC; body rooted as an
    // argument on the caller RS).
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

    // Zero the task's context image (a recycled block holds the previous
    // owner's): the ZP fields are seeded below; a clean lexer indent state
    // and an empty line editor are all zero.
    lda #<TB_ZPSAVE
    ldy #>TB_ZPSAVE
    jsr _tb_ptr
    lda TB_PTR
    sta W3
    lda TB_PTR+1
    sta W3+1                         // W3 = zpsave base
    ldy #TB_CTX_N-1                  // the whole context image: ZP file,
    lda #0                           // lexer state, line editor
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
    // Nothing below can fail: take the block off the free list (the link is
    // its first word; the HW image never uses $0100/$0101).
    ldy #0
    lda (W2),y
    sta tb_free
    iny
    lda (W2),y
    sta tb_free+1
    ldy #$FE
    lda #<(task_bootstrap-1)
    sta (W2),y
    iny
    lda #>(task_bootstrap-1)
    sta (W2),y
    lda #$FD
    sta t_hwsp,x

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
    jsr block_w0_to_w2           // W2 = block; A = O_LEN low, Y = 0
    iny
    ora (W2),y
    bne _brecv_pop
    jsr task_brk_check               // X = ts_cur kept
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
    lda t_wake_hi,x                  // high byte first (see _ts_runnable)
    ora t_wake_lo,x
    beq _bsl_done
    jsr task_brk_check               // (panic_break cancels the sleep)
    jmp _bsl_loop
_bsl_done:
    jmp postamble_return_none

// --- EXIT([V]) — leave the running program at once, from any depth. A
// spawned task ends: V (default NONE) goes to its result channel as a RETURN
// from the body would, and its console closes with it. In task 0 the
// running shell ends and shell_run starts it afresh, silently (globals are
// kept). A spawned task's SH is never restarted by EXIT — this is how a
// shell is left on purpose.
builtin_exit:
    preamble_call(0, 1)
    arg_get_or(0, NONE, eh_exit_val)
    lda #EH_EXIT
    sta eh_mode
    jmp error_handler

// --- KILL(T) → NONE — request a break (ERR_BREAK) in the task whose result
// channel is T (what SPAWN returned); the task's RECV(T) join then yields
// -ERR_BREAK (-8). An unknown T is a silent no-op (the task already ended).
// The EH_KILL bit makes the break end the task even if it bound SH
// (RUN/STOP only interrupts the running command; a shell restarts).
builtin_kill:
    jsr preamble_call_1_1_w0
    ldx #MAX_TASKS-1
_bk_loop:
    lda t_res_lo,x
    cmp W0
    bne _bk_next
    lda t_res_hi,x
    cmp W0+1
    bne _bk_next
    lda #$80 | EH_KILL
    sta t_brk,x
_bk_next:
    dex
    bpl _bk_loop
    jmp postamble_return_none

// --- TASKS() → LIST — one entry per task slot: the result channel (what
// SPAWN returned) of an active spawned task, NONE for a free slot and for
// task 0 (it has no channel). KILL(TASKS()[N]) ends task N. t_res goes stale
// when a task exits (task_exit clears t_state only), so t_state decides.
builtin_tasks:
    jsr preamble_call_0_0
    lda #MAX_TASKS
    jsr list_alloc                   // RV = list of MAX_TASKS null slots
    jsr deref_RV_to_W2               // W2 = payload (nothing allocates below)
    ldx #0
    ldy #0
_bt_loop:
    lda t_state,x
    beq _bt_none
    lda t_res_lo,x
    ora t_res_hi,x
    beq _bt_none                     // task 0
    lda t_res_lo,x
    sta (W2),y
    iny
    lda t_res_hi,x
    bne _bt_store                    // always: handles live above HEAP_BASE
_bt_none:
    lda #<NONE
    sta (W2),y
    iny
    lda #>NONE
_bt_store:
    sta (W2),y
    iny
    inx
    cpx #MAX_TASKS
    bne _bt_loop
    jmp postamble                    // RV = the list
