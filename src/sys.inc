// -----------------------------------------------------------------------------
// sys.inc — the plugin ABI: fixed addresses of the system jump table.
//
// This file is the ONLY contract between the kernel and disk-loaded
// TYPE_CODE plugins. The table lives at $0810-$08BB, between the BASIC
// stub and the kernel code (see systab.asm). Entries are APPEND-ONLY:
// never renumber or remove a slot — plugins on user disks were assembled
// against these addresses. (Renumbered once, when the window manager was
// removed: every plugin on the disk is rebuilt by `make`.)
//
// Data directory ($0810-$081F): 16-bit addresses of static handles.
// Plugins read them indirectly, e.g.:
//     lda SYSD_NONE     // lo byte of NONE's handle address
//     ldx SYSD_NONE+1
//
// Jump slots ($0820-$08BB): 3-byte `jmp` thunks to kernel routines.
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
.const SYSD_INT0  = SYSD_BASE + 6    // the value word of 0
.const SYSD_INT1  = SYSD_BASE + 8    // the value word of 1
                                     // $081A-$081F reserved (zero)

// Kernel root slots: 4 handle words at KROOTS (fixed RAM, zeroed at boot)
// that the GC marks on behalf of plugins — write the handle, 0 clears. Slot
// 0 is the kernel's (SYS); 1-3 are free for plugins. Plugins address them
// as KROOTS + 2*KROOT_*.
.const KROOTS        = $02D0
.const KROOT_SYS     = 0             // TYPE_DICT, the system dict SYS (scope.asm):
                                     //   the implicit last scope of every name
                                     //   lookup; IMPORT stores libraries here
.const KROOT_COUNT   = 4
.const KROOTS_END    = KROOTS + 2*KROOT_COUNT   // = $02D8

// The view: what the VIC shows. Either a text console (console.asm) or the
// bitmap — one bitmap, shared by both tasks, there in the graphics
// configuration only (BITMAP(TRUE)). The kernel owns the VIC: a plugin
// never writes a VIC register, the CIA2 bank bits or colour RAM. It
// describes the bitmap view in GFX_MODE / GFX_BG / GFX_INK3, asks for a view
// in GFX_VIS, and the kernel applies both at the next yield point
// (con_service → view_apply, screen.asm). Fixed RAM in the datasette buffer,
// after the task tables (task.asm).
//   GFX_VIS    the view wanted: 0 = text (console CON_VIS), 1 = the bitmap.
//              F5 toggles it (IRQ; graphics configuration only), F7 and
//              an error drop it. A plugin may write it when its task has the
//              keyboard (SYS_TASK_CUR == CON_VIS) and GFX_CONFIG is set.
//   VIC_ON     the view the VIC is showing: 0 / 1. A plugin that changes
//              GFX_MODE / GFX_BG / GFX_INK3 stores VIEW_STALE here: the
//              view is applied again.
//   GFX_CONFIG 0 = text configuration, else the graphics one. Read only.
//   GFX_MODE   $D016 of the bitmap view: GFX_HIRES or GFX_MC.
//   GFX_BG     $D021 of the bitmap view (multicolor: ink 0).
//   GFX_INK3   colour RAM of the bitmap view (multicolor: ink 3) — one
//              colour for all cells: colour RAM is the text view's too, and
//              is filled on every change of view.
.label GFX_VIS    = $0394
.label VIC_ON     = $0395
.label GFX_CONFIG = $0396
.label GFX_MODE   = $0397
.label GFX_BG     = $0398
.label GFX_INK3   = $0399
.const VIEW_STALE = $FF
.const GFX_HIRES  = $C8              // 40 columns, MCM off
.const GFX_MC     = $D8              // 40 columns, MCM on

// --- jump slots --------------------------------------------------------------
.const SYS_TAB                  = $0820
.const SYS_PREAMBLE             = SYS_TAB + 3*0   // preamble.asm: preamble — X = the
                                                  //   RS (handle) arguments. There are
                                                  //   no FS arguments any more: Y is
                                                  //   ignored
.const SYS_PREAMBLE_CALL        = SYS_TAB + 3*1   // preamble.asm: _preamble_call — kernel
                                                  //   builtins only (it frames the ARGC
                                                  //   arguments _call_dispatch left on RS;
                                                  //   a TYPE_CODE call gets its arguments
                                                  //   in W1.. / B6, see EXTENSIONS.md)
.const SYS_POSTAMBLE            = SYS_TAB + 3*2
.const SYS_POSTAMBLE_PEEK_RV    = SYS_TAB + 3*3
                                                  // slot 4 is retired (ERR_NAME)
.const SYS_POSTAMBLE_RET_NONE   = SYS_TAB + 3*5
.const SYS_ARG_GET_W0           = SYS_TAB + 3*6   // preamble.asm arg helpers: the word at
                                                  //   (W3),Y — of use after
                                                  //   SYS_PREAMBLE_CALL only
.const SYS_ARG_GET_W1           = SYS_TAB + 3*7
                                                  // slot 8 is retired (ERR_NAME)
.const SYS_ARG0_W0_DEREF        = SYS_TAB + 3*9
.const SYS_ARG0_W0_PUSH         = SYS_TAB + 3*10
.const SYS_DEREF_W0_TO_W2       = SYS_TAB + 3*11  // handle.asm
.const SYS_STR_ALLOC            = SYS_TAB + 3*12  // GATE: str.asm
.const SYS_RS_PUSH_RV           = SYS_TAB + 3*13  // stacks.asm
.const SYS_RS_PUSH_W0           = SYS_TAB + 3*14
.const SYS_RS_PUSH_W1           = SYS_TAB + 3*15
.const SYS_RS_POP_RV            = SYS_TAB + 3*16
.const SYS_RS_POP_W0            = SYS_TAB + 3*17
.const SYS_RS_PEEK_W0           = SYS_TAB + 3*18
.const SYS_VAL_CMP              = SYS_TAB + 3*19  // val.asm: RS a, b → A = $FF / 0 / 1. RV is not kept
.const SYS_VAL_TRUTHY           = SYS_TAB + 3*20
.const SYS_ARRAY_REPEAT         = SYS_TAB + 3*21  // GATE: array_repeat_f — RS [sequence, n] → RV
.const SYS_SCREEN_CLEAR         = SYS_TAB + 3*22  // screen.asm (the task's output console)
.const SYS_SCREEN_SHOW_CURSOR   = SYS_TAB + 3*23  // bit 7 of the cursor's cell on / off; either
                                                  //   may be repeated
.const SYS_SCREEN_HIDE_CURSOR   = SYS_TAB + 3*24
.const SYS_SCR_ROW_W2_A         = SYS_TAB + 3*25  // scr_row_offset_to_w2_a: A = row → W2 (clobbers A, X; keeps Y)
.const SYS_PETSCII_TO_SCREEN    = SYS_TAB + 3*26
.const SYS_PANIC_TYPE           = SYS_TAB + 3*27  // admiral.asm
.const SYS_PANIC_ARITY          = SYS_TAB + 3*28
.const SYS_POSTAMBLE_POP_RV     = SYS_TAB + 3*29
.const SYS_RS_PUSH_CONST_AX     = SYS_TAB + 3*30  // A/X = lo/hi of handle addr
// PIC plugin runtime (plugin_rt.asm, see PLANS/pic-libraries.md).
// "base" below = (LH)->H_PTR + O_HEADER, re-derived on every use.
.const SYS_LENTER               = SYS_TAB + 3*31  // payload+0 signature; W0 := entry (clobbers A, X)
.const SYS_LCALL                = SYS_TAB + 3*32  // jsr SYS_LCALL ; .word off → call base+off
.const SYS_LJMP                 = SYS_TAB + 3*33  // jsr SYS_LJMP  ; .word off → jump base+off
.const SYS_LJMP_AX              = SYS_TAB + 3*34  // jmp SYS_LJMP_AX, A/X = off → jump base+off
.const SYS_GATE                 = SYS_TAB + 3*35  // jsr SYS_GATE ; .word SYS_X → call a GATE slot
.const SYS_HEAP_REALLOC         = SYS_TAB + 3*36  // GATE: alloc.asm: resize the RS-top object to
                                                  // ALLOC_SIZE bytes; A = 1 done / 0 no room (no
                                                  // panic). A smaller size cuts it and cannot fail
// Heap/collection services. Contracts are the target routines' own
// (dict.asm, list.asm, alloc.asm, stacks.asm).
                                                  // slot 37 is retired (ERR_NAME)
.const SYS_DICT_SET             = SYS_TAB + 3*38  // GATE: RS [dict, key, value]
.const SYS_DICT_ALLOC           = SYS_TAB + 3*39  // GATE: → RV = empty dict
.const SYS_LIST_ALLOC           = SYS_TAB + 3*40  // GATE: A = N → RV = list of N nulls
.const SYS_LIST_APPEND          = SYS_TAB + 3*41  // GATE: RS [list, child]. RV is not kept
                                                  // slot 42 is retired (ERR_NAME): an element is
                                                  //   read through SYS_DEREF_W0_TO_W2 (W2 = the
                                                  //   slots, A:X = the length)
.const SYS_LIST_DEL             = SYS_TAB + 3*43  // RS [list], RV = the index (a plain
                                                  //   word; it was a word on FS, pushed
                                                  //   through slot 47, while FS
                                                  //   arguments existed)
                                                  // slot 44 is retired (ERR_NAME): the length is
                                                  //   SYS_DEREF_W0_TO_W2's A:X
.const SYS_ALLOC                = SYS_TAB + 3*45  // GATE: ALLOC_SIZE/ALLOC_TYPE → RV
.const SYS_ALLOC_INLINE_INT     = SYS_TAB + 3*46  // GATE: W2:W3 (32-bit) → RV
                                                  // slot 47 is retired (ERR_NAME): it pushed an
                                                  //   FS argument
.const SYS_KBD_GETCHAR          = SYS_TAB + 3*48  // GATE: → A = key; yields until the task's
                                                  //  console is shown (the other runs and may GC)
.const SYS_TASK_CUR             = SYS_TAB + 3*49  // → A = the running task's index, 0 or 1 (leaf)
.const SYS_CONSOLE              = SYS_TAB + 3*50  // does nothing: every task has its console (a
                                                  //  plugin once asked for one here). Slot kept.
.const SYS_ARG_INT              = SYS_TAB + 3*51  // an integer argument: the value word at the ZP
                                                  //  address X (W1, W2, W3, B0, B2, B4 — as the
                                                  //  call passed it) becomes the low 16 bits of
                                                  //  the INT it stands for; ERR_TYPE unless an
                                                  //  INT. → A = the low byte, X = X + 2 (the next
                                                  //  argument). Clobbers Y, RV. No allocation.
.const SYS_TAB_END              = SYS_TAB + 3*52  // = $08BC (kernel code start)
