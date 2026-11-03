// -----------------------------------------------------------------------------
// plugins/wmcore.asm — the window manager as a disk-loaded PIC TYPE_CODE plugin
// (PLANS/multitasking.md ch. 8). Shipped inside the dict `LOAD("WM")`
// (examples/wm.admiral), whose TYPE_STR methods call this one core with a
// selector as the first argument:
//
//   WM.WINDOW(X=, Y=, W=, H= [, T=])  _C(0, X, Y, W, H [, T])   → window dict
//   WM.USE(P=)                        _C(1, P)                  → NONE
//   WM.CLOSE(P=)                      _C(2, P)                  → NONE
//   WM.AT(P=, X=, Y=)                 _C(3, P, X, Y)            → NONE
//   WM.ATTR(P=, X=, Y=, W=, F=)       _C(4, P, X, Y, W, F)      → NONE
//   WM.CUR()                          _C(5)                     → window | NONE
//   WM.REFRESH()                      _C(6)                     → NONE
//   WM.TOP(P=)                        _C(7, P)                  → NONE
//
// Model: WINDOWS (TYPE_LIST, root slot KROOT_WINDOWS) is the z-order, last =
// topmost. A window is a TYPE_DICT {"X","Y","W","H" outer rect ints, "T"
// title STR (bordered only), "BUF" cell buffer STR (interior only, stride =
// interior width), "R","C" cursor ints, "O" owner task index (the kernel
// closes a dying task's windows)}. MAP (TYPE_STR 1000 B, slot
// KROOT_MAP) holds per screen cell the z-index of the owning window. The
// screen is painted only by REFRESH here and by the kernel's write-through
// (screen.asm) and scroll blit for owned cells.
//
// Lazy start: the first WINDOW() allocates MAP + a fullscreen borderless ROOT
// window that inherits the screen contents, hands them to the kernel root
// slots and calls SYS_WM_ON (binds the global ROOT, flips WM_FLAGS bit 0).
//
// State: the heap objects above (rooted by the kernel slots) plus the fixed
// scratch block WMS_PLUGIN.. (sys.inc). Ops never yield, so the scratch is
// safe to share between tasks — exactly as the kernel statics it replaces.
// The payload is read-only and position-independent (src/pic.inc rules).
//
// The kernel calls this core with argc 0 (B6 = 0) to repaint: wm_on registers
// it as KROOT_PAINTER and wm_idle_paint runs op_refresh from the key wait.
// The request flag's value says why: 1 = repaint, 2 = the keyboard focus
// changed — op_refresh then raises the focused task's current window first,
// so the task that reads the keys is never covered.
//
// CODE ABI (parser.asm _llp_code_call): B6 = argc (0..6), W1 = selector,
// W2 W3 B0:B1 B2:B3 B4:B5 = args 1..5, LH = this code's handle. Out: C=1,
// W0 = result handle.
// -----------------------------------------------------------------------------
#import "defs.asm"
#import "sys.inc"
#import "pic.inc"

// --- scratch (sys.inc WMS_PLUGIN block, 30 bytes) ---------------------------
.const P_SEL     = WMS_PLUGIN + 0   // selector
.const P_A1      = WMS_PLUGIN + 1   // arg handles 1..5 (10 bytes, +1..+10)
.const P_A2      = WMS_PLUGIN + 3
.const P_A3      = WMS_PLUGIN + 5
.const P_A4      = WMS_PLUGIN + 7
.const P_A5      = WMS_PLUGIN + 9
.const P_X       = WMS_PLUGIN + 11  // mkwin rect / AT col / ATTR col
.const P_Y       = WMS_PLUGIN + 12  //            / AT row / ATTR row
.const P_W       = WMS_PLUGIN + 13  //            / ATTR width
.const P_H       = WMS_PLUGIN + 14
.const P_TITLE   = WMS_PLUGIN + 15  // word: title STR handle or 0
.const P_INHERIT = WMS_PLUGIN + 17  // 1 = BUF inherits the screen cells
.const P_Z       = WMS_PLUGIN + 18  // z-index walker (refresh) / CLOSE index / ATTR z
.const P_F       = WMS_PLUGIN + 19  // ATTR flags / focused z (colour pass)
.const P_BOOT_R  = WMS_PLUGIN + 20  // live cursor at WM start (ROOT inherits)
.const P_BOOT_C  = WMS_PLUGIN + 21
.const P_B0      = WMS_PLUGIN + 22  // border/blit scratch
.const P_B1      = WMS_PLUGIN + 23
.const P_B2      = WMS_PLUGIN + 24
.const P_BZ      = WMS_PLUGIN + 25  // z-index of the window being drawn
.const P_CNT     = WMS_PLUGIN + 26  // word: 16-bit cell counter
.const P_DV      = WMS_PLUGIN + 28  // _dset_int: value
.const P_DK      = WMS_PLUGIN + 29  // _dset_int: key

// --- local macros ------------------------------------------------------------
.macro ldw(dst, src) {              // ZP word dst := RAM word src
    lda src
    sta dst
    lda src+1
    sta dst+1
}
.macro stw(src, dst) {              // RAM word dst := ZP word src
    lda src
    sta dst
    lda src+1
    sta dst+1
}
.macro root_w0(slot) {              // W0 := KROOTS[slot]
    lda KROOTS + 2*slot
    sta W0
    lda KROOTS + 2*slot + 1
    sta W0+1
}
.macro push_root(slot) {            // rs_push(KROOTS[slot]); clobbers A, X
    lda KROOTS + 2*slot
    ldx KROOTS + 2*slot + 1
    jsr SYS_RS_PUSH_CONST_AX
}

.var pbase = $1000
.if (cmdLineVars.containsKey("base")) .eval pbase = cmdLineVars.get("base").asNumber()

* = pbase "Plugin"

lib_base:
    jsr SYS_LENTER                    // +0 signature (W0 := entry)

// --- entry (= base+3): park the args, dispatch on the selector -------------
entry:
    ldx #9
_e_copy:
    lda W2,x                          // $14..$1D → P_A1..P_A5
    sta P_A1,x
    dex
    bpl _e_copy
    lda B6
    bne _e_sel
    ljmp(op_refresh)                  // argc 0: the kernel's repaint call
_e_sel:
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_INT
    bne _e_type
    ldy #0
    lda (W1),y
    cmp #8
    bcs _e_type
    sta P_SEL
    lptr(optab, W2)                   // W2 = &optab (valid: no alloc before use)
    lda P_SEL
    asl
    adc P_SEL
    tay                               // Y = 3*sel
    lda B6
    cmp (W2),y                        // argc >= min?
    bcc _e_arity
    iny
    lda (W2),y
    pha
    iny
    lda (W2),y
    tax
    pla
    jmp SYS_LJMP_AX
_e_arity:
    jmp SYS_PANIC_ARITY
_e_type:
    jmp SYS_PANIC_TYPE

// per op: min argc (selector included), offset of the handler
optab:
    .byte 5
    .word loff(op_window)
    .byte 2
    .word loff(op_use)
    .byte 2
    .word loff(op_close)
    .byte 4
    .word loff(op_at)
    .byte 6
    .word loff(op_attr)
    .byte 1
    .word loff(op_cur)
    .byte 1
    .word loff(op_refresh)
    .byte 2
    .word loff(op_raise)

// --- shared returns ----------------------------------------------------------
_ret_none:
    lda SYSD_NONE
    sta W0
    lda SYSD_NONE+1
    sta W0+1
    sec
    rts

// =============================================================================
// 0: WINDOW(X, Y, W, H [, T]) → window dict
// =============================================================================
op_window:
    lcall(_read_args)                 // P_X..P_H, P_TITLE (type-checked)
    // Bounds: W,H >= 1 (>= 3 when bordered), X+W <= 40, Y+H <= 25.
    lda P_W
    beq _ow_bad
    lda P_H
    beq _ow_bad
    lda P_TITLE
    ora P_TITLE+1
    beq _ow_min_ok
    lda P_W
    cmp #3
    bcc _ow_bad
    lda P_H
    cmp #3
    bcc _ow_bad
_ow_min_ok:
    clc
    lda P_X
    adc P_W
    cmp #SCREEN_COLS+1
    bcs _ow_bad
    clc
    lda P_Y
    adc P_H
    cmp #SCREEN_ROWS+1
    bcc _ow_geom_ok
_ow_bad:
    jmp SYS_PANIC_TYPE
_ow_geom_ok:
    // Lazy start. _start builds ROOT through the same P_* block, so the
    // caller's args are re-read afterwards.
    lda WM_FLAGS
    lsr
    bcs _ow_started
    lcall(_start)
    lcall(_read_args)
_ow_started:
    // Titled windows clear their interior; borderless inherit the screen.
    // (Not while the window desktop is hidden: the screen is EDIT's.)
    ldx #0
    lda P_TITLE
    ora P_TITLE+1
    bne !+
    lda WM_FLAGS
    and #4
    bne !+
    inx
!:
    stx P_INHERIT
    lcall(_mkwin)                     // RV = win
    jsr SYS_RS_PUSH_RV                // RS: [win]
    // WINDOWS.append(win)
    push_root(KROOT_WINDOWS)          // RS: [win, WINDOWS]
    ldy #2
    lda (RSP),y
    sta W0
    iny
    lda (RSP),y
    sta W0+1
    jsr SYS_RS_PUSH_W0                // RS: [win, WINDOWS, win]
    scall(SYS_LIST_APPEND)            // consumes 2; RS: [win]
    jsr SYS_RS_PEEK_W0
    lcall(_use)                       // make it current
    lcall(_refresh)
    jsr SYS_RS_POP_RV
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    sec
    rts

// _read_args — P_X/Y/W/H from args 1-4 (ints), P_TITLE from arg 5 (STR, or
// NONE/absent → 0). Panics ERR_TYPE on a wrong type.
_read_args:
    ldx #0
    lcall(_arg_byte_x)
    sta P_X
    ldx #2
    lcall(_arg_byte_x)
    sta P_Y
    ldx #4
    lcall(_arg_byte_x)
    sta P_W
    ldx #6
    lcall(_arg_byte_x)
    sta P_H
    lda #0
    sta P_TITLE
    sta P_TITLE+1
    lda B6
    cmp #6
    bne _ra_done
    ldw(W0, P_A5)
    lda W0
    cmp SYSD_NONE
    bne !+
    lda W0+1
    cmp SYSD_NONE+1
    beq _ra_done                      // T=NONE → borderless
!:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    beq !+
    jmp SYS_PANIC_TYPE
!:
    stw(W0, P_TITLE)
_ra_done:
    rts

// _arg_byte_x — A = low byte of the int arg at P_A1+X (X = 0,2,..,8); panics
// ERR_TYPE unless it is an INT. Leaves W0 = the arg handle.
_arg_byte_x:
    lda P_A1,x
    sta W0
    lda P_A1+1,x
    sta W0+1
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_INT
    beq !+
    jmp SYS_PANIC_TYPE
!:
    ldy #0
    lda (W0),y
    rts

// _require_window — panic ERR_TYPE unless the WM is on and W0 is a dict.
_require_window:
    lda WM_FLAGS
    lsr
    bcc _rw_bad
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_DICT
    bne _rw_bad
    rts
_rw_bad:
    jmp SYS_PANIC_TYPE

// _require_listed — W0 = arg 1; must be a listed window: W0 kept, A = z.
_require_listed:
    ldw(W0, P_A1)
    lcall(_require_window)
    jsr SYS_WM_FIND_IDX_C
    bcc _rw_bad
    rts

// --- window-dict writes (the kernel only reads window dicts) ----------------
// _key_ax — A:X = the key handle for X = WMK_* (kernel table via SYSD_WM_KEYS).
_key_ax:
    lda SYSD_WM_KEYS
    sta W2
    lda SYSD_WM_KEYS+1
    sta W2+1
    txa
    tay
    lda (W2),y
    pha
    iny
    lda (W2),y
    tax
    pla
    rts

// _dset_h — W0[key X] = handle W1. W0 kept (dict_set is V4'). May GC.
_dset_h:
    jsr SYS_RS_PUSH_W0
    lcall(_key_ax)
    jsr SYS_RS_PUSH_CONST_AX
    jsr SYS_RS_PUSH_W1
    scall(SYS_DICT_SET)               // consumes 3
    rts

// _dset_int — W0[key X] = inline int A (0..255). W0 kept. May GC.
_dset_int:
    sta P_DV
    stx P_DK
    jsr SYS_RS_PUSH_W0                // roots the dict across the alloc
    lda P_DV
    sta W2
    lda #0
    sta W2+1
    sta W3
    sta W3+1
    scall(SYS_ALLOC_INLINE_INT)       // RV = int handle
    jsr SYS_RS_POP_W0
    jsr SYS_RS_PUSH_W0
    ldx P_DK
    lcall(_key_ax)
    jsr SYS_RS_PUSH_CONST_AX
    jsr SYS_RS_PUSH_RV
    scall(SYS_DICT_SET)
    rts

// =============================================================================
// _start — first WINDOW(): MAP, WINDOWS, ROOT (inherits screen + live
// cursor), SYS_WM_ON, USE(ROOT). Clobbers the P_* block.
// =============================================================================
_start:
    lda SCREEN_ROW
    sta P_BOOT_R
    lda SCREEN_COL
    sta P_BOOT_C
    // MAP: 1000-byte STR, zero-filled (index 0 = ROOT owns everything).
    lda #<1000
    sta ALLOC_SIZE
    lda #>1000
    sta ALLOC_SIZE+1
    scall(SYS_STR_ALLOC)
    stw(RV, KROOTS + 2*KROOT_MAP)
    lcall(_map_zero)
    // WINDOWS = []
    lda #0
    scall(SYS_LIST_ALLOC)
    stw(RV, KROOTS + 2*KROOT_WINDOWS)
    // ROOT = fullscreen, borderless, inherits the screen.
    lda #0
    sta P_X
    sta P_Y
    sta P_TITLE
    sta P_TITLE+1
    lda #SCREEN_COLS
    sta P_W
    lda #SCREEN_ROWS
    sta P_H
    lda #1
    sta P_INHERIT
    lcall(_mkwin)                     // RV = root
    stw(RV, KROOTS + 2*KROOT_ROOT)
    root_w0(KROOT_ROOT)
    // Seed ROOT's cursor with the captured live position (W0 kept by _dset).
    lda P_BOOT_R
    ldx #WMK_R
    lcall(_dset_int)
    lda P_BOOT_C
    ldx #WMK_C
    lcall(_dset_int)
    // WINDOWS.append(ROOT)
    push_root(KROOT_WINDOWS)
    push_root(KROOT_ROOT)
    scall(SYS_LIST_APPEND)
    // Kernel: WM_FLAGS on, global ROOT bound, other tasks → ROOT.
    scall(SYS_WM_ON)
    root_w0(KROOT_ROOT)
    ljmp(_use)                        // make ROOT current (rts from there)

// =============================================================================
// _mkwin — build a window dict from P_X/Y/W/H, P_TITLE (0 = borderless;
// rooted by its arg slot), P_INHERIT. Out: RV = window dict. May GC.
// =============================================================================
_mkwin:
    scall(SYS_DICT_ALLOC)
    jsr SYS_RS_PUSH_RV                // RS: [win]
    jsr SYS_RS_PEEK_W0                // _dset keeps W0, so peek once
    lda P_X
    ldx #WMK_X
    lcall(_dset_int)
    lda P_Y
    ldx #WMK_Y
    lcall(_dset_int)
    lda P_W
    ldx #WMK_W
    lcall(_dset_int)
    lda P_H
    ldx #WMK_H
    lcall(_dset_int)
    lda #0
    ldx #WMK_R
    lcall(_dset_int)
    lda #0
    ldx #WMK_C
    lcall(_dset_int)
    jsr SYS_TASK_CUR                  // owner: the kernel closes a dying
    ldx #WMK_O                        // task's windows (wm_task_release)
    lcall(_dset_int)
    // Title (bordered) before BUF so the interior math sees it.
    lda P_TITLE
    ora P_TITLE+1
    beq _mk_no_title
    ldw(W1, P_TITLE)
    ldx #WMK_T
    lcall(_dset_h)
_mk_no_title:
    jsr SYS_WM_INTERIOR               // WMS_I*
    // BUF = STR of iw*ih cells.
    lda #0
    sta ALLOC_SIZE
    sta ALLOC_SIZE+1
    ldx WMS_IH
_mk_size:
    clc
    lda ALLOC_SIZE
    adc WMS_IW
    sta ALLOC_SIZE
    bcc !+
    inc ALLOC_SIZE+1
!:
    dex
    bne _mk_size
    scall(SYS_STR_ALLOC)              // RV = buf (win rooted on RS)
    jsr SYS_RS_PUSH_RV                // RS: [win, buf]
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    jsr SYS_DEREF_W0_TO_W2            // W2 = buf payload
    ldx #0                            // X = interior row
_mk_row:
    cpx WMS_IH
    bcs _mk_filled
    lda P_INHERIT
    beq _mk_blank
    // W3 = screen row (iy+row) + ix
    txa
    pha
    clc
    adc WMS_IY
    jsr SYS_WM_ROW40                  // WM_SCR_PTR = $0400 + row*40
    clc
    lda WM_SCR_PTR
    adc WMS_IX
    sta W3
    lda WM_SCR_PTR+1
    adc #0
    sta W3+1
    pla
    tax
    ldy #0
_mk_copy:
    cpy WMS_IW
    bcs _mk_row_done
    lda (W3),y
    sta (W2),y
    iny
    bra(_mk_copy)
_mk_blank:
    lda #$20
    ldy #0
_mk_blank_cell:
    cpy WMS_IW
    bcs _mk_row_done
    sta (W2),y
    iny
    bra(_mk_blank_cell)
_mk_row_done:
    clc
    lda W2
    adc WMS_IW
    sta W2
    bcc !+
    inc W2+1
!:
    inx
    bra(_mk_row)
_mk_filled:
    // win["BUF"] = buf   (RS: [win, buf])
    ldy #2
    lda (RSP),y
    sta W0
    iny
    lda (RSP),y
    sta W0+1
    ldy #0
    lda (RSP),y
    sta W1
    iny
    lda (RSP),y
    sta W1+1
    ldx #WMK_BUF
    lcall(_dset_h)
    jsr SYS_RS_POP_RV                 // drop buf
    jmp SYS_RS_POP_RV                 // RV = win

// =============================================================================
// _use — make the listed window in W0 the current output target: write the
// cursor back into the outgoing window, switch, load the new cursor.
// =============================================================================
_use:
    jsr SYS_RS_PUSH_W0                // RS: [new]
    lda WMS_CUR
    ora WMS_CUR+1
    beq _us_no_wb
    ldw(W0, WMS_CUR)
    lda SCREEN_ROW
    ldx #WMK_R
    lcall(_dset_int)
    lda SCREEN_COL
    ldx #WMK_C
    lcall(_dset_int)
_us_no_wb:
    jsr SYS_RS_POP_W0                 // W0 = new
    stw(W0, WMS_CUR)
    jsr SYS_WM_REACTIVATE             // target cache + CURBUF slot
    ldw(W0, WMS_CUR)                  // (ROOT if `new` was not listed)
    ldx #WMK_R
    jsr SYS_WM_DGET_BYTE_X
    sta SCREEN_ROW
    ldx #WMK_C
    jsr SYS_WM_DGET_BYTE_X
    sta SCREEN_COL
    rts

// =============================================================================
// 1: USE(P) → NONE
// =============================================================================
op_use:
    lcall(_require_listed)
    lcall(_use)
    ljmp(_ret_none)

// =============================================================================
// 2: CLOSE(P) → NONE
// =============================================================================
op_close:
    lcall(_require_listed)
    sta P_Z                           // z-index
    // ROOT is immortal.
    lda W0
    cmp KROOTS + 2*KROOT_ROOT
    bne !+
    lda W0+1
    cmp KROOTS + 2*KROOT_ROOT + 1
    bne !+
    jmp SYS_PANIC_TYPE
!:
    // Was it current? Then fall back to ROOT first.
    lda W0
    cmp WMS_CUR
    bne _cl_not_cur
    lda W0+1
    cmp WMS_CUR+1
    bne _cl_not_cur
    root_w0(KROOT_ROOT)
    lcall(_use)
_cl_not_cur:
    // WINDOWS.del(z)
    push_root(KROOT_WINDOWS)
    lda P_Z
    ldx #0
    jsr SYS_FS_PUSH_AX
    jsr SYS_LIST_DEL
    jsr SYS_WM_REACTIVATE             // the current window's z may have shifted
    lcall(_refresh)
    ljmp(_ret_none)

// =============================================================================
// 3: AT(P, X, Y) → NONE — set P's cursor (and the live one if P is current)
// =============================================================================
op_at:
    ldw(W0, P_A1)
    lcall(_require_window)
    ldx #2
    lcall(_arg_byte_x)
    sta P_X
    ldx #4
    lcall(_arg_byte_x)
    sta P_Y
    ldw(W0, P_A1)
    lda P_X
    ldx #WMK_C
    lcall(_dset_int)
    lda P_Y
    ldx #WMK_R
    lcall(_dset_int)
    lda W0
    cmp WMS_CUR
    bne _at_done
    lda W0+1
    cmp WMS_CUR+1
    bne _at_done
    lda P_X
    sta SCREEN_COL
    lda P_Y
    sta SCREEN_ROW
_at_done:
    ljmp(_ret_none)

// =============================================================================
// 4: ATTR(P, X, Y, W, F) → NONE — W cells of P's interior row Y from column
// X: F = 1 reverse on (bit 7 set), F = 2 reverse off. Buffer cells change and
// are mirrored to the screen where P owns the cell. No allocation.
// =============================================================================
op_attr:
    ldx #2
    lcall(_arg_byte_x)
    sta P_X                           // col
    ldx #4
    lcall(_arg_byte_x)
    sta P_Y                           // row
    ldx #6
    lcall(_arg_byte_x)
    sta P_W                           // width
    ldx #8
    lcall(_arg_byte_x)
    sta P_F
    lcall(_require_listed)            // W0 = P, A = z
    sta P_Z
    jsr SYS_WM_INTERIOR               // WMS_I* for P
    // bounds: row < ih, 1 <= width <= iw, col < iw, col+width <= iw.
    lda P_W
    beq _atr_bad
    lda P_Y
    cmp WMS_IH
    bcs _atr_bad
    lda P_X
    cmp WMS_IW
    bcs _atr_bad
    clc
    lda P_X
    adc P_W                           // <= 39+40, no 8-bit wrap
    cmp WMS_IW
    bcc _atr_ok
    beq _atr_ok
_atr_bad:
    jmp SYS_PANIC_TYPE
_atr_ok:
    // W3 = BUF payload + row*iw
    ldx #WMK_BUF
    jsr SYS_WM_DGET_X
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    jsr SYS_DEREF_W0_TO_W2
    lda W2
    sta W3
    lda W2+1
    sta W3+1
    ldx P_Y
    beq _atr_rowed
_atr_rowmul:
    clc
    lda W3
    adc WMS_IW
    sta W3
    bcc !+
    inc W3+1
!:
    dex
    bne _atr_rowmul
_atr_rowed:
    lda WM_FLAGS
    and #4                            // window desktop hidden: buffer only
    beq !+
    lda #$FF
    sta P_Z                           // (no cell has that owner)
!:
    lda WMS_IY
    clc
    adc P_Y
    jsr SYS_WM_ROW40                  // screen/map row ptrs for iy+row
    ldx #0
_atr_loop:
    cpx P_W
    bcs _atr_done
    txa
    clc
    adc P_X
    tay                               // Y = interior column
    lda (W3),y
    ldx P_F
    cpx #2
    beq _atr_off
    ora #$80
    bne _atr_store                    // (always: bit 7 set)
_atr_off:
    and #$7F
_atr_store:
    sta (W3),y
    sta P_B0                          // cell value for the mirror
    tya
    sec
    sbc P_X
    tax                               // X = k again
    tya
    clc
    adc WMS_IX
    tay                               // absolute column
    lda (WM_MAP_PTR),y
    cmp P_Z
    bne _atr_next
    lda P_B0
    sta (WM_SCR_PTR),y
_atr_next:
    inx
    bra(_atr_loop)
_atr_done:
    ljmp(_ret_none)

// =============================================================================
// 5: CUR() → current window (NONE while the WM is off)
// =============================================================================
op_cur:
    lda WMS_CUR
    ora WMS_CUR+1
    beq _cu_none
    ldw(W0, WMS_CUR)
    sec
    rts
_cu_none:
    ljmp(_ret_none)

// =============================================================================
// 6: REFRESH() → NONE — rebuild MAP, repaint, recolour; clears the kernel's
// repaint request. No-op (flag cleared) while the WM is off.
// =============================================================================
op_refresh:
    lda WM_FLAGS
    lsr
    bcc _rf_off
    and #2                            // window desktop hidden: _refresh just
    bne _rf_paint                     // leaves the request (its value too)
    lda WM_PENDING_ADDR
    cmp #2                            // the focus changed: raise its window
    bne _rf_paint
    jsr SYS_WM_FOCUS_CUR              // W0 = the focused task's window, 0 = none
    lda W0
    ora W0+1
    beq _rf_paint
    jsr SYS_WM_FIND_IDX_C             // A = its z
    bcc _rf_paint                     // (not listed: fullscreen or gone)
    sta P_Z
    lcall(_raise_w0)
_rf_paint:
    lcall(_refresh)
    ljmp(_ret_none)
_rf_off:
    lda #0
    sta WM_PENDING_ADDR
    ljmp(_ret_none)

// =============================================================================
// 7: TOP(P) → NONE — P on top of the z-order, repaint. ("RAISE" is a
// language keyword, hence the wrapper's name.)
// =============================================================================
op_raise:
    lcall(_require_listed)            // W0 = P, A = z
    sta P_Z                           // (lcall clobbers A)
    lcall(_raise_w0)
    lcall(_refresh)
    ljmp(_ret_none)

// _raise_w0 — move the listed window W0 (P_Z = its z-index) to the end of
// WINDOWS, unless it is there already, and reattach the running task's
// target cache (its window's z may have shifted). ROOT (z = 0) stays where
// the MAP rebuild expects it: a no-op. W0 kept. May GC (append).
_raise_w0:
    lda P_Z
    beq _rz_done                      // ROOT
    push_root(KROOT_WINDOWS)
    jsr SYS_LIST_LEN                  // A = count (consumes)
    sec
    sbc #1
    cmp P_Z
    beq _rz_done                      // topmost already
    push_root(KROOT_WINDOWS)
    lda P_Z
    ldx #0
    jsr SYS_FS_PUSH_AX
    jsr SYS_LIST_DEL                  // no allocation: W0 stays valid
    push_root(KROOT_WINDOWS)
    jsr SYS_RS_PUSH_W0                // (and rooted here across the append)
    scall(SYS_LIST_APPEND)
    jsr SYS_WM_REACTIVATE
_rz_done:
    rts

// _refresh — Phase A: MAP ← z-order (ROOT = 0 everywhere, then rect-fill
// windows 1..n-1 with their index). Phase B: blit every window bottom-up
// (owned cells only). Phase C: colour pass. Clears WM_PENDING_ADDR. While
// the window desktop is hidden (WM_FLAGS bit 2) it only leaves the request
// (a standing one as it is: 2 keeps its focus raise for the return).
_refresh:
    lda WM_FLAGS
    and #4                            // window desktop hidden (EDIT shows)?
    beq !+
    lda WM_PENDING_ADDR
    bne _rf_hidden                    // a request stands already
    lda #1                            // then later: its return repaints
    sta WM_PENDING_ADDR
_rf_hidden:
    rts
!:
    lcall(_map_zero)
    lda #1
    sta P_Z
_rfa_loop:
    lcall(_win_z)                     // W0 = WINDOWS[P_Z], C=0 past the end
    bcc _rfa_done
    ldx #WMK_X
    jsr SYS_WM_DGET_BYTE_X
    sta P_X
    ldx #WMK_Y
    jsr SYS_WM_DGET_BYTE_X
    sta P_Y
    ldx #WMK_W
    jsr SYS_WM_DGET_BYTE_X
    sta P_W
    ldx #WMK_H
    jsr SYS_WM_DGET_BYTE_X
    tax                               // X = rows left
_rfa_row:
    beq _rfa_rect_done
    txa
    pha
    lda P_Y
    jsr SYS_WM_ROW40
    // fill [x .. x+w) with the index; store first, then test the left edge
    // (avoids the unsigned-underflow trap at x = 0).
    lda P_X
    clc
    adc P_W
    tay                               // Y = x+w (exclusive end, <= 40)
_rfa_cell:
    dey
    lda P_Z
    sta (WM_MAP_PTR),y
    cpy P_X
    bne _rfa_cell
    inc P_Y
    pla
    tax
    dex
    bra(_rfa_row)
_rfa_rect_done:
    inc P_Z
    bra(_rfa_loop)
_rfa_done:
    lda #0
    sta P_Z
_rfb_loop:
    lcall(_win_z)
    bcc _rfb_done
    lda P_Z
    lcall(_blit_one)
    inc P_Z
    bra(_rfb_loop)
_rfb_done:
    lcall(_color_pass)
    lda #0
    sta WM_PENDING_ADDR
    rts

// _win_z — W0 = WINDOWS[P_Z], C=1; C=0 if P_Z >= len(WINDOWS).
_win_z:
    push_root(KROOT_WINDOWS)
    jsr SYS_LIST_LEN                  // A = count (consumes)
    cmp P_Z
    beq _wz_none
    bcc _wz_none
    push_root(KROOT_WINDOWS)
    lda P_Z
    ldx #0
    jsr SYS_FS_PUSH_AX
    jsr SYS_LIST_GET                  // RV = element
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    sec
    rts
_wz_none:
    clc
    rts

// _map_zero — zero the 1000-byte MAP payload (4 x 250).
_map_zero:
    root_w0(KROOT_MAP)
    jsr SYS_DEREF_W0_TO_W2
    ldx #4
    lda #0
_mz_page:
    ldy #0
_mz_cell:
    sta (W2),y
    iny
    cpy #250
    bne _mz_cell
    pha
    clc
    lda W2
    adc #250
    sta W2
    bcc !+
    inc W2+1
!:
    pla
    dex
    bne _mz_page
    rts

// _blit_one — repaint the window in W0 (z-index in A): border (if any), then
// the owned interior cells via the kernel.
_blit_one:
    sta P_BZ
    jsr SYS_WM_INTERIOR               // WMS_I*; C = bordered
    bcc _bo_interior
    lcall(_border)                    // W0 kept
_bo_interior:
    lda P_BZ
    jmp SYS_WM_BLIT_INTERIOR          // (rts from there)

// _border — frame + title of the bordered window in W0 into the screen
// (owned cells only). WMS_I* hold the INTERIOR rect; the frame is one cell
// outside it. Screen codes: corners $70/$6E/$6D/$7D, horiz $40, vert $5D.
//   in: W0 = window dict (bordered), P_BZ = z-index. W0 kept.
_border:
    // top row (iy-1): corner, horizontal run, corner — title overlaid
    ldx WMS_IY
    dex
    txa
    jsr SYS_WM_ROW40
    lda #$70
    lcall(_cell_left)
    lda #$6E
    lcall(_cell_right)
    lcall(_hrun)
    // title text over the top-left run
    ldx #WMK_T
    jsr SYS_WM_DGET_X                 // RV = title STR
    lda RV
    sta W1
    lda RV+1
    sta W1+1
    ldy #H_PTR
    lda (W1),y
    sta W2
    iny
    lda (W1),y
    sta W2+1
    ldy #0
    lda (W2),y                        // O_LEN low
    cmp WMS_IW
    bcc !+
    lda WMS_IW                        // cap to the interior width
!:
    sta P_B0                          // title length
    clc
    lda W2
    adc #O_HEADER
    sta W2
    bcc !+
    inc W2+1
!:
    ldy #0
_bd_title:
    cpy P_B0
    bcs _bd_title_done
    sty P_B2                          // title index (the conversion clobbers Y)
    lda (W2),y
    jsr SYS_PETSCII_TO_SCREEN
    sta P_B1
    lda P_B2
    clc
    adc WMS_IX
    tay
    lda (WM_MAP_PTR),y
    cmp P_BZ
    bne !+
    lda P_B1
    sta (WM_SCR_PTR),y
!:
    ldy P_B2
    iny
    bra(_bd_title)
_bd_title_done:
    // bottom row (iy+ih)
    lda WMS_IY
    clc
    adc WMS_IH
    jsr SYS_WM_ROW40
    lda #$6D
    lcall(_cell_left)
    lda #$7D
    lcall(_cell_right)
    lcall(_hrun)
    // side columns: rows iy .. iy+ih-1 at ix-1 and ix+iw
    ldx #0
_bd_side:
    cpx WMS_IH
    bcs _bd_done
    txa
    pha
    clc
    adc WMS_IY
    jsr SYS_WM_ROW40
    lda #$5D
    lcall(_cell_left)
    lda #$5D
    lcall(_cell_right)
    pla
    tax
    inx
    bra(_bd_side)
_bd_done:
    rts

// _cell_left / _cell_right — put screen code A at column ix-1 / ix+iw of the
// row in WM_SCR_PTR if the window (P_BZ) owns it.
_cell_left:
    ldy WMS_IX
    dey
    bpl _cell_put                     // (always: ix >= 1 for a bordered window)
_cell_right:
    pha
    lda WMS_IX
    clc
    adc WMS_IW
    tay
    pla
_cell_put:
    sta P_B1
    lda (WM_MAP_PTR),y
    cmp P_BZ
    bne !+
    lda P_B1
    sta (WM_SCR_PTR),y
!:
    rts

// _hrun — horizontal run ($40) over columns ix .. ix+iw-1 of the current row.
_hrun:
    ldy WMS_IX
_hr_loop:
    tya
    sec
    sbc WMS_IX
    cmp WMS_IW
    bcs _hr_done
    lda (WM_MAP_PTR),y
    cmp P_BZ
    bne !+
    lda #$40
    sta (WM_SCR_PTR),y
!:
    iny
    bra(_hr_loop)
_hr_done:
    rts

// _color_pass — paint colour RAM ($D800) from the MAP: cells owned by the
// FOCUSED task's window get white ($01), the rest COLOR_FG. Runs with I/O
// banked in ($01 = $35). Clobbers W0, W2, W3, P_F, P_CNT.
_color_pass:
    jsr SYS_WM_FOCUS_CUR              // W0 = focused task's window (0 = none)
    lda W0
    ora W0+1
    beq _cp_root
    jsr SYS_WM_FIND_IDX_C             // A = its z-index
    bcs _cp_have
_cp_root:
    lda #0
_cp_have:
    sta P_F
    root_w0(KROOT_MAP)
    jsr SYS_DEREF_W0_TO_W2            // W2 = MAP payload
    lda #<COLOR_BASE
    sta W3
    lda #>COLOR_BASE
    sta W3+1
    lda #<1000
    sta P_CNT
    lda #>1000
    sta P_CNT+1
    inc $01                           // $34 → $35: colour RAM visible
    ldy #0
_cp_loop:
    lda P_CNT
    ora P_CNT+1
    beq _cp_done
    lda (W2),y                        // owner index
    cmp P_F
    beq _cp_white
    lda #COLOR_FG
    .byte $2C                         // BIT abs — skips the lda #imm below
_cp_white:
    lda #$01
    sta (W3),y
    inc W2
    bne !+
    inc W2+1
!:
    inc W3
    bne !+
    inc W3+1
!:
    lda P_CNT
    bne !+
    dec P_CNT+1
!:
    dec P_CNT
    bra(_cp_loop)
_cp_done:
    dec $01                           // back to $34
    rts
