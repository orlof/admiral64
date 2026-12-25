// -----------------------------------------------------------------------------
// lineedit.asm — the line editor: what INPUT(prompt, hist) runs
// (builtin_input, builtins.asm — its only caller).
//
// One line on one row. The text starts where the cursor stood (after the
// prompt) and may be longer than the rest of the row: the view scrolls
// sideways, a `<` over the prompt's last cell while it is scrolled.
//
// Keys (PETSCII):
//     $1D right  $9D left  $13 home  $93 shift-home (= end)
//     $14 del (the byte left of the cursor)  $94 inst (a blank at the cursor)
//     $91 up  $11 down — the history, when INPUT was given one
//     $0D return
// Everything else printable ($20-$7E, $A0-$FF) is inserted at the cursor as
// it comes — shift-space ($A0) as a plain space, which the lexer can read.
//
// NOTHING HERE IS A FIXED CELL. Two tasks can be in INPUT at once (a shell
// waiting on the hidden console, the other one typing), so the editor keeps
//   - the line on its task's FS: LEDIT_ROOM bytes at (FSP), carved by the
//     caller — the line itself in the first LEDIT_CAP, the line that was
//     being typed when UP left it for the history in the rest;
//   - its state in the caller's register file (the le_* cells below), which
//     kbd_getchar leaves alone and the task's context carries across the
//     key wait
// — both per task by nature, so a task switch needs nothing more for it.
//
// History is not kernel state either: a TYPE_LIST of TYPE_STR the shell
// keeps and appends to (W1 = its handle, 0 = none; rooted by the caller).
// The list and its strings may move while a key is waited for (the other
// task collects): the handle is dereferenced anew on every recall.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "handle.asm"

// LEDIT_CAP (a line's bytes at most) and LEDIT_ROOM (what ledit_read wants at
// (FSP)) are in defs.asm: INPUT carves the room.

.label le_len   = B0                 // bytes in the line
.label le_pos   = B1                 // the cursor: 0..len
.label le_shift = B2                 // the first byte shown (sideways scroll)
.label le_col   = B3                 // the column the text starts at
.label le_cell  = B4                 // the prompt's last cell, as it was
.label le_row   = B5                 // the row
.label le_view  = B6                 // history depth: 0 = the line being
                                     //   typed, 1 = the newest entry, ...
.label le_keep  = B7                 // length of the kept line (view != 0)

// -----------------------------------------------------------------------------
// ledit_read — read one edited line from the keyboard.
//   in:  the cursor (SCREEN_ROW / SCREEN_COL) where the text starts — just
//        past the prompt;
//        W1 = the history list, or 0;
//        (FSP) = LEDIT_ROOM bytes.
//   out: A = le_len = the line's length, its bytes at (FSP).
//        The cursor is at the end of the line, on its row, so the caller's
//        $0D starts a new one.
//   clobbers: X, Y, W0, W2, W3, B0..B7. Allocates nothing. ERR_TYPE for a
//   history entry that is not a string; ERR_BREAK from the key wait.
// -----------------------------------------------------------------------------
ledit_read:
    lda SCREEN_ROW
    sta le_row
    ldy SCREEN_COL
    sty le_col
    beq !+                           // no prompt: no cell to keep
    jsr scr_row_offset_to_w2         // (keeps Y)
    dey
    lda (W2),y
    sta le_cell
!:
    lda #0
    sta le_len
    sta le_pos
    sta le_shift
    sta le_view
_le_loop:
    jsr screen_show_cursor
    jsr kbd_getchar                  // A = a PETSCII byte (the others run)
    pha
    jsr screen_hide_cursor
    pla
    cmp #$0D
    beq _le_return
    jsr _le_key
    jsr _le_draw
    jmp _le_loop
_le_return:
    jsr _le_end                      // the cursor to the end of the line,
    jsr _le_draw                     // and on the screen
    lda le_len
    rts

// --- the keys: each handler changes the line or the cursor and returns; the
// loop draws -------------------------------------------------------------
_le_left:
    lda le_pos
    beq _le_rts
    dec le_pos
    rts

_le_right:
    lda le_pos
    cmp le_len
    bcs _le_rts
    inc le_pos
_le_rts:
    rts

_le_home:
    lda #0
    .byte $2C                        // BIT abs: skip the lda
_le_end:
    lda le_len
    sta le_pos
    rts

// _le_key — A = the key.
_le_key:
    cmp #$1D
    beq _le_right
    cmp #$9D
    beq _le_left
    cmp #$13
    beq _le_home
    cmp #$93
    beq _le_end
    cmp #$14
    beq _le_del
    cmp #$94
    beq _le_blank
    cmp #$91
    beq _le_up
    cmp #$11
    beq _le_down
    cmp #$A0
    bne !+
    lda #$20                         // shift-space is a space
!:
    cmp #$20
    bcc _le_rts                      // a control code
    cmp #$7F
    bcc !+
    cmp #$A0
    bcc _le_rts                      // $7F-$9F: control codes too
!:
    jsr _le_open                     // the byte in, at the cursor
    bcs _le_rts                      // (no room)
    inc le_pos
    rts

// _le_blank — INST: a space at the cursor, which stays (as in BASIC).
// _le_open  — A into the line at the cursor, what follows moving right.
//   out: C = 1 and nothing done when the line is full.
_le_blank:
    lda #$20
_le_open:
    ldy le_len
    cpy #LEDIT_CAP
    bcs _le_rts
    pha
_leo_move:
    cpy le_pos
    beq _leo_put
    dey
    lda (FSP),y
    iny
    sta (FSP),y
    dey
    bpl _leo_move                    // always: Y is below LEDIT_CAP
_leo_put:
    pla
    sta (FSP),y
    inc le_len
    clc
    rts

// _le_del — DEL: the byte left of the cursor goes, what follows moves left.
_le_del:
    ldy le_pos
    beq _le_rts
    dec le_pos
_led_move:
    cpy le_len
    bcs _led_done
    lda (FSP),y
    dey
    sta (FSP),y
    iny
    iny
    bne _led_move                    // always
_led_done:
    dec le_len
    rts

// _le_up / _le_down — one step into the history / back. The line being typed
// is depth 0: UP from there keeps it (the second half of the room), DOWN to
// there brings it back. The depth stops at the list's length, and at 255.
_leu_rts:
    rts
_le_up:
    jsr _le_hist                     // A:X = the entries
    cpx #0
    beq !+
    lda #$FF
!:
    cmp le_view
    bcc _leu_rts
    beq _leu_rts                     // at the oldest — or there is no list
    lda le_view
    bne _leu_go
    jsr _le_kept                     // W2 = where the line waits
    ldy le_len
    sty le_keep
    beq _leu_go
!:
    dey
    lda (FSP),y
    sta (W2),y
    tya
    bne !-
_leu_go:
    inc le_view
    bne _le_recall                   // always

_le_down:
    lda le_view
    beq _leu_rts                     // at the line being typed
    dec le_view
    bne _le_recall
    jsr _le_kept
    lda le_keep
    bpl _le_set                      // always: LEDIT_CAP at most

// _le_recall — the line := history entry le_view (1 = the list's last
// element), cut to LEDIT_CAP; the cursor at its end. In: 1 <= le_view <= the
// list's length (the handlers above see to it).
_le_recall:
    jsr _le_hist                     // W0 = the list, A:X = its length
    sec
    sbc le_view
    bcs !+
    dex                              // A:X = the element's index
!:
    jsr array_at_w                   // A:X = the entry
    sta W0
    stx W0+1
    jsr need_str_w0                  // ERR_TYPE: the list must hold strings
    jsr deref_W0_to_W2               // W2 = its bytes, A:X = their count
    cpx #0
    bne _ler_cut
    cmp #LEDIT_CAP + 1
    bcc _le_set
_ler_cut:
    lda #LEDIT_CAP
// _le_set — the line := the A bytes at (W2); the cursor at its end, the view
// at its start (the draw scrolls as far as the cursor needs).
_le_set:
    sta le_len
    sta le_pos
    ldx #0
    stx le_shift
    tay
    beq _le_rts2
!:
    dey
    lda (W2),y
    sta (FSP),y
    tya
    bne !-
_le_rts2:
    rts

// _le_hist — W0 = the history list, A:X = its length, W2 = its slots;
// A = X = 0 when INPUT was given none.
_le_hist:
    lda W1
    sta W0
    lda W1+1
    sta W0+1
    ora W0
    bne !+
    tax
    rts
!:
    jmp deref_W0_to_W2

// _le_kept — W2 = the second half of the room: where the line being typed
// waits while the history is shown. Clobbers A.
_le_kept:
    clc
    lda FSP
    adc #LEDIT_CAP
    sta W2
    lda FSP+1
    adc #0
    sta W2+1
    rts

// -----------------------------------------------------------------------------
// _le_draw — the line on its row, from the text's first column to the right
// edge (the cells past the end are blanked: the line may have got shorter),
// and the cursor's place in SCREEN_ROW / SCREEN_COL.
//
// The view first: le_shift moves so that the cursor's column lies in
// [le_col, SCREEN_COLS). Cells are written straight into the row (W2 from
// scr_row_offset_to_w2: the task's own console, shown or hidden).
//   clobbers: A, X, Y, W0, W2.
// -----------------------------------------------------------------------------
_le_draw:
    lda le_row
    sta SCREEN_ROW
    jsr scr_row_offset_to_w2         // W2 = the row
    lda le_pos
    cmp le_shift
    bcs !+
    sta le_shift                     // the cursor is left of the view
!:
    sec
    sbc le_shift
    clc
    adc le_col                       // A = the cursor's column
    cmp #SCREEN_COLS
    bcc !+
    sbc #SCREEN_COLS - 1             // past the right edge by this much less 1
    clc
    adc le_shift
    sta le_shift
    lda #SCREEN_COLS - 1
!:
    sta SCREEN_COL

    // The cell before the text: the prompt's last one, or `<` when text is
    // scrolled off to the left. No such cell when the text starts at column 0.
    ldy le_col
    beq _ldr_text
    dey
    lda le_cell
    ldx le_shift
    beq !+
    lda #$3C                         // '<' (PETSCII = screen code)
!:
    sta (W2),y
_ldr_text:
    ldx le_col                       // X = the column
    ldy le_shift                     // Y = the byte shown there
_ldr_cell:
    sty W0                           // (petscii_to_screen_code clobbers Y)
    lda #$20                         // past the end: a blank
    cpy le_len
    bcs !+
    lda (FSP),y
    jsr petscii_to_screen_code       // (keeps X)
!:
    stx W0+1
    ldy W0+1
    sta (W2),y
    ldy W0
    iny
    inx
    cpx #SCREEN_COLS
    bcc _ldr_cell
    rts
