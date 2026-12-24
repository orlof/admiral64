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

// ===== MC_SHOW: the bitmap view is multicolor; show it ======================
// As HIRES_SHOW (see there): GFX_MODE and a request, no VIC register. The
// background (ink 0) is GFX_BG — blue from boot; ink 3 is GFX_INK3, set by
// MC_COLOR. The kernel puts both in place whenever the bitmap comes on show.
MC_SHOW:
        lda GFX_CONFIG
        beq ms_done
        lda #GFX_MC
        sta GFX_MODE
        lda #VIEW_STALE
        sta VIC_ON              // a bitmap that is on show changes mode
        jsr SYS_TASK_CUR
        cmp CON_VIS
        bne ms_done
        lda #1
        sta GFX_VIS
ms_done:
        clc                     // unified ABI: C clear = int return (value unused)
        rts
