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

// ===== MC_COLOR(c01=W1, c10=W2, c11=W3): matrix nibbles + color RAM ==========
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
        // fill color RAM $D800-$DBE7 (1000) with B5 (needs I/O)
        inc $01
        lda #0
        sta W0
        lda #$D8
        sta W0+1
        ldx #3
        ldy #0
        lda B5
mcc_cpg:
        sta (W0),y
        iny
        bne mcc_cpg
        inc W0+1
        dex
        bne mcc_cpg
        ldy #0
        lda B5
mcc_ctail:
        sta $DB00,y             // $DB00-$DBE7 (232 bytes)
        iny
        cpy #$E8
        bne mcc_ctail
        dec $01
        clc                     // unified ABI: C clear = int return (value unused)
        rts
