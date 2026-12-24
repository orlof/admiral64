// -----------------------------------------------------------------------------
// task.asm — the two tasks: context switch, scheduling, break requests.
//
// There are exactly two tasks and both are shells: task 0 and task 1, each
// with a console of its own (console.asm) and a root scope of its own, on
// one shared heap and one shared SYS. Nothing creates or ends a task at run
// time. A task is an interpreter execution context. Per task (swapped on a
// switch): the software stacks FS/RS, the zero-page register file ($02-$1F,
// $31-$47 — FSP/RSP/FP, RV/RV2, W0-W3/B0-B7, LEX_*, SCREEN_ROW/COL,
// CURRENT_SCOPE/ROOT_SCOPE, METHOD_RECEIVER), the lexer's indent cells and
// the 6510 hardware stack (page $01). A line being edited needs nothing of
// its own: it lies on the task's FS, the editor's state in the register
// file (lineedit.asm). SHARED (never
// swapped): the heap allocator + GC ($20-$30, $48), CON_VIS/CON_ON, the
// view and the bitmap (GFX_VIS, VIC_ON, GFX_*: sys.inc).
//
// Scheduling: a task gives way where it waits (a key, SLEEP), and the jiffy
// IRQ preempts — it sets TASK_SWITCH_PENDING and parser_stmt switches at the
// next statement boundary (GC-safe: live state is on FS/RS there, transient
// ZP is idle). A task that waits for a key on the hidden console is not
// runnable (t_kwait): an idle shell costs the busy one nothing.
//
// Memory: the task area (defs.asm TA_*), carved once at boot from the handle
// end of the heap — above everything gc_compact moves, so it needs no
// handle, no flag and no special case in the collector. It holds each
// task's stacks and ONE rest image: of two tasks exactly one is not running,
// so a switch swaps the live HW stack and context with the image in place.
//
// Task 1 exists from task_boot1 on (ts_two; shell_main calls it). Until then
// — and in a test that never calls it — task 0 is alone and task_switch
// only serves the console.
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
// Where a ZP cell lands in the context image (task_boot1 seeds task 1's;
// task_gc_mark_all reads the resting task's RSP).
.const ZPO_FSP   = FSP - ZPS_R1_LO
.const ZPO_RSP   = RSP - ZPS_R1_LO
.const ZPO_FP    = FP - ZPS_R1_LO
.const ZPO_RV    = RV - ZPS_R1_LO
.const ZPO_SCOPE = (ZPS_R1_HI - ZPS_R1_LO) + CURRENT_SCOPE - ZPS_R2_LO
.errorif ROOT_SCOPE != CURRENT_SCOPE + 2, "task_boot1 seeds the two scope cells as one run"

ts_cur:      .byte 0                 // the running task: 0 or 1
ts_next:     .byte 0                 // task_switch: the task being switched to
ts_sp_tmp:   .byte 0
// The task tables live in the datasette buffer (from $037C; $033C-$037B
// before them is free — tape is never used), not in the PRG image. The first rows
// are set by task_boot0; task_init clears the rest (from T_CLEAR), so nothing
// relies on an assembler zero fill.
.const T_TABLES = $037C
// Addresses inside the task area, low and high bytes apart. [0] and [1] are
// the tasks' stack blocks (X = task indexes them); [2] is the rest image and
// [3] the hidden console's cells less SCREEN_BASE: what screen.asm adds to a
// row of the screen to get the same row of the hidden console.
.label t_blk_lo    = T_TABLES + 0
.label t_blk_hi    = T_TABLES + 4
.label ts_img_lo   = t_blk_lo + 2
.label ts_img_hi   = t_blk_hi + 2
.label con_base_lo = t_blk_lo + 3
.label con_base_hi = t_blk_hi + 3
// The stack floors of the RUNNING task: FS may not be carved below fs_floor
// (its block's base plus FS_MARGIN; fs_carve, fs_check), RS not below
// rs_floor (the end of FS plus RS_MARGIN; rs_check). Set by task_boot0 and task_switch. rs_floor
// follows fs_floor as RSP follows FSP: the two checks are one routine.
.label fs_floor    = T_TABLES + 8
.label rs_floor    = T_TABLES + 10
.errorif RSP != FSP + 2, "fs_check / rs_check index FSP and fs_floor alike"
.label T_CLEAR     = T_TABLES + 12
// Shell-restart guard, per task (see shell_run): set when SH is started,
// cleared when THAT task reaches an interactive key wait.
.label t_shell_retry = T_CLEAR + 0
// t_wake = jiffies left in SLEEP (the IRQ counts it down; 0 = awake).
.label t_wake_lo   = T_CLEAR + 2
.label t_wake_hi   = T_CLEAR + 4
// t_brk = break request: non-zero → ERR_BREAK at the task's next statement
// boundary or wait loop (task_brk_check). The IRQ sets it on a RUN/STOP
// press, for the task of the shown console.
.label t_brk       = T_CLEAR + 6
// t_kwait = the task gave way inside kbd_getchar. It is then runnable only
// while its console is the shown one (ts_pick_next). Set around that one
// task_switch call, so it is never left behind.
.label t_kwait     = T_CLEAR + 8
.label ts_hwsp     = T_CLEAR + 10    // byte: S of the resting task
.label ts_two      = T_CLEAR + 11    // byte: 0 until task 1 exists (task_boot1)
// The view (sys.inc; console.asm): GFX_VIS and VIC_ON are cleared with the
// tables — a boot starts on the text view, which screen_init applies. The
// cells after them (GFX_CONFIG, the bitmap view's description) are not: they
// are set by cold / BITMAP and by _heap_apply, before task_init runs.
.const T_TABLES_END = T_CLEAR + 14   // $0396; then GFX_CONFIG.., free from $039A
.errorif GFX_VIS != T_CLEAR + 12 || VIC_ON != T_CLEAR + 13 || GFX_CONFIG != T_TABLES_END, "sys.inc's view cells follow the task tables: task_init clears GFX_VIS and VIC_ON, not GFX_CONFIG"
.errorif indent_stack < T_TABLES_END || indent_stack + LEX_AUX_N > $03FC, "the lexer's indent state (lexer.asm) must follow the task tables inside the datasette buffer"

// -----------------------------------------------------------------------------
// _tb_end — W0 = end of task X's RS (A = 0) or FS (A = 1): the block base
// plus a size whose low byte is 0. Leaf; clobbers A, Y; preserves X.
// -----------------------------------------------------------------------------
_tb_end:
    tay
    lda t_blk_lo,x
    sta W0
    lda t_blk_hi,x
    clc
    adc _tb_end_hi,y
    sta W0+1
    rts
_tb_end_hi: .byte >TASK_BLOCK_SIZE, >TB_FS_SIZE
.errorif (TASK_BLOCK_SIZE & $FF) != 0 || (TB_FS_SIZE & $FF) != 0, "_tb_end adds the high byte only"

// _tb_set_floor — fs_floor / rs_floor of task X: the block's base +
// FS_MARGIN, and the end of its FS + RS_MARGIN. Leaf; preserves X.
.errorif FS_MARGIN != RS_MARGIN || (TB_FS_SIZE & $FF) != 0, "_tb_set_floor: rs_floor = fs_floor + TB_FS_SIZE, high byte only"
_tb_set_floor:
    clc
    lda t_blk_lo,x
    adc #FS_MARGIN
    sta fs_floor
    sta rs_floor
    lda t_blk_hi,x
    adc #0
    sta fs_floor+1
    adc #>TB_FS_SIZE                 // (C = 0: the block does not wrap)
    sta rs_floor+1
    rts

// -----------------------------------------------------------------------------
// task_boot0 — boot (right after alloc_init, before the first V4' call):
// carve the task area from the fresh heap, note where its parts are and
// point FSP/FP/RSP at task 0's empty stacks.
// -----------------------------------------------------------------------------
task_boot0:
    sec
    lda NEXT_HANDLE
    sbc #<TASK_AREA_SIZE
    sta NEXT_HANDLE
    sta W0
    lda NEXT_HANDLE+1
    sbc #>TASK_AREA_SIZE
    sta NEXT_HANDLE+1
    sta W0+1                         // W0 = the area
    ldx #3
!:
    clc
    lda W0
    adc _ta_lo,x
    sta t_blk_lo,x
    lda W0+1
    adc _ta_hi,x
    sta t_blk_hi,x
    dex
    bpl !-
    inx                              // X = 0
    jsr _tb_set_floor
    // fall through: task 0's stacks, empty

// -----------------------------------------------------------------------------
// _tb_stacks — FSP = FP = the end of task X's FS, RSP = the end of its RS:
// both stacks empty. The boot (above) and task_ground (shell.asm: the way
// back from a panic). Clobbers A, Y, W0; keeps X.
// -----------------------------------------------------------------------------
_tb_stacks:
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
_ta_lo: .byte <TA_BLK0, <TA_BLK1, <TA_IMG, <((TA_CON - SCREEN_BASE) & $FFFF)
_ta_hi: .byte >TA_BLK0, >TA_BLK1, >TA_IMG, >((TA_CON - SCREEN_BASE) & $FFFF)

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
// task_init — boot: task 0 runs, alone, on console 0.
// -----------------------------------------------------------------------------
task_init:
    lda #0
    sta ts_cur
    sta TASK_SWITCH_PENDING
    sta FLOW                         // no BREAK / CONTINUE / RETURN under way
    sta CBM_LAST
    sta STOP_LAST
    sta CON_VIS                      // console 0 is the shown one
    sta CON_ON
    sta PAUSE_BLOCKED                // RESTORE pauses (zero page: not ours
    sta NMI_PAUSED                   // before the boot), and nothing is paused
    ldx #2*KROOT_COUNT-1
!:
    sta KROOTS,x                     // root slots empty (fixed RAM: not in the PRG image)
    dex
    bpl !-
    ldx #T_TABLES_END - T_CLEAR - 1
!:
    sta T_CLEAR,x
    dex
    bpl !-
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS
    rts

// -----------------------------------------------------------------------------
// task_boot1 — create task 1, the second shell (shell_main, once the heap
// and SYS are up; runs in task 0). Its state is built where a resting task's
// is — in the rest image — so the first switch to it is like any other:
//   context   all zero (a clean lexer, cursor at 0,0)
//             but FSP/FP (empty FS), RSP, RV = NONE and the two scope cells;
//   RS        [root scope] — a fresh dict, as task 0's is (shell_main);
//   HW stack  one return address: task1_entry.
// Clobbers A, X, Y, W0, W2, W3, RV. May GC (before anything is built).
// -----------------------------------------------------------------------------
task_boot1:
    jsr dict_alloc                   // RV = its root scope; nothing below
                                     // allocates, and ts_two roots it
    lda ts_img_lo
    sta W2
    sta W3
    ldx ts_img_hi
    stx W2+1                         // W2 = the HW-stack image
    inx
    stx W3+1                         // W3 = the context image
    .errorif IMG_HWBUF != 0 || IMG_ZPSAVE != $100, "task_boot1: the images are a page apart"
    ldy #IMG_CTX_N
    lda #0
!:
    dey
    sta (W3),y
    bne !-
    ldx #1
    txa
    jsr _tb_end                      // W0 = FS end
    .errorif ZPO_FSP != 0, "task_boot1: FSP is the first cell"
    ldy #ZPO_FSP
    jsr _tb1_w0                      // FSP = FS end: empty (Y = ZPO_RSP after)
    ldy #ZPO_FP
    jsr _tb1_w0                      // FP likewise
    ldx #1
    lda #0
    jsr _tb_end                      // W0 = RS end
    sec
    lda W0
    sbc #2
    sta W0
    bcs !+
    dec W0+1
!:
    ldy #0
    lda RV
    sta (W0),y
    iny
    lda RV+1
    sta (W0),y                       // RS: [root scope]
    iny                              // Y = ZPO_RSP
    .errorif ZPO_RSP != 2, "task_boot1: RSP is the second cell"
    jsr _tb1_w0                      // RSP
    ldy #ZPO_RV
    lda #<NONE
    sta (W3),y
    iny
    lda #>NONE
    sta (W3),y
    ldy #ZPO_SCOPE
    jsr _tb1_rv                      // CURRENT_SCOPE
    jsr _tb1_rv                      // ROOT_SCOPE
    ldy #$FE                         // its first turn "returns" into the entry
    lda #<(task1_entry-1)
    sta (W2),y
    iny
    lda #>(task1_entry-1)
    sta (W2),y
    lda #$FD
    sta ts_hwsp
    inc ts_two                       // it exists: schedulable, a GC root
    rts
// _tb1_w0 / _tb1_rv — the context image's word at Y := W0 / RV; Y += 2.
_tb1_rv:
    ldx #RV
    .byte $2C
_tb1_w0:
    ldx #W0
    lda $00,x
    sta (W3),y
    iny
    lda $01,x
    sta (W3),y
    iny
    rts

// task1_entry — task 1's first instruction. Its console starts blank (the
// hidden cells were never written), then it is a shell like task 0.
task1_entry:
    jsr screen_clear
    jmp shell_run

// sys_task_cur — SYS_TASK_CUR: A = the running task's index. Leaf.
sys_task_cur:
    lda ts_cur
    rts

// -----------------------------------------------------------------------------
// task_brk_check — break (ERR_BREAK) if a request is pending for the running
// task (t_brk: RUN/STOP on its console). Polled at every statement boundary
// (parser_stmt) and in the key and SLEEP wait loops. The only caller of
// panic_break, which consumes the request. Returns with X = ts_cur, A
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
// ts_pick_next — X = the task to run now; Z set when that is the running one.
// The other task gets the turn if it exists and is runnable:
//   - a break request is pending (its wait loop must see it), else
//   - it is not sleeping (t_wake = 0), and
//   - it is not waiting for a key on the hidden console (t_kwait).
// So a caller that waits (SLEEP, a key) keeps spinning in its own loop only
// while the other task cannot run either. Clobbers A, X.
// -----------------------------------------------------------------------------
ts_pick_next:
    lda ts_two
    beq _tpn_stay
    lda ts_cur
    eor #1
    tax
    lda t_brk,x
    bne _tpn_done
    lda t_wake_hi,x                  // high byte first: the IRQ counts the
    ora t_wake_lo,x                  // word down, and lo-then-hi could read
    bne _tpn_stay                    // $0100 → $00FF as 0. Sleeping.
    lda t_kwait,x
    beq _tpn_done
    cpx CON_VIS
    beq _tpn_done
_tpn_stay:
    ldx ts_cur
_tpn_done:
    cpx ts_cur
    rts

// -----------------------------------------------------------------------------
// The task context: everything outside the stacks that belongs to one task
// and lives at a fixed address, so a switch swaps it with the resting task's
// copy in the rest image. `_ts_ctx_tab` IS the definition — add a segment
// here and it is carried along. The image is contiguous from IMG_ZPSAVE on,
// in table order.
//
// ($08/$09 is SB, a per-task plugin register, and must round-trip intact.
// TB_PTR is outside every segment, so the swap never clobbers a live cell.)
// -----------------------------------------------------------------------------
_ts_ctx_tab:
    .word ZPS_R1_LO
    .byte ZPS_R1_HI - ZPS_R1_LO      // ZP $02-$1F: stack pointers, W/B file, …
    .word ZPS_R2_LO
    .byte ZPS_R2_HI - ZPS_R2_LO      // ZP $31-$47: RV2, lexer, scopes, …
    .word indent_stack
    .byte LEX_AUX_N                  // the lexer's non-ZP state      (IMG_INDENT)
_ts_ctx_tab_end:
.label IMG_CTX_N = IMG_SIZE - IMG_ZPSAVE                             // 71
.errorif IMG_INDENT != IMG_ZPSAVE + ZPS_N, "IMG_INDENT must follow the ZP image"
.errorif IMG_INDENT + LEX_AUX_N != IMG_SIZE, "IMG_SIZE is the HW image plus the context image"
.errorif IMG_CTX_N > 255, "context image: Y indexes it"

// _ts_ctx_swap — swap the live context with the one in the rest image. Run
// before the critical section (jsr-clean). The cells it works with are
// outside every segment. Clobbers A, X, Y, TB_PTR.
_ts_ctx_swap:
    lda ts_img_lo
    sta TB_PTR
    ldx ts_img_hi
    inx
    stx TB_PTR+1                     // TB_PTR = the context image
    ldy #0                           // offset into the image
    ldx #0                           // offset into the table
_tsc_seg:
    lda _ts_ctx_tab,x
    sta _tsc_get + 1
    sta _tsc_put + 1
    lda _ts_ctx_tab + 1,x
    sta _tsc_get + 2
    sta _tsc_put + 2
    lda _ts_ctx_tab + 2,x
    sta _tsc_n
    stx _tsc_x
    ldx #0
_tsc_get:
    lda $FFFF,x                      // (operand patched: the segment)
    sta _tsc_t
    lda (TB_PTR),y
_tsc_put:
    sta $FFFF,x                      // (operand patched)
    lda _tsc_t
    sta (TB_PTR),y
    iny
    inx
    cpx _tsc_n
    bne _tsc_get
    ldx _tsc_x
    inx
    inx
    inx
    cpx #_ts_ctx_tab_end - _ts_ctx_tab
    bne _tsc_seg
    rts
_tsc_t:   .byte 0
_tsc_n:   .byte 0
_tsc_x:   .byte 0

// -----------------------------------------------------------------------------
// task_switch — serve a pending console switch, then give the other task its
// turn if it can run; otherwise return at once. Every yield point comes
// through here (parser_stmt preemption, kbd_getchar, SLEEP), so the screen
// follows CON_VIS within a statement of the chord.
//
// The switch is a swap with the rest image, which holds the other task:
//   1. the context. The four LEX_* payload pointers are absolute addresses
//      into the source string, and the other task's compaction may move that
//      string while this one rests — so they go out as OFFSETS (the trick
//      gc_collect uses for the running task) and the incoming ones are
//      rebased from the handle (both are no-ops without a source);
//   2. the HW stack, byte for byte from the deeper of the two stack tops up
//      to $01FF. A jsr/push/pull-free critical section, IRQs off: a timer
//      IRQ mid-swap would push onto the stack being exchanged. S is moved to
//      the deeper top FIRST: an NMI (RESTORE) is not masked by sei and pushes
//      at S — there it lands below every live byte of both stacks.
// The incoming task starts a full slice: a yield hands over the rest of the
// outgoing one, not its leftovers.
// -----------------------------------------------------------------------------
task_switch:
    jsr con_service
    jsr ts_pick_next
    bne !+
    rts
!:
    stx ts_next
    jsr _lex_to_offsets
    jsr _ts_ctx_swap
    jsr _lex_from_offsets
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS
    lda #0
    sta TASK_SWITCH_PENDING
    ldx ts_next
    jsr _tb_set_floor                // the stack guards follow the task
    lda ts_img_lo
    sta TB_PTR
    lda ts_img_hi
    sta TB_PTR+1                     // TB_PTR = the HW-stack image

    // --- critical section: no jsr / push / pull until the rts ---
    sei
    tsx
    stx ts_sp_tmp
    cpx ts_hwsp
    bcc !+
    ldx ts_hwsp
!:
    txs                              // S = the deeper top
    txa
    tay
_tsw_swap:
    iny
    beq _tsw_done
    lda $0100,y
    tax
    lda (TB_PTR),y
    sta $0100,y
    txa
    sta (TB_PTR),y
    jmp _tsw_swap
_tsw_done:
    ldx ts_hwsp
    lda ts_sp_tmp
    sta ts_hwsp                      // the image now holds the outgoing task
    txs
    lda ts_next
    sta ts_cur
    cli
    rts

// -----------------------------------------------------------------------------
// task_gc_mark_all — mark the roots: the RS of both tasks and the kernel
// root slots. The running task uses its live RSP; the resting one the RSP in
// the rest image. FS is not GC-scanned. Each root goes through gc_mark_w3
// (gc.asm), which keeps X, W0 and GC_END. Clobbers A,X,Y,W0-W3,B0-B7,GC_END,
// TB_PTR. This is the collector's mark phase: gc_mark is its other name.
// -----------------------------------------------------------------------------
gc_mark:
task_gc_mark_all:
    ldx ts_cur
    jsr _tgma_end                    // GC_END = the end of its RS
    lda RSP
    sta W0
    lda RSP+1
    sta W0+1
    jsr gc_mark_rs_range
    lda ts_two
    beq _tgma_roots
    lda ts_cur
    eor #1
    tax
    jsr _tgma_end
    lda ts_img_lo
    sta TB_PTR
    ldx ts_img_hi
    inx
    stx TB_PTR+1                     // the context image
    ldy #ZPO_RSP
    lda (TB_PTR),y
    sta W0
    iny
    lda (TB_PTR),y
    sta W0+1
    jsr gc_mark_rs_range
_tgma_roots:
    // Kernel root slots (KROOTS, sys.inc): SYS and the plugins' handles.
    ldx #2*KROOT_COUNT-2
_tgma_kr:
    lda KROOTS,x
    sta W3
    lda KROOTS+1,x
    sta W3+1
    jsr gc_mark_w3
    dex
    dex
    bpl _tgma_kr
    rts
// GC_END = the end of task X's RS. Clobbers A, Y, W0.
_tgma_end:
    lda #0
    jsr _tb_end
    lda W0
    sta GC_END
    lda W0+1
    sta GC_END+1
    rts

// =============================================================================
// SLEEP(N) → NONE — wait for N jiffies (1/60 s); the IRQ counts down, and
// the other task runs meanwhile. N is taken as a 16-bit count (low word of
// the int). SLEEP(0) just gives way once. RUN/STOP ends it.
// =============================================================================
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
    lda t_wake_hi,x                  // high byte first (see ts_pick_next)
    ora t_wake_lo,x
    beq _bsl_done
    jsr task_brk_check               // (panic_break cancels the sleep)
    jmp _bsl_loop
_bsl_done:
    jmp postamble_return_none
