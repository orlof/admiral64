// -----------------------------------------------------------------------------
// plugins/gfx/hires_color.asm — HIRES_COLOR: a TYPE_CODE primitive of the HIRES
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("HIRES_COLOR")` it into its dict.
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
        jsr SYS_LENTER          // +0 signature (W0 := entry = HIRES_COLOR)

// ===== HIRES_COLOR(fg=W1, bg=W2): fill matrix with (fg<<4)|bg ================
HIRES_COLOR:
        ldx #W1
        jsr SYS_ARG_INT         // W1 = fg
        jsr SYS_ARG_INT         // W2 = bg
        lda W1                  // fg
        asl
        asl
        asl
        asl
        sta B4                  // B4 = fg<<4
        lda W2                  // bg
        and #$0F
        ora B4
        sta B4                  // B4 = color byte
        lda #0
        sta W0                  // W0 (base) is no longer needed → reuse as ptr
        lda #>MATRIX
        sta W0+1
        ldx #3                  // 3 pages: $DC00-$DEFF
        ldy #0
        lda B4
hc_pg:
        sta (W0),y
        iny
        bne hc_pg
        inc W0+1
        dex
        bne hc_pg
        ldy #0                  // tail: $DF00-$DFE7 (232 bytes)
hc_tail:
        sta $DF00,y
        iny
        cpy #$E8
        bne hc_tail
        clc                     // unified ABI: C clear = int return (value unused)
        rts
