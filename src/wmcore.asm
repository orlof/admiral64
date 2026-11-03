// -----------------------------------------------------------------------------
// wmcore.asm — the kernel-resident half of the window manager
// (PLANS/multitasking.md ch. 8). The desktop itself — WINDOW/USE/CLOSE/AT/
// ATTR/CUR/REFRESH, borders, MAP rebuild, colour pass — is the WM plugin
// (plugins/wmcore.asm, loaded as the dict `LOAD("WM")`). The kernel keeps only
// what its own hooks need:
//   screen.asm      write-through target cache (wm_buf/wm_w/.. live there),
//                   wm_blit_window after a scroll
//   gc.asm          kroots_mark (root slots), wm_gc_rederef (moved payloads)
//   task.asm        wm_reactivate (switch-in), wm_task_release (exit),
//                   KROOTS[ROOT] as a new task's default window
//   admiral.asm     wm_panic_reset(_task) from error_handler
//   systab.asm      the SYS_WM_* / SYS_ROOT_* slots the plugin calls
//
// Model (unchanged): WINDOWS (TYPE_LIST, root slot 2) is the z-order, last =
// topmost. A window is a TYPE_DICT {"X","Y","W","H" outer rect, "T" title
// (bordered only), "BUF" interior cell buffer, "R","C" cursor, "O" the
// task index that opened it — its windows close with it}. MAP (TYPE_STR,
// 1000 B, root slot 0) holds per screen cell the z-index of the owning
// window. ROOT (root slot 3) is the fullscreen borderless window index 0.
//
// State the plugin and kernel share lives at fixed RAM addresses (sys.inc):
// WMS_CUR = the running task's current window handle (saved per task in its
// block, TB_WMCUR), WMS_IX..IH = wm_interior's output, WMS_T0..T3 scratch,
// WM_PENDING_ADDR = "repaint wanted" flag the plugin's REFRESH clears.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "sys.inc"

.label wm_cur_h = WMS_CUR            // word; 0 = fullscreen (WM off or boot)
.label WM_REFRESH_PENDING = WM_PENDING_ADDR
.label KROOTS_BASE = KROOTS          // (exported for the tests; code uses KROOTS)

// --- kernel root slots -------------------------------------------------------
// 8 handle words at KROOTS ($02D0, sys.inc) the GC treats as roots
// (kroots_mark); zeroed by task_init. Slots 0-3 are read by the kernel hooks
// below (KROOT_* in sys.inc); 4-7 belong to plugins, which write them
// directly (a handle, or 0 to release).

// kroots_mark — gray every non-null root slot plus the running task's current
// window. Called from gc_mark phase 1. Clobbers A, X, Y, W1.
kroots_mark:
    ldx #2*KROOT_COUNT
_krm_loop:
    dex
    dex
    bmi _krm_cur                     // X runs 14..0, then $FE
    lda KROOTS,x
    sta W1
    lda KROOTS+1,x
    sta W1+1
    jsr _tgma_gray_w1                // (task.asm; preserves X)
    jmp _krm_loop
_krm_cur:
    lda wm_cur_h
    sta W1
    lda wm_cur_h+1
    sta W1+1
    jmp _tgma_gray_w1

// --- dict key statics (handle struct + inline payload, like statics.asm) ----
WM_STR_X:
    .word WM_STR_X_OBJ
    .word 3
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_X_OBJ:
    .word 1
    .text "X"

WM_STR_Y:
    .word WM_STR_Y_OBJ
    .word 3
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_Y_OBJ:
    .word 1
    .text "Y"

WM_STR_W:
    .word WM_STR_W_OBJ
    .word 3
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_W_OBJ:
    .word 1
    .text "W"

WM_STR_H:
    .word WM_STR_H_OBJ
    .word 3
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_H_OBJ:
    .word 1
    .text "H"

WM_STR_T:
    .word WM_STR_T_OBJ
    .word 3
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_T_OBJ:
    .word 1
    .text "T"

WM_STR_R:
    .word WM_STR_R_OBJ
    .word 3
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_R_OBJ:
    .word 1
    .text "R"

WM_STR_C:
    .word WM_STR_C_OBJ
    .word 3
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_C_OBJ:
    .word 1
    .text "C"

WM_STR_BUF:
    .word WM_STR_BUF_OBJ
    .word 5
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_BUF_OBJ:
    .word 3
    .text "BUF"

WM_STR_ROOT:
    .word WM_STR_ROOT_OBJ
    .word 6
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_ROOT_OBJ:
    .word 4
    .text "ROOT"

WM_STR_O:
    .word WM_STR_O_OBJ
    .word 3
    .word 0
    .byte TYPE_STR
    .byte 0
WM_STR_O_OBJ:
    .word 1
    .text "O"

// key table for wm_dget_x and the plugin's dict_set calls (SYSD_WM_KEYS;
// X = WMK_* byte offset)
wm_key_tab:
    .word WM_STR_X, WM_STR_Y, WM_STR_W, WM_STR_H
    .word WM_STR_T, WM_STR_R, WM_STR_C, WM_STR_BUF
    .word WM_STR_O

// -----------------------------------------------------------------------------
// wm_dget_x — RV = dict[key]. Plain subroutine (dict_get is V4' and so
// preserves the caller's W file; W1 is clobbered here, W0 kept). The kernel
// only reads window dicts; writes (X, Y, R, C, BUF, ...) are the plugin's.
//   in:  W0 = dict handle, X = WMK_* key index.
//   out: RV = value handle (NONE if absent).
// -----------------------------------------------------------------------------
wm_dget_x:
    rs_push(W0)
    lda wm_key_tab,x
    ldy wm_key_tab+1,x
    sta W1
    sty W1+1
    rs_push(W1)
    jmp dict_get                     // consumes 2; RV = value; rts from there

// wm_dget_byte_x — A = low byte of int dict[key]. W0 kept.
wm_dget_byte_x:
    jsr wm_dget_x
    ldy #0
    lda (RV),y
    rts

// -----------------------------------------------------------------------------
// wm_interior — read the window in W0's geometry into WMS_IX/IY/IW/IH
// (interior) and set C = border flag (set = bordered).
//   in:  W0 = window dict.   clobbers: A, X, Y, W1. W0 kept.
// -----------------------------------------------------------------------------
wm_interior:
    ldx #WMK_X
    jsr wm_dget_byte_x
    sta WMS_IX
    ldx #WMK_Y
    jsr wm_dget_byte_x
    sta WMS_IY
    ldx #WMK_W
    jsr wm_dget_byte_x
    sta WMS_IW
    ldx #WMK_H
    jsr wm_dget_byte_x
    sta WMS_IH
    // bordered? ("T" present and != NONE)
    ldx #WMK_T
    jsr wm_dget_x
    lda RV
    cmp #<NONE
    bne _wi_bordered
    lda RV+1
    cmp #>NONE
    bne _wi_bordered
    clc
    rts
_wi_bordered:
    inc WMS_IX
    inc WMS_IY
    dec WMS_IW
    dec WMS_IW
    dec WMS_IH
    dec WMS_IH
    sec
    rts

// -----------------------------------------------------------------------------
// wm_row40 — WM_SCR_PTR = $0400 + A*40, WM_MAP_PTR = map_base + A*40.
// Absolute screen row helpers for refresh/blit. Leaf.
//   in: A = absolute row 0..24.  clobbers: A, X.
// -----------------------------------------------------------------------------
wm_row40:
    tax
    lda screen_row_lo,x
    sta WM_SCR_PTR
    lda screen_row_hi,x
    sta WM_SCR_PTR+1
    // WM_MAP_PTR = map_base + row*40 = map_base + (table[x] - SCREEN_BASE)
    sec
    lda screen_row_lo,x
    sbc #<SCREEN_BASE
    sta WM_MAP_PTR
    lda screen_row_hi,x
    sbc #>SCREEN_BASE
    sta WM_MAP_PTR+1
    clc
    lda WM_MAP_PTR
    adc wm_map_base
    sta WM_MAP_PTR
    lda WM_MAP_PTR+1
    adc wm_map_base+1
    sta WM_MAP_PTR+1
    rts

// -----------------------------------------------------------------------------
// wm_gc_rederef — refresh the raw payload pointers (wm_map_base in screen.asm,
// wm_buf) from root slots 0 (MAP) and 1 (CURBUF) after a compaction moved
// heap payloads. Called from gc_compact's tail and from wm_on. No-op while
// the WM is off; a null slot is skipped. Leaf; clobbers A, X, Y, W1.
// -----------------------------------------------------------------------------
wm_gc_rederef:
    lda WM_FLAGS
    lsr
    bcc _wgr_done
    ldx #2*KROOT_MAP
    jsr _wgr_payload
    beq !+
    sta wm_map_base
    sty wm_map_base+1
!:
    ldx #2*KROOT_CURBUF
    jsr _wgr_payload
    beq _wgr_done
    sta wm_buf
    sty wm_buf+1
_wgr_done:
    rts
// A:Y = KROOTS[x]->H_PTR + O_HEADER, Z = slot null (A:Y = 0 then)
_wgr_payload:
    lda KROOTS,x
    sta W1
    lda KROOTS+1,x
    sta W1+1
    ora W1
    beq _wgp_rts
    ldy #H_PTR
    lda (W1),y
    clc
    adc #O_HEADER
    pha
    iny
    lda (W1),y
    adc #0
    tay
    pla
    // Z must be clear: a payload address is never 0
_wgp_rts:
    rts

// -----------------------------------------------------------------------------
// wm_find_idx_c — C=1 and A = z-index if the window in W0 is in WINDOWS,
// C=0 if it is not (closed by another task, say). Plain subroutine (V4' list
// ops; clobbers W1, W2, WMS_T2; W0 kept).
// -----------------------------------------------------------------------------
wm_find_idx_c:
    lda #0
    sta WMS_T2                       // index
_wfi_loop:
    jsr _wm_push_windows
    jsr list_len                     // A = count (consumes arg)
    cmp WMS_T2
    beq _wfi_missing
    jsr _wm_push_windows
    lda WMS_T2
    ldx #0
    jsr _fs_push_ax
    jsr list_get                     // RV = WINDOWS[T2]
    lda RV
    cmp W0
    bne _wfi_next
    lda RV+1
    cmp W0+1
    bne _wfi_next
    lda WMS_T2
    sec
    rts
_wfi_next:
    inc WMS_T2
    jmp _wfi_loop
_wfi_missing:
    clc
    rts

// _wm_push_windows — rs_push(KROOTS[WINDOWS]). Clobbers A, Y, W1.
_wm_push_windows:
    lda KROOTS+2*KROOT_WINDOWS
    sta W1
    lda KROOTS+2*KROOT_WINDOWS+1
    sta W1+1
    jmp rs_push_w1

// _wm_root_to_cur — wm_cur_h = KROOTS[ROOT]. Leaf.
_wm_root_to_cur:
    lda KROOTS+2*KROOT_ROOT
    sta wm_cur_h
    lda KROOTS+2*KROOT_ROOT+1
    sta wm_cur_h+1
    rts

// _wm_cur_to_w0 — W0 = wm_cur_h; Z = fullscreen (0). Leaf.
_wm_cur_to_w0:
    lda wm_cur_h
    sta W0
    lda wm_cur_h+1
    sta W0+1
    ora W0
    rts

// -----------------------------------------------------------------------------
// wm_blit_interior — copy the window in W0's buffer to the screen cells the
// window owns per MAP (interior only; the border is the plugin's business).
//   in: W0 = window dict, A = its z-index. Plain subroutine (V4' sub-calls).
// -----------------------------------------------------------------------------
wm_blit_interior:
    sta WMS_T3                       // z-index
    jsr wm_interior                  // WMS_I*
    ldx #WMK_BUF
    jsr wm_dget_x
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    jsr deref_W0_to_W2
    lda W2
    sta W3
    lda W2+1
    sta W3+1                         // W3 = BUF payload (row 0)
    ldx #0                           // interior row
_wb_row:
    cpx WMS_IH
    bcs _wb_done
    txa
    pha
    clc
    adc WMS_IY
    jsr wm_row40                     // WM_SCR_PTR/WM_MAP_PTR for abs row
    ldy WMS_IW
_wb_cell:
    dey
    bmi _wb_row_next                 // iw <= 40
    sty WMS_T1                       // interior column
    tya
    clc
    adc WMS_IX
    tay                              // absolute column
    lda (WM_MAP_PTR),y
    cmp WMS_T3
    bne _wb_skip
    sty WMS_T0
    ldy WMS_T1
    lda (W3),y
    ldy WMS_T0
    sta (WM_SCR_PTR),y
_wb_skip:
    ldy WMS_T1
    jmp _wb_cell
_wb_row_next:
    clc
    lda W3
    adc WMS_IW
    sta W3
    bcc !+
    inc W3+1
!:
    pla
    tax
    inx
    jmp _wb_row
_wb_done:
    rts

// -----------------------------------------------------------------------------
// wm_blit_window — repaint the CURRENT window's interior. Called from
// screen_scroll_up after the buffer moved. V4'-wrapped so the print/put_char
// callers' W/B file survives (RV is clobbered — volatile by convention).
// -----------------------------------------------------------------------------
wm_blit_window:
    preamble_args(0, 0)
    jsr _wm_cur_to_w0
    beq !+
    lda wm_idx
    jsr wm_blit_interior
!:
    jmp postamble

// -----------------------------------------------------------------------------
// wm_reactivate — set the live output-target statics (wm_buf/w/h/x0/y0/idx in
// screen.asm, KROOTS[CURBUF]) from the current window handle in wm_cur_h,
// WITHOUT touching the cursor (SCREEN_ROW/COL are per-task ZP state). Used by
// the task switch to reattach a task to its window (re-derives buf from the
// handle, so a GC-moved buffer is handled) and by the plugin's USE. A window
// that is no longer in WINDOWS (closed by another task) falls back to ROOT.
// wm_cur_h == 0 -> fullscreen ($0400, 40x25). Plain subroutine that keeps
// RV and W0..W3: the task switch calls it after restoring the target's ZP
// file (RV included), and a task parked inside RECV holds its channel in W0
// across the switch.
// -----------------------------------------------------------------------------
wm_reactivate:
    ldx #9
!:
    lda RV,x                         // $0E..$17: RV, W0-W3 (ts_load_target_zp
    pha                              // has just restored the task's RV)
    dex
    bpl !-
    jsr _wm_reactivate_body
    ldx #0
!:
    pla
    sta RV,x
    inx
    cpx #10
    bne !-
    rts

_wm_reactivate_body:
    jsr _wm_cur_to_w0
    bne _wra_windowed
    // fullscreen pseudo-window
    lda #<SCREEN_BASE
    sta wm_buf
    lda #>SCREEN_BASE
    sta wm_buf+1
    lda #SCREEN_COLS
    sta wm_w
    lda #SCREEN_ROWS
    sta wm_h
    lda #0
    sta wm_x0
    sta wm_y0
    sta wm_idx
    rts
_wra_windowed:
    jsr wm_find_idx_c
    bcs _wra_have_idx
    jsr _wm_root_to_cur              // ROOT is immortal (index 0)
    jmp _wm_reactivate_body
_wra_have_idx:
    sta wm_idx
    jsr wm_interior
    lda WMS_IX
    sta wm_x0
    lda WMS_IY
    sta wm_y0
    lda WMS_IW
    sta wm_w
    lda WMS_IH
    sta wm_h
    ldx #WMK_BUF
    jsr wm_dget_x                    // RV = buf handle
    lda RV
    sta W0
    sta KROOTS+2*KROOT_CURBUF
    lda RV+1
    sta W0+1
    sta KROOTS+2*KROOT_CURBUF+1
    jsr deref_W0_to_W2
    lda W2
    sta wm_buf
    lda W2+1
    sta wm_buf+1
    rts

// -----------------------------------------------------------------------------
// wm_task_release — the running task is exiting: remove every window it
// opened ("O" = its index) from WINDOWS — their handles die with the task's
// scope, so nobody could ever CLOSE them — and request a repaint if any went.
// Windows it merely USEd stay with their owners. Walks the list from the
// top so a removal never shifts an unvisited index; index 0 is ROOT, which
// is immortal. The target-cache is left for the switch-in of the next task.
// No-op while the WM is off. Plain subroutine (V4' sub-calls); WMS_T0.
// -----------------------------------------------------------------------------
wm_task_release:
    lda WM_FLAGS
    lsr
    bcc _wtr_done
    jsr _wm_push_windows
    jsr list_len                     // A = len(WINDOWS) (consumes)
    sta WMS_T0
_wtr_loop:
    dec WMS_T0
    beq _wtr_done                    // ROOT reached
    jsr _wm_push_windows
    lda WMS_T0
    ldx #0
    jsr _fs_push_ax
    jsr list_get                     // RV = WINDOWS[i]
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    ldx #WMK_O
    jsr wm_dget_byte_x               // A = owner task
    cmp ts_cur
    bne _wtr_loop
    jsr _wm_push_windows
    lda WMS_T0
    ldx #0
    jsr _fs_push_ax
    jsr list_del                     // WINDOWS.del(i)
    lda #1
    sta WM_REFRESH_PENDING
    jmp _wtr_loop
_wtr_done:
    rts

// -----------------------------------------------------------------------------
// wm_on — SYS_WM_ON: the plugin has filled root slots 0, 2 and 3 (MAP,
// WINDOWS, ROOT; CURBUF may still be 0). Flip WM_FLAGS bit 0, register the
// calling core (LH) as the painter (KROOT_PAINTER), derive wm_map_base, bind
// ROOT in the system dict SYS (visible to every task), and point every other active task
// (fullscreen until now) at ROOT. Panics ERR_TYPE if a required slot is 0.
// May GC (dict_set).
// -----------------------------------------------------------------------------
wm_on:
    ldx #2*KROOT_ROOT
_won_chk:
    cpx #2*KROOT_CURBUF
    beq _won_next
    lda KROOTS,x
    ora KROOTS+1,x
    beq _won_bad
_won_next:
    dex
    dex
    bpl _won_chk
    lda WM_FLAGS
    ora #1
    sta WM_FLAGS
    lda LH                           // the calling core paints from now on
    sta KROOTS+2*KROOT_PAINTER
    lda LH+1
    sta KROOTS+2*KROOT_PAINTER+1
    jsr wm_gc_rederef
    // SYS["ROOT"] = KROOTS[ROOT]: every task sees it
    jsr sys_dict                     // W0 = SYS (may GC)
    rs_push(W0)
    lda #<WM_STR_ROOT
    sta W1
    lda #>WM_STR_ROOT
    sta W1+1
    rs_push(W1)
    lda KROOTS+2*KROOT_ROOT
    sta W1
    lda KROOTS+2*KROOT_ROOT+1
    sta W1+1
    rs_push(W1)
    jsr dict_set
    lda KROOTS+2*KROOT_ROOT
    ldx KROOTS+2*KROOT_ROOT+1
    jmp task_set_others_root_window  // (task.asm; rts from there)
_won_bad:
    jmp panic_type

// -----------------------------------------------------------------------------
// wm_idle_paint — kbd_getchar's wait loop: when a repaint is pending and the
// desktop is on and unlocked, call the painter core (KROOT_PAINTER) with
// argc 0 = its REFRESH. The caller is parked in a blocking read, the point
// where task_switch already lets other tasks allocate, so the GC the repaint
// may run is safe here. Keeps RV and LH (a plugin may be waiting for a key).
// Clobbers A, X, Y, W0-W3, B0-B7.
// -----------------------------------------------------------------------------
wm_idle_paint:
    lda WM_REFRESH_PENDING
    beq _wip_done
    lda WM_FLAGS
    lsr
    bcc _wip_drop                    // WM off: nothing to paint, drop the request
    bne _wip_done                    // bit 1/2: EDIT shows, wait for its return
    lda KROOTS+2*KROOT_PAINTER+1
    beq _wip_done                    // no painter (a handle is never in page 0)
    sta W0+1
    lda KROOTS+2*KROOT_PAINTER
    sta W0
    ldx #3                           // HW stack: LH, RV ($0C-$0F, adjacent)
!:  lda LH,x
    pha
    dex
    bpl !-
    lda W0                           // LH = the painter's handle
    sta LH
    lda W0+1
    sta LH+1
    jsr deref_W0_to_W2               // W2 = payload base (jsr SYS_LENTER)
    lda #0
    sta B6                           // argc 0 = kernel repaint
    jsr _wip_go
    ldx #0
!:  pla
    sta LH,x
    inx
    cpx #4
    bne !-
_wip_done:
    rts
_wip_drop:
    // The request is raised without the WM too (EDIT left, CTRL+C=): left
    // standing, every parser_stmt would call wm_stmt_paint for the rest of
    // the session.
    lda #0
    sta WM_REFRESH_PENDING
    rts
_wip_go:
    jmp (W2)

// wm_stmt_paint — parser_stmt's statement-boundary repaint. Same safe point
// as the preemptive task switch there (live state on FS/RS, allocator idle);
// the V4' frame keeps the statement's W0-W3/B0-B7.
wm_stmt_paint:
    preamble_args(0, 0)
    jsr wm_idle_paint
    jmp postamble

// wm_focus_cur — SYS_WM_FOCUS_CUR: W0 = the focused task's current window
// (live for the running task, block-saved for a suspended one; 0 = none,
// also while no task has the focus).
wm_focus_cur:
    ldx TASK_FOCUS
    bmi !+                           // $FF: nobody has the focus
    jmp task_get_wmcur
!:
    lda #0
    sta W0
    sta W0+1
    rts

// -----------------------------------------------------------------------------
// Desktops. The window desktop (WINDOWS, ROOT and every task without a
// fullscreen desktop) is one; each task inside EDIT holds a fullscreen one
// (t_desk = 2). DESK_VIS says which is shown ($FF = the window desktop).
// WM_FLAGS bit 1 = the RUNNING task owns a fullscreen desktop: screen.asm
// writes straight to $0400 (set at switch-in from t_desk). Bit 2 = the window
// desktop is hidden: window output stays in the buffers (no write-through,
// no scroll blit, no repaint) until it shows again. CTRL+SHIFT+C= cycles the
// desktops (desk_next, IRQ); a fullscreen desktop that comes back gets a
// 0 "key" from kbd_getchar and repaints itself. Without the WM there is no
// window desktop to go back to, and kbd_getchar does not yield while a
// fullscreen desktop is held: EDIT is modal, as it always was.
//
// Bit 1 does not tell a shown fullscreen desktop from a hidden one: its
// owner would write straight to $0400 either way. The invariant that keeps
// this right is a convention, not a check — the owner (EDIT) draws only
// after a key, and gets keys only while focused, i.e. while its desktop
// shows (or the 0 "key" that announces its return).
// -----------------------------------------------------------------------------

// wm_screen_lock — SYS_SCREEN_LOCK: the running task opens its fullscreen
// desktop, which shows at once with the keyboard focus — from a background
// task too (its EDIT opens over whatever the user was doing: intended).
wm_screen_lock:
    ldx ts_cur
    lda #2
    sta t_desk,x
    php
    sei
    lda #0                           // the owner draws its first screen itself
    jsr _desk_show
    lda WM_FLAGS
    ora #2                           // raw screen writes for this task
    sta WM_FLAGS
    plp
    jmp screen_color_fill

// _desk_show — show task X's fullscreen desktop, focus on it; A = DESK_REDRAW.
// Leaf, IRQ-safe (called with interrupts off or from the IRQ).
_desk_show:
    sta DESK_REDRAW
    lda DESK_VIS
    bpl !+                           // leaving a fullscreen desktop
    lda TASK_FOCUS
    sta DESK0_FOCUS                  // leaving the window desktop: remember
!:
    stx DESK_VIS
    stx TASK_FOCUS
    lda WM_FLAGS
    ora #4                           // window desktop hidden
    sta WM_FLAGS
    rts

// wm_screen_unlock — SYS_SCREEN_UNLOCK / desk_release: the running task
// drops its fullscreen desktop (no-op without one; task exit and the panic
// resets call it too). If it was showing, the window desktop comes back with
// the focus on this task, and a repaint is requested.
wm_screen_unlock:
desk_release:
    ldx ts_cur
    lda t_desk,x
    beq _dr_done
    lda #0
    sta t_desk,x
    php
    sei
    lda WM_FLAGS
    and #$FF-2
    cpx DESK_VIS
    bne _dr_store                    // hidden: nothing on screen changes
    and #$FF-4
    ldy #$FF
    sty DESK_VIS
    stx TASK_FOCUS
    ldy #2                           // focus changed: raise its window too
    sty WM_REFRESH_PENDING
_dr_store:
    sta WM_FLAGS
    plp
_dr_done:
    rts

// desk_next — CTRL+SHIFT+C= (IRQ): show the next desktop: the fullscreen
// desktops in task order, then the window desktop — only while the WM is on
// and some task there can take the focus (the one that had it, else the
// next). Leaf; clobbers A, X, Y.
desk_next:
    lda TASK_FOCUS
    pha
    ldx DESK0_FOCUS
    dex
    stx TASK_FOCUS
    jsr task_focus_next              // the window desktop's focus-to-be
    lda WM_FLAGS
    lsr
    lda TASK_FOCUS
    bcs !+
    lda #$FF                         // WM off: no window desktop
!:
    sta DESK_F0
    pla
    sta TASK_FOCUS
    ldx DESK_VIS
    ldy #MAX_TASKS+1
_dn_loop:
    dey
    beq _dn_done                     // no other desktop
    inx
    cpx #MAX_TASKS
    bcs _dn_desk0
    lda t_desk,x
    beq _dn_loop
    lda #1                           // the owner repaints on its next key wait
    jmp _desk_show
_dn_desk0:
    ldx #$FF
    lda DESK_F0
    bmi _dn_loop                     // not available: wrap to the fullscreen ones
    sta TASK_FOCUS
    stx DESK_VIS
    lda WM_FLAGS
    and #$FF-4
    sta WM_FLAGS
    lda #2                           // focus (re)given: raise its window too
    sta WM_REFRESH_PENDING
_dn_done:
    rts
DESK_F0: .byte 0

// -----------------------------------------------------------------------------
// wm_panic_reset — error_handler hook (task 0): drop the task's EDIT desktop and make
// ROOT the output target so the panic message is visible; request a repaint.
// Already in ROOT: the live cursor stays (ROOT's saved R/C is only written
// when USE leaves it, and may be another task's cursor from the WM start).
// Coming from another window: the cursor goes where USE left ROOT's.
// No-op while WM is off.
// -----------------------------------------------------------------------------
wm_panic_reset:
    jsr desk_release                 // drop a stale EDIT desktop
    lda WM_FLAGS
    lsr
    bcc _wpr_done
    lda #1
    sta WM_REFRESH_PENDING
    lda wm_cur_h
    cmp KROOTS+2*KROOT_ROOT
    bne _wpr_switch
    lda wm_cur_h+1
    cmp KROOTS+2*KROOT_ROOT+1
    beq wm_panic_reset_task          // in ROOT: reattach + clamp the live cursor
_wpr_switch:
    jsr _wm_root_to_cur
    jsr wm_reactivate
    jsr _wm_cur_to_w0
    ldx #WMK_R
    jsr wm_dget_byte_x
    sta SCREEN_ROW
    ldx #WMK_C
    jsr wm_dget_byte_x
    sta SCREEN_COL
_wpr_done:
    rts

// -----------------------------------------------------------------------------
// wm_panic_reset_task — error_handler hook for a spawned task: drop a stale
// EDIT desktop, reattach to the task's current window (ROOT if it vanished)
// and clamp the cursor into it — a panic mid-USE can leave the old window's
// cursor against the new window's geometry.
// -----------------------------------------------------------------------------
wm_panic_reset_task:
    jsr desk_release
    lda WM_FLAGS
    lsr
    bcc _wprt_done
    jsr wm_reactivate
    lda SCREEN_ROW
    cmp wm_h
    bcc !+
    ldx wm_h
    dex
    stx SCREEN_ROW
!:
    lda SCREEN_COL
    cmp wm_w
    bcc _wprt_done
    lda #0
    sta SCREEN_COL
_wprt_done:
    rts
