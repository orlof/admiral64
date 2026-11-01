// -----------------------------------------------------------------------------
// plugins/gfx/gfx_cls.asm — GFX_CLS: a TYPE_CODE primitive of the HIRES and MC
// graphics libraries (examples/*.admiral). Built by tools/build_plugin.py like
// every other plugin; tools/pack_object.py seeds the record onto the pack-time
// disk so the library source can `LOAD("GFX_CLS")` it into its dict.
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
        jsr SYS_LENTER          // +0 signature (W0 := entry = GFX_CLS)

// ===== HIRES_CLS / MC_CLS: zero the bitmap $E000-$FF3F (8000 bytes) ==========
GFX_CLS:
        lda #0
        sta W0
        lda #>BITMAP
        sta W0+1
        ldx #31                 // 31 full pages: $E000-$FEFF
        ldy #0
        lda #0
gc_pg:
        sta (W0),y
        iny
        bne gc_pg
        inc W0+1
        dex
        bne gc_pg
        ldy #0                  // tail: $FF00-$FF3F (64 bytes)
gc_tail:
        sta $FF00,y
        iny
        cpy #$40
        bne gc_tail
        clc                     // unified ABI: C clear = int return (value unused)
        rts
