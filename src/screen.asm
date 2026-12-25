// -----------------------------------------------------------------------------
// screen.asm — two things: text output onto the running task's console, and
// the VIC itself (view_apply: text screen or bitmap).
//
// A console is a 25x40 cell image: the VIC text screen ($0400) while it is
// the one shown (CON_ON), else the hidden cells in the task area (con_base,
// console.asm). Every routine here goes through scr_row_offset_to_w2, which
// picks the image for the running task on each call — no cached pointer, so
// a console switch leaves nothing stale to refresh.
//
// Cursor state: SCREEN_ROW / SCREEN_COL (per task: part of the saved ZP
// file). Bypasses KERNAL CHROUT entirely — we own the PETSCII →
// screen-code translation, cursor state, and scrolling.
//
// Memory layout of the text view (VIC bank 0; view_apply sets it):
//   SCREEN_BASE ($0400): 25×40 screen codes
//   COLOR_BASE  ($D800): 25×40 4-bit foreground colors (through I/O)
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "sys.inc"

// -----------------------------------------------------------------------------
// view_apply — point the VIC at a view: A = 0 the text screen ($0400, bank
// 0), else the bitmap (bank 3, matrix $DC00, bitmap $E000, the mode in
// GFX_MODE). Sets the view's background and fills colour RAM with the view's
// colour — colour RAM is global, so every change of view refills it. The
// text view has the colours of the console in $0400 (CON_ON: con_service
// comes here after every swap of the cells): its background, and its text
// colour in colour RAM and in the border. The bitmap view has GFX_BG and
// GFX_INK3 and leaves the border as the console under it set it. VIC_ON :=
// A. The only code that writes these registers — but for one bit: bit 1 of
// $D018 is the character set (0 = upper case + graphics, 1 = lower + upper
// case), and it is the whole of that state. The KERNAL's SCNKEY flips it on
// SHIFT+C=, screen_put_char sets it on CHR(14) / CHR(142), and both views
// carry it over here (the bitmap view ignores the bit). Leaf.
//   clobbers: A, X.
view_apply:
    sta VIC_ON
    inc $01                          // $34 → $35 (I/O in)
    tax
    beq !+
    ldx #1                           // X = 0 text, 1 bitmap
!:
    lda $DD00
    and #$FC
    ora _va_bank,x                   // the CIA2 bank bits
    sta $DD00
    lda VIC_MEMPTR
    and #$02                         // the character set, as it was
    ora _va_memptr,x
    sta VIC_MEMPTR
    lda _va_d011,x
    sta $D011
    txa
    beq _va_text
    lda GFX_MODE
    sta $D016
    lda GFX_BG
    sta VIC_BG
    lda GFX_INK3
    jmp _va_fill
_va_bank:   .byte $03, $00           // bank 0 ($0000) / bank 3 ($C000)
_va_memptr: .byte $15, $78           // screen $0400, the ROM's characters /
                                     //   matrix $DC00, bitmap $E000
_va_d011:   .byte $1B, $3B           // DEN + RSEL / the same + BMM
_va_bg:     .byte COLOR_BG, COLOR1_BG    // per console: the background,
_va_fg:     .byte COLOR_FG, COLOR1_FG    // the text and the border
_va_text:
    lda #GFX_HIRES                   // 40 columns, MCM off
    sta $D016
    ldx CON_ON                       // the console whose cells are shown
    lda _va_bg,x
    sta VIC_BG
    lda _va_fg,x
    sta VIC_BORDER
_va_fill:
    ldx #0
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
// screen_init — show the text view, then clear the screen (console 0 is the
// shown one at boot: task_init ran first, so the colours are console 0's and
// VIC_ON = 0 is true from here on). A warm boot out of the bitmap view
// (BITMAP) comes through here too.
// Leaf helper: no preamble, no alloc.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
screen_init:
    lda #0
    jsr view_apply                   // (brackets its own I/O banking)
    // Fall into screen_clear (fills the console with $20 + resets cursor).

// -----------------------------------------------------------------------------
// screen_clear — fill the running task's console with screen-code space
// ($20), cursor → 0,0. Leaves color RAM and VIC registers alone. Row by row
// through scr_row_offset_to_w2, so the hidden console clears where it is.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
screen_clear:
    lda #0
    sta SCREEN_COL
    lda #SCREEN_ROWS-1
    sta SCREEN_ROW
_scl_row:
    lda SCREEN_ROW
    jsr scr_blank_row_a
    dec SCREEN_ROW
    bpl _scl_row
    inc SCREEN_ROW                   // $FF → 0
    rts

// -----------------------------------------------------------------------------
// screen_show_cursor / screen_hide_cursor — set / clear the reverse-video bit
// of the cell at (SCREEN_ROW, SCREEN_COL) on the output console. One body:
// bit 7 := the carry. Each may be repeated (show, show is one cursor). A cell
// that was reversed before the cursor came — a control code, WSET — is plain
// after it left: the cursor keeps no copy of what it covers.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
screen_show_cursor:
    sec
    .byte $24                        // bit zp: over the clc
screen_hide_cursor:
    clc
    php
    jsr scr_row_offset_to_w2
    ldy SCREEN_COL
    lda (W2),y
    asl
    plp
    ror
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
    cmp #$0E                         // CHR(14): lower + upper case
    beq _spc_case
    cmp #$8E                         // CHR(142): upper case + graphics
    beq _spc_case

    tay
    jsr scr_row_offset_to_w2         // W2 = row base (keeps Y)
    tya
    jsr petscii_to_screen_code
    ldy SCREEN_COL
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
    // Cursor fell off the bottom (row 25: it never is further down — CURSOR
    // clips, nothing else sets it): scroll up, back onto the last row.
    jsr screen_scroll_up
    dec SCREEN_ROW
scr_done:
    rts

// The character set: bit 1 of $D018 (see view_apply). A = $0E sets it, $8E
// clears it; no cell is written and the cursor stays.
_spc_case:
    tax
    inc $01                          // $34 → $35 (I/O in)
    lda VIC_MEMPTR
    ora #$02
    cpx #$80
    bcc !+
    eor #$02
!:
    sta VIC_MEMPTR
    dec $01
    rts

// -----------------------------------------------------------------------------
// scr_row_offset_to_w2 — W2 = base of row SCREEN_ROW on the running task's
// console (console N is task N's): the screen itself when that console is
// the shown one (CON_ON), else the hidden cells. The row tables are the
// screen's own addresses, so the shown console — the usual case — costs two
// table reads; con_base (task.asm) is the hidden cells' distance from $0400
// and is added for the other one.
// scr_row_offset_to_w2_a — same for an arbitrary row in A.
//   clobbers: A, X (Y is kept: callers rely on it). W2 written.
// -----------------------------------------------------------------------------
scr_row_offset_to_w2:
    lda SCREEN_ROW
    // fall through
scr_row_offset_to_w2_a:
    tax                              // X = row
    lda screen_row_lo,x
    sta W2
    lda screen_row_hi,x
    sta W2+1
    lda ts_cur
    cmp CON_ON
    beq _sro_done
    clc
    lda W2
    adc con_base_lo
    sta W2
    lda W2+1
    adc con_base_hi
    sta W2+1
_sro_done:
    rts

// screen_row_lo / screen_row_hi — the 25 rows of the screen at $0400.
screen_row_lo:
    .fill SCREEN_ROWS, <(SCREEN_BASE + i * SCREEN_COLS)
screen_row_hi:
    .fill SCREEN_ROWS, >(SCREEN_BASE + i * SCREEN_COLS)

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
// scr_blank_row_a — fill row A of the output console with spaces.
//   clobbers: A, X, Y, W2.
// -----------------------------------------------------------------------------
screen_scroll_up:
    lda #0
    jsr scr_row_offset_to_w2_a       // row 0: the destination
    lda W2
    sta GC_DEST
    lda W2+1
    sta GC_DEST+1
    lda #1
    jsr scr_row_offset_to_w2_a       // row 1: the source
    lda #<((SCREEN_ROWS-1) * SCREEN_COLS)
    sta W3
    lda #>((SCREEN_ROWS-1) * SCREEN_COLS)
    sta W3+1
    jsr mem_copy_down                // mem.asm; the destination is below
    lda #SCREEN_ROWS-1
scr_blank_row_a:
    jsr scr_row_offset_to_w2_a
    lda #$20
    ldy #SCREEN_COLS-1
!:
    sta (W2),y
    dey
    bpl !-
    rts
