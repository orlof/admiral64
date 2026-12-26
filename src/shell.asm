// -----------------------------------------------------------------------------
// shell.asm — what runs a task: the shell runner and the way back to it
// after an error.
//
//   shell_main     — boot, task 0: the root scope, SYS, task 1, IMPORT "SH",
//                    then shell_run. Never returns.
//   shell_run      — put the task in its ground state (task_ground) and run
//                    its shell — SH in its root scope, else in SYS — as a
//                    body in a child scope. Where a task starts, where a
//                    shell that returned starts again, where every panic
//                    ends. A shell that will not run: "?SH", a key, and the
//                    system shell is read from the disk again — never a
//                    reboot, the other task must survive.
//   panic_<code>   — the ERR_* entries, a chain that falls into
//   error_handler  — the panic sink: close the disk, "?ERR xx [IN line]" on
//                    the task's console, shell_run.
//   kmsg           — the kernel's own texts (the banner, ?ERR, ?SH).
//
// There is no kernel REPL: the shell is an Admiral program on the disk
// (examples/sh.admiral — INPUT + EXEC), and the kernel holds no Admiral
// source, only the name "SH".
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"

// -----------------------------------------------------------------------------
// shell_main — boot entry, task 0. Allocates the persistent root scope and
// SYS, creates task 1 (task_boot1: the second shell, which starts in
// shell_run below at its first turn), imports the shell ("SH" from disk into
// SYS through IMPORT's own routine, import_rs) and runs it.
// Never returns.
// -----------------------------------------------------------------------------
shell_main:
    jsr scope_new_root               // permanent root on RS — never popped
    jsr sys_dict                     // SYS exists at the prompt
    jsr task_boot1

    // The import can panic (no disk, no "sh" on it): error_handler leads to
    // shell_run, whose fallback takes over.
    rs_push_const(STR_SH_NAME)
    jsr import_rs
    // fall through

// -----------------------------------------------------------------------------
// shell_run — run the task's shell: the callable bound to SH in the task's
// ROOT_SCOPE or else in SYS (the one both tasks share), executed as a body
// via parser_exec in a fresh child scope of the root. Entered at boot
// (above; task 1: task1_entry), after every panic (error_handler) and when
// the body ends — always from the ground state, which it sets itself.
// Guarded per task by t_shell_retry: set before the run, cleared by
// kbd_getchar/KEY once the shell reaches an interactive wait — a shell that
// panics or returns BEFORE reading a key is broken and is not run again.
//   No runnable shell: "?SH", wait for a key (on a hidden console that is a
//   wait for the user to come and look), then drop the task's own SH, load
//   the system one afresh — the disk may have been swapped — and try again.
//   The other task is not disturbed.
// In: the HW stack empty (S = $FF: every way in is a jmp from its base).
// -----------------------------------------------------------------------------
shell_run:
    jsr task_ground                  // X = ts_cur
    lda t_shell_retry,x
    bne _sr_fallback                 // previous run never got to a key
    jsr _sr_sh_root                  // RV = the task's own SH
    bne _sr_have
    jsr sys_dict                     // W0 = SYS
    jsr _sr_sh                       // RV = the system one
    beq _sr_fallback
_sr_have:
    jsr rs_push_rv                   // RS: [root, body] — rooted for the run
    ldx ts_cur
    inc t_shell_retry,x
    jsr scope_push_child             // RS: [root, body, old_scope, new_scope]
    rs_peek(W0)
    lda W0
    sta CURRENT_SCOPE
    lda W0+1
    sta CURRENT_SCOPE+1
    rs_peek_at(W0, 2)
    rs_push(W0)                      // RS: [.., body] for parser_exec (consumed)
    jsr parser_exec                  // runs until RETURN / end of body
    // The shell returned on purpose: run it again (the retry guard stops one
    // that returns without ever reading a key).
    jmp shell_run
_sr_fallback:
    ldx #MSG_SH
    jsr kmsg                         // "?SH"
    jsr kbd_getchar                  // any key (clears the retry guard)
    // A shell of the task's own is unbound the way the lookup reads it —
    // SH = NONE is "no SH here" — so the system shell is tried next, and
    // import_force_rs reads that from the disk even when SYS holds one.
    // A disk error panics, and the panic comes back here through shell_run.
    jsr _sr_sh_root                  // (W3 = the entry it found)
    beq !+                           // none of its own
    ldy #O_HEADER + 2
    lda #<NONE
    sta (W3),y
    iny
    lda #>NONE
    sta (W3),y
!:
    rs_push_const(STR_SH_NAME)
    jsr import_force_rs
    jmp shell_run

// _sr_sh_root — the SH of the task's root scope; _sr_sh — of the dict W0.
//   out: Z = 1: no SH there — the name is absent, or bound to NONE (both
//        mean "no SH here"). Z = 0: RV = it, W3 = its entry (dict_val).
//   clobbers: A, X, Y, W0..W3, B0..B6 (dict_search). No frame; nothing
//   allocates and RS is left alone.
_sr_sh_root:
    lda ROOT_SCOPE
    sta W0
    lda ROOT_SCOPE+1
    sta W0+1
_sr_sh:
    lda #<STR_SH_NAME
    sta W1
    lda #>STR_SH_NAME
    sta W1+1
    jsr dict_search                  // the dict's own entries, no chain
    beq !+                           // absent
    jsr dict_val
    lda RV
    cmp #<NONE
    bne !+
    lda RV+1
    cmp #>NONE
!:
    rts

// "SH" — the shell's name (shell_run looks it up, shell_main imports it).
STR_SH_NAME:
    .word STR_SH_NAME_OBJ
    .word 4
    .word 0
    .byte TYPE_STR
    .byte 0
STR_SH_NAME_OBJ:
    .word 2
    .text "SH"

// -----------------------------------------------------------------------------
// task_ground — the running task as its shell starts: both stacks empty but
// for RS = [root scope] (the task keeps it rooted there for good —
// scope_new_root / task_boot1 — so variables survive a panic with the
// scope), the root scope current, no BREAK / CONTINUE / RETURN under way, no
// method receiver. Whatever a panic, or a shell that ended, left behind —
// frames, a function's scope (a panic inside a call leaves CURRENT_SCOPE at
// the call's dict), a receiver set by led_dot and never consumed — is gone.
// The HW stack is the caller's business (shell_run is entered with it empty).
//   out: X = ts_cur. clobbers: A, Y, W0.
// A panic before shell_main has made the root scope (a boot-time allocation)
// is not handled: it would point at a misconfiguration.
// -----------------------------------------------------------------------------
task_ground:
    ldx ts_cur
    jsr _tb_stacks                   // FSP = FP = FS end, RSP = RS end
    rs_push(ROOT_SCOPE)              // RS: [root scope] (keeps X)
    lda ROOT_SCOPE
    sta CURRENT_SCOPE
    lda ROOT_SCOPE+1
    sta CURRENT_SCOPE+1
    lda #0
    sta FLOW
    sta METHOD_RECEIVER
    sta METHOD_RECEIVER+1
    rts

// -----------------------------------------------------------------------------
// kmsg — one of the kernel's own texts to the running task's console.
//   in:  X = MSG_* (the text's offset in _kmsg_txt; it ends at a 0)
//   clobbers: A, X, Y, W2 (W3 / GC_DEST when the screen scrolls).
// Not a string object and not the output sink: this is what the kernel says
// when nothing else can be trusted (a panic), or before there is a heap.
// -----------------------------------------------------------------------------
kmsg:
    lda _kmsg_txt,x
    beq _km_rts
    stx _km_x + 1                    // (screen_put_char clobbers X)
    jsr screen_put_char
_km_x:
    ldx #0                           // (operand patched)
    inx
    bne kmsg                         // always: the texts are one page at most
_km_rts:
    rts

_kmsg_txt:
// The boot banner, after the C64's own (`**** COMMODORE 64 BASIC V2 ****`):
// 5 leading spaces center the first line's 30 characters in the 40 columns,
// one the second line — with a five-digit number of free bytes between its
// two halves.
.label MSG_BANNER = * - _kmsg_txt
    .text "     **** COMMODORE 64 ADMIRAL ****"
    .byte $0D
    .text " 64K RAM SYSTEM  "
    .byte 0
.label MSG_FREE = * - _kmsg_txt
    .text " HEAP BYTES FREE"
    .byte $0D, 0
.label MSG_ERR = * - _kmsg_txt
    .byte $0D                        // a fresh row, wherever the output was
    .text "?ERR "
    .byte 0
.label MSG_IN = * - _kmsg_txt
    .text " IN "
    .byte 0
.label MSG_SH = * - _kmsg_txt
    .text "?SH"
    .byte $0D, 0
.errorif * - _kmsg_txt > 255, "kmsg indexes its texts with X"

// -----------------------------------------------------------------------------
// panic_<code> — load A with the ERR_* code, then fall through to a shared
// `sta ERROR_CODE` and error_handler. 3 bytes an entry: the `.byte $2C`
// between two is `BIT abs`, which consumes the next 2 bytes (`lda #N`) as a
// harmless absolute-address read, leaving A untouched and threading control
// through to the tail.
// -----------------------------------------------------------------------------
panic_break:
    // in: X = ts_cur (task_brk_check). The request is consumed — one press
    // breaks one task — and a SLEEP in progress is cancelled.
    lda #0
    sta t_brk,x
    sta t_wake_lo,x
    sta t_wake_hi,x
    lda #ERR_BREAK
    .byte $2C
panic_brk:
    lda #ERR_BRK
    .byte $2C
panic_stack:
    lda #ERR_STACK
    .byte $2C
panic_index:
    lda #ERR_INDEX
    .byte $2C
panic_overflow:
    lda #ERR_OVERFLOW
    .byte $2C
panic_arity:
    lda #ERR_ARITY
    .byte $2C
panic_disk:
    lda #ERR_DISK
    .byte $2C
panic_div_zero:
    lda #ERR_DIV_ZERO
    .byte $2C
panic_oom:
    lda #ERR_OOM
    .byte $2C
panic_name:
    lda #ERR_NAME
    .byte $2C
panic_syntax:
    lda #ERR_SYNTAX
    .byte $2C
panic_lex:
    lda #ERR_LEX
    .byte $2C
panic_type:
    lda #ERR_TYPE
    sta ERROR_CODE
    // falls through into error_handler

// -----------------------------------------------------------------------------
// error_handler — the panic sink. Callers store an ERR_* code in ERROR_CODE
// and JMP here (the panic_<code> chain above does). The same in either task:
//   1. The HW stack restarts at $FF: page 1 holds only this task's.
//   2. What the aborted operation left open is closed: the disk channels
//      (KERNAL CLOSE on a channel that is not open does nothing), the
//      renderer's cycle guards, a collector's output sink. The bitmap view is
//      left when the task is the one with the keyboard (RUN/STOP comes
//      through here too) — the message is on its console.
//   3. "?ERR <hex>" and, past the first line of a source, " IN <line>".
//   4. shell_run: the task's stacks and scope back to the ground state
//      (task_ground), its shell run again.
// Nothing here touches FS or RS — they may be anywhere (ERR_STACK).
// -----------------------------------------------------------------------------
error_handler:
    ldx #$FF
    txs
    ldx ts_cur
    cpx CON_VIS
    bne !+
    lda #0
    sta GFX_VIS
!:
    jsr disk_close_data              // (each clears PAUSE_BLOCKED)
    jsr disk_close_cmd
    jsr render_unflag_all
    jsr out_screen                   // a panic inside STR leaves the collector

    ldx #MSG_ERR
    jsr kmsg                         // a fresh row, "?ERR "
    lda ERROR_CODE
    jsr out_hex_a
    jsr _err_line                    // " IN <line>"
    lda #$0D
    jsr screen_put_char

    // Clear the code so a stray re-entry shows 00 instead of stale state.
    lda #0
    sta ERROR_CODE

    // Back into the task's shell (shell_run asks for the disk when there
    // is none to run).
    jmp shell_run

// -----------------------------------------------------------------------------
// _err_line — " IN <n>" after the error code: the line, counted from 1, of
// the token the lexer stood at, within the source it was reading — a
// function's body, an EXEC string, a program. Nothing for the first line (a
// shell command is one line), and nothing when the lexer's cells do not
// describe a live source (checked, not trusted: the handle must be a string
// whose end is LEX_END, with the token inside it).
// Allocates nothing — this runs after ERR_OOM too. Clobbers A, X, Y, W0..W2,
// B0..B3.
// -----------------------------------------------------------------------------
_el_rts:
    rts
_err_line:
    lda LEX_SRC_HANDLE
    sta W0
    lda LEX_SRC_HANDLE+1
    sta W0+1
    ora W0
    beq _el_rts
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    bne _el_rts
    jsr deref_W0_to_W2                // W2 = the text, A:X = its length
    clc
    adc W2
    tay
    txa
    adc W2+1
    cmp LEX_END+1
    bne _el_rts
    cpy LEX_END
    bne _el_rts                       // not the lexer's source any more
    lda LEX_END
    cmp LEX_TOKEN_START
    lda LEX_END+1
    sbc LEX_TOKEN_START+1
    bcc _el_rts                       // the token lies beyond the end
    // W1 = the line ends in [text, token).
    ldy #0
    sty W1
    sty W1+1
_el_scan:
    lda W2
    cmp LEX_TOKEN_START
    lda W2+1
    sbc LEX_TOKEN_START+1
    bcs _el_done
    lda (W2),y
    cmp #$0A
    beq !+
    cmp #$0D
    bne _el_next
!:
    inc W1
    bne _el_next
    inc W1+1
_el_next:
    inc W2
    bne _el_scan
    inc W2+1
    bne _el_scan                      // always
_el_done:
    lda W1
    ora W1+1
    beq _el_rts                       // the first line
    inc W1
    bne !+
    inc W1+1
!:
    ldx #MSG_IN
    jsr kmsg                          // " IN "
    lda W1
    ldx W1+1
    jmp out_dec_ax                    // (print.asm: the screen is the sink)
