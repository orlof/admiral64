// -----------------------------------------------------------------------------
// plugins/gfx/mc_plot.asm — MC_PLOT: a TYPE_CODE primitive of the MC
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("MC_PLOT")` it into its dict.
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
        jsr SYS_LENTER          // +0 signature (W0 := entry = MC_PLOT)

// ===== MC_PLOT(x=W1 0..159, y=W2, ink=W3 0..3): set the 2-bit pixel ==========
// Port of xcb3 lib_gfx's PlotMC. Byte addressing uses the same `asl; rol W0+1`
// carry trick as the hi-res routines so x_mc >= 128 doesn't lose the high
// byte. Mask + pattern are computed inline (no fixed tables in RAM).
//
//   byte_addr  = YTBL[charrow] + (x & $FC) * 2
//   Y register = y & 7                       (within-cell row)
//   pixel bit-field = bits at position (3 - (x & 3)) * 2 within the byte
MC_PLOT:
        // Read args.
        ldx #W1
        jsr SYS_ARG_INT         // x_mc (0..159)
        sta B6
        jsr SYS_ARG_INT         // y    (0..199)
        sta B4
        jsr SYS_ARG_INT         // ink  (0..3: the low two bits)
        and #$03
        sta B7

        // Y = y & 7 (within-cell row).
        lda B4
        and #$07
        tay
        sta B5                  // save for the charrow calc

        // X = charrow * 2 (word offset into YTBL).
        lda B4
        eor B5                  // y & ~7 = charrow * 8
        lsr                     // charrow * 4
        lsr                     // charrow * 2
        tax

        // W0 = YTBL[charrow] + (x & $FC) * 2 — the column byte offset within
        // the row is up to 320, so we asl into a fresh W0+1 to capture the
        // carry, then chain the row-base add.
        lda #0
        sta W0+1
        lda B6
        and #$FC
        asl                     // (x & $FC) * 2, low byte; C = carry
        rol W0+1                // shift carry into W0+1 bit 0
        adc YTBL,x              // + row base low
        sta W0
        lda YTBL+1,x
        adc W0+1                // + row base high + previous carry
        sta W0+1

        // Shift count = (3 - (x & 3)) * 2 in {0, 2, 4, 6}.
        lda B6
        and #$03
        eor #$03
        asl
        tax

        // B6 = field mask (3 << shift), B7 = ink << shift. Both start at the
        // low end and shift left together.
        lda #$03
        sta B6
mc_sh:
        cpx #0
        beq mc_set
        asl B7
        asl B6
        dex
        bne mc_sh
mc_set:
        lda B6
        eor #$FF
        and (W0),y              // clear the 2-bit field
        ora B7                  // set ink<<shift
        sta (W0),y
        clc                     // unified ABI: C clear = int return (value unused)
        rts
