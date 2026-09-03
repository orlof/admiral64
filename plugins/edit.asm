// -----------------------------------------------------------------------------
// plugins/edit.asm — EDIT() as a disk-loaded v2 TYPE_CODE plugin.
//
// Usage from Admiral:   EDIT = LOAD("EDIT")
//                       S = EDIT()          empty buffer
//                       S = EDIT(TEXT)      pre-loaded buffer
// F1 saves and returns the buffer; F3 cancels and returns the original arg
// (or ""). Body = src edit core + the old builtin_edit driver, ported to
// the v2 CODE ABI (args in W1, argc in B6, carry-set handle return).
//
// See plugins/sort.asm for the plugin rules (SYS_*-only kernel access, no
// 8-bit refs to internal labels).
// -----------------------------------------------------------------------------
#import "defs.asm"
#import "sys.inc"

.const EDIT_BUF_SIZE     = 1024     // initial allocation
.const EDIT_BUF_GROW_BY  = 1024     // grow increment per overflow

.var pbase = $1000
.if (cmdLineVars.containsKey("base")) .eval pbase = cmdLineVars.get("base").asNumber()

* = pbase "Plugin"

plugin_base:
    jsr SYS_RELOC
    .word plugin_base                 // +3 linked_base (rewritten on move)
    .word fixup_table - plugin_base   // +5 fixup-table offset (relative: PIC)

// --- entry (= base+7): CODE ABI — B6 = argc (0..1), W1 = seed STR ---------
entry:
    lda B6
    cmp #2
    bcc !+
    jmp SYS_PANIC_ARITY
!:
    sta edit_argc
    // Whole-screen mode: suppress WM write-through/refresh for the session.
    // A panic mid-session is fine — error_handler clears the lock.
    jsr SYS_SCREEN_LOCK
    lda edit_argc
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
    jsr SYS_STR_ALLOC
    jsr SYS_RS_PUSH_RV                // RS: [arg?, buf]

    // Cache the buffer handle so edit_grow can re-deref through it after a
    // GC-triggering alloc on overflow.
    lda RV
    sta edit_buf_handle
    lda RV+1
    sta edit_buf_handle+1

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
    jsr edit_init

    // If 1 arg given, copy text into buffer via edit_insert_char.
    // (Type was checked at entry; the arg handle sits at RS depth 1.)
    lda edit_argc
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
    bne !go+
    jmp _bedit_render_initial
!go:
    ldy #0
    lda (B2),y
    jsr edit_insert_char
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
    jmp _bedit_copy

_bedit_render_initial:
    jsr SYS_SCREEN_CLEAR
    jsr edit_view_focus
    jsr edit_draw_screen
    lda edit_scr_x
    sta SCREEN_COL
    lda edit_scr_y
    sta SCREEN_ROW

_bedit_loop:
    // Show cursor (reverse-video the cell at SCREEN_COL/ROW) before polling.
    // _bedit_after_key updates SCREEN_COL/ROW so the cursor reappears at the
    // post-edit position each time round.
    jsr SYS_SCREEN_SHOW_CURSOR

_bedit_poll:
    // KERNAL is normally banked OUT ($01 = MEM_NORMAL = $34). Flip it back
    // in for the GETIN call only, then bank back out so the rest of the
    // editor body runs in the steady-state config.
    inc $01                            // $34 → $36 (KERNAL+I/O in)
    inc $01
    jsr KERNAL_GETIN
    pha
    dec $01
    dec $01
    pla
    bne _bedit_got_key
    jmp _bedit_poll

_bedit_got_key:
    // Hide the cursor before any redraw — key handlers that mutate the
    // buffer call edit_draw_line / edit_draw_screen, which overwrite cells
    // unconditionally; if the cursor's bit-7 is still set on a cell those
    // routines don't touch, it would linger as a stale highlight. Hiding
    // here keeps cell state in sync with the model.
    pha
    jsr SYS_SCREEN_HIDE_CURSOR
    pla

_bedit_dispatch:
    // Branch range to handlers is too far for relative beq; trampoline
    // through near JMPs.
    cmp #$85                           // F1 → save & exit
    bne !+
    jmp _bedit_save
!:
    cmp #$86                           // F3 → cancel
    bne !+
    jmp _bedit_cancel
!:
    // F5 (kill) is the only key that does NOT clear edit_clip_cut, so the
    // accumulating-cut behavior works. Handle it before the reset.
    cmp #$87                           // F5 → kill line
    bne !+
    jsr edit_key_kill
    jmp _bedit_after_key
!:
    // Any other key resets clip_cut so the next F5 starts a fresh kill.
    pha
    lda #0
    sta edit_clip_cut
    pla
    cmp #$88                           // F7 → yank
    bne !+
    jsr edit_key_yank
    jmp _bedit_after_key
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
    bcs _bedit_check_printable
    jmp _bedit_loop
_bedit_check_printable:
    cmp #$7F
    bcc _bedit_insert
    cmp #$A0
    bcs _bedit_check_high_printable
    jmp _bedit_loop
_bedit_check_high_printable:
    cmp #$FF
    bcc _bedit_insert
    jmp _bedit_loop

_bedit_insert:
    jsr edit_insert_char
    jmp _bedit_after_key
_bedit_newline:
    jsr edit_key_newline
    jmp _bedit_after_key
_bedit_bs:
    jsr edit_key_bs
    jmp _bedit_after_key
_bedit_left:
    jsr edit_key_left
    jmp _bedit_after_key
_bedit_right:
    jsr edit_key_right
    jmp _bedit_after_key
_bedit_up:
    jsr edit_key_up
    jmp _bedit_after_key
_bedit_down:
    jsr edit_key_down
    jmp _bedit_after_key

_bedit_after_key:
    // Cursor moves alone don't set edit_dirty, so any key that slides the
    // viewport — horizontally (edit_view_shift) when cursor crosses col 39,
    // or vertically (edit_view_start) when cursor crosses the visible top/
    // bottom — would otherwise leave the screen painted against the old
    // origin. Stash all 3 origin bytes on the HW stack across
    // edit_view_focus (a leaf that balances the stack), XOR each post-JSR
    // value against its saved twin into B0, and OR bit 1 (full-screen-dirty)
    // if any byte differs.
    lda edit_view_shift
    pha
    lda edit_view_start
    pha
    lda edit_view_start+1
    pha
    jsr edit_view_focus
    pla
    eor edit_view_start+1
    sta B0
    pla
    eor edit_view_start
    ora B0
    sta B0
    pla
    eor edit_view_shift
    ora B0
    beq _bedit_check_dirty
    lda edit_dirty
    ora #$02
    sta edit_dirty
_bedit_check_dirty:
    lda edit_dirty
    and #$02
    beq _bedit_check_line_dirty
    jsr edit_draw_screen
    jmp _bedit_update_cursor
_bedit_check_line_dirty:
    lda edit_dirty
    and #$01
    beq _bedit_update_cursor
    jsr edit_draw_current_line
_bedit_update_cursor:
    lda edit_scr_x
    sta SCREEN_COL
    lda edit_scr_y
    sta SCREEN_ROW
    jmp _bedit_loop

_bedit_save:
    jsr SYS_SCREEN_CLEAR
    // logical_size = (gap_start - buf_start) + (buf_end - gap_end)
    sec
    lda edit_gap_start
    sbc edit_buf_start
    sta B0
    lda edit_gap_start+1
    sbc edit_buf_start+1
    sta B1
    sec
    lda edit_buf_end
    sbc edit_gap_end
    sta B2
    lda edit_buf_end+1
    sbc edit_gap_end+1
    sta B3
    clc
    lda B0
    adc B2
    sta ALLOC_SIZE
    lda B1
    adc B3
    sta ALLOC_SIZE+1
    jsr SYS_STR_ALLOC                      // RV = result handle
    jsr SYS_RS_PUSH_RV                 // RS: [arg?, buf, result]

    // That alloc may have run a GC compaction and MOVED the buffer: every
    // edit_* pointer is an absolute address into its payload. Re-derive
    // them from the handle (delta = current base - remembered base; the
    // seven pointer words are contiguous from edit_buf_start).
    lda edit_buf_handle
    sta W0
    lda edit_buf_handle+1
    sta W0+1
    jsr SYS_DEREF_W0_TO_W2             // W2 = current payload base
    sec
    lda W2
    sbc edit_buf_start
    sta B0
    lda W2+1
    sbc edit_buf_start+1
    sta B1                             // B0:B1 = delta (0 if it didn't move)
    ldx #0
_bsv_rebase:
    clc
    lda edit_buf_start,x
    adc B0
    sta edit_buf_start,x
    inx
    lda edit_buf_start,x
    adc B1
    sta edit_buf_start,x
    inx
    cpx #14                            // buf_start .. view_start = 7 words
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
    lda edit_buf_start
    sta W0
    lda edit_buf_start+1
    sta W0+1
_bedit_save_pre:
    lda W0
    cmp edit_gap_start
    bne _bedit_save_pre_step
    lda W0+1
    cmp edit_gap_start+1
    beq _bedit_save_post
_bedit_save_pre_step:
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
    jmp _bedit_save_pre

_bedit_save_post:
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
_bedit_save_post_loop:
    lda W0
    cmp edit_buf_end
    bne _bedit_save_post_step
    lda W0+1
    cmp edit_buf_end+1
    beq _bedit_finish
_bedit_save_post_step:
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
    jmp _bedit_save_post_loop

_bedit_finish:
    // RS: [arg?, buf, result] → return the result handle, drop the rest.
    jsr SYS_RS_POP_RV                  // RV = result
    jsr SYS_RS_POP_W0                  // drop buf
    lda edit_argc
    beq _bedit_ret_rv
    jsr SYS_RS_POP_W0                  // drop arg
_bedit_ret_rv:
    // Park the result in W0 BEFORE unlocking — the unlock repaints the
    // desktop (wm_refresh) and clobbers RV; W0 survives (V4').
    lda RV
    sta W0
    lda RV+1
    sta W0+1
    jsr SYS_SCREEN_UNLOCK
    sec                                // carry set → W0 is a handle
    rts

_bedit_cancel:
    jsr SYS_SCREEN_CLEAR
    jsr SYS_RS_POP_W0                  // drop buf; RS: [arg?]
    lda edit_argc
    beq _bedit_cancel_empty
    // Return the original seed arg (rooted on RS at entry — the editor
    // loop clobbered W1 long ago).
    jsr SYS_RS_POP_RV                  // RV = arg
    jmp _bedit_ret_rv
_bedit_cancel_empty:
    lda #0
    sta ALLOC_SIZE
    sta ALLOC_SIZE+1
    jsr SYS_STR_ALLOC                  // RV = fresh ""
    jmp _bedit_ret_rv


// --- plugin-local state ------------------------------------------------------
edit_argc: .byte 0                    // 0 or 1 (B6 at entry)


// --- editor state (static) --------------------------------------------------
// All 16-bit pointers are absolute addresses into the buffer's payload.
// Persistent across all editor sub-call invocations within a single edit()
// session; not part of any V4' frame.
edit_buf_handle:   .word 0     // the TYPE_STR handle (stable across GC; re-deref
                                //  through this to refresh payload pointers).
// The seven pointer words below are rebased as a block by _bedit_save
// (`cpx #14`): keep them contiguous and in this order.
edit_buf_start:    .word 0
edit_buf_end:      .word 0
edit_gap_start:    .word 0
edit_gap_end:      .word 0
edit_pos:          .word 0     // cursor's physical address
edit_line:         .word 0     // start of current line (pre-gap reads, post-gap reads)
edit_view_start:   .word 0     // top-left visible char (offset from buf_start)
edit_view_shift:   .byte 0     // horizontal scroll (column 0..SCREEN_COLS-1)
edit_scr_x:        .byte 0     // cursor on-screen column
edit_scr_y:        .byte 0     // cursor on-screen row
edit_dirty:        .byte 0     // bit 0 = current line dirty, bit 1 = full screen dirty
edit_clip_cut:     .byte 0     // 1 if last key was kill-line (for accumulating cuts)

// edit_grow doesn't need any extra scratch — it extends the buffer in
// place by bumping NEXT_DATA into the free heap region just above it.
// The editor's "no alloc in main loop" invariant guarantees the buffer is
// the topmost heap allocation, so widening it doesn't collide with
// anything else.


// -----------------------------------------------------------------------------
// edit_init — populate state for a freshly allocated empty buffer.
//   in:  W0 = buffer base address (heap object payload pointer)
//        W2 = buffer size in bytes (typically EDIT_BUF_SIZE)
//   out: gap covers the whole buffer; cursor at start; all flags clear.
//   clobbers: A.
// -----------------------------------------------------------------------------
edit_init:
    lda W0
    sta edit_buf_start
    sta edit_gap_start
    sta edit_line
    sta edit_view_start
    lda W0+1
    sta edit_buf_start+1
    sta edit_gap_start+1
    sta edit_line+1
    sta edit_view_start+1

    clc
    lda W0
    adc W2
    sta edit_buf_end
    sta edit_gap_end
    sta edit_pos
    lda W0+1
    adc W2+1
    sta edit_buf_end+1
    sta edit_gap_end+1
    sta edit_pos+1

    lda #0
    sta edit_view_shift
    sta edit_scr_x
    sta edit_scr_y
    sta edit_dirty
    sta edit_clip_cut
    rts


// -----------------------------------------------------------------------------
// edit_grow — extend the buffer by EDIT_BUF_GROW_BY bytes IN PLACE.
//
// The editor's main loop has a strict "no allocation" invariant, so the
// editor's buffer is guaranteed to be the topmost heap allocation while
// editing. That means the free region just above edit_buf_end (between
// NEXT_DATA and NEXT_HANDLE) is unclaimed — we can simply bump NEXT_DATA up
// by GROW_BY bytes, update the handle's H_SIZE / O_LEN, shift the post-gap
// region of the buffer upward by GROW_BY (reverse copy), and widen the gap.
// No alloc, no GC, no handle re-deref — pointers stay valid throughout.
//
//   in:  buffer is gap-full (caller already detected gap_start == gap_end).
//   out: gap is GROW_BY bytes wide, post-gap content shifted up, all
//        editor pointers other than gap_end/buf_end unchanged.
//        Silent no-op if NEXT_DATA + GROW_BY > NEXT_HANDLE (heap full).
// Leaf — no V4' frame needed.
// -----------------------------------------------------------------------------
edit_grow:
    // ---- Safety: only grow if the buffer is the topmost heap allocation
    // (edit_buf_end == NEXT_DATA). The editor's main-loop "no alloc"
    // invariant guarantees this in normal use; we check it anyway so a
    // misuse (e.g., test calling edit_insert_char directly with a hand-set
    // buffer not anchored to NEXT_DATA) silently no-ops instead of stomping
    // other heap data.
    lda edit_buf_end
    cmp NEXT_DATA
    bne _eg_bail
    lda edit_buf_end+1
    cmp NEXT_DATA+1
    beq _eg_at_top
_eg_bail:
    rts
_eg_at_top:

    // ---- Headroom check: gap = NEXT_HANDLE - NEXT_DATA; need GROW_BY. ----
    sec
    lda NEXT_HANDLE
    sbc NEXT_DATA
    tay                              // Y = gap low
    lda NEXT_HANDLE+1
    sbc NEXT_DATA+1
    tax                              // X = gap high
    // Compare gap (X:Y) vs GROW_BY.
    tya
    cmp #<EDIT_BUF_GROW_BY
    txa
    sbc #>EDIT_BUF_GROW_BY
    bcs _eg_have_room
    rts                              // not enough room — silent no-op
_eg_have_room:

    // ---- Bump NEXT_DATA by GROW_BY. ----
    clc
    lda NEXT_DATA
    adc #<EDIT_BUF_GROW_BY
    sta NEXT_DATA
    lda NEXT_DATA+1
    adc #>EDIT_BUF_GROW_BY
    sta NEXT_DATA+1

    // ---- Update handle's H_SIZE (+= GROW_BY). ----
    lda edit_buf_handle
    sta W0
    lda edit_buf_handle+1
    sta W0+1
    ldy #H_SIZE
    clc
    lda (W0),y
    adc #<EDIT_BUF_GROW_BY
    sta (W0),y
    iny
    lda (W0),y
    adc #>EDIT_BUF_GROW_BY
    sta (W0),y

    // ---- Update O_LEN at the payload header (= buf_start - O_HEADER). ----
    sec
    lda edit_buf_start
    sbc #O_HEADER
    sta W0
    lda edit_buf_start+1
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
    lda edit_buf_end
    sta W2
    lda edit_buf_end+1
    sta W2+1
    clc
    lda edit_buf_end
    adc #<EDIT_BUF_GROW_BY
    sta W3
    lda edit_buf_end+1
    adc #>EDIT_BUF_GROW_BY
    sta W3+1
_eg_shift:
    // Stop when W2 == edit_gap_end.
    lda W2
    cmp edit_gap_end
    bne _eg_shift_step
    lda W2+1
    cmp edit_gap_end+1
    beq _eg_shift_done
_eg_shift_step:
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
    jmp _eg_shift
_eg_shift_done:

    // ---- buf_end += GROW_BY; gap_end += GROW_BY. ----
    clc
    lda edit_buf_end
    adc #<EDIT_BUF_GROW_BY
    sta edit_buf_end
    lda edit_buf_end+1
    adc #>EDIT_BUF_GROW_BY
    sta edit_buf_end+1
    clc
    lda edit_gap_end
    adc #<EDIT_BUF_GROW_BY
    sta edit_gap_end
    lda edit_gap_end+1
    adc #>EDIT_BUF_GROW_BY
    sta edit_gap_end+1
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
    lda edit_gap_start
    sta W0
    lda edit_gap_start+1
    sta W0+1
    lda edit_gap_end
    sta W1
    lda edit_gap_end+1
    sta W1+1
    lda edit_pos
    sta W2
    lda edit_pos+1
    sta W2+1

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
    jmp _egm_loop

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
    jmp _egm_loop

_egm_done:
    // Write W0/W1 back; pos = W1 (= gap_end after move).
    lda W0
    sta edit_gap_start
    lda W0+1
    sta edit_gap_start+1
    lda W1
    sta edit_gap_end
    sta edit_pos
    lda W1+1
    sta edit_gap_end+1
    sta edit_pos+1
    rts


// -----------------------------------------------------------------------------
// edit_insert_char — insert one byte at cursor. Gap shrinks by 1.
//   in:  A = byte to insert
//   out: gap_start advanced by 1; pos = gap_end (still); buffer logical len += 1.
//        If gap is full (gap_start == gap_end), the call is a silent no-op
//        (matches Admiral's "buffer full" semantics).
//   clobbers: A, X, Y, W0, W1, W2.
// -----------------------------------------------------------------------------
edit_insert_char:
    pha                          // save char
    lda edit_gap_start
    cmp edit_gap_end
    bne _eic_have_room
    lda edit_gap_start+1
    cmp edit_gap_end+1
    bne _eic_have_room
    // Gap collapsed — buffer full. Try to grow it by EDIT_BUF_GROW_BY bytes.
    // edit_grow may refuse (e.g., heap full, or the buffer isn't actually
    // the topmost heap allocation), in which case the gap stays empty and
    // we silently drop the char — same fail-safe behaviour as before grow
    // existed.
    jsr edit_grow
    lda edit_gap_start
    cmp edit_gap_end
    bne _eic_have_room
    lda edit_gap_start+1
    cmp edit_gap_end+1
    bne _eic_have_room
    pla                          // discard saved char (grow refused)
    rts
_eic_have_room:
    jsr edit_gap_move

    // *gap_start = saved char; gap_start++.
    lda edit_gap_start
    sta W0
    lda edit_gap_start+1
    sta W0+1
    pla
    sta B0                       // save char (W0 deref might shadow A)
    ldy #0
    lda B0
    sta (W0),y

    // Mark current line dirty; mark whole screen dirty if char was newline.
    lda edit_dirty
    ora #$01
    sta edit_dirty
    lda B0
    cmp #$0D
    bne _eic_inc
    lda edit_dirty
    ora #$02
    sta edit_dirty
_eic_inc:
    inc edit_gap_start
    bne !+
    inc edit_gap_start+1
!:
    rts


// -----------------------------------------------------------------------------
// edit_remove_char — forward delete one byte at cursor (DEL key). Gap grows
// by 1. No-op if cursor is already at end-of-buffer.
//   clobbers: A, X, Y, W0, W1, W2.
// -----------------------------------------------------------------------------
edit_remove_char:
    // No-op if pos == buf_end (nothing to delete to the right).
    lda edit_pos
    cmp edit_buf_end
    bne _erc_proceed
    lda edit_pos+1
    cmp edit_buf_end+1
    beq _erc_done
_erc_proceed:
    jsr edit_gap_move
    // After move, pos == gap_end. Read the byte we're about to swallow into
    // the gap so we can detect newline → full-screen dirty.
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
    ldy #0
    lda (W0),y
    sta B0

    lda edit_dirty
    ora #$01
    sta edit_dirty
    lda B0
    cmp #$0D
    bne _erc_inc
    lda edit_dirty
    ora #$02
    sta edit_dirty
_erc_inc:
    inc edit_gap_end
    bne !+
    inc edit_gap_end+1
!:
    inc edit_pos
    bne !+
    inc edit_pos+1
!:
_erc_done:
    rts


// -----------------------------------------------------------------------------
// edit_bol — find the start of the line containing W0. Walks backward from
// W0 until either buf_start or a newline at W0[-1].
//   in:  W0 = pointer (somewhere in the buffer)
//   out: W0 = pointer to first char of that line (or buf_start if W0 was
//        already on the first line).
//   clobbers: A, X, Y, W2.
//
// Note: gap-aware. If W0 == gap_end, treat it as gap_start for the walk
// (i.e., the byte "before" gap_end is the byte before gap_start).
// -----------------------------------------------------------------------------
edit_bol:
    // If W0 == gap_end, jump to gap_start (cross the gap leftward).
    lda W0
    cmp edit_gap_end
    bne _ebol_walk
    lda W0+1
    cmp edit_gap_end+1
    bne _ebol_walk
    // W0 is at gap_end. If gap_start == buf_start, we're at line 0.
    lda edit_gap_start
    cmp edit_buf_start
    bne _ebol_to_gap_start
    lda edit_gap_start+1
    cmp edit_buf_start+1
    bne _ebol_to_gap_start
    // gap_start == buf_start: copy buf_start into W0 (already at it logically).
    lda edit_buf_start
    sta W0
    lda edit_buf_start+1
    sta W0+1
    rts
_ebol_to_gap_start:
    lda edit_gap_start
    sta W0
    lda edit_gap_start+1
    sta W0+1
_ebol_walk:
    // Gap-transparent: if W0 == gap_end, hop to gap_start. The byte just
    // before gap_start is the logical predecessor of the byte at gap_end;
    // without this hop the dec below walks INTO the gap and reads stale
    // bytes, producing a bogus line_ptr that _evf_window then chases
    // forever (BS-then-RIGHT hang).
    lda W0
    cmp edit_gap_end
    bne !+
    lda W0+1
    cmp edit_gap_end+1
    bne !+
    lda edit_gap_start
    sta W0
    lda edit_gap_start+1
    sta W0+1
!:
    // While W0 != buf_start AND *(W0-1) != '\n', W0--.
    lda W0
    cmp edit_buf_start
    bne _ebol_step
    lda W0+1
    cmp edit_buf_start+1
    beq _ebol_done
_ebol_step:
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
    lda W0
    cmp edit_gap_start
    bne _ebol_done
    lda W0+1
    cmp edit_gap_start+1
    bne _ebol_done
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
_ebol_done:
    rts


// -----------------------------------------------------------------------------
// edit_eol — find the end of the line containing W0. Walks forward until
// either buf_end or *W0 == '\n'.
//   in:  W0 = pointer
//   out: W0 = pointer to the newline (or buf_end if line is the last and
//        unterminated).
//   clobbers: A, X, Y.
// -----------------------------------------------------------------------------
edit_eol:
    // If W0 == gap_start, jump to gap_end first.
    lda W0
    cmp edit_gap_start
    bne _eeol_loop
    lda W0+1
    cmp edit_gap_start+1
    bne _eeol_loop
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
_eeol_loop:
    // If W0 == buf_end, done.
    lda W0
    cmp edit_buf_end
    bne _eeol_step
    lda W0+1
    cmp edit_buf_end+1
    beq _eeol_done
_eeol_step:
    ldy #0
    lda (W0),y
    cmp #$0D
    beq _eeol_done
    inc W0
    bne !+
    inc W0+1
!:
    // After increment, if W0 == gap_start, jump to gap_end.
    lda W0
    cmp edit_gap_start
    bne _eeol_loop
    lda W0+1
    cmp edit_gap_start+1
    bne _eeol_loop
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
    jmp _eeol_loop
_eeol_done:
    rts


// -----------------------------------------------------------------------------
// edit_prevline — return start of the line *before* the line containing W0.
// If already on line 0, W0 is left at buf_start.
//   in:  W0 = pointer
//   out: W0 = previous line start (or buf_start)
// -----------------------------------------------------------------------------
edit_prevline:
    jsr edit_bol
    // If W0 == buf_start, we're at line 0 — done.
    lda W0
    cmp edit_buf_start
    bne _eprev_back
    lda W0+1
    cmp edit_buf_start+1
    beq _eprev_done
_eprev_back:
    // W0 currently points at a line-start. Step back over the newline that
    // ended the previous line, then bol() again.
    //
    // Compare W0 vs gap_end as a 16-bit value — checking the low byte alone
    // mis-triggered the cross-gap path whenever a regular line-start happened
    // to share its low byte with gap_end (e.g. $C220 vs $C320), which sent
    // prevline back to the LAST line of the buffer instead of the previous
    // one.
    lda W0
    cmp edit_gap_end
    bne _eprev_dec
    lda W0+1
    cmp edit_gap_end+1
    bne _eprev_dec
    // W0 == gap_end → cross the gap leftward.
    lda edit_gap_start
    sta W0
    lda edit_gap_start+1
    sta W0+1
_eprev_dec:
    lda W0
    bne !+
    dec W0+1
!:
    dec W0
    jsr edit_bol
_eprev_done:
    rts


// -----------------------------------------------------------------------------
// edit_nextline — return start of the line *after* the line containing W0.
// If already on the last line, W0 is left at buf_end.
//   in:  W0 = pointer
//   out: W0 = next line start (or buf_end)
// -----------------------------------------------------------------------------
edit_nextline:
    jsr edit_eol
    // If W0 == buf_end, no next line.
    lda W0
    cmp edit_buf_end
    bne _enext_step
    lda W0+1
    cmp edit_buf_end+1
    beq _enext_done
_enext_step:
    // *W0 is a newline (eol stops on '\n' or buf_end). Step past it.
    inc W0
    bne !+
    inc W0+1
!:
    // After step, if W0 == gap_start, cross the gap.
    lda W0
    cmp edit_gap_start
    bne _enext_done
    lda W0+1
    cmp edit_gap_start+1
    bne _enext_done
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
_enext_done:
    rts


// -----------------------------------------------------------------------------
// _edit_advance_w0 — increment W0 by 1, crossing the gap if W0 lands on
// gap_start. Internal helper used by render and key handlers.
//   in:  W0 = pointer
//   out: W0 advanced
//   clobbers: A. (Y/X preserved.)
// -----------------------------------------------------------------------------
_edit_advance_w0:
    inc W0
    bne !+
    inc W0+1
!:
    lda W0
    cmp edit_gap_start
    bne _eaw0_done
    lda W0+1
    cmp edit_gap_start+1
    bne _eaw0_done
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
_eaw0_done:
    rts


// -----------------------------------------------------------------------------
// edit_draw_line — render one logical line to a screen row.
//   in:  W0 = buffer pointer, start of line. May straddle the gap.
//        A  = screen row (0..SCREEN_ROWS-1).
//   out: W0 advanced past the trailing newline (or to buf_end if line was
//        unterminated).
//   clobbers: A, X, Y, W2, B0..B2.
//
// `edit_view_shift` is the horizontal-scroll offset: that many leading chars
// of the line are dropped. After drawing up to SCREEN_COLS chars, any
// further line content is skipped (long lines clip at the right edge).
// -----------------------------------------------------------------------------
edit_draw_line:
    jsr SYS_SCR_ROW_W2_A            // W2 = SCREEN_BASE + row*40

    // Phase 1: skip `view_shift` leading chars (or stop if line ends first).
    ldx edit_view_shift
_edl_skip:
    cpx #0
    beq _edl_draw_init
    jsr _edl_at_line_end
    bcs _edl_draw_init               // line shorter than shift → stop skipping
    jsr _edit_advance_w0
    dex
    jmp _edl_skip

_edl_draw_init:
    ldy #0                            // Y = current screen col

_edl_draw:
    cpy #SCREEN_COLS
    bcs _edl_skip_tail
    sty B0                            // stash screen col
    jsr _edl_at_line_end
    bcs _edl_blank
    ldy #0
    lda (W0),y
    jsr SYS_PETSCII_TO_SCREEN
    ldy B0
    sta (W2),y
    jsr _edit_advance_w0
    iny
    sty B0
    jmp _edl_draw
_edl_blank:
    ldy B0
_edl_blank_loop:
    cpy #SCREEN_COLS
    bcs _edl_skip_tail
    lda #$20
    sta (W2),y
    iny
    jmp _edl_blank_loop

_edl_skip_tail:
    // Walk W0 forward past the rest of the line and over the trailing
    // newline, leaving W0 at the start of the next line (or buf_end).
    jsr _edl_at_buf_end
    bcs _edl_done                    // already at buf_end
    ldy #0
    lda (W0),y
    cmp #$0D
    beq _edl_step_past_nl
    jsr _edit_advance_w0
    jmp _edl_skip_tail
_edl_step_past_nl:
    jsr _edit_advance_w0
_edl_done:
    rts


// _edl_at_line_end — Carry set if W0 is at end of line (buf_end or '\r').
//   in:  W0
//   out: C=1 if at line end, C=0 otherwise.
//   clobbers: A, Y.
_edl_at_line_end:
    lda W0
    cmp edit_buf_end
    bne _ell_check_nl
    lda W0+1
    cmp edit_buf_end+1
    beq _ell_yes
_ell_check_nl:
    ldy #0
    lda (W0),y
    cmp #$0D
    beq _ell_yes
    clc
    rts
_ell_yes:
    sec
    rts


// _edl_at_buf_end — Carry set if W0 == buf_end.
_edl_at_buf_end:
    lda W0
    cmp edit_buf_end
    bne _eabe_no
    lda W0+1
    cmp edit_buf_end+1
    bne _eabe_no
    sec
    rts
_eabe_no:
    clc
    rts


// -----------------------------------------------------------------------------
// edit_draw_screen — render `view_start` onward into the full 25 rows.
//   in:  edit_view_start, edit_view_shift, gap pointers.
//   out: dirty flags cleared.
//   clobbers: A, X, Y, W0, W2, B0..B2.
// -----------------------------------------------------------------------------
edit_draw_screen:
    lda edit_view_start
    sta W0
    lda edit_view_start+1
    sta W0+1
    // If W0 hits the gap, cross it.
    lda W0
    cmp edit_gap_start
    bne _eds_init
    lda W0+1
    cmp edit_gap_start+1
    bne _eds_init
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
_eds_init:
    ldx #0                            // X = current row
_eds_loop:
    cpx #SCREEN_ROWS
    bcs _eds_done
    stx B2
    txa
    jsr edit_draw_line
    ldx B2
    inx
    jmp _eds_loop
_eds_done:
    lda #0
    sta edit_dirty
    rts


// -----------------------------------------------------------------------------
// edit_draw_current_line — render only the line at edit_line, on row scr_y.
// -----------------------------------------------------------------------------
edit_draw_current_line:
    lda edit_line
    sta W0
    lda edit_line+1
    sta W0+1
    // If edit_line is at gap_start, hop W0 across to gap_end before drawing.
    // edit_view_focus only sets edit_line at line starts, but a newly-empty
    // buffer (after BS-to-empty) leaves edit_line == buf_start == gap_start,
    // so the renderer would otherwise read garbage gap bytes.
    lda W0
    cmp edit_gap_start
    bne _edcl_draw
    lda W0+1
    cmp edit_gap_start+1
    bne _edcl_draw
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
_edcl_draw:
    lda edit_scr_y
    jsr edit_draw_line
    lda #0
    sta edit_dirty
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
    jsr _edl_at_line_end             // C=1 if at line end
    bcs _eltp_done
    jsr _edit_advance_w0
    dex
    jmp _eltp_loop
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
//   clobbers: A, X, Y, W0, W2, B0..B2.
// -----------------------------------------------------------------------------
edit_view_focus:
    // line_ptr = bol(pos)
    lda edit_pos
    sta W0
    lda edit_pos+1
    sta W0+1
    jsr edit_bol
    lda W0
    sta edit_line
    lda W0+1
    sta edit_line+1

    // For the col walk only: if W0 == gap_start, hop to gap_end. Same
    // logical position, but on the right side of the gap. Without this,
    // an empty buffer (or any line that starts at the gap boundary) makes
    // the col loop walk through gap bytes one at a time, giving
    // B0 = (buffer_size mod 256) and parking the cursor in nonsense
    // columns. We don't update edit_line here — _evf_window walks via
    // edit_nextline from view_start (which lives on the buf_start side
    // of the boundary), so edit_line must stay there to be findable.
    lda W0
    cmp edit_gap_start
    bne _evf_col_init
    lda W0+1
    cmp edit_gap_start+1
    bne _evf_col_init
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
_evf_col_init:
    // col = chars from line_ptr to pos, walking forward.
    lda #0
    sta B0
_evf_col_loop:
    lda W0
    cmp edit_pos
    bne _evf_col_step
    lda W0+1
    cmp edit_pos+1
    beq _evf_col_done
_evf_col_step:
    inc B0
    jsr _edit_advance_w0
    jmp _evf_col_loop
_evf_col_done:
    // Adjust view_shift so col is in [view_shift, view_shift + SCREEN_COLS).
    lda B0
    cmp edit_view_shift
    bcs _evf_check_right
    sta edit_view_shift              // col < view_shift → snap left
    jmp _evf_set_scr_x
_evf_check_right:
    sec
    lda B0
    sbc edit_view_shift
    cmp #SCREEN_COLS
    bcc _evf_set_scr_x
    sec
    lda B0
    sbc #SCREEN_COLS - 1
    sta edit_view_shift
_evf_set_scr_x:
    sec
    lda B0
    sbc edit_view_shift
    sta edit_scr_x

    // Vertical: if line_ptr < view_start, snap view_start = line_ptr.
    lda edit_line+1
    cmp edit_view_start+1
    bcc _evf_snap_up
    bne _evf_window
    lda edit_line
    cmp edit_view_start
    bcc _evf_snap_up
    jmp _evf_window
_evf_snap_up:
    lda edit_line
    sta edit_view_start
    lda edit_line+1
    sta edit_view_start+1
    lda #0
    sta edit_scr_y
    rts

_evf_window:
    // Walk view_start forward up to SCREEN_ROWS, looking for line_ptr.
    lda edit_view_start
    sta W0
    lda edit_view_start+1
    sta W0+1
    ldx #0
_evf_window_step:
    // If W0 == line_ptr, found.
    lda W0
    cmp edit_line
    bne _evf_window_next
    lda W0+1
    cmp edit_line+1
    beq _evf_window_found
_evf_window_next:
    cpx #SCREEN_ROWS - 1
    bcs _evf_advance_view            // not in window → scroll down 1
    jsr edit_nextline
    inx
    jmp _evf_window_step
_evf_window_found:
    stx edit_scr_y
    rts
_evf_advance_view:
    lda edit_view_start
    sta W0
    lda edit_view_start+1
    sta W0+1
    jsr edit_nextline
    lda W0
    sta edit_view_start
    lda W0+1
    sta edit_view_start+1
    jmp _evf_window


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
    lda edit_pos
    cmp edit_buf_start
    bne _ekl_check_post_gap
    lda edit_pos+1
    cmp edit_buf_start+1
    beq _ekl_no_move
_ekl_check_post_gap:
    // Case (b): pos == gap_end. Check whether anything sits before the gap.
    lda edit_pos
    cmp edit_gap_end
    bne _ekl_dec
    lda edit_pos+1
    cmp edit_gap_end+1
    bne _ekl_dec
    // pos == gap_end. If gap_start == buf_start, prefix is empty → logical 0.
    lda edit_gap_start
    cmp edit_buf_start
    bne _ekl_hop
    lda edit_gap_start+1
    cmp edit_buf_start+1
    beq _ekl_no_move
_ekl_hop:
    // pos at gap_end with non-empty prefix: hop to gap_start, then decrement.
    lda edit_gap_start
    sta edit_pos
    lda edit_gap_start+1
    sta edit_pos+1
_ekl_dec:
    lda edit_pos
    bne !+
    dec edit_pos+1
!:
    dec edit_pos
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
    lda edit_pos
    cmp edit_buf_end
    bne _ekr_proceed
    lda edit_pos+1
    cmp edit_buf_end+1
    beq _ekr_done
_ekr_proceed:
    // If pos == gap_start, jump to gap_end first.
    lda edit_pos
    cmp edit_gap_start
    bne _ekr_inc
    lda edit_pos+1
    cmp edit_gap_start+1
    bne _ekr_inc
    lda edit_gap_end
    sta edit_pos
    lda edit_gap_end+1
    sta edit_pos+1
_ekr_inc:
    inc edit_pos
    bne !+
    inc edit_pos+1
!:
    // After increment, if pos == gap_start, hop over the gap.
    lda edit_pos
    cmp edit_gap_start
    bne _ekr_done
    lda edit_pos+1
    cmp edit_gap_start+1
    bne _ekr_done
    lda edit_gap_end
    sta edit_pos
    lda edit_gap_end+1
    sta edit_pos+1
_ekr_done:
    rts


// -----------------------------------------------------------------------------
// edit_key_up — move cursor to the same column on the previous line, or
// clamp to end-of-prev-line if shorter. No-op if already on first line.
// -----------------------------------------------------------------------------
edit_key_up:
    // line_ptr = prevline(line_ptr)
    lda edit_line
    sta W0
    lda edit_line+1
    sta W0+1
    jsr edit_prevline
    lda W0
    sta edit_line
    lda W0+1
    sta edit_line+1

    // col = scr_x + view_shift; pos = line_ptr advanced by col chars.
    clc
    lda edit_scr_x
    adc edit_view_shift
    sta B0
    jsr edit_line_ptr_and_col_to_ptr
    lda W0
    sta edit_pos
    lda W0+1
    sta edit_pos+1
    rts


// -----------------------------------------------------------------------------
// edit_key_down — move cursor to next line. No-op if already on last line.
// -----------------------------------------------------------------------------
edit_key_down:
    // If eol(pos) == buf_end, we're on the last line — bail.
    lda edit_pos
    sta W0
    lda edit_pos+1
    sta W0+1
    jsr edit_eol
    lda W0
    cmp edit_buf_end
    bne _ekd_have_next
    lda W0+1
    cmp edit_buf_end+1
    beq _ekd_done
_ekd_have_next:
    lda edit_line
    sta W0
    lda edit_line+1
    sta W0+1
    jsr edit_nextline
    lda W0
    sta edit_line
    lda W0+1
    sta edit_line+1

    clc
    lda edit_scr_x
    adc edit_view_shift
    sta B0
    jsr edit_line_ptr_and_col_to_ptr
    lda W0
    sta edit_pos
    lda W0+1
    sta edit_pos+1
_ekd_done:
    rts


// -----------------------------------------------------------------------------
// edit_key_bs — backspace: move left, then forward-delete. If left was a
// no-op (we were already at logical 0) skip the delete — otherwise we'd
// remove the first character of the buffer.
// -----------------------------------------------------------------------------
edit_key_bs:
    jsr edit_key_left
    bcc _ekbs_done
    jsr edit_remove_char
_ekbs_done:
    rts


// -----------------------------------------------------------------------------
// Clipboard: 80-byte static buffer + length byte. Used by F5 (kill) and F7
// (yank). Static (not heap-allocated) so it survives across edit() calls
// without GC concerns.
// -----------------------------------------------------------------------------
.const EDIT_CLIP_CAP = 80
edit_clip_buf:    .fill EDIT_CLIP_CAP, 0
edit_clip_len:    .byte 0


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
    lda edit_clip_cut
    bne _ekk_have_clip
    lda #0
    sta edit_clip_len
_ekk_have_clip:
    // Find EOL of current line. W0 = pos initially.
    lda edit_pos
    sta W0
    lda edit_pos+1
    sta W0+1
    jsr edit_eol
    // If pos == eol → kill the newline char (1 byte) instead.
    lda W0
    cmp edit_pos
    bne _ekk_walk
    lda W0+1
    cmp edit_pos+1
    bne _ekk_walk
    // pos == eol: at end of line. Kill the '\r' (or no-op if at buf_end).
    lda edit_pos
    cmp edit_buf_end
    bne _ekk_kill_nl
    lda edit_pos+1
    cmp edit_buf_end+1
    beq _ekk_done
_ekk_kill_nl:
    // Append '\r' to clip then remove_char.
    ldx edit_clip_len
    cpx #EDIT_CLIP_CAP
    bcs _ekk_skip_clip_nl
    lda #$0D
    sta edit_clip_buf,x
    inc edit_clip_len
_ekk_skip_clip_nl:
    jsr edit_remove_char
    jmp _ekk_set_flag

_ekk_walk:
    // Walk: while pos < eol, append *pos to clip and remove_char.
    // Save eol's pointer in B0:B1 (it might shift relative to the gap as
    // remove_char fires, but actually remove_char only changes gap_end
    // forward — the post-gap shrinks by 1 each call, but the LOGICAL
    // content "to the right of cursor" changes too. So eol may need to
    // be recomputed each iteration. Easiest: just check at-line-end each
    // iteration.
_ekk_loop:
    // If at-line-end → done.
    lda edit_pos
    sta W0
    lda edit_pos+1
    sta W0+1
    jsr _edl_at_line_end
    bcs _ekk_done_walk
    // Read char at pos (cross gap if needed).
    lda edit_pos
    cmp edit_gap_start
    bne _ekk_read
    lda edit_pos+1
    cmp edit_gap_start+1
    bne _ekk_read
    // pos is at gap_start: actual byte is at gap_end.
    lda edit_gap_end
    sta W0
    lda edit_gap_end+1
    sta W0+1
    jmp _ekk_read_w0
_ekk_read:
    lda edit_pos
    sta W0
    lda edit_pos+1
    sta W0+1
_ekk_read_w0:
    ldy #0
    lda (W0),y
    // Append to clip if room.
    ldx edit_clip_len
    cpx #EDIT_CLIP_CAP
    bcs _ekk_skip_append
    sta edit_clip_buf,x
    inc edit_clip_len
_ekk_skip_append:
    jsr edit_remove_char
    jmp _ekk_loop
_ekk_done_walk:
_ekk_set_flag:
    lda #1
    sta edit_clip_cut
_ekk_done:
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
    jsr edit_insert_char             // clobbers W0..W2

    // Skip if edit_line is in post-gap (cursor was at column 0).
    lda edit_line
    cmp edit_gap_end
    bne _eknl_walk_init
    lda edit_line+1
    cmp edit_gap_end+1
    beq _eknl_done
_eknl_walk_init:
    lda edit_line
    sta W0
    lda edit_line+1
    sta W0+1
_eknl_loop:
    // Stop if W0 reaches gap_start (the '\r' we just inserted lives at
    // gap_start - 1, so stepping further would cross into gap content).
    lda W0
    cmp edit_gap_start
    bne _eknl_check
    lda W0+1
    cmp edit_gap_start+1
    beq _eknl_done
_eknl_check:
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
    jsr edit_insert_char
    pla
    sta W0+1
    pla
    sta W0
    inc W0
    bne _eknl_loop
    inc W0+1
    jmp _eknl_loop
_eknl_done:
    rts


// -----------------------------------------------------------------------------
// edit_key_yank — insert the clipboard contents at cursor.
//   No-op if clip is empty.
// -----------------------------------------------------------------------------
edit_key_yank:
    lda edit_clip_len
    beq _eky_done
    ldx #0
_eky_loop:
    cpx edit_clip_len
    bcs _eky_done
    txa
    pha                              // save loop counter (insert clobbers X)
    lda edit_clip_buf,x
    jsr edit_insert_char
    pla
    tax
    inx
    jmp _eky_loop
_eky_done:
    rts

fixup_table:                          // build_plugin.py appends [nfix][offsets]
