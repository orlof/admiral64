// -----------------------------------------------------------------------------
// plugins/gfx/hires_text.asm — HIRES_TEXT: a TYPE_CODE primitive of the HIRES
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("HIRES_TEXT")` it into its dict.
// Call convention and memory map: plugins/gfx/gfx.inc.
// -----------------------------------------------------------------------------
#import "defs.asm"
#import "sys.inc"
#import "pic.inc"
#import "gfx.inc"

.var pbase = $1000
.if (cmdLineVars.containsKey("base")) .eval pbase = cmdLineVars.get("base").asNumber()
* = pbase "Plugin"

lib_base:
        jsr SYS_LENTER          // +0 signature (W0 := entry = HIRES_TEXT)

// ===== HIRES_TEXT(col=W1, row=W2, str=W3, mode=B0:B1, bgmode=B2:B3) =========
// Paint a string into the bitmap from char ROM at $D000 (charset 0 —
// uppercase + graphics, matches our REPL). No double-size.
//
// Two modes, as xcb3 lib_gfx's `Text` has them (gfx.inc, "Draw mode"): mode
// is for the glyph's own pixels (the pen), bgmode for the rest of the cell
// (the paper). Each is 1 = set the pixels, 0 = clear them, -1 = transparent:
// leave what is there. 1 and 0 is the glyph as it is in the ROM, opaque.
// The colours are the matrix's (COLOR).
//
// Bracketed by sei/$01-flip/cli so char ROM is readable. While flipped, I/O
// is gone — the timer IRQ would mis-ack CIA1 if it fired, hence the sei.
//
// Scratch:
//   W0       = current bitmap byte (cell base, row 0). Advances by 8 per char.
//   W1       = current font byte address ($D000 + screen_code * 8).
//   W2       = STR payload pointer (advances past O_HEADER once).
//   B0       = char index (0..len-1).
//   B1       = remaining length (decremented per char so loop exit is bne).
//   B2       = scratch (saved low byte across petscii_to_screen_code split).
//   B3       = the glyph row being written.
//   B4, B5   = pen mode, paper mode: 0 clear, 1..$7F set, $80..$FF transparent.
//   W3 (lo)  = the pen's part of the row (after the string is dereferenced).
//   B6:B7    = PETSCII->screen offset table pointer (set once at entry).
HIRES_TEXT:
        // 0) The integer arguments: their value words → their values. The
        // modes are taken at once, before B0 and B2 are reused.
        ldx #W1
        jsr SYS_ARG_INT              // W1 = col
        jsr SYS_ARG_INT              // W2 = row
        ldx #B0
        jsr SYS_ARG_INT              // A = mode
        sta B4
        jsr SYS_ARG_INT              // A = bgmode
        sta B5

        // 1) Compute the PETSCII table address inside this blob (PI: blob can
        // live anywhere on the heap, so build the pointer from W0 = base).
        clc
        lda W0
        adc #<(_ht_petscii - HIRES_TEXT)
        sta B6
        lda W0+1
        adc #>(_ht_petscii - HIRES_TEXT)
        sta B7

        // 2) Read COL, ROW. Compute W0 = bitmap base for (col, row).
        lda W1                       // col (0..39)
        sta B0                       // stash col
        lda W2                       // row (0..24)
        asl                           // *2 = word index into YTBL
        tax
        lda YTBL,x
        sta W0
        lda YTBL+1,x
        sta W0+1
        // Add col * 8 to W0 (col<=39 so col*8 <=312 — must carry into hi).
        lda B0
        asl
        asl
        asl                           // A = col_lo<<3; C may be set
        bcc !+
        inc W0+1
        clc
!:
        adc W0
        sta W0
        bcc !+
        inc W0+1
!:

        // 3) Deref STR. (W3),0..1 = H_PTR; (H_PTR),0..1 = O_LEN; bytes at +2.
        // W3 = the string's value word: the kernel derefs it (a short one has no
        // object). W0, the bitmap base, waits on the HW stack.
        lda W0
        pha
        lda W0+1
        pha
        lda W3
        sta W0
        lda W3+1
        sta W0+1
        jsr SYS_DEREF_W0_TO_W2       // W2 = the bytes, A:X = their count
        // Long strings are truncated to the length's low byte — a screen row
        // is only 40 columns anyway.
        sta B1
        pla
        sta W0+1
        pla
        sta W0

        // 4) Bank flip: sei; push $01; set $01=$31 (char ROM at $D000).
        sei
        lda $01
        pha
        lda #$31
        sta $01

        // 5) Bail immediately if string is empty (len=0).
        lda B1
        beq ht_done

        lda #0
        sta B0                       // char index

ht_char_loop:
        // Read PETSCII at W2[B0].
        ldy B0
        lda (W2),y
        // PETSCII -> screen code: special-case $FF (pi -> $5E), else add
        // table[top3].
        cmp #$FF
        bne ht_convert
        lda #$5E
        bra(ht_have_code)
ht_convert:
        sta B2                       // save original PETSCII
        lsr
        lsr
        lsr
        lsr
        lsr
        tay                           // Y = top3 (0..7)
        lda (B6),y                   // table[top3] = offset
        clc
        adc B2                       // screen code = (table[top3] + petscii) mod 256
ht_have_code:

        // W1 = $D000 + screen_code * 8.
        // (A = screen_code, max $FF -> *8 = $7F8 which fits 11 bits; high byte
        // of the *8 result is in 0..7, added to $D0.)
        sta W1                        // W1 lo = screen_code (for the asl chain)
        lda #0
        sta W1+1
        asl W1
        rol W1+1
        asl W1
        rol W1+1
        asl W1
        rol W1+1
        // Add $D000 to W1.
        clc
        lda W1+1
        adc #$D0
        sta W1+1

        // Render 8 byte-rows, Y=7..0: the pen's share of the row (the
        // glyph's bits) OR the paper's (the other bits), each by its mode.
        // The bitmap reads as RAM under the char ROM's $01 ($E000 up).
        ldy #7
ht_row_loop:
        lda (W1),y
        sta B3                       // the glyph row
        ldx B4                       // pen
        beq ht_pen_clr
        bpl ht_pen_ok                // set: the glyph's bits
        and (W0),y                   // transparent: what is there
        .byte $2C                    // (bit abs: skip the lda)
ht_pen_clr:
        lda #0
ht_pen_ok:
        sta W3
        lda B3
        eor #$FF                     // the paper's bits
        ldx B5                       // paper
        beq ht_pap_clr
        bpl ht_pap_ok                // set
        and (W0),y                   // transparent
        .byte $2C
ht_pap_clr:
        lda #0
ht_pap_ok:
        ora W3
        sta (W0),y
        dey
        bpl ht_row_loop

        // Advance bitmap pointer by 8 (next cell column).
        clc
        lda W0
        adc #8
        sta W0
        bcc !+
        inc W0+1
!:

        // char index++; loop while < len.
        inc B0
        lda B0
        cmp B1
        bcc ht_char_loop

ht_done:
        pla
        sta $01
        cli
        clc                     // unified ABI: C clear = int return (value unused)
        rts

_ht_petscii:
        .byte $80, $00, $C0, $E0, $40, $C0, $80, $80
