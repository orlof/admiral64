// -----------------------------------------------------------------------------
// plugins/gfx/mc_show.asm — MC_SHOW: a TYPE_CODE primitive of the MC
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("MC_SHOW")` it into its dict.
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
        jsr SYS_LENTER          // +0 signature (W0 := entry = MC_SHOW)

// ===== MC_SHOW: VIC -> multicolor bitmap mode (row table from BITMAP) ======
// Also sets $D021 (ink-0 / bg) to blue as a sensible default. Color RAM at
// $D800 (ink-3) is left to MC.COLOR — filling it from here would write under
// VIC bank 3's bitmap RAM where the heap also lives (RAM and color RAM share
// $D800 addresses but live on different planes selected by $01; the tests run
// without banking so the auto-fill would clobber heap handles).
MC_SHOW:
        inc $01
        lda $DD02
        ora #$03
        sta $DD02
        lda $DD00
        and #$FC
        sta $DD00               // bank 3
        lda #$78
        sta $D018
        lda #$3B
        sta $D011               // BMM+DEN+RSEL
        lda #$D8
        sta $D016               // 40-col, MCM=1
        lda #$06
        sta $D021               // ink-0 bg = blue
        dec $01
        clc                     // unified ABI: C clear = int return (value unused)
        rts
