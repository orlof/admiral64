// -----------------------------------------------------------------------------
// plugins/gfx/text_show.asm — TEXT_SHOW: a TYPE_CODE primitive of the TEXT
// graphics library (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("TEXT_SHOW")` it into its dict.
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
        jsr SYS_LENTER          // +0 signature (W0 := entry = TEXT_SHOW)

// ===== TEXT_SHOW: VIC -> 40x25 text, bank 0, screen $0400, charset ROM =======
TEXT_SHOW:
        inc $01                 // $34 -> $35 (I/O in)
        lda $DD02
        ora #$03
        sta $DD02
        lda $DD00
        ora #$03                // CIA2 bank bits = %11 -> bank 0
        sta $DD00
        lda #$15
        sta $D018               // screen $0400, charset ROM
        lda #$1B
        sta $D011               // DEN+RSEL, BMM=0 (text)
        lda #$C8
        sta $D016               // 40-col, MCM=0
        dec $01                 // $35 -> $34
        clc                     // unified ABI: C clear = int return (value unused)
        rts
