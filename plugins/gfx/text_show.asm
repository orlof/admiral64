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

// ===== TEXT_SHOW: leave the bitmap view — back to the text console ==========
// What F8 does from the keyboard. Only for the task that has the keyboard:
// the other shell does not change what the user is looking at. The kernel
// applies the view (sys.inc, "The view").
TEXT_SHOW:
        jsr SYS_TASK_CUR
        cmp CON_VIS
        bne ts_done
        lda #0
        sta GFX_VIS
ts_done:
        clc                     // unified ABI: C clear = int return (value unused)
        rts
