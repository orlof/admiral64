// -----------------------------------------------------------------------------
// plugins/edit.asm — EDIT() as a disk-loaded PIC TYPE_CODE plugin.
//
// Usage from Admiral:   EDIT = LOAD("EDIT")
//                       S = EDIT()          empty buffer
//                       S = EDIT(TEXT)      pre-loaded buffer
// F1 saves and returns the buffer; F3 cancels and returns the original arg
// (or ""). F5 kills to end of line into the clipboard (consecutive kills
// append), F7 yanks it. The clipboard lives for one EDIT() session.
//
// PLUGIN RULES (position-independent, PLANS/pic-libraries.md, src/pic.inc):
// the payload is read-only and may be shared by every task, so
//   - internal calls/jumps go via lcall()/ljmp()/bra(), never bare jsr/jmp
//     to a local label; no `#<label`/`#>label`; no writes into the payload;
//   - ALL editor state lives in an FS-resident locals block addressed via
//     SB (locals_alloc at entry, locals_free before the final rts). The
//     `.label edit_* = off` definitions below are offsets into that block,
//     accessed with the lds/sts/ldws/stws/cmpws/cmpss/movss/incws/decws
//     macros (all clobber Y — re-load Y after them where it was live);
//   - kernel calls ONLY through sys.inc SYS_* slots; the allocating ones
//     (GATE: SYS_STR_ALLOC, SYS_SCREEN_LOCK/UNLOCK) through scall(), since
//     their GC may move this very payload under us.
//
// CODE ABI (parser.asm _llp_code_call): B6 = argc (0..1), W1 = seed STR,
// LH = this code's handle. Out: carry set, W0 = result handle.
// -----------------------------------------------------------------------------
#import "defs.asm"
#import "sys.inc"
#import "pic.inc"

.const EDIT_BUF_SIZE     = 1024     // initial allocation
.const EDIT_BUF_GROW_BY  = 1024     // grow increment per overflow
.const EDIT_CLIP_CAP     = 80

// --- editor state: offsets into the SB locals block --------------------------
// All 16-bit pointers are absolute addresses into the buffer's payload.
.label edit_argc        = 0        // 0 or 1 (B6 at entry)
.label edit_buf_handle  = 1        // the TYPE_STR handle (stable across GC; re-deref
                                   //  through this to refresh payload pointers)
// The seven pointer words below are rebased as a block by _bedit_save
// (`cpy #edit_buf_start+14`): keep them contiguous and in this order.
.label edit_buf_start   = 3
.label edit_buf_end     = 5
.label edit_gap_start   = 7
.label edit_gap_end     = 9
.label edit_pos         = 11       // cursor's physical address
.label edit_line        = 13       // start of current line
.label edit_view_start  = 15       // top-left visible char
.label edit_view_shift  = 17       // horizontal scroll (column 0..SCREEN_COLS-1)
.label edit_scr_x       = 18       // cursor on-screen column
.label edit_scr_y       = 19       // cursor on-screen row
.label edit_dirty       = 20       // bit 0 = current line dirty, bit 1 = full screen dirty,
                                   //  bit 2 / bit 3 = view scrolled one line down / up
.label edit_clip_cut    = 21       // 1 if last key was kill-line (accumulating cuts)
.label edit_clip_len    = 22
.label edit_clip_buf    = 23       // EDIT_CLIP_CAP bytes
.const EDIT_STATE_SIZE  = 23 + EDIT_CLIP_CAP

.var pbase = $1000
.if (cmdLineVars.containsKey("base")) .eval pbase = cmdLineVars.get("base").asNumber()

* = pbase "Plugin"

lib_base:
    jsr SYS_LENTER                    // +0 signature (W0 := entry)

// --- entry (= base+3) --------------------------------------------------------
entry:
    lda B6
    cmp #2
    bcc !+
    jmp SYS_PANIC_ARITY
!:
    locals_alloc(EDIT_STATE_SIZE)     // SB = our state block (on this task's FS)
    lda B6
    sts(edit_argc)
    // Whole-screen mode: suppress WM write-through/refresh for the session.
    // A panic mid-session is fine — error_handler clears the lock.
    scall(SYS_SCREEN_LOCK)
    lds(edit_argc)
    tax                               // Z := (argc == 0)
    beq _bedit_no_arg
    // Root the seed arg on RS so F3-cancel can return it after the editor
    // loop has clobbered W1. Type-check it first.
    lda W1
    sta W0
    lda W1+1
    sta W0+1
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    beq !+
    jmp SYS_PANIC_TYPE
!:
    jsr SYS_RS_PUSH_W0                // RS: [arg]
_bedit_no_arg:

    // Allocate the editor buffer.
    lda #<EDIT_BUF_SIZE
    sta ALLOC_SIZE
    lda #>EDIT_BUF_SIZE
    sta ALLOC_SIZE+1
    scall(SYS_STR_ALLOC)
    jsr SYS_RS_PUSH_RV                // RS: [arg?, buf]

    // Cache the buffer handle so edit_grow can re-deref through it after a
    // GC-triggering alloc on overflow.
    lda RV
    sts(edit_buf_handle)
    lda RV+1
    sts(edit_buf_handle+1)

    // Init editor state.
    jsr SYS_RS_PEEK_W0
    jsr SYS_DEREF_W0_TO_W2            // W2 = buf payload
    lda W2
    sta W0
    lda W2+1
    sta W0+1
    lda #<EDIT_BUF_SIZE
    sta W2
    lda #>EDIT_BUF_SIZE
    sta W2+1
    lcall(edit_init)

    // If 1 arg given, copy text into buffer via edit_insert_char.
    // (Type was checked at entry; the arg handle sits at RS depth 1.)
    lds(edit_argc)
    beq _bedit_render_initial
    lda W1
    sta W0
    lda W1+1
    sta W0+1
    jsr SYS_DEREF_W0_TO_W2            // W2 = arg payload, A:X = O_LEN word
    sta B4                             // B4:B5 = remaining bytes (word)
    stx B5
    lda W2
    sta B2
    lda W2+1
    sta B3                             // B2:B3 = current src pointer
_bedit_copy:
    lda B4
    ora B5
    beq _bedit_render_initial
    ldy #0
    lda (B2),y
    lcall(edit_insert_char)
    // src++ (16-bit)
    inc B2
    bne !+
    inc B3
!:
    // remaining-- (16-bit)
    lda B4
    bne !+
    dec B5
!:
    dec B4
    bra(_bedit_copy)

_bedit_render_initial:
    jsr SYS_SCREEN_CLEAR
    lcall(edit_view_focus)
    lcall(edit_draw_screen)
    lds(edit_scr_x)
    sta SCREEN_COL
    lds(edit_scr_y)
    sta SCREEN_ROW

_bedit_loop:
    // Show cursor (reverse-video the cell at SCREEN_COL/ROW) before polling.
    // _bedit_after_key updates SCREEN_COL/ROW so the cursor reappears at the
    // post-edit position each time round.
    jsr SYS_SCREEN_SHOW_CURSOR

_bedit_poll:
    // The kernel's key wait: other tasks run (and may GC — hence scall)
    // while we wait, and only the focused task gets keys. A 0 "key" means
    // our desktop is back on screen after CTRL+SHIFT+C=: repaint it all.
    scall(SYS_KBD_GETCHAR)
    pha
    lcall(edit_rebase)                 // others may have run the GC
    pla

    // Hide the cursor before any redraw — key handlers that mutate the
    // buffer call edit_draw_line / edit_draw_screen, which overwrite cells
    // unconditionally; if the cursor's bit-7 is still set on a cell those
    // routines don't touch, it would linger as a stale highlight. Hiding
    // here keeps cell state in sync with the model.
    pha
    jsr SYS_SCREEN_HIDE_CURSOR
    pla
    bne _bedit_dispatch
    lda #$02                           // full-screen dirty
    sts(edit_dirty)
    ljmp(_bedit_after_key)

_bedit_dispatch:
    cmp #$85                           // F1 → save & exit
    bne !+
    ljmp(_bedit_save)
!:
    cmp #$86                           // F3 → cancel
    bne !+
    ljmp(_bedit_cancel)
!:
    // F5 (kill) is the only key that does NOT clear edit_clip_cut, so the
    // accumulating-cut behavior works. Handle it before the reset.
    cmp #$87                           // F5 → kill line
    bne !+
    lcall(edit_key_kill)
    ljmp(_bedit_after_key)
!:
    // Any other key resets clip_cut so the next F5 starts a fresh kill.
    pha
    lda #0
    sts(edit_clip_cut)
    pla
    cmp #$88                           // F7 → yank
    bne !+
    lcall(edit_key_yank)
    ljmp(_bedit_after_key)
!:
    cmp #$0D                           // RETURN
    beq _bedit_newline
    cmp #$14                           // INST/DEL → backspace
    beq _bedit_bs
    cmp #$11                           // CRSR-DOWN
    beq _bedit_down
    cmp #$91                           // SHIFT+CRSR-DOWN = up
    beq _bedit_up
    cmp #$1D                           // CRSR-RIGHT
    beq _bedit_right
    cmp #$9D                           // SHIFT+CRSR-RIGHT = left
    beq _bedit_left
    // Printable PETSCII: $20-$7E (ASCII) or $A0-$FE (graphics).
    cmp #$20
    bcc _bedit_ignore
    cmp #$7F
    bcc _bedit_insert
    cmp #$A0
    bcc _bedit_ignore
    cmp #$FF
    bcc _bedit_insert
_bedit_ignore:
    ljmp(_bedit_loop)

_bedit_insert:
    lcall(edit_insert_char)
    bra(_bedit_after_key)
_bedit_newline:
    lcall(edit_key_newline)
    bra(_bedit_after_key)
_bedit_bs:
    lcall(edit_key_bs)
    bra(_bedit_after_key)
_bedit_left:
    lcall(edit_key_left)
    bra(_bedit_after_key)
_bedit_right:
    lcall(edit_key_right)
    bra(_bedit_after_key)
_bedit_up:
    lcall(edit_key_up)
    bra(_bedit_after_key)
_bedit_down:
    lcall(edit_key_down)

_bedit_after_key:
    // edit_view_focus marks a one-line vertical scroll (dirty bit 2 / 3) or
    // a bigger jump (bit 1); a moved view_shift is a full redraw too.
    lds(edit_view_shift)
    pha
    lcall(edit_view_focus)
    pla
    ldy #edit_view_shift
    eor (SB),y
    beq !+
    lda #$02
!:
    ldy #edit_dirty
    ora (SB),y
    lsr                                // bit 0 out
    lsr                                // bit 1 → C
    bcc !+
    lcall(edit_draw_screen)
    bra(_bedit_update_cursor)
!:
    lsr                                // bit 2 → C, A = bit 3
    bcs !+                             // down: A = 0, rows up
    beq _bedit_check_line_dirty        // no scroll
!:
    lcall(edit_scroll_rows)            // up: A = 1, rows down
    lcall(edit_draw_current_line)
    bra(_bedit_update_cursor)
_bedit_check_line_dirty:
    lds(edit_dirty)
    lsr
    bcc _bedit_update_cursor
    lcall(edit_draw_current_line)
_bedit_update_cursor:
    lds(edit_scr_x)
    sta SCREEN_COL
    lds(edit_scr_y)
    sta SCREEN_ROW
    ljmp(_bedit_loop)

_bedit_save:
    jsr SYS_SCREEN_CLEAR
    // logical_size = (gap_start - buf_start) + (buf_end - gap_end)
    sec
    ldy #edit_gap_start
    lda (SB),y
    ldy #edit_buf_start
    sbc (SB),y
    sta B0
    ldy #edit_gap_start+1
    lda (SB),y
    ldy #edit_buf_start+1
    sbc (SB),y
    sta B1
    sec
    ldy #edit_buf_end
    lda (SB),y
    ldy #edit_gap_end
    sbc (SB),y
    sta B2
    ldy #edit_buf_end+1
    lda (SB),y
    ldy #edit_gap_end+1
    sbc (SB),y
    sta B3
    clc
    lda B0
    adc B2
    sta ALLOC_SIZE
    lda B1
    adc B3
    sta ALLOC_SIZE+1
    scall(SYS_STR_ALLOC)                  // RV = result handle
    jsr SYS_RS_PUSH_RV                 // RS: [arg?, buf, result]

    // That alloc may have run a GC compaction and MOVED the buffer: every
    // edit_* pointer is an absolute address into its payload. Re-derive
    // them from the handle (delta = current base - remembered base; the
    // seven pointer words are contiguous from edit_buf_start).
    ldws(edit_buf_handle, W0)
    jsr SYS_DEREF_W0_TO_W2             // W2 = current payload base
    sec
    ldy #edit_buf_start
    lda W2
    sbc (SB),y
    sta B0
    iny
    lda W2+1
    sbc (SB),y
    sta B1                             // B0:B1 = delta (0 if it didn't move)
    ldy #edit_buf_start
_bsv_rebase:
    clc
    lda (SB),y
    adc B0
    sta (SB),y
    iny
    lda (SB),y
    adc B1
    sta (SB),y
    iny
    cpy #edit_buf_start + 14           // buf_start .. view_start = 7 words
    bne _bsv_rebase

    // Copy logical content into result. No further allocations from here,
    // so the pointers are stable for the loop.
    jsr SYS_RS_PEEK_W0
    jsr SYS_DEREF_W0_TO_W2             // W2 = result payload
    lda W2
    sta W3
    lda W2+1
    sta W3+1

    // pre-gap [buf_start..gap_start)
    ldws(edit_buf_start, W0)
_bedit_save_pre:
    cmpws(W0, edit_gap_start)
    beq _bedit_save_post
    ldy #0
    lda (W0),y
    sta (W3),y
    inc W0
    bne !+
    inc W0+1
!:
    inc W3
    bne !+
    inc W3+1
!:
    bra(_bedit_save_pre)

_bedit_save_post:
    ldws(edit_gap_end, W0)
_bedit_save_post_loop:
    cmpws(W0, edit_buf_end)
    beq _bedit_finish
    ldy #0
    lda (W0),y
    sta (W3),y
    inc W0
    bne !+
    inc W0+1
!:
    inc W3
    bne !+
    inc W3+1
!:
    bra(_bedit_save_post_loop)

_bedit_finish:
    // RS: [arg?, buf, result] → return the result handle, drop the rest.
    jsr SYS_RS_POP_RV                  // RV = result
    jsr SYS_RS_POP_W0                  // drop buf
    lds(edit_argc)
    beq _bedit_ret_rv
    jsr SYS_RS_POP_W0                  // drop arg
_bedit_ret_rv:
    // Park the result in W0 BEFORE unlocking — the unlock repaints the
    // desktop (wm_refresh) and clobbers RV; W0 survives (V4').
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    scall(SYS_SCREEN_UNLOCK)
    locals_free(EDIT_STATE_SIZE)       // the dispatcher restores the caller's SB
    sec                                // carry set → W0 is a handle
    rts

_bedit_cancel:
    jsr SYS_SCREEN_CLEAR
    jsr SYS_RS_POP_W0                  // drop buf; RS: [arg?]
    lds(edit_argc)
    beq _bedit_cancel_empty
    // Return the original seed arg (rooted on RS at entry — the editor
    // loop clobbered W1 long ago).
    jsr SYS_RS_POP_RV                  // RV = arg
    bra(_bedit_ret_rv)
_bedit_cancel_empty:
    lda #0
    sta ALLOC_SIZE
    sta ALLOC_SIZE+1
    scall(SYS_STR_ALLOC)                  // RV = fresh ""
    bra(_bedit_ret_rv)


// -----------------------------------------------------------------------------
// edit_init — populate state for a freshly allocated empty buffer.
//   in:  W0 = buffer base address (heap object payload pointer)
//        W2 = buffer size in bytes (typically EDIT_BUF_SIZE)
//   out: gap covers the whole buffer; cursor at start; all flags clear;
//        clipboard empty.
//   clobbers: A, Y.
// -----------------------------------------------------------------------------
edit_init:
    lda W0
    sts(edit_buf_start)
    sts(edit_gap_start)
    sts(edit_line)
    sts(edit_view_start)
    lda W0+1
    sts(edit_buf_start+1)
    sts(edit_gap_start+1)
    sts(edit_line+1)
    sts(edit_view_start+1)

    clc
    lda W0
    adc W2
    sts(edit_buf_end)
    sts(edit_gap_end)
    sts(edit_pos)
    lda W0+1
    adc W2+1
    sts(edit_buf_end+1)
    sts(edit_gap_end+1)
    sts(edit_pos+1)

    lda #0
    sts(edit_view_shift)
    sts(edit_scr_x)
    sts(edit_scr_y)
    sts(edit_dirty)
    sts(edit_clip_cut)
    sts(edit_clip_len)
    rts


// -----------------------------------------------------------------------------
// edit_rebase — the buffer payload may have moved (realloc, or another task's
// GC while we waited for a key): shift the seven pointer words (buf_start ..
// view_start) by delta = current payload base - buf_start. No-op without a
// buffer handle (unit tests driving a hand-set buffer).
//   out: W2 = current payload base.   clobbers: A, Y, W0, W1.
// -----------------------------------------------------------------------------
edit_rebase:
    ldws(edit_buf_handle, W0)
    lda W0
    ora W0+1
    bne !+
    rts
!:
    jsr SYS_DEREF_W0_TO_W2           // W2 = current payload base
    sec
    ldy #edit_buf_start
    lda W2
    sbc (SB),y
    sta W1
    iny
    lda W2+1
    sbc (SB),y
    sta W1+1                         // W1 = delta
    ldy #edit_buf_start
_eg_rebase:
    clc
    lda (SB),y
    adc W1
    sta (SB),y
    iny
    lda (SB),y
    adc W1+1
    sta (SB),y
    iny
    cpy #edit_buf_start + 14
    bne _eg_rebase
    rts

// -----------------------------------------------------------------------------
// edit_grow — extend the buffer by EDIT_BUF_GROW_BY bytes via SYS_HEAP_REALLOC.
//
// The kernel grows the buffer in place when it is the topmost heap block (the
// usual case: nothing allocates during an edit session) and falls back to
// carve-and-copy when something else — another task, typically — has
// allocated above it. Either way the handle stays put; the payload may move
// and the realloc may run the GC, which may also move this code (hence
// scall). After the call every editor pointer is rebased through the handle,
// then the post-gap text is shifted up by GROW_BY to widen the gap.
//
//   in:  buffer is gap-full (caller already detected gap_start == gap_end).
//   out: gap is GROW_BY bytes wide, post-gap content shifted up, all editor
//        pointers rebased onto the (possibly moved) payload.
//        Silent no-op when the heap cannot supply the bytes — the caller
//        drops the char; an editor must not OOM-panic the user's text away —
//        or when there is no buffer handle (unit tests driving a hand-set
//        buffer).
//   clobbers: A, X, Y, W0, W1, W2, W3.
// -----------------------------------------------------------------------------
edit_grow:
    ldws(edit_buf_handle, W0)
    lda W0
    ora W0+1
    bne _eg_have_handle
    rts
_eg_have_handle:
    jsr SYS_RS_PUSH_W0               // RS: [.., buf] — realloc pops it
    // ALLOC_SIZE = new payload size = (H_SIZE - O_HEADER) + GROW_BY
    ldy #H_SIZE
    clc
    lda (W0),y
    adc #<(EDIT_BUF_GROW_BY - O_HEADER)
    sta ALLOC_SIZE
    iny
    lda (W0),y
    adc #>(EDIT_BUF_GROW_BY - O_HEADER)
    sta ALLOC_SIZE+1
    scall(SYS_HEAP_REALLOC)          // A = 1 grown, 0 refused
    tax
    bne _eg_grown
    rts
_eg_grown:
    lcall(edit_rebase)               // W2 = current payload base

    // ---- O_LEN (capacity, as alloc wrote it) += GROW_BY. The header sits
    // O_HEADER bytes below the payload base. ----
    sec
    lda W2
    sbc #O_HEADER
    sta W0
    lda W2+1
    sbc #0
    sta W0+1
    ldy #O_LEN
    clc
    lda (W0),y
    adc #<EDIT_BUF_GROW_BY
    sta (W0),y
    iny
    lda (W0),y
    adc #>EDIT_BUF_GROW_BY
    sta (W0),y

    // ---- Reverse-copy [gap_end .. buf_end) up by GROW_BY bytes. ----
    // We walk W2 down from buf_end (exclusive) toward gap_end (exclusive),
    // copying each byte to W3 = W2 + GROW_BY. dst = W2+GROW_BY computed
    // incrementally by decrementing alongside W2.
    ldws(edit_buf_end, W2)
    clc
    lda W2
    adc #<EDIT_BUF_GROW_BY
    sta W3
    lda W2+1
    adc #>EDIT_BUF_GROW_BY
    sta W3+1
_eg_shift:
    cmpws(W2, edit_gap_end)          // stop when W2 == gap_end
    beq _eg_shift_done
    // Decrement W2, W3.
    lda W2
    bne !+
    dec W2+1
!:
    dec W2
    lda W3
    bne !+
    dec W3+1
!:
    dec W3
    ldy #0
    lda (W2),y
    sta (W3),y
    bra(_eg_shift)
_eg_shift_done:

    // ---- buf_end += GROW_BY; gap_end += GROW_BY. ----
    ldy #edit_buf_end
    clc
    lda (SB),y
    adc #<EDIT_BUF_GROW_BY
    sta (SB),y
    iny
    lda (SB),y
    adc #>EDIT_BUF_GROW_BY
    sta (SB),y
    ldy #edit_gap_end
    clc
    lda (SB),y
    adc #<EDIT_BUF_GROW_BY
    sta (SB),y
    iny
    lda (SB),y
    adc #>EDIT_BUF_GROW_BY
    sta (SB),y
    rts


// -----------------------------------------------------------------------------
// edit_gap_move — shift the gap so that pos is at the gap boundary. Either
// gap_end advances down to pos (gap moves right) or gap_start retreats up to
// pos (gap moves left). After return, pos == gap_end (caller's invariant for
// inserts) and the gap is at the cursor.
//
// Algorithm (6502 port of Admiral's edit__gap_move):
//   while NOT (gap_start == pos OR gap_end == pos):
//     if gap_end < pos:                  // pos is to the right of the gap
//       *gap_start = *gap_end; gap_start++; gap_end++
//     else if gap_start > pos:           // pos is to the left of the gap
//       gap_start--; gap_end--; *gap_end = *gap_start
//
//   clobbers: A, X, Y, W0, W1, W2.
// -----------------------------------------------------------------------------
edit_gap_move:
    // Load gap_start → W0, gap_end → W1, pos → W2 for fast indirect access
    // and compares.
    ldws(edit_gap_start, W0)
    ldws(edit_gap_end, W1)
    ldws(edit_pos, W2)
    // view_start <= pos is behind the gap only when the gap is about to move
    // right over it: those bytes slide down by the gap size, so view_start
    // := gap_start + (view_start - gap_end).
    ldy #edit_view_start
    sec
    lda (SB),y
    sbc W1
    tax
    iny
    lda (SB),y
    sbc W1+1
    bcc _egm_loop                    // view_start < gap_end: stays put
    pha
    clc
    txa
    adc W0
    dey
    sta (SB),y
    iny
    pla
    adc W0+1
    sta (SB),y

_egm_loop:
    // Compare W1 (gap_end) vs W2 (pos). If W1 < W2 → move right.
    lda W1+1
    cmp W2+1
    bcc _egm_right
    bne _egm_check_left
    lda W1
    cmp W2
    bcc _egm_right
_egm_check_left:
    // Compare W0 (gap_start) vs W2 (pos). If W0 > W2 → move left.
    lda W0+1
    cmp W2+1
    bcc _egm_done
    bne _egm_left_yes
    lda W0
    cmp W2
    bcc _egm_done
    beq _egm_done
_egm_left_yes:
    // Move gap left: W0--; W1--; *W1 = *W0.
    lda W0
    bne !+
    dec W0+1
!:
    dec W0
    lda W1
    bne !+
    dec W1+1
!:
    dec W1
    ldy #0
    lda (W0),y
    sta (W1),y
    bra(_egm_loop)

_egm_right:
    // *W0 = *W1; W0++; W1++.
    ldy #0
    lda (W1),y
    sta (W0),y
    inc W0
    bne !+
    inc W0+1
!:
    inc W1
    bne !+
    inc W1+1
!:
    bra(_egm_loop)

_egm_done:
    // Write W0/W1 back; pos = W1 (= gap_end after move).
    stws(W0, edit_gap_start)
    lda W1
    sts(edit_gap_end)
    sts(edit_pos)
    lda W1+1
    sts(edit_gap_end+1)
    sts(edit_pos+1)
    rts


// -----------------------------------------------------------------------------
// edit_insert_char — insert one byte at cursor. Gap shrinks by 1.
//   in:  A = byte to insert
//   out: gap_start advanced by 1; pos = gap_end (still); buffer logical len += 1.
//        If gap is full (gap_start == gap_end), the call is a silent no-op
//        (matches Admiral's "buffer full" semantics).
//   clobbers: A, X, Y, W0, W1, W2, W3, B0.
// -----------------------------------------------------------------------------
edit_insert_char:
    pha                          // save char
    cmpss(edit_gap_start, edit_gap_end)
    bne _eic_have_room
    // Gap collapsed — buffer full. Try to grow it by EDIT_BUF_GROW_BY bytes.
    // edit_grow may refuse (heap full, or no buffer handle), in which case
    // the gap stays empty and we silently drop the char — same fail-safe
    // behaviour as before grow existed.
    lcall(edit_grow)
    cmpss(edit_gap_start, edit_gap_end)
    bne _eic_have_room
    pla                          // discard saved char (grow refused)
    rts
_eic_have_room:
    lcall(edit_gap_move)

    // *gap_start = saved char; gap_start++.
    ldws(edit_gap_start, W0)
    pla
    sta B0                       // save char
    ldy #0
    sta (W0),y

    // Mark current line dirty; mark whole screen dirty if char was newline.
    lds(edit_dirty)
    ora #$01
    sts(edit_dirty)
    lda B0
    cmp #$0D
    bne _eic_inc
    lds(edit_dirty)
    ora #$02
    sts(edit_dirty)
_eic_inc:
    incws(edit_gap_start)
    rts


// -----------------------------------------------------------------------------
// edit_remove_char — forward delete one byte at cursor (DEL key). Gap grows
// by 1. No-op if cursor is already at end-of-buffer.
//   clobbers: A, X, Y, W0, W1, W2, B0.
// -----------------------------------------------------------------------------
edit_remove_char:
    // No-op if pos == buf_end (nothing to delete to the right).
    cmpss(edit_pos, edit_buf_end)
    bne _erc_proceed
    rts
_erc_proceed:
    lcall(edit_gap_move)
    // After move, pos == gap_end. Read the byte we're about to swallow into
    // the gap so we can detect newline → full-screen dirty.
    ldws(edit_gap_end, W0)
    ldy #0
    lda (W0),y
    sta B0

    lds(edit_dirty)
    ora #$01
    sts(edit_dirty)
    lda B0
    cmp #$0D
    bne _erc_inc
    lds(edit_dirty)
    ora #$02
    sts(edit_dirty)
_erc_inc:
    incws(edit_gap_end)
    incws(edit_pos)
    rts


// -----------------------------------------------------------------------------
// edit_bol — find the start of the line containing W0. Walks backward from
// W0 until either buf_start or a newline at W0[-1].
//   in:  W0 = pointer (somewhere in the buffer)
//   out: W0 = pointer to first char of that line (or buf_start if W0 was
//        already on the first line).
//   clobbers: A, Y.
//
// Note: gap-aware. If W0 == gap_end, treat it as gap_start for the walk
// (i.e., the byte "before" gap_end is the byte before gap_start).
// -----------------------------------------------------------------------------
edit_bol:
    // If W0 == gap_end, jump to gap_start (cross the gap leftward).
    cmpws(W0, edit_gap_end)
    bne _ebol_walk
    // W0 is at gap_end. If gap_start == buf_start, we're at line 0.
    cmpss(edit_gap_start, edit_buf_start)
    bne _ebol_to_gap_start
    // gap_start == buf_start: copy buf_start into W0 (already at it logically).
    ldws(edit_buf_start, W0)
    rts
_ebol_to_gap_start:
    ldws(edit_gap_start, W0)
_ebol_walk:
    // Gap-transparent: if W0 == gap_end, hop to gap_start. The byte just
    // before gap_start is the logical predecessor of the byte at gap_end;
    // without this hop the dec below walks INTO the gap and reads stale
    // bytes, producing a bogus line_ptr that _evf_window then chases
    // forever (BS-then-RIGHT hang).
    cmpws(W0, edit_gap_end)
    bne !+
    ldws(edit_gap_start, W0)
!:
    // While W0 != buf_start AND *(W0-1) != '\n', W0--.
    cmpws(W0, edit_buf_start)
    beq _ebol_done
    // Decrement W0 by 1, then read *W0 (= the char that was at W0-1 before).
    lda W0
    bne !+
    dec W0+1
!:
    dec W0
    ldy #0
    lda (W0),y
    cmp #$0D
    bne _ebol_walk
    // *W0 is a newline → the line starts at W0+1. Step forward.
    inc W0
    bne !+
    inc W0+1
!:
    // If W0 == gap_start, jump to gap_end (cross the gap rightward).
    cmpws(W0, edit_gap_start)
    bne _ebol_done
    ldws(edit_gap_end, W0)
_ebol_done:
    rts


// -----------------------------------------------------------------------------
// edit_eol — find the end of the line containing W0. Walks forward until
// either buf_end or *W0 == '\n'.
//   in:  W0 = pointer
//   out: W0 = pointer to the newline (or buf_end if line is the last and
//        unterminated).
//   clobbers: A, Y.
// -----------------------------------------------------------------------------
edit_eol:
    // If W0 == gap_start, jump to gap_end first.
    cmpws(W0, edit_gap_start)
    bne _eeol_loop
    ldws(edit_gap_end, W0)
_eeol_loop:
    // If W0 == buf_end, done.
    cmpws(W0, edit_buf_end)
    beq _eeol_done
    ldy #0
    lda (W0),y
    cmp #$0D
    beq _eeol_done
    inc W0
    bne !+
    inc W0+1
!:
    // After increment, if W0 == gap_start, jump to gap_end.
    cmpws(W0, edit_gap_start)
    bne _eeol_loop
    ldws(edit_gap_end, W0)
    bra(_eeol_loop)
_eeol_done:
    rts


// -----------------------------------------------------------------------------
// edit_prevline — return start of the line *before* the line containing W0.
// If already on line 0, W0 is left at buf_start.
//   in:  W0 = pointer
//   out: W0 = previous line start (or buf_start)
// -----------------------------------------------------------------------------
edit_prevline:
    lcall(edit_bol)
    // If W0 == buf_start, we're at line 0 — done.
    cmpws(W0, edit_buf_start)
    beq _eprev_done
    // W0 currently points at a line-start. Step back over the newline that
    // ended the previous line, then bol() again. Full 16-bit compare
    // against gap_end — a low-byte-only check mis-fired whenever a
    // line-start shared its low byte with gap_end.
    cmpws(W0, edit_gap_end)
    bne _eprev_dec
    // W0 == gap_end → cross the gap leftward.
    ldws(edit_gap_start, W0)
_eprev_dec:
    lda W0
    bne !+
    dec W0+1
!:
    dec W0
    lcall(edit_bol)
_eprev_done:
    rts


// -----------------------------------------------------------------------------
// edit_nextline — return start of the line *after* the line containing W0.
// If already on the last line, W0 is left at buf_end.
//   in:  W0 = pointer
//   out: W0 = next line start (or buf_end). X preserved.
// -----------------------------------------------------------------------------
edit_nextline:
    lcall(edit_eol)
    // If W0 == buf_end, no next line.
    cmpws(W0, edit_buf_end)
    beq _enext_done
    // *W0 is a newline (eol stops on '\n' or buf_end). Step past it.
    inc W0
    bne !+
    inc W0+1
!:
    // After step, if W0 == gap_start, cross the gap.
    cmpws(W0, edit_gap_start)
    bne _enext_done
    ldws(edit_gap_end, W0)
_enext_done:
    rts


// -----------------------------------------------------------------------------
// _edit_advance_w0 — increment W0 by 1, crossing the gap if W0 lands on
// gap_start. Internal helper used by render and key handlers.
//   in:  W0 = pointer
//   out: W0 advanced
//   clobbers: A, Y. (X preserved.)
// -----------------------------------------------------------------------------
_edit_advance_w0:
    inc W0
    bne !+
    inc W0+1
!:
    cmpws(W0, edit_gap_start)
    bne _eaw0_done
    ldws(edit_gap_end, W0)
_eaw0_done:
    rts


// -----------------------------------------------------------------------------
// edit_draw_line — render one logical line to a screen row.
//   in:  W0 = buffer pointer, start of line. May straddle the gap, and may
//        sit on gap_start.
//        A  = screen row (0..SCREEN_ROWS-1).
//   out: W0 advanced past the trailing newline (or to buf_end if line was
//        unterminated).
//   clobbers: A, X, Y, W1, W2, W3, B0, B4, B5.
//
// One pass over the line with B0 = the char's screen column, starting at
// -view_shift: only columns 0..39 are stored (long lines clip at the right
// edge, B0 stops at 40). The gap/end pointers are copied to ZP first (W1 =
// gap_start, W3 = gap_end, B4:B5 = buf_end) — this loop runs ~1000 times a
// screen, so no lcall and no (SB),y in it.
// -----------------------------------------------------------------------------
edit_draw_line:
    jsr SYS_SCR_ROW_W2_A            // W2 = SCREEN_BASE + row*40
    ldws(edit_gap_start, W1)
    ldws(edit_gap_end, W3)
    ldws(edit_buf_end, B4)
    lds(edit_view_shift)
    eor #$FF
    sta B0
    inc B0                          // B0 = -view_shift
    ldx #0                          // X = 1 once past the newline
    beq _edl_hop                    // (always) W0 on gap_start → gap_end
_edl_loop:
    lda W0
    cmp B4
    bne !+
    lda W0+1
    cmp B5
    beq _edl_eol                    // buf_end
!:
    ldy #0
    lda (W0),y
    cmp #$0D
    beq _edl_eol_nl
    ldy B0
    cpy #SCREEN_COLS
    beq _edl_next                   // past the right edge: stay at 40
    bcs _edl_inc                    // left of the view (negative column)
    jsr SYS_PETSCII_TO_SCREEN
    ldy B0
    sta (W2),y
_edl_inc:
    inc B0
_edl_next:
    inc W0
    bne _edl_hop
    inc W0+1
_edl_hop:
    lda W0
    cmp W1
    bne !+
    lda W0+1
    cmp W1+1
    bne !+
    lda W3
    sta W0
    lda W3+1
    sta W0+1
!:
    txa
    beq _edl_loop
    rts
_edl_eol_nl:
    inx                             // step over the '\r' after the fill
_edl_eol:
    ldy B0                          // blank the rest of the row
    cpy #SCREEN_COLS+1
    bcc _edl_fill
    ldy #0                          // line ended left of the view
_edl_fill:
    cpy #SCREEN_COLS
    bcs _edl_filled
    lda #$20
    sta (W2),y
    iny
    bne _edl_fill                   // (always)
_edl_filled:
    txa
    bne _edl_next
    rts


// _edl_at_line_end — Carry set if W0 is at end of line (buf_end or '\r').
//   in:  W0
//   out: C=1 if at line end, C=0 otherwise.
//   clobbers: A, Y.
_edl_at_line_end:
    cmpws(W0, edit_buf_end)
    beq _ell_yes
    ldy #0
    lda (W0),y
    cmp #$0D
    beq _ell_yes
    clc
    rts
_ell_yes:
    sec
    rts


// -----------------------------------------------------------------------------
// edit_draw_screen — render `view_start` onward into the full 25 rows.
//   in:  edit_view_start, edit_view_shift, gap pointers.
//   out: dirty flags cleared.
//   clobbers: A, X, Y, W0, W2, B0, B2.
// -----------------------------------------------------------------------------
edit_draw_screen:
    ldws(edit_view_start, W0)
    ldx #0                            // X = current row
_eds_loop:
    cpx #SCREEN_ROWS
    bcs _eds_done
    stx B2
    txa
    lcall(edit_draw_line)
    ldx B2
    inx
    bra(_eds_loop)
_eds_done:
    lda #0
    sts(edit_dirty)
    rts


// -----------------------------------------------------------------------------
// edit_draw_current_line — render only the line at edit_line, on row scr_y.
// -----------------------------------------------------------------------------
edit_draw_current_line:
    ldws(edit_line, W0)             // (edit_draw_line hops a gap_start W0)
    lds(edit_scr_y)
    lcall(edit_draw_line)
    lda #0
    sts(edit_dirty)
    rts


// -----------------------------------------------------------------------------
// edit_line_ptr_and_col_to_ptr — walk forward from line start by `col`
// chars, stopping early at newline or buf_end.
//   in:  W0 = line start, B0 = target column
//   out: W0 = pointer to the char at that column (or line/buf end)
//   clobbers: A, X, Y.
// -----------------------------------------------------------------------------
edit_line_ptr_and_col_to_ptr:
    ldx B0
_eltp_loop:
    cpx #0
    beq _eltp_done
    lcall(_edl_at_line_end)          // C=1 if at line end
    bcs _eltp_done
    lcall(_edit_advance_w0)
    dex
    bra(_eltp_loop)
_eltp_done:
    rts


// -----------------------------------------------------------------------------
// edit_view_focus — recompute scr_x / scr_y / view_shift / view_start so the
// cursor is visible. Called after every key handler that moves edit_pos.
//
// Steps:
//   1. line_ptr = bol(pos)
//   2. col = chars from line_ptr to pos
//   3. Clamp view_shift so col is in [view_shift, view_shift + SCREEN_COLS).
//      scr_x = col - view_shift.
//   4. If line_ptr is before view_start: view_start = line_ptr, scr_y = 0.
//   5. Else walk view_start forward up to SCREEN_ROWS lines counting rows
//      until line_ptr is in the window; if not found, advance view_start
//      one line at a time and retry.
//
//   clobbers: A, X, Y, W0, W2, B0.
// -----------------------------------------------------------------------------
edit_view_focus:
    // line_ptr = bol(pos)
    ldws(edit_pos, W0)
    lcall(edit_bol)
    stws(W0, edit_line)

    // For the col walk only: if W0 == gap_start, hop to gap_end. Same
    // logical position, but on the right side of the gap. Without this,
    // an empty buffer (or any line that starts at the gap boundary) makes
    // the col loop walk through gap bytes one at a time, giving
    // B0 = (buffer_size mod 256) and parking the cursor in nonsense
    // columns. We don't update edit_line here — _evf_window walks via
    // edit_nextline from view_start (which lives on the buf_start side
    // of the boundary), so edit_line must stay there to be findable.
    cmpws(W0, edit_gap_start)
    bne _evf_col_init
    ldws(edit_gap_end, W0)
_evf_col_init:
    // col = chars from line_ptr to pos, walking forward.
    lda #0
    sta B0
_evf_col_loop:
    cmpws(W0, edit_pos)
    beq _evf_col_done
    inc B0
    lcall(_edit_advance_w0)
    bra(_evf_col_loop)
_evf_col_done:
    // Adjust view_shift so col is in [view_shift, view_shift + SCREEN_COLS).
    lda B0
    cmps(edit_view_shift)
    bcs _evf_check_right
    sts(edit_view_shift)             // col < view_shift → snap left (A = col)
    bra(_evf_set_scr_x)
_evf_check_right:
    sec
    lda B0
    ldy #edit_view_shift
    sbc (SB),y
    cmp #SCREEN_COLS
    bcc _evf_set_scr_x
    sec
    lda B0
    sbc #SCREEN_COLS - 1
    sts(edit_view_shift)
_evf_set_scr_x:
    sec
    lda B0
    ldy #edit_view_shift
    sbc (SB),y
    sts(edit_scr_x)

    // Vertical: if line_ptr < view_start, snap view_start = line_ptr.
    ldws(edit_view_start, W2)
    ldy #edit_line+1
    lda (SB),y
    cmp W2+1
    bcc _evf_snap_up
    bne _evf_window
    dey
    lda (SB),y
    cmp W2
    bcs _evf_window
_evf_snap_up:
    // One line up (nextline(line_ptr) == view_start) is a scroll; more is
    // a full redraw.
    ldws(edit_line, W0)
    lcall(edit_nextline)
    ldx #$08
    cmpws(W0, edit_view_start)
    beq !+
    ldx #$02
!:
    lcall(_evf_mark)
    movss(edit_line, edit_view_start)
    lda #0
    sts(edit_scr_y)
    rts

_evf_window:
    // Walk view_start forward up to SCREEN_ROWS, looking for line_ptr.
    ldws(edit_view_start, W0)
    ldx #0
_evf_window_step:
    // If W0 == line_ptr, found.
    cmpws(W0, edit_line)
    beq _evf_window_found
    cpx #SCREEN_ROWS - 1
    bcs _evf_advance_view            // not in window → scroll down 1
    lcall(edit_nextline)
    inx
    bra(_evf_window_step)
_evf_window_found:
    txa
    sts(edit_scr_y)
    rts
_evf_advance_view:
    ldx #$04                         // first line down: a scroll
    lds(edit_dirty)
    and #$04
    beq !+
    ldx #$02                         // the second: full redraw
!:
    lcall(_evf_mark)
    ldws(edit_view_start, W0)
    lcall(edit_nextline)
    stws(W0, edit_view_start)
    bra(_evf_window)


// _evf_mark — edit_dirty |= X. Clobbers A, Y.
_evf_mark:
    txa
    ldy #edit_dirty
    ora (SB),y
    sta (SB),y
    rts


// -----------------------------------------------------------------------------
// edit_scroll_rows — move screen rows 1..24 up one (A = 0) or rows 0..23
// down one (A != 0). The row that opens keeps its old content: the caller
// redraws it. ~13k cycles against ~110k for a full redraw.
//   clobbers: A, X, Y, W2, W3, B0, B1.
// -----------------------------------------------------------------------------
edit_scroll_rows:
    tax
    bne _esr_down
    lda #<SCREEN_BASE                // dst = row 0, src = dst + 40
    sta W2
    lda #>SCREEN_BASE
    sta W2+1
    lda #SCREEN_COLS
    ldy #0
    beq _esr_go                      // (always)
_esr_down:
    lda #<(SCREEN_BASE + (SCREEN_ROWS-1)*SCREEN_COLS)
    sta W2                           // dst = row 24, src = dst - 40
    lda #>(SCREEN_BASE + (SCREEN_ROWS-1)*SCREEN_COLS)
    sta W2+1
    lda #<(-SCREEN_COLS)
    ldy #$FF
_esr_go:
    sta B0                           // B0:B1 = step
    sty B1
    ldx #SCREEN_ROWS-1
_esr_row:
    clc
    lda W2
    adc B0
    sta W3
    lda W2+1
    adc B1
    sta W3+1
    ldy #SCREEN_COLS-1
!:
    lda (W3),y
    sta (W2),y
    dey
    bpl !-
    lda W3
    sta W2
    lda W3+1
    sta W2+1
    dex
    bne _esr_row
    rts


// -----------------------------------------------------------------------------
// edit_key_left — move cursor one byte left. Crosses gap and line breaks.
//   No-op if already at logical position 0. Returns C=1 if it moved, C=0 if
//   it didn't — edit_key_bs uses this to skip the trailing remove_char.
//
// At logical 0 means either (a) pos == buf_start, or (b) pos == gap_end AND
// gap_start == buf_start (the gap covers the whole prefix; cursor is on the
// right side of the gap but logically at position 0). In the no-move case
// we must NOT mutate pos — leaving it at gap_end vs flipping to gap_start
// both represent the same logical position, but downstream code reads pos
// directly and assumes its representation is stable across no-op moves.
// -----------------------------------------------------------------------------
edit_key_left:
    // Case (a): pos == buf_start → already at logical 0.
    cmpss(edit_pos, edit_buf_start)
    beq _ekl_no_move
    // Case (b): pos == gap_end. Check whether anything sits before the gap.
    cmpss(edit_pos, edit_gap_end)
    bne _ekl_dec
    // pos == gap_end. If gap_start == buf_start, prefix is empty → logical 0.
    cmpss(edit_gap_start, edit_buf_start)
    beq _ekl_no_move
    // pos at gap_end with non-empty prefix: hop to gap_start, then decrement.
    movss(edit_gap_start, edit_pos)
_ekl_dec:
    decws(edit_pos)
    sec
    rts
_ekl_no_move:
    clc
    rts


// -----------------------------------------------------------------------------
// edit_key_right — move cursor one byte right. Crosses gap and line breaks.
//   No-op if already at buf_end.
// -----------------------------------------------------------------------------
edit_key_right:
    cmpss(edit_pos, edit_buf_end)
    beq _ekr_done
    // If pos == gap_start, jump to gap_end first.
    cmpss(edit_pos, edit_gap_start)
    bne _ekr_inc
    movss(edit_gap_end, edit_pos)
_ekr_inc:
    incws(edit_pos)
    // After increment, if pos == gap_start, hop over the gap.
    cmpss(edit_pos, edit_gap_start)
    bne _ekr_done
    movss(edit_gap_end, edit_pos)
_ekr_done:
    rts


// -----------------------------------------------------------------------------
// edit_key_up — move cursor to the same column on the previous line, or
// clamp to end-of-prev-line if shorter. No-op if already on first line.
// -----------------------------------------------------------------------------
edit_key_up:
    // line_ptr = prevline(line_ptr)
    ldws(edit_line, W0)
    lcall(edit_prevline)
    stws(W0, edit_line)

    // col = scr_x + view_shift; pos = line_ptr advanced by col chars.
    clc
    lds(edit_scr_x)
    ldy #edit_view_shift
    adc (SB),y
    sta B0
    lcall(edit_line_ptr_and_col_to_ptr)
    stws(W0, edit_pos)
    rts


// -----------------------------------------------------------------------------
// edit_key_down — move cursor to next line. No-op if already on last line.
// -----------------------------------------------------------------------------
edit_key_down:
    // If eol(pos) == buf_end, we're on the last line — bail.
    ldws(edit_pos, W0)
    lcall(edit_eol)
    cmpws(W0, edit_buf_end)
    beq _ekd_done
    ldws(edit_line, W0)
    lcall(edit_nextline)
    stws(W0, edit_line)

    clc
    lds(edit_scr_x)
    ldy #edit_view_shift
    adc (SB),y
    sta B0
    lcall(edit_line_ptr_and_col_to_ptr)
    stws(W0, edit_pos)
_ekd_done:
    rts


// -----------------------------------------------------------------------------
// edit_key_bs — backspace: move left, then forward-delete. If left was a
// no-op (we were already at logical 0) skip the delete — otherwise we'd
// remove the first character of the buffer.
// -----------------------------------------------------------------------------
edit_key_bs:
    lcall(edit_key_left)
    bcc _ekbs_done
    lcall(edit_remove_char)
_ekbs_done:
    rts


// -----------------------------------------------------------------------------
// Clipboard: EDIT_CLIP_CAP bytes + length byte inside the SB state block.
// Lives for one EDIT() session (edit_init clears it).
//
// _clip_append — append A to the clipboard if there is room.
//   clobbers: A, X, Y.
// -----------------------------------------------------------------------------
_clip_append:
    tax                              // X = byte
    lds(edit_clip_len)
    cmp #EDIT_CLIP_CAP
    bcs _ca_full
    clc
    adc #edit_clip_buf
    tay                              // Y = offset of clip[len]
    txa
    sta (SB),y
    incs(edit_clip_len)
_ca_full:
    rts


// -----------------------------------------------------------------------------
// edit_key_kill — kill from cursor to end-of-line into the clipboard.
// Behavior:
//   - If `edit_clip_cut` is 0, the clipboard is overwritten (fresh kill).
//   - If 1 (set on the previous keypress that was also a kill), the new
//     content is appended to the clipboard.
//   - If the cursor is already at end-of-line, kill the trailing newline.
//   - Sets `edit_clip_cut = 1` on the way out so the next kill appends.
//
// Caller is responsible for marking edit_clip_cut = 0 on any non-kill key
// (the main dispatcher does this).
// -----------------------------------------------------------------------------
edit_key_kill:
    // If edit_clip_cut == 0, reset clip length first.
    lds(edit_clip_cut)
    bne _ekk_have_clip
    lda #0
    sts(edit_clip_len)
_ekk_have_clip:
    // Find EOL of current line. W0 = pos initially.
    ldws(edit_pos, W0)
    lcall(edit_eol)
    // If pos == eol → kill the newline char (1 byte) instead.
    cmpws(W0, edit_pos)
    bne _ekk_loop
    // pos == eol: at end of line. Kill the '\r' (or no-op if at buf_end).
    cmpss(edit_pos, edit_buf_end)
    bne _ekk_kill_nl
    rts
_ekk_kill_nl:
    lda #$0D
    lcall(_clip_append)
    lcall(edit_remove_char)
    bra(_ekk_set_flag)

_ekk_loop:
    // Walk: while pos < eol, append *pos to clip and remove_char. The line
    // end shifts as remove_char fires, so re-test at-line-end each round.
    ldws(edit_pos, W0)
    lcall(_edl_at_line_end)
    bcs _ekk_set_flag
    // Read char at pos (cross gap if needed).
    cmpss(edit_pos, edit_gap_start)
    bne _ekk_read
    // pos is at gap_start: actual byte is at gap_end.
    ldws(edit_gap_end, W0)
    bra(_ekk_read_w0)
_ekk_read:
    ldws(edit_pos, W0)
_ekk_read_w0:
    ldy #0
    lda (W0),y
    lcall(_clip_append)
    lcall(edit_remove_char)
    bra(_ekk_loop)
_ekk_set_flag:
    lda #1
    sts(edit_clip_cut)
    rts


// -----------------------------------------------------------------------------
// edit_key_newline — insert '\r' at cursor and copy the leading whitespace of
// the previous line as auto-indent.
//
// After edit_insert_char('\r'), edit_line still references the OLD line in
// pre-gap. We walk it forward, copying spaces until we hit gap_start (which
// now holds the just-inserted '\r' at gap_start - 1) or a non-space byte.
//
// Edge case: when the cursor was at column 0 of a line that lives in
// post-gap, edit_line == gap_end. The line "above" the new cursor is then
// the freshly-inserted empty line, so we skip auto-indent entirely.
// -----------------------------------------------------------------------------
edit_key_newline:
    lda #$0D
    lcall(edit_insert_char)          // clobbers W0..W3

    // W0 = start of the line the '\r' (at gap_start - 1) ended. Not
    // edit_line: the gap move may have slid that line's bytes. At column 0
    // that line is empty (W0 = the '\r' itself): no indent.
    ldws(edit_gap_start, W0)
    lda W0
    bne !+
    dec W0+1
!:
    dec W0
    lcall(edit_bol)
_eknl_loop:
    // Stop if W0 reaches gap_start (the '\r' we just inserted lives at
    // gap_start - 1, so stepping further would cross into gap content).
    cmpws(W0, edit_gap_start)
    beq _eknl_done
    ldy #0
    lda (W0),y
    cmp #$20
    bne _eknl_done
    // *W0 is a space. Save W0 across edit_insert_char (which clobbers it),
    // insert ' ', restore W0, advance.
    lda W0
    pha
    lda W0+1
    pha
    lda #$20
    lcall(edit_insert_char)
    pla
    sta W0+1
    pla
    sta W0
    inc W0
    bne _eknl_loop
    inc W0+1
    bra(_eknl_loop)
_eknl_done:
    rts


// -----------------------------------------------------------------------------
// edit_key_yank — insert the clipboard contents at cursor.
//   No-op if clip is empty.
// -----------------------------------------------------------------------------
edit_key_yank:
    ldx #0
_eky_loop:
    txa
    cmps(edit_clip_len)
    bcs _eky_done                    // X >= len → done (covers empty clip)
    txa
    pha                              // save loop counter (insert clobbers X)
    clc
    adc #edit_clip_buf
    tay
    lda (SB),y                       // clip[X]
    lcall(edit_insert_char)
    pla
    tax
    inx
    bra(_eky_loop)
_eky_done:
    rts
