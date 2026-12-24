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

// ===== HIRES_SHOW: the bitmap view is mono hi-res; show it ==================
// The kernel owns the VIC (sys.inc, "The view"): this only says what the
// bitmap view is (GFX_MODE) and asks for it (GFX_VIS) — the registers follow
// at the caller's next yield point, within a time slice. The view changes
// only when the caller's task has the keyboard; from the other shell SHOW
// sets the mode and the user gets there with F8. Nothing in the text
// configuration: there is no bitmap.
HIRES_SHOW:
        lda GFX_CONFIG
        beq hs_done
        lda #GFX_HIRES
        sta GFX_MODE
        lda #VIEW_STALE
        sta VIC_ON              // a bitmap that is on show changes mode
        jsr SYS_TASK_CUR
        cmp CON_VIS
        bne hs_done
        lda #1
        sta GFX_VIS
hs_done:
        clc                     // unified ABI: C clear = int return (value unused)
        rts
