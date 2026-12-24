// -----------------------------------------------------------------------------
// repl.asm — the line editor and the shell runner.
//
// Layout:
//   shell_main      — one-time init: persistent root scope + SYS, IMPORT
//                     "SH" from disk, then shell_run. Never returns.
//   shell_run       — run the task's shell (SH in its root scope, or SYS for
//                     task 0) as a body in a child scope; the panic / EXIT
//                     re-entry point. Task 0 without a shell: "?SH", key,
//                     reboot.
//   _rpl_read_line  — read one editable line into repl_line_buf. Movable
//                     cursor (LEFT/RIGHT/HOME/SHIFT-HOME), insert/delete,
//                     UP/DOWN history. Returns when RETURN is pressed with
//                     SCREEN_COL parked at end-of-line so the caller's $0D
//                     advances correctly.
//   _rpl_redraw     — repaint the line on its anchor row + place the screen
//                     cursor at (anchor_row, 1 + pos). Single-row only —
//                     REPL_LINE_CAP is sized so the prompt + line + cursor
//                     fit on one 40-col row, no wrap math required.
//   _rpl_hist_len   — the history list INPUT was given (word at FS top,
//                     0 = none): A:X = entry count, W2 = first slot.
//   _rpl_hist_load  — copy entry count-view (view 1 = the list's last
//                     element) into the buffer. pos lands at end-of-line
//                     (= len), as in any conventional shell history recall.
//
// Editing keys (PETSCII):
//     $1D right  $9D left  $13 home  $93 shift-home (= end)
//     $14 del    $94 ins
//     $11 down   $91 up   (history)
//     $0D return
// Lowercase ASCII letters are folded before being stored, so a typed-uppercase
// PRINT matches the lexer's lowercase-only keyword table; the screen still
// echoes the original PETSCII so glyphs render naturally in the unshifted
// charset.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"

.const REPL_LINE_CAP = 64           // longer than the row: the editor
                                    // horizontally scrolls (repl_view_shift)

// --- static state -----------------------------------------------------------
// repl_line_buf lives in the unused datasette buffer region ($033C-$03FD,
// 194 bytes). We don't drive tape, so this RAM is otherwise idle. Reads are
// always preceded by a write, so no init needed. The per-task tables follow
// it at $037C (T_TABLES, task.asm), the lexer's indent state at $03C8
// (lexer.asm); $03DB is FLOW (defs.asm); $03DC-$03FD is free.
.label repl_line_buf   = $033C       // 64 bytes  — ends at $037B

// --- per-task line-editor state -------------------------------------------
// These 7 bytes + the 64-byte repl_line_buf at $033C are the in-progress
// line edit. They are swapped on a task switch (_ts_ctx_tab in task.asm):
// the two shells are each parked mid-edit inside _rpl_read_line's
// kbd_getchar spin, and without per-task state they would share one buffer
// and cross-write each other's text. Keep these 7 contiguous and in sync
// with REPL_LEDIT_N.
repl_ledit_scalars:
repl_line_len:    .byte 0
repl_line_pos:    .byte 0           // cursor index within line, 0..len
repl_view_shift:  .byte 0           // leftmost visible buffer index (h-scroll)
repl_base_col:    .byte 0           // screen column where editable text starts
                                    //  (past the prompt); captured at entry
repl_prompt_last: .byte 0           // screencode shown at base_col-1 when NOT
                                    //  scrolled (the prompt's last cell)
repl_line_anchor_row: .byte 0       // screen row the prompt lives on
repl_hist_view:   .byte 0           // recall depth: 0 = current line, 1..count
.const REPL_LEDIT_N = 7             // bytes of scalar editor state (above)

// --- shared editor state ---------------------------------------------------
repl_scroll_tmp:  .byte 0           // h-scroll math scratch (transient)
// History is not kernel state: INPUT(prompt, hist) hands the editor a
// TYPE_LIST of TYPE_STR (word at FS top while _rpl_read_line runs, 0 = none)
// and the shell appends to it itself. Only the per-task `repl_hist_view`
// above (recall depth into that list) lives here.


// -----------------------------------------------------------------------------
// shell_main — boot entry, task 0. Allocates the persistent root scope and
// SYS, creates task 1 (task_boot1: the second shell, which starts in
// shell_run below at its first turn), imports the shell ("SH" from disk into
// SYS through IMPORT's own routine, import_rs) and runs it.
// Never returns under normal operation.
// -----------------------------------------------------------------------------
shell_main:
    jsr scope_new_root               // permanent root on RS — never popped
    jsr sys_dict                     // SYS exists at the prompt
    jsr task_boot1

    lda #0
    sta PAUSE_BLOCKED                // ensure NMI banner enabled at boot
    sta NMI_PAUSED                   // 0 = no banner showing

    // The import can panic (no disk, no "sh" on it): error_handler unwinds
    // to the stack bases — RS back to [root scope], as it is here — and
    // shell_run's fallback takes over.
    rs_push_const(STR_SH_NAME)
    jsr import_rs
    // fall through

// -----------------------------------------------------------------------------
// shell_run — run the task's shell: the callable bound to SH in the task's
// ROOT_SCOPE or else in SYS (the one both tasks share), executed as a body
// via parser_exec in a fresh child scope of the root. Entered at boot
// (above; task 1: task1_entry) and after every panic (error_handler, stacks
// reset). Guarded per task by t_shell_retry: set before the run, cleared by
// kbd_getchar/KEY once the shell reaches an interactive wait — a shell that
// panics or returns BEFORE reading a key is broken and is not run again.
//   No runnable shell: "?SH", wait for a key (on a hidden console that is a
//   wait for the user to come and look), then drop the task's own SH, load
//   the system one afresh — the disk may have been swapped — and try again.
//   The other task is not disturbed.
// -----------------------------------------------------------------------------
shell_run:
    ldx ts_cur
    lda t_shell_retry,x
    bne _sr_fallback                 // previous run never got to a key
    jsr _sr_sh_root                  // RV = the task's own SH
    bne _sr_have
    lda KROOTS+2*KROOT_SYS+1
    beq _sr_fallback                 // no SYS (never a handle in page 0)
    sta W0+1
    lda KROOTS+2*KROOT_SYS
    sta W0
    jsr _sr_sh                       // RV = the system one
    beq _sr_fallback
_sr_have:
    jsr rs_push_rv                   // RS: [body] — rooted for the run
    ldx ts_cur
    inc t_shell_retry,x
    jsr scope_push_child             // RS: [body, old_scope, new_scope]
    rs_peek(W0)
    lda W0
    sta CURRENT_SCOPE
    lda W0+1
    sta CURRENT_SCOPE+1
    rs_peek_at(W0, 2)
    rs_push(W0)                      // RS: [.., body] for parser_exec (consumed)
    jsr parser_exec                  // runs until RETURN / end of body
    // The shell returned on purpose: drop its frame and run it again (the
    // retry guard stops one that returns without ever reading a key).
    rs_drop(3)
    lda ROOT_SCOPE
    sta CURRENT_SCOPE
    lda ROOT_SCOPE+1
    sta CURRENT_SCOPE+1
    jmp shell_run
_sr_fallback:
    lda #$3F                         // "?SH" + newline
    jsr screen_put_char
    lda #$53
    jsr screen_put_char
    lda #$48
    jsr screen_put_char
    lda #$0D
    jsr screen_put_char
    jsr kbd_getchar                  // any key (clears the retry guard)
    // A shell of the task's own is unbound the way the lookup above reads
    // it — SH = NONE is "no SH here" — so the system shell is tried next,
    // and import_force_rs reads that from the disk even when SYS holds one.
    // A disk error panics, and the panic comes back here through shell_run.
    jsr _sr_sh_root
    beq !+                           // none of its own
    rs_push(ROOT_SCOPE)
    rs_push_const(STR_SH_NAME)
    rs_push_const(NONE)
    jsr dict_set
!:
    rs_push_const(STR_SH_NAME)
    jsr import_force_rs
    jmp shell_run

// _sr_sh_root — the SH of the task's root scope; _sr_sh — of the dict W0.
//   out: Z = 1: no SH there — the name is absent, or bound to NONE (both
//        mean "no SH here"). Z = 0: RV = it.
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
    jsr dict_pair_val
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
// _rpl_read_line — read one editable line from the keyboard.
//
//   in:  repl_line_anchor_row holds the row the prompt was printed on.
//        Screen cursor is at (anchor_row, 1) — i.e. just past the prompt.
//   out: repl_line_buf / _len populated with the user-submitted line.
//        repl_line_pos is unspecified (might be mid-line if the user moved
//        the cursor before pressing RETURN). SCREEN_COL = 1 + repl_line_len
//        so the caller's `$0D` puts the newline past everything typed.
//
// Side effects: writes to repl_hist_view (resets to 0 at entry, walked by
// UP/DOWN). Calls into screen / kbd routines. No allocation.
// -----------------------------------------------------------------------------
_rpl_read_line:
    // Text starts at the current cursor column (caller printed the prompt);
    // capture it and the char sitting just left of it (restored as the
    // non-scrolled indicator cell). Generalizes the old hardcoded 1-col '>'
    // prompt so INPUT can pass an arbitrary prompt string.
    lda SCREEN_COL
    sta repl_base_col
    beq _rrl_no_prompt
    lda repl_line_anchor_row
    sta SCREEN_ROW
    jsr scr_row_offset_to_w2
    ldy repl_base_col
    dey
    lda (W2),y
    sta repl_prompt_last
_rrl_no_prompt:
    lda #0
    sta repl_line_len
    sta repl_line_pos
    sta repl_view_shift
    sta repl_hist_view               // each new line resets history walk

_rrl_key_loop:
    jsr screen_show_cursor
    jsr kbd_getchar                  // A = PETSCII byte (blocking)
    pha
    jsr screen_hide_cursor
    pla

    cmp #$0D                         // RETURN
    bne !nfin+
    jmp _rrl_finish
!nfin:
    cmp #$1D                         // CRSR RIGHT
    bne !nrr+
    jmp _rrl_right
!nrr:
    cmp #$9D                         // SHIFT-CRSR-RIGHT = LEFT
    beq _rrl_left
!nlr:
    cmp #$13                         // HOME
    bne !nh+
    jmp _rrl_home
!nh:
    cmp #$93                         // SHIFT-HOME → end-of-line
    bne !ne+
    jmp _rrl_end
!ne:
    cmp #$11                         // CRSR DOWN
    bne !ndn+
    jmp _rrl_hist_down
!ndn:
    cmp #$91                         // SHIFT-CRSR-DOWN = UP
    bne !nup+
    jmp _rrl_hist_up
!nup:
    cmp #$14                         // INST/DEL → backspace-style delete
    bne !nbs+
    jmp _rrl_delete
!nbs:
    cmp #$94                         // SHIFT-INST → insert blank
    bne !nin+
    jmp _rrl_insert_blank
!nin:

    // Normalize shift-space ($A0) to plain space.
    cmp #$A0
    bne _rrl_not_shift_space
    lda #$20
_rrl_not_shift_space:

    // Printable PETSCII: $20-$7E, and $A0-$FF — the shifted letters
    // ($C1-$DA: upper case in the lower + upper character set) and the
    // graphics. $80-$9F are control codes.
    cmp #$20
    bcc _rrl_key_loop
    cmp #$7F
    bcc !ok+
    cmp #$A0
    bcc _rrl_key_loop
!ok:

    // Buffer-full guard.
    ldy repl_line_len
    cpy #REPL_LINE_CAP
    bcs _rrl_key_loop

_rrl_insert_char:
    // Insert (A) at repl_line_pos, shifting buf[pos..len-1] right by one.
    pha
    ldx repl_line_pos
    cpx repl_line_len
    beq _rrl_insert_at_end           // pos == len → just append

    ldy repl_line_len
    dey                              // y = len - 1 (last existing char)
_rrl_shift_right:
    lda repl_line_buf,y
    sta repl_line_buf+1,y
    cpy repl_line_pos
    beq _rrl_insert_at_end           // shifted everything from pos onward
    dey
    jmp _rrl_shift_right
_rrl_insert_at_end:
    pla
    ldx repl_line_pos
    sta repl_line_buf,x
    inc repl_line_len
    inc repl_line_pos
    jsr _rpl_redraw
    jmp _rrl_key_loop

// --- navigation -------------------------------------------------------------
// Many of the handlers below want to bail back to _rrl_key_loop on a no-op
// (cursor at edge, buffer empty/full). The dispatcher at the top is now
// > 128 bytes away, so a direct `beq _rrl_key_loop` doesn't fit a branch
// — they go through this trampoline instead.
_rrl_back_to_top:
    jmp _rrl_key_loop

_rrl_left:
    lda repl_line_pos
    beq _rrl_back_to_top
    dec repl_line_pos
    jsr _rpl_redraw                  // handles h-scroll + cursor
    jmp _rrl_key_loop

_rrl_right:
    lda repl_line_pos
    cmp repl_line_len
    bcs _rrl_back_to_top             // pos already at end
    inc repl_line_pos
    jsr _rpl_redraw
    jmp _rrl_key_loop

_rrl_home:
    lda #0
    sta repl_line_pos
    jsr _rpl_redraw
    jmp _rrl_key_loop

_rrl_end:
    lda repl_line_len
    sta repl_line_pos
    jsr _rpl_redraw                  // handles h-scroll + cursor
    jmp _rrl_key_loop

// --- delete / insert-blank --------------------------------------------------
_rrl_delete:
    // Backspace: delete char left of cursor; shift tail left by one.
    lda repl_line_pos
    beq _rrl_back_to_top
    dec repl_line_pos
    ldx repl_line_pos
_rrl_del_loop:
    cpx repl_line_len
    bcs _rrl_del_done
    lda repl_line_buf+1,x
    sta repl_line_buf,x
    inx
    jmp _rrl_del_loop
_rrl_del_done:
    dec repl_line_len
    jsr _rpl_redraw
    jmp _rrl_key_loop

_rrl_insert_blank:
    // SHIFT-INST: insert a space at cursor; shift tail right; pos stays put
    // (matches C64 BASIC INST behavior — opens up a hole at the cursor).
    ldy repl_line_len
    cpy #REPL_LINE_CAP
    bcs _rrl_back_to_top             // full → drop

    ldx repl_line_pos
    cpx repl_line_len
    beq _rrl_blank_at_end

    ldy repl_line_len
    dey
_rrl_blank_shift:
    lda repl_line_buf,y
    sta repl_line_buf+1,y
    cpy repl_line_pos
    beq _rrl_blank_at_end
    dey
    jmp _rrl_blank_shift
_rrl_blank_at_end:
    ldx repl_line_pos
    lda #$20
    sta repl_line_buf,x
    inc repl_line_len
    jsr _rpl_redraw
    jmp _rrl_key_loop

// --- history walk -----------------------------------------------------------
// Second trampoline — the first one near `_rrl_left` is now also too far for
// branches in this section.
_rrl_back_to_top2:
    jmp _rrl_key_loop

_rrl_hist_up:
    jsr _rpl_hist_len                // A:X = entries in the history list
    cpx #0
    beq !+
    lda #$FF                         // >= 256 entries: recall depth caps at 255
!:
    cmp repl_hist_view
    beq _rrl_back_to_top2            // view == count: already at the oldest
    bcc _rrl_back_to_top2            // (count < view: no list)
    inc repl_hist_view
    jsr _rpl_hist_load
    jsr _rpl_redraw
    jmp _rrl_key_loop

_rrl_hist_down:
    lda repl_hist_view
    beq _rrl_back_to_top2            // at the in-progress slot
    dec repl_hist_view
    bne _rrl_hist_down_load
    // view dropped to 0 → empty the line.
    lda #0
    sta repl_line_len
    sta repl_line_pos
    jsr _rpl_redraw
    jmp _rrl_key_loop
_rrl_hist_down_load:
    jsr _rpl_hist_load
    jsr _rpl_redraw
    jmp _rrl_key_loop

// --- finish -----------------------------------------------------------------
_rrl_finish:
    // Park the screen cursor at end-of-line (clamped to the row — the
    // caller's $0D newline doesn't care, but the cell must be on it).
    lda repl_line_len
    sec
    sbc repl_view_shift
    clc
    adc repl_base_col
    cmp #SCREEN_COLS
    bcc !+
    lda #SCREEN_COLS-1
!:
    sta SCREEN_COL
    rts


// -----------------------------------------------------------------------------
// _rpl_redraw — repaint repl_line_buf on its anchor row + position the screen
// cursor at (anchor_row, 1 + pos). After painting `len` chars we blank every
// cell from column `1 + len` through the right edge of the row. That clears
// stale glyphs left behind when the new line is shorter than the previous one
// (a backspace, or a history recall onto a now-shorter buffer).
//
// Cells are written straight into the row (W2 from scr_row_offset_to_w2:
// the task's output console, shown or buffered).
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
_rpl_redraw:
    lda repl_line_anchor_row
    sta SCREEN_ROW
    jsr scr_row_offset_to_w2         // W2 = row base on the output console

    // Horizontal scroll: keep the cursor inside the text columns
    // [base_col .. 40). textwidth = 40 - base_col.
    lda repl_view_shift
    cmp repl_line_pos
    bcc !+
    beq !+
    lda repl_line_pos                // shift > pos → shift = pos
    sta repl_view_shift
!:
    lda #SCREEN_COLS
    sec
    sbc repl_base_col
    sta repl_scroll_tmp              // textwidth
    lda repl_line_pos
    sec
    sbc repl_view_shift              // A = cursor's visible offset
    cmp repl_scroll_tmp
    bcc !+                           // offset < textwidth → visible
    // offset >= textwidth → shift = pos - textwidth + 1
    lda repl_line_pos
    sec
    sbc repl_scroll_tmp
    clc
    adc #1
    sta repl_view_shift
!:

    // Indicator cell at base_col-1: the prompt's last char normally, '<'
    // when text is scrolled off to the left. Skipped when base_col == 0.
    lda repl_base_col
    beq _rrd_after_ind
    tay
    dey                              // y = base_col - 1
    lda repl_view_shift
    beq _rrd_ind_prompt
    lda #$3C                         // '<'  ($3C: petscii == screencode)
    jmp _rrd_ind_write
_rrd_ind_prompt:
    lda repl_prompt_last             // restore the prompt's last cell
_rrd_ind_write:
    sta (W2),y
_rrd_after_ind:

    ldx repl_view_shift
_rrd_loop:
    cpx repl_line_len
    bcs _rrd_pad
    lda repl_line_buf,x
    jsr petscii_to_screen_code       // X preserved, Y clobbered
    pha
    txa
    sec
    sbc repl_view_shift
    clc
    adc repl_base_col                // y = base_col + (x - shift)
    tay
    cpy #SCREEN_COLS
    bcs _rrd_clip                    // ran off the right edge
    pla
    sta (W2),y
    inx
    jmp _rrd_loop
_rrd_clip:
    pla                              // balance the stash; stop painting
_rrd_pad:
    // Erase every cell from the first unpainted column through the right
    // edge so a shrinking line doesn't leave a stale tail visible.
    txa                              // x = last painted buffer index
    sec
    sbc repl_view_shift
    clc
    adc repl_base_col                // y = first cell to clear
    tay
    lda #$20                         // screen-code space
_rrd_pad_loop:
    cpy #SCREEN_COLS
    bcs _rrd_pad_done
    sta (W2),y
    iny
    bne _rrd_pad_loop                // never wraps to 0
_rrd_pad_done:

    // Cursor at base_col + (pos - shift); the clamp above guarantees it fits.
    lda repl_line_pos
    sec
    sbc repl_view_shift
    clc
    adc repl_base_col
    sta SCREEN_COL
    rts


// -----------------------------------------------------------------------------
// _rpl_hist_len — the history list the running INPUT was given: the word at
// FS top (pushed by builtin_input around its _rpl_read_line call; 0 = none).
// Re-read on every use: the key loop yields inside kbd_getchar and a GC may
// move the list meanwhile, so no payload pointer survives across keys — only
// the handle does (rooted as INPUT's argument on RS).
//   out: A:X = element count (lo:hi), W2 = slot 0 (handle pointers),
//        W0 = list handle. A = X = 0 when there is no list.
//   Panics ERR_TYPE if the word is not a TYPE_LIST.
// -----------------------------------------------------------------------------
_rpl_hist_len:
    ldy #0
    lda (FSP),y
    sta W0
    iny
    lda (FSP),y
    sta W0+1
    ora W0
    bne !+
    tax                              // A = X = 0: no history
    rts
!:
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_LIST
    beq !+
    jmp panic_type
!:
    jmp deref_W0_to_W2               // A = O_LEN lo, X = hi, W2 = payload


// -----------------------------------------------------------------------------
// _rpl_hist_load — copy the history entry at depth `view` into repl_line_buf.
// view 1 = newest (the list's last element) ... view = count = the oldest.
// Caller guarantees 1 <= view <= count (the UP/DOWN handlers gate this).
// Entries longer than REPL_LINE_CAP are truncated; a non-STR entry panics
// ERR_TYPE. pos lands at len so the cursor sits at end-of-recalled-line.
//   clobbers: A, X, Y, W0, W2, B0, B1.
// -----------------------------------------------------------------------------
_rpl_hist_load:
    jsr _rpl_hist_len                // A:X = count, W2 = slot 0
    sec
    sbc repl_hist_view
    sta B0
    txa
    sbc #0
    sta B1                           // B0:B1 = count - view (element index)
    asl B0
    rol B1                           // byte offset = 2 * index
    lda W2
    clc
    adc B0
    sta W2
    lda W2+1
    adc B1
    sta W2+1
    ldy #0
    lda (W2),y
    sta W0
    iny
    lda (W2),y
    sta W0+1                         // W0 = entry handle
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    beq !+
    jmp panic_type
!:
    jsr deref_W0_to_W2               // A:X = byte length, W2 = bytes
    cpx #0
    bne _rhl_clamp
    cmp #REPL_LINE_CAP+1
    bcc _rhl_have_len
_rhl_clamp:
    lda #REPL_LINE_CAP
_rhl_have_len:
    sta repl_line_len
    sta repl_line_pos                // cursor lands at end-of-line
    ldy #0
_rhl_copy:
    cpy repl_line_len
    bcs _rhl_copy_done
    lda (W2),y
    sta repl_line_buf,y
    iny
    jmp _rhl_copy
_rhl_copy_done:
    rts
