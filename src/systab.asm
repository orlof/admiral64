// -----------------------------------------------------------------------------
// systab.asm — the fixed-address system table (see sys.inc for the ABI).
//
// Emitted at $0810, right after the BASIC stub, BEFORE all kernel code, so
// its addresses never move when the kernel is reassembled. Append-only;
// 52 slots ($0820-$08BB). A retired slot keeps its place and panics with
// ERR_NAME: the routine behind it had no caller, in the kernel or in a plugin.
// -----------------------------------------------------------------------------
#importonce
#import "defs.asm"
#import "sys.inc"

* = SYSD_BASE "SysTab"

// --- data directory ($0810) --------------------------------------------------
.word NONE
.word TRUE
.word FALSE
.word SMALL_INT_0                // (value words: small INTs, no objects)
.word SMALL_INT_1
.word 0, 0, 0                       // reserved → pad to SYS_TAB ($0820)

// --- jump slots ($0820) ------------------------------------------------------
jmp preamble                        //  0 SYS_PREAMBLE
jmp _preamble_call                  //  1 SYS_PREAMBLE_CALL
jmp postamble                       //  2 SYS_POSTAMBLE
jmp postamble_peek_rv               //  3 SYS_POSTAMBLE_PEEK_RV
jmp panic_name                      //  4 retired (was SYS_POSTAMBLE_ARG0_RV)
jmp postamble_return_none           //  5 SYS_POSTAMBLE_RET_NONE
jmp arg_get_w0                      //  6 SYS_ARG_GET_W0
jmp arg_get_w1                      //  7 SYS_ARG_GET_W1
jmp panic_name                      //  8 retired (was SYS_ARG_GET_RV)
jmp arg0_w0_deref                   //  9 SYS_ARG0_W0_DEREF
jmp arg0_w0_push                    // 10 SYS_ARG0_W0_PUSH
jmp deref_W0_to_W2                  // 11 SYS_DEREF_W0_TO_W2
jmp str_alloc                       // 12 SYS_STR_ALLOC
jmp rs_push_rv                      // 13 SYS_RS_PUSH_RV
jmp rs_push_w0                      // 14 SYS_RS_PUSH_W0
jmp rs_push_w1                      // 15 SYS_RS_PUSH_W1
jmp rs_pop_rv                       // 16 SYS_RS_POP_RV
jmp rs_pop_w0                       // 17 SYS_RS_POP_W0
jmp rs_peek_w0                      // 18 SYS_RS_PEEK_W0
jmp val_cmp                         // 19 SYS_VAL_CMP
jmp val_truthy                      // 20 SYS_VAL_TRUTHY
jmp array_repeat_f                  // 21 SYS_ARRAY_REPEAT
jmp screen_clear                    // 22 SYS_SCREEN_CLEAR
jmp screen_show_cursor              // 23 SYS_SCREEN_SHOW_CURSOR
jmp screen_hide_cursor              // 24 SYS_SCREEN_HIDE_CURSOR
jmp scr_row_offset_to_w2_a          // 25 SYS_SCR_ROW_W2_A
jmp petscii_to_screen_code          // 26 SYS_PETSCII_TO_SCREEN
jmp panic_type                      // 27 SYS_PANIC_TYPE
jmp panic_arity                     // 28 SYS_PANIC_ARITY
jmp postamble_pop_rv                // 29 SYS_POSTAMBLE_POP_RV
jmp rs_push_const_ax                // 30 SYS_RS_PUSH_CONST_AX
jmp sys_lenter                      // 31 SYS_LENTER
jmp sys_lcall                       // 32 SYS_LCALL
jmp sys_ljmp                        // 33 SYS_LJMP
jmp sys_ljmp_ax                     // 34 SYS_LJMP_AX
jmp sys_gate                        // 35 SYS_GATE
jmp heap_realloc                    // 36 SYS_HEAP_REALLOC
jmp panic_name                      // 37 retired (was SYS_DICT_GET)
jmp dict_set                        // 38 SYS_DICT_SET
jmp dict_alloc                      // 39 SYS_DICT_ALLOC
jmp list_alloc                      // 40 SYS_LIST_ALLOC
jmp list_append                     // 41 SYS_LIST_APPEND
jmp panic_name                      // 42 retired (was SYS_LIST_GET)
jmp list_del                        // 43 SYS_LIST_DEL
jmp panic_name                      // 44 retired (was SYS_LIST_LEN)
jmp alloc                           // 45 SYS_ALLOC
jmp alloc_inline_int                // 46 SYS_ALLOC_INLINE_INT
jmp panic_name                      // 47 retired (was SYS_FS_PUSH_AX)
jmp kbd_getchar                     // 48 SYS_KBD_GETCHAR
jmp sys_task_cur                    // 49 SYS_TASK_CUR
jmp con_open                        // 50 SYS_CONSOLE (an rts)
jmp arg_int_x                       // 51 SYS_ARG_INT

.if (* != SYS_TAB_END) .error "systab size drifted — table must end at SYS_TAB_END"
