// -----------------------------------------------------------------------------
// plugins/gfx/mc_color.asm — MC_COLOR: a TYPE_CODE primitive of the MC
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("MC_COLOR")` it into its dict.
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
        jsr SYS_LENTER          // +0 signature (W0 := entry = MC_COLOR)

// ===== MC_COLOR(c01=W1, c10=W2, c11=W3): matrix nibbles + ink 3 =============
MC_COLOR:
        ldy #0
        lda (W1),y              // c01
        asl
        asl
        asl
        asl
        sta B4
        lda (W2),y              // c10
        and #$0F
        ora B4
        sta B4                  // matrix byte = (c01<<4)|c10
        lda (W3),y              // c11
        and #$0F
        sta B5                  // color-RAM byte
        // fill matrix $DC00-$DFE7 (1000) with B4
        lda #0
        sta W0
        lda #>MATRIX
        sta W0+1
        ldx #3
        ldy #0
        lda B4
mcc_pg:
        sta (W0),y
        iny
        bne mcc_pg
        inc W0+1
        dex
        bne mcc_pg
        ldy #0
        lda B4
mcc_tail:
        sta $DF00,y
        iny
        cpy #$E8
        bne mcc_tail
        // ink 3 is colour RAM, which the text view uses too: the kernel
        // fills it with GFX_INK3 whenever the bitmap comes on show. Have the
        // view applied again in case it is on show now.
        lda B5
        sta GFX_INK3
        lda #VIEW_STALE
        sta VIC_ON
        clc                     // unified ABI: C clear = int return (value unused)
        rts
