// plugins/edit.asm — EDIT() as a disk-loaded PIC TYPE_CODE plugin.
//
// Usage from Admiral:   IMPORT "EDIT"       (or E = LOAD("EDIT"))
//                       S = EDIT()          an empty text
//                       S = EDIT(TEXT)      TEXT to begin with
// F1 ends the session and returns the text; F2 gives up and returns the
// argument (or ""). F3 cuts from the cursor to the end of the line into the
// clipboard — at the end of a line, the line end itself — and consecutive
// F3s add to it; F4 pastes. The clipboard lives for one EDIT() session.
// (F5 and F7 are the system's — the bitmap view, the other console — and
// never get here.)
//
// THE MODEL: a gap buffer whose gap IS the cursor. The text is one TYPE_STR
// payload [BS, BE): the bytes left of the cursor are [BS, GS), the bytes
// right of it [GE, BE), the gap [GS, GE) between them is free. Moving the
// cursor moves bytes across the gap; typing stores at GS, deleting moves GS
// or GE. So there is no cursor pointer apart from the gap, and everything
// the editor looks back at — the start of the cursor's line (LN), the top
// line of the view (VS) — is at or below GS, in one run of bytes: only the
// drawing ever steps over the gap. The column is GS - LN.
//
// The six pointers live in zero page for the whole session (the kernel's
// key wait and realloc are framed: they keep W0..W3 / B0..B7). They are
// addresses into a payload that the collector may move — while we wait for
// a key (the other task runs) and when the buffer grows — so edit_rebase
// shifts all of them after both. The cursor's screen position is the
// kernel's own SCREEN_ROW / SCREEN_COL.
//
// The screen follows the text by rows: a handler marks the rows it changed
// (B6..B7), scrolls the cells itself when a line appears or the view moves
// (edit_scroll) and edit_refresh draws the marked rows before the next key.
//
// The result is the buffer itself, cut to the length of the text
// (SYS_HEAP_REALLOC): F1 needs no memory, so it cannot fail.
//
// PLUGIN RULES (position-independent, PLANS/pic-libraries.md, src/pic.inc):
// internal calls and jumps go through lcall() / ljmp() / bra(), the payload
// is read-only, kernel calls go through sys.inc slots — the allocating ones
// (GATE) through scall(), since their GC may move this very code.
//
// CODE ABI (parser.asm _llp_code_call): B6 = argc (0..1), W1 = the seed
// string, LH = this code's handle. Out: carry set, W0 = result handle.
// -----------------------------------------------------------------------------
#import "defs.asm"
#import "sys.inc"
#import "pic.inc"

.const EDIT_GROW     = 1024         // the gap a new or a full buffer gets
.const EDIT_CLIP_CAP = 80
.const CR            = $0D
.const KEY_SAVE      = $85          // F1
.const KEY_CANCEL    = $89          // F2
.const KEY_CUT       = $86          // F3
.const KEY_PASTE     = $8A          // F4
.const LAST_ROW      = SCREEN_ROWS - 1
.const ZP            = 0            // `lda ZP,x`: the pointer whose address is in X

// --- the pointers (zero page) ------------------------------------------------
.const GS = W0                      // gap start = the cursor
.const GE = W1                      // gap end: the byte right of the cursor
                                    // W2: scratch (the kernel's row pointer)
.const LN = W3                      // start of the cursor's line (<= GS)
.const VS = B0                      // start of the view's top line (<= LN)
.const BS = B2                      // the buffer
.const BE = B4
.const D0 = B6                      // rows D0..D1 are to be drawn (D0 > D1: none)
.const D1 = B7
.errorif GE != GS+2 || W2 != GS+4 || LN != GS+6 || VS != GS+8 || BS != GS+10 || BE != GS+12, "edit_rebase shifts the seven words from GS"

// The same under the names the tests read (the symbol file lists labels).
.label edit_gap_start  = GS
.label edit_gap_end    = GE
.label edit_line       = LN
.label edit_view_start = VS
.label edit_buf_start  = BS
.label edit_buf_end    = BE
.label edit_draw_from  = D0
.label edit_draw_to    = D1
.label edit_scr_y      = SCREEN_ROW
.label edit_scr_x      = SCREEN_COL

// --- the rest of the state: offsets into the FS locals block (SB) ------------
.label lv_argc     = 0              // 0 or 1
.label lv_handle   = 1              // the buffer's handle (word)
.label lv_shift    = 3              // the column the view starts at (word)
.label lv_clip_cut = 5              // the last key was F3: the next one adds
.label lv_clip_len = 6
.label lv_clip     = 7              // EDIT_CLIP_CAP bytes
.const LV_SIZE     = lv_clip + EDIT_CLIP_CAP
.errorif LV_SIZE > 256, "the clipboard is indexed with Y"
.errorif (EDIT_GROW & $FF) != 0, "EDIT_GROW is added to high bytes only"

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
    locals_alloc(LV_SIZE)             // SB = our state block (on this task's FS)
    lda #0
    ldy #lv_shift
!:
    sta (SB),y                        // lv_shift, lv_clip_cut, lv_clip_len
    iny
    cpy #lv_clip
    bne !-
    lda B6
    sts(lv_argc)
    tax
    beq _en_alloc                     // no seed: A / X = 0, the length of no text
    lda W1                            // an argument is a value word: an odd
    lsr                               // one is a small INT, not a handle
    bcc !+
    lsr                               // odd: a short string (01) or an INT (11)
    bcc !+++
    bcs !++
!:
    ldy #H_TYPE
    lda (W1),y
    cmp #TYPE_STR
    beq !++
!:
    jmp SYS_PANIC_TYPE
!:
    lda W1
    sta W0
    lda W1+1
    sta W0+1
    jsr SYS_RS_PUSH_W0                // RS: [seed] — what F2 returns
    jsr SYS_DEREF_W0_TO_W2            // A / X = its length
_en_alloc:
    // The buffer: the text and EDIT_GROW bytes of gap. (No text is long
    // enough for the sum to wrap: the heap is 33 KB.)
    sta ALLOC_SIZE
    txa
    clc
    adc #>EDIT_GROW
    sta ALLOC_SIZE+1
    scall(SYS_STR_ALLOC)              // may collect: the seed's bytes may move
    jsr SYS_RS_PUSH_RV                // RS: [seed?, buffer]
    lda RV
    sts(lv_handle)
    lda RV+1
    iny
    sta (SB),y
    jsr SYS_RS_PEEK_W0
    jsr SYS_DEREF_W0_TO_W2            // W2 = its bytes, A / X = how many
    clc
    adc W2
    sta BE
    txa
    adc W2+1
    sta BE+1
    lda W2
    sta BS
    lda W2+1
    sta BS+1
    // The seed's bytes are taken as "left of the cursor" [W2, GS) for one
    // edit_left_to: that puts them at the end of the buffer. Then the cursor
    // runs from the start of the buffer to the end of the text.
    lda W1                            // (W1 is GE from here on)
    sta W0
    lda W1+1
    sta W0+1
    lda BE
    sta GE
    lda BE+1
    sta GE+1
    lds(lv_argc)
    beq _en_text
    jsr SYS_DEREF_W0_TO_W2            // W2 = the seed's bytes, A / X = length
    clc
    adc W2
    sta GS
    txa
    adc W2+1
    sta GS+1
    lcall(edit_left_to)
_en_text:
    lda BS
    sta GS
    lda BS+1
    sta GS+1
    ldx #1
    lcall(edit_run)
    // The cursor's line, and a view that ends with it: up to 24 lines above.
    jsr SYS_SCREEN_CLEAR              // the task's own console; cursor row 0
    lda GS
    sta LN
    lda GS+1
    sta LN+1
    ldx #LN
    lcall(edit_bol)
    lda LN
    sta VS
    lda LN+1
    sta VS+1
_en_view:
    lda VS
    cmp BS
    bne !+
    lda VS+1
    cmp BS+1
    beq _en_draw
!:
    lda SCREEN_ROW
    cmp #LAST_ROW
    bcs _en_draw
    inc SCREEN_ROW
    lda VS                            // onto the line end above
    bne !+
    dec VS+1
!:
    dec VS
    ldx #VS
    lcall(edit_bol)
    bra(_en_view)
_en_draw:
    lda #0
    sta D0
    lda #LAST_ROW
    sta D1                            // every row is to be drawn

_loop:
    lcall(edit_refresh)
    jsr SYS_SCREEN_SHOW_CURSOR
    // The kernel's key wait: the other task runs meanwhile (and may collect:
    // hence scall and the rebase), and the key comes when this task's
    // console is the one on the screen.
    scall(SYS_KBD_GETCHAR)
    pha
    jsr SYS_SCREEN_HIDE_CURSOR
    lcall(edit_rebase)
    pla
    cmp #KEY_CUT
    bne !+
    lcall(edit_key_kill)
    bra(_loop)
!:
    tax
    lda #0
    sts(lv_clip_cut)                  // any other key ends a run of cuts
    txa
    cmp #KEY_PASTE
    bne !+
    lcall(edit_key_yank)
    bra(_loop)
!:
    cmp #CR                           // RETURN
    bne !+
    lcall(edit_key_newline)
    bra(_loop)
!:
    cmp #$14                          // INST/DEL
    bne !+
    lcall(edit_key_bs)
    bra(_loop)
!:
    cmp #$11                          // cursor down
    bne !+
    lcall(edit_key_down)
    bra(_again)
!:
    cmp #$91                          // cursor up
    bne !+
    lcall(edit_key_up)
    bra(_again)
!:
    cmp #$1D                          // cursor right
    bne !+
    lcall(edit_key_right)
    bra(_again)
!:
    cmp #$9D                          // cursor left
    bne !+
    lcall(edit_key_left)
    bra(_again)
!:
    cmp #KEY_SAVE
    beq _save
    cmp #KEY_CANCEL
    beq _cancel
    and #$7F                          // printable: $20-$7E, $A0-$FE
    cmp #$20
    bcc _again
    cmp #$7F
    beq _again
    txa
    lcall(edit_insert_char)
_again:
    ljmp(_loop)

_save:
    ldx #1
    lcall(edit_run)                   // the gap to the end: the text is [BS, GS)
_result:
    // The buffer becomes the result: its length is the text's, and the
    // realloc cuts the block to it (the rest is free at the next collection).
    sec
    lda BS
    sbc #O_HEADER
    sta W2
    lda BS+1
    sbc #0
    sta W2+1                          // W2 = the block (its O_LEN word)
    sec
    lda GS
    sbc BS
    sta ALLOC_SIZE
    ldy #O_LEN
    sta (W2),y
    lda GS+1
    sbc BS+1
    sta ALLOC_SIZE+1
    iny
    sta (W2),y
    scall(SYS_HEAP_REALLOC)           // takes the buffer off RS
    ldws(lv_handle, W0)
    lds(lv_argc)
    beq _out
    jsr SYS_RS_POP_RV                 // the seed
_out:
    jsr SYS_SCREEN_CLEAR
    locals_free(LV_SIZE)              // the dispatcher restores the caller's SB
    sec                               // W0 is a handle
    rts

_cancel:
    lds(lv_argc)
    bne !+
    lda BS                            // no seed: the result is no text
    sta GS
    lda BS+1
    sta GS+1
    bra(_result)
!:
    jsr SYS_RS_POP_W0                 // the buffer
    jsr SYS_RS_POP_W0                 // W0 = the seed
    bra(_out)


// -----------------------------------------------------------------------------
// edit_rebase — the buffer may have moved: shift every pointer by the
// distance from BS to where the handle says the payload is now.
//   clobbers: A, X, Y, RV (and W2, shifted with the rest).
// -----------------------------------------------------------------------------
edit_rebase:
    ldws(lv_handle, W2)
    ldy #H_PTR
    clc
    lda (W2),y
    adc #O_HEADER
    tax
    iny
    lda (W2),y
    adc #0
    tay                               // Y:X = the payload now
    sec
    txa
    sbc BS
    sta RV
    tya
    sbc BS+1
    sta RV+1                          // RV = how far it moved
    ldx #BE - GS
_rb_word:
    clc
    lda GS,x
    adc RV
    sta GS,x
    lda GS+1,x
    adc RV+1
    sta GS+1,x
    dex
    dex
    bpl _rb_word
    rts

// -----------------------------------------------------------------------------
// edit_grow — the gap is empty: EDIT_GROW more bytes for it.
//   out: C = 1 grown (every pointer rebased), C = 0 the heap is full —
//        nothing changed; the caller drops the key instead of losing the text.
//   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_grow:
    ldy #lv_handle+1
    lda (SB),y
    tax
    dey
    lda (SB),y
    jsr SYS_RS_PUSH_CONST_AX          // RS: [.., buffer] — the realloc takes it
    sec
    lda BE
    sbc BS
    sta ALLOC_SIZE
    lda BE+1
    sbc BS+1
    clc
    adc #>EDIT_GROW
    sta ALLOC_SIZE+1
    scall(SYS_HEAP_REALLOC)           // A = 1 grown, 0 no room
    pha
    lcall(edit_rebase)                // either way it may have collected
    pla
    lsr
    bcc _gr_done
    // The new bytes are behind BE; the bytes right of the cursor go to the
    // new end. That is edit_left_to with the registers borrowed: "the
    // cursor" at the old BE, the gap ending at the new one.
    lda GS
    pha
    lda GS+1
    pha
    lda GE
    sta W2
    lda GE+1
    sta W2+1
    lda BE
    sta GS
    sta GE
    lda BE+1
    sta GS+1
    clc
    adc #>EDIT_GROW
    sta BE+1
    sta GE+1
    lcall(edit_left_to)               // GE = the old GE + EDIT_GROW
    pla
    sta GS+1
    pla
    sta GS
    sec
_gr_done:
    rts

// -----------------------------------------------------------------------------
// edit_bol — the pointer in zero page at X goes back to the start of its
// line: to BS, or to the byte after the nearest line end below it. The
// pointer is at or below GS.
//   clobbers: A.
// -----------------------------------------------------------------------------
edit_bol:
    lda ZP,x
    cmp BS
    bne _bl_back
    lda ZP+1,x
    cmp BS+1
    beq _bl_done
_bl_back:
    lda ZP,x
    bne !+
    dec ZP+1,x
!:
    dec ZP,x
    lda (ZP,x)
    cmp #CR
    bne edit_bol
    inc ZP,x
    bne _bl_done
    inc ZP+1,x
_bl_done:
    rts

// -----------------------------------------------------------------------------
// edit_to_col — the cursor goes back to column RV of its line (it stays
// where it is when it is not past that column).
// edit_left_to — the cursor goes back to W2 (BS <= W2 <= GS): the bytes
// [W2, GS) cross to the far side of the gap, last byte first.
//   clobbers: A, Y.
// -----------------------------------------------------------------------------
edit_to_col:
    clc
    lda LN
    adc RV
    sta W2
    lda LN+1
    adc RV+1
    sta W2+1
    bcs _lt_done
    lda W2
    cmp GS
    lda W2+1
    sbc GS+1
    bcs _lt_done                      // the line is no longer than that
edit_left_to:
    ldy #0
    clv                               // (nothing in the loop touches V)
_lt_byte:
    lda GS
    cmp W2
    bne !+
    lda GS+1
    cmp W2+1
    beq _lt_done
!:
    lda GS
    bne !+
    dec GS+1
!:
    dec GS
    lda GE
    bne !+
    dec GE+1
!:
    dec GE
    lda (GS),y
    sta (GE),y
    bvc _lt_byte
_lt_done:
    rts

// -----------------------------------------------------------------------------
// edit_eol — the cursor goes right to the end of its line.
// edit_run — the same with X != 0: over the line ends too, to the end of
// the text.
//   out: C = 1 at the end of the text, C = 0 before a line end.
//   clobbers: A, Y.
// -----------------------------------------------------------------------------
edit_eol:
    ldx #0
edit_run:
    ldy #0
_rn_byte:
    lda GE
    cmp BE
    bne !+
    lda GE+1
    cmp BE+1
    beq _rn_done                      // (C = 1)
!:
    lda (GE),y
    cpx #0
    bne !+
    cmp #CR
    beq _rn_cr
!:
    sta (GS),y
    inc GS
    bne !+
    inc GS+1
!:
    inc GE
    bne _rn_byte
    inc GE+1
    bne _rn_byte                      // (always)
_rn_cr:
    clc
_rn_done:
    rts

// -----------------------------------------------------------------------------
// edit_scroll — move the screen rows from row A down by one row.
//   C = 0: up   — rows A+1..24 go to A..23 (row 24 keeps its cells)
//   C = 1: down — rows A..23 go to A+1..24 (row A keeps its cells)
// The caller marks the rows that still show something old.
//   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_scroll:
    php
    pha
    bcc !+
    lda #LAST_ROW                     // down: the last row is the first target
!:
    jsr SYS_SCR_ROW_W2_A              // W2 = the target row (this task's console)
    pla
    eor #$FF
    clc
    adc #SCREEN_ROWS
    tax                               // X = LAST_ROW - A rows to move
    beq _sc_done
_sc_row:
    plp
    php
    lda W2
    bcs _sc_above
    adc #SCREEN_COLS
    sta RV
    lda W2+1
    adc #0
    bcc _sc_from                      // (always)
_sc_above:
    sbc #SCREEN_COLS
    sta RV
    lda W2+1
    sbc #0
_sc_from:
    sta RV+1                          // RV = the row it gets its cells from
    ldy #SCREEN_COLS-1
!:
    lda (RV),y
    sta (W2),y
    dey
    bpl !-
    lda RV
    sta W2
    lda RV+1
    sta W2+1
    dex
    bne _sc_row
_sc_done:
    plp
    rts

// -----------------------------------------------------------------------------
// edit_line_dn — the cursor has passed a line end: GS is the start of its
// line now. C = 1: that line end is new (RETURN), the lines below it moved
// down. Keeps the cursor on the screen (the view goes down a line from the
// last row), scrolls and marks the rows.
//   out: C as it came.   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_line_dn:
    php
    lda GS
    sta LN
    lda GS+1
    sta LN+1
    lda SCREEN_ROW
    cmp #LAST_ROW
    bcs _ld_last
    inc SCREEN_ROW
    plp
    bcc _ld_done                      // the cursor only moved
    lda SCREEN_ROW
    lcall(edit_scroll)                // (C = 1) make a row for the new line
    sec
    bcs _ld_mark
_ld_last:
    ldy #0                            // the view's top line goes: VS to the next
_ld_view:
    lda (VS),y
    inc VS
    bne !+
    inc VS+1
!:
    cmp #CR
    bne _ld_view
    lda D0                            // rows marked so far go up with the cells
    beq !+
    dec D0
!:
    tya
    clc
    lcall(edit_scroll)                // rows 1..24 → 0..23
    plp
_ld_mark:
    lda SCREEN_ROW
    bcc !+
    sbc #1                            // a new line: the one it was cut from, too
!:
    cmp D0
    bcs !+
    sta D0
!:
    ljmp(edit_mark_line)
_ld_done:
    rts

// -----------------------------------------------------------------------------
// edit_line_up — the cursor has passed a line end backwards. C = 1: that
// line end is gone (backspace), the lines below came up. Finds LN, keeps
// the cursor on the screen, scrolls and marks the rows.
//   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_line_up:
    php
    lda GS
    sta LN
    lda GS+1
    sta LN+1
    ldx #LN
    lcall(edit_bol)
    lda SCREEN_ROW
    beq _lu_top
    dec SCREEN_ROW
    plp
    bcc _lu_done                      // the cursor only moved
    lda #LAST_ROW                     // joined: every row from here on
    sta D1
    bne _lu_mark                      // (always)
_lu_top:
    lda LN                            // the view starts a line earlier
    sta VS
    lda LN+1
    sta VS+1
    plp
    bcs _lu_mark                      // joined into the top row: only that row
    lda #0
    sec
    lcall(edit_scroll)                // rows 0..23 → 1..24
_lu_mark:
    ljmp(edit_mark_line)
_lu_done:
    rts

// -----------------------------------------------------------------------------
// edit_mark_line — the cursor's row is to be drawn (with what is marked).
//   out: C = 1.   clobbers: A.
// -----------------------------------------------------------------------------
edit_mark_line:
    lda SCREEN_ROW
    cmp D0
    bcs !+
    sta D0
!:
    cmp D1
    bcc !+
    sta D1
!:
    sec
    rts

// -----------------------------------------------------------------------------
// edit_insert_char — A goes into the text at the cursor.
//   out: C = 1 done; C = 0 no room and the heap is full: nothing changed.
//   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_insert_char:
    pha
    lda GS
    cmp GE
    bne _in_room
    lda GS+1
    cmp GE+1
    bne _in_room
    lcall(edit_grow)
    bcs _in_room
    pla
    rts
_in_room:
    pla
    ldy #0
    sta (GS),y
    inc GS
    bne !+
    inc GS+1
!:
    cmp #CR
    beq !+
    ljmp(edit_mark_line)
!:
    sec
    ljmp(edit_line_dn)

// -----------------------------------------------------------------------------
// edit_key_right — the cursor one byte right, over a line end too.
//   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_key_right:
    lda GE
    cmp BE
    bne !+
    lda GE+1
    cmp BE+1
    beq _kr_done
!:
    ldy #0
    lda (GE),y
    sta (GS),y
    inc GS
    bne !+
    inc GS+1
!:
    inc GE
    bne !+
    inc GE+1
!:
    cmp #CR
    bne _kr_done
    clc
    ljmp(edit_line_dn)
_kr_done:
    rts

// -----------------------------------------------------------------------------
// edit_key_bs / edit_key_left — the cursor one byte left, over a line end
// too. Backspace drops the byte, cursor-left carries it across the gap.
//   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_key_bs:
    sec
    .byte $24                         // BIT zp: skips the clc
edit_key_left:
    clc
    php                               // C = 1: the byte goes
    lda GS
    cmp BS
    bne _kl_go
    lda GS+1
    cmp BS+1
    bne _kl_go
    plp                               // nothing left of the cursor
    rts
_kl_go:
    lda GS
    bne !+
    dec GS+1
!:
    dec GS
    ldy #0
    lda (GS),y
    tax                               // X = the byte the cursor passes
    plp
    php
    bcs _kl_passed
    lda GE
    bne !+
    dec GE+1
!:
    dec GE
    txa
    sta (GE),y
_kl_passed:
    cpx #CR
    beq _kl_line
    plp
    bcc _kl_done                      // a move inside the line: nothing to draw
    ljmp(edit_mark_line)
_kl_line:
    plp
    ljmp(edit_line_up)
_kl_done:
    rts

// -----------------------------------------------------------------------------
// edit_key_down / edit_key_up — the cursor to its column on the next / the
// previous line, or to the end of a shorter line. On the last / first line
// it stays where it is.
//   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_key_down:
    sec
    lda GS
    sbc LN
    pha
    lda GS+1
    sbc LN+1
    pha                               // the column
    lcall(edit_eol)
    bcs _kd_col                       // the last line: back to the column
    lcall(edit_key_right)             // over the line end; the view follows
    lcall(edit_eol)
_kd_col:
    pla
    sta RV+1
    pla
    sta RV
    ljmp(edit_to_col)

edit_key_up:
    lda LN
    cmp BS
    bne !+
    lda LN+1
    cmp BS+1
    beq _ku_done                      // the first line
!:
    sec
    lda GS
    sbc LN
    pha
    lda GS+1
    sbc LN+1
    pha                               // the column
    sec
    lda LN
    sbc #1
    sta W2
    lda LN+1
    sbc #0
    sta W2+1
    lcall(edit_left_to)               // to the end of the line above
    clc
    lcall(edit_line_up)               // LN, and the view follows
    bra(_kd_col)
_ku_done:
    rts

// -----------------------------------------------------------------------------
// edit_key_newline — a line end at the cursor, and the new line starts with
// the spaces its line starts with (as far as the cursor was into them).
//   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_key_newline:
    sec
    lda GS
    sbc LN
    tax
    lda GS+1
    sbc LN+1
    beq !+
    ldx #$FF
!:
    stx W2                            // the cursor's column, 255 at most
    ldy #0
_nl_count:
    cpy W2
    beq _nl_cr
    lda (LN),y
    cmp #$20
    bne _nl_cr
    iny
    bne _nl_count
_nl_cr:
    tya
    pha                               // the spaces to make
    lda #CR
    lcall(edit_insert_char)
    bcc _nl_drop                      // no room for a line: no spaces either
_nl_pad:
    pla
    beq _nl_done
    sec
    sbc #1
    pha
    lda #$20
    lcall(edit_insert_char)
    bcs _nl_pad
_nl_drop:
    pla
_nl_done:
    rts

// -----------------------------------------------------------------------------
// edit_key_kill — F3: cut from the cursor to the end of the line into the
// clipboard; at the end of a line, cut the line end. A run of F5s fills one
// clipboard (lv_clip_cut; the key loop clears it on any other key). What
// the clipboard has no room for stays in the text.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
edit_key_kill:
    lds(lv_clip_cut)
    bne !+
    iny
    sta (SB),y                        // a new run: lv_clip_len = 0
!:
    lda #1
    sts(lv_clip_cut)
    lda #0
    sta W2                            // W2 = bytes cut by this key
_kk_byte:
    lda GE
    cmp BE
    bne !+
    lda GE+1
    cmp BE+1
    beq _kk_line                      // the end of the text
!:
    ldx #0
    lda (GE,x)
    tax                               // X = the byte
    cmp #CR
    bne !+
    lda W2
    bne _kk_line                      // the line's bytes went: its end stays
!:
    lds(lv_clip_len)
    cmp #EDIT_CLIP_CAP
    bcs _kk_line                      // full
    adc #lv_clip                      // (C = 0)
    tay
    txa
    sta (SB),y
    ldy #lv_clip_len
    lda (SB),y
    adc #1                            // (C = 0)
    sta (SB),y
    inc GE
    bne !+
    inc GE+1
!:
    inc W2
    cpx #CR
    bne _kk_byte
    lda #LAST_ROW                     // a line end went: the rows below come up
    sta D1
_kk_line:
    ljmp(edit_mark_line)

// -----------------------------------------------------------------------------
// edit_key_yank — F4: the clipboard goes into the text at the cursor.
//   clobbers: A, X, Y, W2, RV.
// -----------------------------------------------------------------------------
edit_key_yank:
    lda #0
_ky_byte:
    pha
    cmps(lv_clip_len)
    bcs _ky_done
    adc #lv_clip                      // (C = 0)
    tay
    lda (SB),y
    lcall(edit_insert_char)
    pla
    clc
    adc #1
    bne _ky_byte                      // (always)
_ky_done:
    pla
    rts

// -----------------------------------------------------------------------------
// edit_refresh — before the next key: the cursor's column (the view moves
// sideways to keep it in sight: then every row is drawn), then the marked
// rows.
// edit_redraw — draw the rows D0..D1 and mark none.
//   clobbers: A, X, Y, W2, RV, RV2.
// -----------------------------------------------------------------------------
edit_refresh:
    sec
    lda GS
    sbc LN
    sta RV
    lda GS+1
    sbc LN+1
    sta RV+1                          // RV = the cursor's column
    sec
    lda RV
    ldy #lv_shift
    sbc (SB),y
    tax
    lda RV+1
    iny
    sbc (SB),y                        // A:X = the column on the screen
    bcc _rf_left
    bne _rf_right
    cpx #SCREEN_COLS
    bcc _rf_col                       // in sight
_rf_right:
    lda RV                            // (C = 1) right of it: the last column
    sbc #SCREEN_COLS-1
    sta RV
    bcs !+
    dec RV+1
!:
    ldx #SCREEN_COLS-1
    .byte $2C                         // BIT abs: skips the ldx
_rf_left:
    ldx #0                            // left of it: the first column
    stws(RV, lv_shift)
    lda #0
    sta D0
    lda #LAST_ROW
    sta D1
_rf_col:
    stx SCREEN_COL

edit_redraw:
    // RV = the start of the line on row D0: lines back from the cursor's.
    lda LN
    sta RV
    lda LN+1
    sta RV+1
    lda SCREEN_ROW
_rd_back:
    cmp D0
    bcc _rd_row
    beq _rd_row
    pha
    lda RV                            // onto the line end above
    bne !+
    dec RV+1
!:
    dec RV
    ldx #RV
    lcall(edit_bol)
    pla
    sec
    sbc #1
    bcs _rd_back                      // (always)
_rd_row:
    lda D1
    cmp D0
    bcc _rd_done
    lda D0
    jsr SYS_SCR_ROW_W2_A              // W2 = the row's cells
    sec                               // RV2 = the column of the next byte,
    lda #0                            // from -lv_shift: 0..39 are on the screen
    ldy #lv_shift
    sbc (SB),y
    sta RV2
    lda #0
    iny
    sbc (SB),y
    sta RV2+1
    ldx #0
_rd_byte:
    lda RV                            // at the gap: over it
    cmp GS
    bne !+
    lda RV+1
    cmp GS+1
    bne !+
    lda GE
    sta RV
    lda GE+1
    sta RV+1
!:
    lda RV
    cmp BE
    bne !+
    lda RV+1
    cmp BE+1
    beq _rd_eol                       // the text ends: so does the line
!:
    lda (RV,x)
    inc RV
    bne !+
    inc RV+1
!:
    cmp #CR
    beq _rd_eol
    ldy RV2+1
    bne _rd_count                     // left of the view
    ldy RV2
    cpy #SCREEN_COLS
    bcs _rd_byte                      // right of it: the count stays at 40
    jsr SYS_PETSCII_TO_SCREEN         // (keeps X)
    ldy RV2
    sta (W2),y
_rd_count:
    inc RV2
    bne _rd_byte
    inc RV2+1
    bra(_rd_byte)
_rd_eol:
    ldy RV2                           // blanks to the end of the row
    lda RV2+1
    beq !+
    ldy #0                            // the line ended left of the view
!:
    lda #$20
_rd_fill:
    cpy #SCREEN_COLS
    bcs !+
    sta (W2),y
    iny
    bne _rd_fill                      // (always)
!:
    inc D0
    bne _rd_row                       // (always)
_rd_done:
    ldx #$FF
    stx D0
    inx
    stx D1
    rts
