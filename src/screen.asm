// -----------------------------------------------------------------------------
// screen.asm — text output onto the running task's output console.
//
// A console is a 25x40 cell image: the VIC text screen ($0400) while it is
// the one shown (CON_ON), else the owner's 1000-byte TYPE_STR in the heap
// (t_scr, console.asm). Every routine here goes through scr_row_offset_to_w2,
// which picks the image for the running task's output console (t_out) on
// each call — no cached raw pointer, so the GC, a console switch or a task
// exit never leave anything stale to refresh.
//
// Cursor state: SCREEN_ROW / SCREEN_COL (per task: part of the saved ZP
// file). Bypasses KERNAL CHROUT entirely — we own the PETSCII →
// screen-code translation, cursor state, and scrolling.
//
// Memory layout (assumes VIC-II bank 0 — default at reset):
//   SCREEN_BASE ($0400): 25×40 screen codes
//   COLOR_BASE  ($D800): 25×40 4-bit foreground colors (through I/O)
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"

// -----------------------------------------------------------------------------
// screen_color_fill — colour RAM ($D800-$DBE7) := COLOR_FG. Leaf.
//   clobbers: A, X.
screen_color_fill:
    inc $01                          // $34 → $35 (I/O in)
    ldx #0
    lda #COLOR_FG
!loop:
    sta COLOR_BASE,x
    sta COLOR_BASE + $100,x
    sta COLOR_BASE + $200,x
    sta COLOR_BASE + $300,x
    inx
    bne !loop-
    dec $01
    rts

// -----------------------------------------------------------------------------
// screen_init — set border/bg/charset, fill colour RAM, then clear the
// screen (task 0's console 0 is the shown one at boot: task_init ran first).
// Leaf helper: no preamble, no alloc.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
screen_init:
    // VIC registers and color RAM live in I/O space at $D000-$DFFF, which is
    // RAM under MEM_NORMAL ($34). Bank I/O in for the writes; bank out before
    // the screen_clear fall-through (SCREEN_BASE at $0400 is plain RAM and
    // doesn't need I/O on).
    inc $01                          // $34 → $35 (I/O in)
    lda #COLOR_BORDER
    sta VIC_BORDER
    lda #COLOR_BG
    sta VIC_BG
    // Select unshifted charset (uppercase + graphics) — same as C64 BASIC v2
    // boots into.
    lda #$15
    sta VIC_MEMPTR
    dec $01                          // $35 → $34 (I/O out)
    jsr screen_color_fill
    // Fall into screen_clear (fills the console with $20 + resets cursor).

// -----------------------------------------------------------------------------
// screen_clear — fill the output console with screen-code space ($20),
// cursor → 0,0. Leaves color RAM and VIC registers alone. Row by row through
// scr_row_offset_to_w2, so a hidden console clears in its buffer.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
screen_clear:
    lda #0
    sta SCREEN_COL
    lda #SCREEN_ROWS-1
    sta SCREEN_ROW
_scl_row:
    jsr scr_row_offset_to_w2
    lda #$20
    ldy #SCREEN_COLS-1
_scl_cell:
    sta (W2),y
    dey
    bpl _scl_cell
    dec SCREEN_ROW
    bpl _scl_row
    inc SCREEN_ROW                   // $FF → 0
    rts

// -----------------------------------------------------------------------------
// screen_show_cursor / screen_hide_cursor — set/clear the reverse-video bit
// of the cell at (SCREEN_ROW, SCREEN_COL) on the output console.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
screen_show_cursor:
    jsr scr_row_offset_to_w2
    ldy SCREEN_COL
    lda (W2),y
    ora #$80
    sta (W2),y
    rts

screen_hide_cursor:
    jsr scr_row_offset_to_w2
    ldy SCREEN_COL
    lda (W2),y
    and #$7F
    sta (W2),y
    rts

// -----------------------------------------------------------------------------
// screen_put_char — write one PETSCII char to the output console at the
// cursor, advance the cursor, scroll if we fall off the bottom.
//   in:  A = PETSCII byte
//   clobbers: A, X, Y, W2 (W3/GC_DEST too on scroll).
//
// Writes cells only — does NOT touch color RAM.
// -----------------------------------------------------------------------------
screen_put_char:
    // Control chars: both $0D (CR) and $0A (LF) trigger a newline so embedded
    // \n in strings renders as a line break, not as a glyph.
    cmp #$0D
    beq scr_newline
    cmp #$0A
    beq scr_newline

    jsr petscii_to_screen_code
    pha                              // stash the screen code
    jsr scr_row_offset_to_w2         // W2 = row base
    ldy SCREEN_COL
    pla
    sta (W2),y

    // Advance cursor.
    inc SCREEN_COL
    lda SCREEN_COL
    cmp #SCREEN_COLS
    bcc scr_done                     // still on current row
    // Wrapped off right edge: fall into newline.
scr_newline:
    lda #0
    sta SCREEN_COL
    inc SCREEN_ROW
    lda SCREEN_ROW
    cmp #SCREEN_ROWS
    bcc scr_done
    // Cursor fell off the bottom: scroll up, stay on the last row.
    jsr screen_scroll_up
    lda #SCREEN_ROWS-1
    sta SCREEN_ROW
scr_done:
    rts

// -----------------------------------------------------------------------------
// scr_row_offset_to_w2 — W2 = base of row SCREEN_ROW on the running task's
// output console (t_out[ts_cur]): the screen itself when that console is
// the shown one (CON_ON), else the owner's buffer (t_scr; it exists:
// hidden ⇒ buffered, console.asm). The row tables are payload-relative
// (row*40 + O_HEADER) so the screen case adds them to $0400 - O_HEADER.
// scr_row_offset_to_w2_a — same for an arbitrary row in A.
//   clobbers: A, X, Y. W2 written.
// -----------------------------------------------------------------------------
scr_row_offset_to_w2:
    lda SCREEN_ROW
    // fall through
scr_row_offset_to_w2_a:
    pha
    ldx ts_cur
    lda t_out,x
    tax                              // X = output console
    cmp CON_ON
    bne _sro_hidden
    lda #<(SCREEN_BASE - O_HEADER)
    sta W2
    lda #>(SCREEN_BASE - O_HEADER)
    bne _sro_add                     // (always: $03)
_sro_hidden:
    lda t_scr_lo,x
    sta W2
    lda t_scr_hi,x
    sta W2+1
    ldy #H_PTR
    lda (W2),y
    tax
    iny
    lda (W2),y
    stx W2
_sro_add:
    sta W2+1
    pla
    tax                              // X = row
    clc
    lda screen_row_lo,x
    adc W2
    sta W2
    lda screen_row_hi,x
    adc W2+1
    sta W2+1
    rts

// screen_row_lo / screen_row_hi — 25-entry tables of row*40 + O_HEADER.
screen_row_lo:
    .fill SCREEN_ROWS, <(i * SCREEN_COLS + O_HEADER)
screen_row_hi:
    .fill SCREEN_ROWS, >(i * SCREEN_COLS + O_HEADER)

// -----------------------------------------------------------------------------
// petscii_to_screen_code — full PETSCII → C64 screen-code translation.
//   in:  A = PETSCII byte   out: A = screen code   clobbers: Y. (X preserved.)
// -----------------------------------------------------------------------------
petscii_to_screen_code:
    cmp #$FF
    bne _ptsc_convert
    lda #$5E                     // π → π
    rts
_ptsc_convert:
    pha
    lsr
    lsr
    lsr
    lsr
    lsr
    tay
    pla
    clc
    adc _ptsc_table,y
    rts

_ptsc_table:
    .byte $80, $00, $C0, $E0, $40, $C0, $80, $80

// -----------------------------------------------------------------------------
// screen_scroll_up — slide rows 1..24 of the output console up one row;
// blank row 24.
//   clobbers: A, X, Y, W2 (src ptr), W3 (count), GC_DEST (dst ptr).
// -----------------------------------------------------------------------------
screen_scroll_up:
    lda #0
    jsr scr_row_offset_to_w2_a       // W2 = row 0
    lda W2
    sta GC_DEST                      // dest = row 0
    lda W2+1
    sta GC_DEST+1
    lda W2
    clc
    adc #SCREEN_COLS                 // src = row 1
    sta W2
    bcc !+
    inc W2+1
!:
    lda #<((SCREEN_ROWS-1) * SCREEN_COLS)
    sta W3
    lda #>((SCREEN_ROWS-1) * SCREEN_COLS)
    sta W3+1
    jsr mem_copy_down                // gc.asm; src > dest, no aliasing
    lda #SCREEN_ROWS-1
    jsr scr_row_offset_to_w2_a
    lda #$20
    ldy #SCREEN_COLS-1
_sscr_clr:
    sta (W2),y
    dey
    bpl _sscr_clr
    rts
