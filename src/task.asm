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
// file (lineedit.asm). SHARED (never swapped): the heap allocator + GC
// ($20-$30, $48), CON_VIS/CON_ON, the view and the bitmap (GFX_VIS, VIC_ON,
// GFX_*: sys.inc).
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
.const ZPS_R1_N  = ZPS_R1_HI - ZPS_R1_LO                             // 30
.const ZPS_N     = ZPS_R1_N + (ZPS_R2_HI - ZPS_R2_LO)                // 53
// Where a ZP cell lands in the context image (task_boot1 seeds task 1's;
// task_gc_mark_all reads the resting task's RSP).
.const ZPO_RSP   = RSP - ZPS_R1_LO
.const ZPO_ROOT  = ZPS_R1_N + ROOT_SCOPE - ZPS_R2_LO

// The task tables — every variable of this file — live in the datasette
// buffer (from $0377; FIN_BUF, defs.asm, is before them: tape is never used),
// not in the PRG image. The first rows are set by task_boot0; task_init
// clears the rest (from T_CLEAR), so nothing relies on an assembler zero
// fill and a warm boot (BITMAP) starts from the same state as a cold one.
.const T_TABLES = $0377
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
.label ts_cur      = T_CLEAR + 0     // the running task: 0 or 1
.label ts_sp_tmp   = T_CLEAR + 1     // task_switch: the outgoing task's S
// Preemption request: set by the IRQ — the slice is over, or the user asked
// for another console or view (F7, F5: keyboard.asm) — and polled by parser_stmt at
// every statement boundary; task_switch consumes it.
.label TASK_SWITCH_PENDING = T_CLEAR + 2
// Ticks left in the current slice (defs.asm TASK_SLICE_TICKS; IRQ counts down).
.label TASK_TICKS  = T_CLEAR + 3
// The IRQ's edge latch: the RUN/STOP level seen by the previous tick (a
// press requests one break).
.label STOP_LAST   = T_CLEAR + 4
// Shell-restart guard, per task (see shell_run): set when SH is started,
// cleared when THAT task reaches an interactive key wait.
.label t_shell_retry = T_CLEAR + 5
// t_wake = jiffies left in SLEEP (the IRQ counts it down; 0 = awake).
.label t_wake_lo   = T_CLEAR + 7
.label t_wake_hi   = T_CLEAR + 9
// t_brk = break request: non-zero → ERR_BREAK at the task's next statement
// boundary or wait loop (task_brk_check). The IRQ sets it on a RUN/STOP
// press, for the task of the shown console.
.label t_brk       = T_CLEAR + 11
// t_kwait = the task gave way inside kbd_getchar. It is then runnable only
// while its console is the shown one (ts_pick_next). Set around that one
// task_switch call, so it is never left behind.
.label t_kwait     = T_CLEAR + 13
.label ts_hwsp     = T_CLEAR + 15    // byte: S of the resting task
.label ts_two      = T_CLEAR + 16    // byte: 0 until task 1 exists (task_boot1)
// The view (sys.inc; console.asm): GFX_VIS and VIC_ON are cleared with the
// tables — a boot starts on the text view, which screen_init applies. The
// cells after them (GFX_CONFIG, the bitmap view's description) are not: they
// are set by cold / BITMAP and by _heap_apply, before task_init runs.
.const T_TABLES_END = T_CLEAR + 19   // $0396; then GFX_CONFIG.., free from $039A
.errorif GFX_VIS != T_CLEAR + 17 || VIC_ON != T_CLEAR + 18 || GFX_CONFIG != T_TABLES_END, "sys.inc's view cells follow the task tables: task_init clears GFX_VIS and VIC_ON, not GFX_CONFIG"
.errorif indent_stack < T_TABLES_END || indent_stack + LEX_AUX_N > $03FC, "the lexer's indent state (lexer.asm) must follow the task tables inside the datasette buffer"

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
    lda NEXT_HANDLE+1
    sbc #>TASK_AREA_SIZE
    sta NEXT_HANDLE+1                // NEXT_HANDLE = the area
    ldx #3
!:
    clc
    lda NEXT_HANDLE
    adc _ta_lo,x
    sta t_blk_lo,x
    lda NEXT_HANDLE+1
    adc _ta_hi,x
    sta t_blk_hi,x
    dex
    bpl !-
    inx                              // X = 0
    jsr _tb_set_floor
    // fall through: task 0's stacks, empty

// -----------------------------------------------------------------------------
// _tb_stacks — FSP = FP = the end of task X's FS, RSP = the end of its RS:
// both stacks empty. The boot (above) and task_ground (shell.asm: every
// start of a task's shell, the way back from a panic included). A stack's
// end is the block's base plus a size whose low byte is 0. Leaf; clobbers A;
// keeps X, Y.
// -----------------------------------------------------------------------------
.errorif (TB_FS_SIZE & $FF) != 0 || (TB_RS_SIZE & $FF) != 0, "_tb_stacks / _tgma_end add the high byte only"
_tb_stacks:
    lda t_blk_lo,x
    sta FSP
    sta FP
    sta RSP
    clc
    lda t_blk_hi,x
    adc #>TB_FS_SIZE
    sta FSP+1
    sta FP+1
    adc #>TB_RS_SIZE                 // (C = 0: the block does not wrap)
    sta RSP+1
    rts
_ta_lo: .byte <TA_BLK0, <TA_BLK1, <TA_IMG, <((TA_CON - SCREEN_BASE) & $FFFF)
_ta_hi: .byte >TA_BLK0, >TA_BLK1, >TA_IMG, >((TA_CON - SCREEN_BASE) & $FFFF)

// -----------------------------------------------------------------------------
// task_init — boot: task 0 runs, alone, on console 0.
// -----------------------------------------------------------------------------
task_init:
    lda #0
    sta FLOW                         // no BREAK / CONTINUE / RETURN under way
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
    sta T_CLEAR,x                    // ts_cur = 0, no request, no latch, …
    dex
    bpl !-
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS
    lda #KBD_ROOM + 1                // the key buffer's eleventh place: the
    sta KBD_XMAX                     // system keys' way in (defs.asm KBD_*)
    rts

// -----------------------------------------------------------------------------
// task_boot1 — create task 1, the second shell (shell_main, once the heap
// and SYS are up; runs in task 0). Its state is built where a resting task's
// is — in the rest image — so the first switch to it is like any other. Only
// what must be there before its first instruction runs:
//   context   all zero (no source: the switch rebases nothing) but ROOT_SCOPE
//             and RSP;
//   RS        [root scope] — a fresh dict, as task 0's is (shell_main). It
//             is the dict's GC root until the task runs;
//   HW stack  one return address: task1_entry.
// The rest of the ground state — FSP / FP, CURRENT_SCOPE, RS once more — is
// task_ground's (shell.asm), which task1_entry reaches through shell_run
// before anything reads a stack.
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
    bne !-                           // (Y = 0 after)
    sec
    lda t_blk_lo+1
    sbc #2
    sta W0
    lda t_blk_hi+1
    adc #>TASK_BLOCK_SIZE - 1        // + the carry: no borrow, the whole size
    sta W0+1                         // W0 = the end of its RS less one slot
    lda RV
    sta (W0),y
    iny
    lda RV+1
    sta (W0),y                       // RS: [root scope]
    iny
    .errorif ZPO_RSP != 2, "task_boot1: Y is at RSP's cell here"
    lda W0
    sta (W3),y
    iny
    lda W0+1
    sta (W3),y                       // RSP
    ldy #ZPO_ROOT
    lda RV
    sta (W3),y
    iny
    lda RV+1
    sta (W3),y                       // ROOT_SCOPE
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

// task1_entry — task 1's first instruction. Its console starts blank (the
// hidden cells were never written; screen_clear uses no stack), then it is a
// shell like task 0: shell_run begins with task_ground.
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
// copy in the rest image. The three loops of _ts_ctx_swap ARE the definition
// — one per segment, and a new segment is a new loop (and a new IMG_* row in
// defs.asm). The image is contiguous from IMG_ZPSAVE on:
//   ZP $02-$1F   stack pointers, SB / LH, RV, the W/B file      (IMG_ZPSAVE)
//   ZP $31-$47   RV2, the lexer, the cursor, the scopes, …
//   indent_stack the lexer's non-ZP state, LEX_AUX_N bytes      (IMG_INDENT)
//
// ($08/$09 is SB, a per-task plugin register, and must round-trip intact.
// TB_PTR is outside every segment, so the swap never clobbers a live cell.
// The W/B file travelling here is what keeps a caller's registers across a
// wait: kbd_getchar and SLEEP need no frame for it.)
// -----------------------------------------------------------------------------
.label IMG_CTX_N = IMG_SIZE - IMG_ZPSAVE                             // 71
.errorif IMG_INDENT != IMG_ZPSAVE + ZPS_N, "IMG_INDENT must follow the ZP image"
.errorif IMG_INDENT + LEX_AUX_N != IMG_SIZE, "IMG_SIZE is the HW image plus the context image"
.errorif IMG_CTX_N > 128, "_ts_ctx_swap: Y counts the image down to bpl"
.errorif ZPS_R2_LO < ZPS_R1_N, "_ts_ctx_swap: the second range is addressed as (base - offset),y"

// _ts_ctx_swap — swap the live context with the one in the rest image, from
// its last byte down. Y is the offset into the image all the way; each loop
// addresses its segment as (address - the segment's offset),y, and X carries
// the byte across. No stack (FSP itself is among the cells), no memory cell
// of its own. Clobbers A, X, Y, TB_PTR.
_ts_ctx_swap:
    lda ts_img_lo
    sta TB_PTR
    ldx ts_img_hi
    inx
    stx TB_PTR+1                     // TB_PTR = the context image
    ldy #IMG_CTX_N - 1
!:                                   // the lexer's non-ZP state
    ldx indent_stack - ZPS_N,y
    lda (TB_PTR),y
    sta indent_stack - ZPS_N,y
    txa
    sta (TB_PTR),y
    dey
    cpy #ZPS_N
    bcs !-
!:                                   // ZP $31-$47
    ldx ZPS_R2_LO - ZPS_R1_N,y
    lda (TB_PTR),y
    sta ZPS_R2_LO - ZPS_R1_N,y
    txa
    sta (TB_PTR),y
    dey
    cpy #ZPS_R1_N
    bcs !-
!:                                   // ZP $02-$1F
    ldx ZPS_R1_LO,y
    lda (TB_PTR),y
    sta ZPS_R1_LO,y
    txa
    sta (TB_PTR),y
    dey
    bpl !-
    rts

// -----------------------------------------------------------------------------
// task_switch — serve a pending console switch, then give the other task its
// turn if it can run; otherwise return at once. Every yield point comes
// through here (parser_stmt preemption, kbd_getchar, SLEEP), and F7 and F5
// end the slice (TASK_SWITCH_PENDING), so the screen follows CON_VIS and
// GFX_VIS within a statement of the key. The request is consumed here, whoever
// called and whether or not the other task runs.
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
// ts_cur changes as soon as the choice is made: nothing between there and
// the rts reads it (no output, and no interrupt handler looks at it).
// The incoming task starts a full slice: a yield hands over the rest of the
// outgoing one, not its leftovers.
// -----------------------------------------------------------------------------
task_switch:
    lda #0
    sta TASK_SWITCH_PENDING          // the request is served
    jsr con_service
    jsr ts_pick_next
    bne !+
    rts
!:
    stx ts_cur                       // the other task, from here on
    jsr _lex_to_offsets
    jsr _ts_ctx_swap
    jsr _lex_from_offsets
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS
    ldx ts_cur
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
    iny
    beq _tsw_done                    // both stacks empty
_tsw_swap:
    lda $0100,y
    tax
    lda (TB_PTR),y
    sta $0100,y
    txa
    sta (TB_PTR),y
    iny
    bne _tsw_swap
_tsw_done:
    ldx ts_hwsp
    lda ts_sp_tmp
    sta ts_hwsp                      // the image now holds the outgoing task
    txs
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
// GC_END = the end of task X's RS: its block's end. Clobbers A.
_tgma_end:
    lda t_blk_lo,x
    sta GC_END
    clc
    lda t_blk_hi,x
    adc #>TASK_BLOCK_SIZE
    sta GC_END+1
    rts

// =============================================================================
// SLEEP(N) → NONE — wait for N jiffies (1/60 s), N = 0..65535 (anything else
// is ERR_OVERFLOW; a BOOL counts as 1 / 0); the IRQ counts down, and the
// other task runs meanwhile. SLEEP(0) just gives way once. RUN/STOP ends it.
// No frame: the argument is read before the wait, and the caller's register
// file comes back with the task (the context swap).
// =============================================================================
builtin_sleep:
    jsr args1
    jsr int_load_a                   // B0..B3 = N
    lda B2
    ora B3
    beq !+
    jmp panic_overflow               // negative, or more than a word
!:
    ldx ts_cur
    lda B0
    sta t_wake_lo,x
    lda B1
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
    jmp rv_none
