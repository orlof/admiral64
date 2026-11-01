// -----------------------------------------------------------------------------
// plugins/gfx/hires_show.asm — HIRES_SHOW: a TYPE_CODE primitive of the HIRES
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("HIRES_SHOW")` it into its dict.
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
        jsr SYS_LENTER          // +0 signature (W0 := entry = HIRES_SHOW)

// ===== HIRES_SHOW: VIC -> mono hi-res (row table built by BITMAP(TRUE)) ====
HIRES_SHOW:
        inc $01                 // I/O in
        lda $DD02
        ora #$03
        sta $DD02
        lda $DD00
        and #$FC                // CIA2 bank bits = %00 -> bank 3
        sta $DD00
        lda #$78
        sta $D018               // matrix $DC00, bitmap $E000
        lda #$3B
        sta $D011               // BMM+DEN+RSEL
        lda #$C8
        sta $D016               // 40-col, MCM=0 (mono)
        dec $01
        clc                     // unified ABI: C clear = int return (value unused)
        rts
