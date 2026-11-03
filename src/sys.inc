// -----------------------------------------------------------------------------
// sys.inc — the plugin ABI: fixed addresses of the system jump table.
//
// This file is the ONLY contract between the kernel and disk-loaded
// TYPE_CODE plugins. The table lives at $0810-$08DF, between the BASIC
// stub and the kernel code (see systab.asm). Entries are APPEND-ONLY:
// never renumber or remove a slot — plugins on user disks were assembled
// against these addresses.
//
// Data directory ($0810-$081F): 16-bit addresses of static handles.
// Plugins read them indirectly, e.g.:
//     lda SYSD_NONE     // lo byte of NONE's handle address
//     ldx SYSD_NONE+1
//
// Jump slots ($0820-$08DF): 3-byte `jmp` thunks to kernel routines.
// Register/ZP contracts are identical to the target routines' own
// contracts (see their home files).
//
// GATE-marked slots may allocate (and so run the GC, which may move the
// calling plugin's own payload). Plugins must reach them through
// `scall(SYS_X)` (pic.inc → SYS_GATE), never a bare `jsr`: the gate keeps
// only a payload-relative offset on the HW stack, so the return lands in the
// moved code. tools/build_plugin.py rejects a bare `jsr` to a GATE slot. A
// slot that starts allocating must be marked GATE — it is part of the ABI.
// -----------------------------------------------------------------------------
#importonce

// --- data directory ----------------------------------------------------------
.const SYSD_BASE  = $0810
.const SYSD_NONE  = SYSD_BASE + 0    // .word NONE   (statics.asm)
.const SYSD_TRUE  = SYSD_BASE + 2    // .word TRUE
.const SYSD_FALSE = SYSD_BASE + 4    // .word FALSE
.const SYSD_INT0  = SYSD_BASE + 6    // .word INT_0
.const SYSD_INT1  = SYSD_BASE + 8    // .word INT_1
.const SYSD_WM_KEYS = SYSD_BASE + 10 // .word wm_key_tab (wmcore.asm): the
                                     //   window-dict key handles, 2 bytes each,
                                     //   indexed by WMK_* — for dict_set calls
                                     // $081C-$081F reserved (zero)

// --- window manager: fixed RAM shared with the WM plugin ---------------------
// (plugins/wmcore.asm; kernel side in src/wmcore.asm — PLANS/multitasking.md
// ch. 8). $02A7-$02FF is RAM no C64 ROM uses; it survives $01 banking.
//
// Repaint request flag: the kernel sets it when the desktop needs a repaint
// (1: task exit, panic; 2: the keyboard focus changed — CTRL+C=, EDIT left,
// a desktop switch — and the plugin raises the focused task's window before
// painting); the WM plugin's REFRESH clears it. The kernel runs that REFRESH
// itself from the keyboard wait and at statement boundaries (wm_idle_paint,
// through KROOT_PAINTER); Admiral code may read it with PEEK(679).
.const WM_PENDING_ADDR = $02A7

// Scratch block. WM ops never yield (statement-level preemption, no blocking
// call inside an op), so one block serves every task — the same contract the
// kernel's own WM statics had. Plugins may use WMS_PLUGIN.. freely and must
// treat WMS_T0..T3 as clobbered by every SYS_WM_* call.
.const WM_SCRATCH  = $02A8
.const WMS_IX      = WM_SCRATCH + 0  // SYS_WM_INTERIOR output: interior x
.const WMS_IY      = WM_SCRATCH + 1  //   interior y
.const WMS_IW      = WM_SCRATCH + 2  //   interior width
.const WMS_IH      = WM_SCRATCH + 3  //   interior height
.const WMS_CUR     = WM_SCRATCH + 4  // word: the running task's current
                                     //   window handle (0 = fullscreen)
.const WMS_T0      = WM_SCRATCH + 6  // kernel scratch (blit, find_idx)
.const WMS_T1      = WM_SCRATCH + 7
.const WMS_T2      = WM_SCRATCH + 8
.const WMS_T3      = WM_SCRATCH + 9
.const WMS_PLUGIN  = WM_SCRATCH + 10 // 30 bytes for the plugin, to $02CF
.const WM_SCRATCH_END = $02D0

// Window-dict keys for SYS_WM_DGET_X / SYS_WM_DSET_*: X = one of these.
.const WMK_X   = 0
.const WMK_Y   = 2
.const WMK_W   = 4
.const WMK_H   = 6
.const WMK_T   = 8
.const WMK_R   = 10
.const WMK_C   = 12
.const WMK_BUF = 14
.const WMK_O   = 16                  // owner: the task index that opened it
                                     // (wm_task_release closes a dying task's)

// Kernel root slots: 8 handle words at KROOTS (fixed RAM, zeroed at boot)
// that the GC marks on behalf of plugins — write the handle, 0 clears. Slots
// 0-5 are read by the kernel (0-4 window manager, 5 = SYS); 6-7 are free
// for plugins. Plugins address them as KROOTS + 2*KROOT_*.
.const KROOTS        = $02D0
.const KROOT_MAP     = 0             // TYPE_STR, 1000 B: per-cell owner z-index
.const KROOT_CURBUF  = 1             // the running task's window BUF (set by
                                     //   SYS_WM_REACTIVATE; GC re-deref)
.const KROOT_WINDOWS = 2             // TYPE_LIST, z-order (last = topmost)
.const KROOT_ROOT    = 3             // TYPE_DICT, the fullscreen ROOT window
.const KROOT_PAINTER = 4             // TYPE_CODE, the WM core that started the
                                     //   desktop (set by SYS_WM_ON from LH); the
                                     //   kernel calls it with argc 0 to repaint
.const KROOT_SYS     = 5             // TYPE_DICT, the system dict SYS (task_init):
                                     //   the implicit last scope of every name
                                     //   lookup; IMPORT stores libraries here
.const KROOT_COUNT   = 8
.const KROOTS_END    = KROOTS + 2*KROOT_COUNT   // = $02E0

// --- jump slots --------------------------------------------------------------
.const SYS_TAB                  = $0820
                                                  // slot 0 retired (was SYS_RELOC,
                                                  // v2 call-time relocation) → sys_unimpl
.const SYS_PREAMBLE             = SYS_TAB + 3*1   // preamble.asm: preamble
.const SYS_PREAMBLE_CALL        = SYS_TAB + 3*2   // preamble.asm: _preamble_call
.const SYS_POSTAMBLE            = SYS_TAB + 3*3
.const SYS_POSTAMBLE_PEEK_RV    = SYS_TAB + 3*4
.const SYS_POSTAMBLE_ARG0_RV    = SYS_TAB + 3*5
.const SYS_POSTAMBLE_RET_NONE   = SYS_TAB + 3*6
.const SYS_ARG_GET_W0           = SYS_TAB + 3*7   // stacks.asm arg helpers
.const SYS_ARG_GET_W1           = SYS_TAB + 3*8
.const SYS_ARG_GET_RV           = SYS_TAB + 3*9
.const SYS_ARG0_W0_DEREF        = SYS_TAB + 3*10
.const SYS_ARG0_W0_PUSH         = SYS_TAB + 3*11
.const SYS_DEREF_W0_TO_W2       = SYS_TAB + 3*12  // handle.asm
.const SYS_STR_ALLOC            = SYS_TAB + 3*13  // GATE: str.asm
.const SYS_RS_PUSH_RV           = SYS_TAB + 3*14  // stacks.asm
.const SYS_RS_PUSH_W0           = SYS_TAB + 3*15
.const SYS_RS_PUSH_W1           = SYS_TAB + 3*16
.const SYS_RS_POP_RV            = SYS_TAB + 3*17
.const SYS_RS_POP_W0            = SYS_TAB + 3*18
.const SYS_RS_PEEK_W0           = SYS_TAB + 3*19
.const SYS_VAL_CMP              = SYS_TAB + 3*20  // val.asm
.const SYS_VAL_TRUTHY           = SYS_TAB + 3*21
.const SYS_ARRAY_REPEAT         = SYS_TAB + 3*22  // GATE: array.asm
.const SYS_SCREEN_CLEAR         = SYS_TAB + 3*23  // screen.asm
.const SYS_SCREEN_SHOW_CURSOR   = SYS_TAB + 3*24
.const SYS_SCREEN_HIDE_CURSOR   = SYS_TAB + 3*25
.const SYS_SCR_ROW_W2_A         = SYS_TAB + 3*26  // scr_row_offset_to_w2_a
.const SYS_PETSCII_TO_SCREEN    = SYS_TAB + 3*27
.const SYS_PANIC_TYPE           = SYS_TAB + 3*28  // admiral.asm
.const SYS_PANIC_ARITY          = SYS_TAB + 3*29
.const SYS_POSTAMBLE_POP_RV     = SYS_TAB + 3*30
.const SYS_RS_PUSH_CONST_AX     = SYS_TAB + 3*31  // A/X = lo/hi of handle addr
.const SYS_SCREEN_LOCK          = SYS_TAB + 3*32  // GATE: wmcore.asm: open + show the task's fullscreen desktop
.const SYS_SCREEN_UNLOCK        = SYS_TAB + 3*33  // GATE: ... drop it (window desktop back + repaint)
// PIC plugin runtime (plugin_rt.asm, see PLANS/pic-libraries.md).
// "base" below = (LH)->H_PTR + O_HEADER, re-derived on every use.
.const SYS_LENTER               = SYS_TAB + 3*34  // payload+0 signature; W0 := entry
.const SYS_LCALL                = SYS_TAB + 3*35  // jsr SYS_LCALL ; .word off → call base+off
.const SYS_LJMP                 = SYS_TAB + 3*36  // jsr SYS_LJMP  ; .word off → jump base+off
.const SYS_LJMP_AX              = SYS_TAB + 3*37  // jmp SYS_LJMP_AX, A/X = off → jump base+off
.const SYS_GATE                 = SYS_TAB + 3*38  // jsr SYS_GATE ; .word SYS_X → call a GATE slot
.const SYS_HEAP_REALLOC         = SYS_TAB + 3*39  // GATE: alloc.asm: grow RS-top object to ALLOC_SIZE
                                                  // bytes; A = 1 grown / 0 no room (no panic)
// Window-manager core (wmcore.asm) + heap/collection services. Contracts are
// the target routines' own (wmcore.asm, dict.asm, array.asm, list.asm,
// alloc.asm, stacks.asm).
.const SYS_WM_ON                = SYS_TAB + 3*40  // GATE: KROOTS 0,2,3 set → WM_FLAGS bit 0,
                                                  // global ROOT bound, other tasks' window := ROOT
.const SYS_WM_REACTIVATE        = SYS_TAB + 3*41  // (WMS_CUR) → output-target cache + slot 1; keeps W0-W3
.const SYS_DICT_GET             = SYS_TAB + 3*42  // RS [dict, key] → RV (NONE if absent)
.const SYS_DICT_SET             = SYS_TAB + 3*43  // GATE: RS [dict, key, value]
.const SYS_DICT_ALLOC           = SYS_TAB + 3*44  // GATE: → RV = empty dict
.const SYS_LIST_ALLOC           = SYS_TAB + 3*45  // GATE: A = N → RV = list of N nulls
.const SYS_LIST_APPEND          = SYS_TAB + 3*46  // GATE: RS [list, child]
.const SYS_LIST_GET             = SYS_TAB + 3*47  // RS [list], FS [index word] → RV
.const SYS_LIST_DEL             = SYS_TAB + 3*48  // RS [list], FS [index word]
.const SYS_LIST_LEN             = SYS_TAB + 3*49  // RS [list] → A
.const SYS_ALLOC                = SYS_TAB + 3*50  // GATE: ALLOC_SIZE/ALLOC_TYPE → RV
.const SYS_ALLOC_INLINE_INT     = SYS_TAB + 3*51  // GATE: W2:W3 (32-bit) → RV
.const SYS_WM_DGET_X            = SYS_TAB + 3*52  // W0 = dict, X = WMK_* → RV; W0 kept
.const SYS_WM_DGET_BYTE_X       = SYS_TAB + 3*53  // W0 = dict, X = WMK_* → A = int lo; W0 kept
.const SYS_WM_INTERIOR          = SYS_TAB + 3*54  // W0 = window → WMS_IX..IH, C = bordered
.const SYS_WM_ROW40             = SYS_TAB + 3*55  // A = screen row → WM_SCR_PTR/WM_MAP_PTR
.const SYS_WM_FIND_IDX_C        = SYS_TAB + 3*56  // W0 = window → C=1, A = z-index; C=0 absent
.const SYS_WM_BLIT_INTERIOR     = SYS_TAB + 3*57  // W0 = window, A = z: buffer → owned cells
.const SYS_WM_FOCUS_CUR         = SYS_TAB + 3*58  // W0 = focused task's current window (0 = none)
.const SYS_FS_PUSH_AX           = SYS_TAB + 3*59  // push word A (lo) X (hi) on FS
.const SYS_KBD_GETCHAR          = SYS_TAB + 3*60  // GATE: → A = key (yields: others run/GC);
                                                  //  0 = "your fullscreen desktop is back"
.const SYS_TASK_CUR             = SYS_TAB + 3*61  // → A = the running task's index (leaf)
                                                  // slots 62-63 reserved
.const SYS_TAB_END              = SYS_TAB + 3*64  // = $08E0 (kernel code start)
