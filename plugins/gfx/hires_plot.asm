// -----------------------------------------------------------------------------
// plugins/gfx/hires_plot.asm — HIRES_PLOT: a TYPE_CODE primitive of the HIRES
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("HIRES_PLOT")` it into its dict.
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
        jsr SYS_LENTER          // +0 signature (W0 := entry = HIRES_PLOT)

// ===== HIRES_PLOT(x=W1 16-bit, y=W2, mode=W3): write the pixel bit ===========
// mode (gfx.inc, "Draw mode"): 0 clears the pixel, 1 sets it, -1 flips it.
HIRES_PLOT:
        ldx #W1
        jsr SYS_ARG_INT         // W1 = x
        jsr SYS_ARG_INT         // W2 = y
        jsr SYS_ARG_INT         // W3 = mode; A = its low byte
        sta B3                  // B3 = mode
        lda W1                  // x lo
        sta B6
        lda W1+1                // x hi
        sta B7
        ldy #0
        lda W2                  // y
        sta B4
        and #$07
        sta B5                  // y & 7
        lda B4
        lsr
        lsr
        lsr                     // charrow
        asl                     // *2 (word index)
        tax
        lda YTBL,x
        sta W0
        lda YTBL+1,x
        clc
        adc B7                  // + x_hi
        sta W0+1
        lda B6
        and #$F8
        ora B5
        tay                     // Y = (x_lo & $F8) | (y&7)
        lda B6
        and #$07
        tax                     // shift count
        lda #$80
hp_msk:
        dex
        bmi hp_put
        lsr
        bpl hp_msk              // N=0 after LSR -> always taken
hp_put:
        ldx B3                  // A = the pixel's bit
        bmi hp_flip
        bne hp_set
        eor #$FF                // clear: old AND NOT bit
        and (W0),y
        .byte $2C               // (bit abs: skip the eor)
hp_flip:
        eor (W0),y
        .byte $2C               // (bit abs: skip the ora)
hp_set:
        ora (W0),y
        sta (W0),y
        clc                     // unified ABI: C clear = int return (value unused)
        rts
