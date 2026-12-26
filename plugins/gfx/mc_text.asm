// -----------------------------------------------------------------------------
// plugins/gfx/mc_text.asm — MC_TEXT: a TYPE_CODE primitive of the MC
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("MC_TEXT")` it into its dict.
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
        jsr SYS_LENTER          // +0 signature (W0 := entry = MC_TEXT)

// ===== MC_TEXT(col=W1, row=W2, str=W3, ink=B0:B1, bg=B2:B3) ================
// Same envelope as HIRES_TEXT but emits MC-shaped pixels. Each font byte is
// "shrunk" to 3 MC pixels (fields 1, 2, 3) by sampling the C64 char ROM's
// content-area bit pairs (6,5)/(4,3)/(2,1) — same algorithm as xcb3 lib_gfx.
// Field 0 is left as bg, giving each glyph a 1-MC-pixel right padding so they
// sit cleanly side-by-side. INK and BG are 2-bit values (0..3); the displayed
// colour for each comes from the standard MC palette (00=$D021, 01/10=matrix
// nibbles, 11=$D800).
//
// Scratch additions vs HIRES_TEXT:
//   B3       = ink pattern = ink * $55 (4 replicas).
//   B4       = bg pattern  = bg  * $55.
//   B5       = per-row shrunk-mask scratch.
MC_TEXT:
        // Compute PETSCII-table address.
        clc
        lda W0
        adc #<(_mt_petscii - MC_TEXT)
        sta B6
        lda W0+1
        adc #>(_mt_petscii - MC_TEXT)
        sta B7

        // The integer arguments: their value words → their values.
        ldx #W1
        jsr SYS_ARG_INT              // W1 = col
        jsr SYS_ARG_INT              // W2 = row
        ldx #B0
        jsr SYS_ARG_INT              // B0 = ink
        jsr SYS_ARG_INT              // B2 = bg

        // BG -> pattern in B4. Do BG FIRST: the ink's pattern goes to B3.
        lda B2
        and #$03
        sta B4
        asl
        asl
        ora B4
        sta B4
        asl
        asl
        asl
        asl
        ora B4
        sta B4

        // INK -> pattern in B3.
        lda B0
        and #$03
        sta B3
        asl
        asl
        ora B3
        sta B3
        asl
        asl
        asl
        asl
        ora B3
        sta B3

        // COL, ROW into W0 = bitmap base. ROW->charrow*8 lookup; COL*8 add.
        // (MC bytes are 8 per cell same as HIRES — the doubling is only in
        // the X-pixel direction, not byte layout.)
        lda W1
        sta B0                       // col (we've consumed B0:B1 as INK already)
        lda W2
        asl
        tax
        lda YTBL,x
        sta W0
        lda YTBL+1,x
        sta W0+1
        lda B0
        asl
        asl
        asl
        bcc !+
        inc W0+1
        clc
!:
        adc W0
        sta W0
        bcc !+
        inc W0+1
!:

        // STR deref (same shape as HIRES_TEXT).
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

        sei
        lda $01
        pha
        lda #$31
        sta $01

        lda B1
        beq mt_done

        lda #0
        sta B0                       // char index

mt_char_loop:
        ldy B0
        lda (W2),y
        cmp #$FF
        bne mt_convert
        lda #$5E
        bra(mt_have_code)
mt_convert:
        sta B2
        lsr
        lsr
        lsr
        lsr
        lsr
        tay
        lda (B6),y
        clc
        adc B2
mt_have_code:

        sta W1
        lda #0
        sta W1+1
        asl W1
        rol W1+1
        asl W1
        rol W1+1
        asl W1
        rol W1+1
        clc
        lda W1+1
        adc #$D0
        sta W1+1

        // 8 byte-rows: per-row "shrink" pairs (6,5), (4,3), (2,1) of font byte
        // into MC fields 1, 2, 3 of B5; combine with ink/bg patterns.
        ldy #7
mt_row_loop:
        lda (W1),y                   // font byte
        tax                           // save in X for re-AND
        and #$60                      // any of font bits 6,5 set?
        beq !+
        lda #$30                      // -> field 1 active
!:
        sta B5

        txa
        and #$18                      // bits 4,3?
        beq !+
        lda #$0C
!:
        ora B5
        sta B5

        txa
        and #$06                      // bits 2,1?
        beq !+
        lda #$03
!:
        ora B5
        sta B5                        // B5 = full 3-bit "ink mask" (fields 1/2/3)

        // Output byte = (mask AND ink_pattern) | (~mask AND bg_pattern).
        and B3                        // A still = mask -> ink bits at marked fields
        sta B2                        // stash combined fg portion
        lda B5
        eor #$FF
        and B4                        // bg bits at unmarked fields
        ora B2
        sta (W0),y

        dey
        bpl mt_row_loop

        clc
        lda W0
        adc #8
        sta W0
        bcc !+
        inc W0+1
!:

        inc B0
        lda B0
        cmp B1
        bcc mt_char_loop

mt_done:
        pla
        sta $01
        cli
        clc                     // unified ABI: C clear = int return (value unused)
        rts

_mt_petscii:
        .byte $80, $00, $C0, $E0, $40, $C0, $80, $80
