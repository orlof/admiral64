// -----------------------------------------------------------------------------
// console.asm — the two consoles and the view: what is on the VIC screen.
//
// Console N is task N's, for good: a task prints on its own console and
// nowhere else. A console is a 25x40 cell image. One of the two is in the
// VIC's text screen ($0400) — CON_ON — and the cells of the other, the
// hidden one, are in the task area (TA_CON; con_base, task.asm). A switch
// (con_service) swaps the two images in place. screen.asm picks the image
// on every row access from ts_cur and CON_ON, so nothing caches a pointer.
//
// The view (sys.inc): the VIC shows the text screen or — in the graphics
// configuration — the bitmap, which belongs to neither task: both draw into
// the same one. GFX_VIS is the view the user wants, VIC_ON the one that is
// applied (view_apply, screen.asm); the consoles go on living under the
// bitmap. Two keys, two bytes, both written by the IRQ — which takes the key
// out of the key buffer and ends the running task's slice — and served by
// con_service at the next task_switch: a statement boundary or a wait, never
// inside the IRQ:
//   F7   con_next: the other console (CON_VIS ^= 1), and the text view;
//   F5   the bitmap on / off (GFX_VIS ^= 1), over whichever console.
//
// Keyboard: the task of CON_VIS is the only one that reads keys
// (kbd_getchar, KEY()) and the one RUN/STOP breaks — under the bitmap too:
// it is the task of the console the bitmap was opened from.
//
// Until task 1 exists (ts_two; task_boot1) there is one console and F7
// does nothing.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "sys.inc"

// -----------------------------------------------------------------------------
// con_next — F7. CON_VIS := the other console, shown: the key leaves the
// bitmap view. Three bytes — the third is the request for a task_switch, so
// the running task serves it at its next statement, not at the end of its
// slice. Called from the IRQ. Clobbers A.
// -----------------------------------------------------------------------------
con_next:
    lda ts_two
    beq con_open                     // (rts) task 1 is not there yet
    sta TASK_SWITCH_PENDING          // (non-zero)
    lda #0
    sta GFX_VIS
    lda CON_VIS
    eor #1
    sta CON_VIS
// con_open — SYS_CONSOLE, a slot of the plugin ABI (sys.inc) from the time a
// task had to ask for a console. Every task has one now: nothing to do.
con_open:
    rts

// -----------------------------------------------------------------------------
// con_service — make the VIC show what the user asked for. Fast rts when it
// already does. Two steps, in this order:
//   the cells: $0400 holds the console of CON_VIS — swap the screen with the
//       hidden cells when it holds the other one (what was there becomes the
//       hidden console). Under the bitmap too, where nobody sees it: the
//       task that has the keyboard has its cells in $0400, always (EDIT
//       writes there once it has a key);
//   the view: GFX_VIS against VIC_ON (view_apply). After a swap always, so
//       colour RAM is filled anew — and only after it, so the wrong console
//       is never seen.
// Works on TB_PTR / TB_PTR2 (task.asm's transient pointers) and the HW stack
// only, so it runs in anybody's register file; never allocates. Called first
// thing in task_switch. Clobbers A, X, Y.
// -----------------------------------------------------------------------------
con_service:
    lda CON_VIS                      // read once: the IRQ may flip it again
    cmp CON_ON
    bne _cs_cells
    lda GFX_VIS                      // read once, likewise
    cmp VIC_ON
    beq con_open                     // (rts)
    jmp view_apply
_cs_cells:
    sta CON_ON
    lda #<SCREEN_BASE
    sta TB_PTR
    lda #>SCREEN_BASE
    sta TB_PTR+1
    .errorif (SCREEN_BASE & $FF) != 0, "con_service: SCREEN_BASE is taken to be page-aligned"
    lda con_base_lo                  // the hidden cells: con_base + $0400
    sta TB_PTR2                      // (whose low byte is 0)
    clc
    lda con_base_hi
    adc #>SCREEN_BASE
    sta TB_PTR2+1
    ldx #>CON_BUF_SIZE               // whole pages still to do
    ldy #0
_cs_swap:
    lda (TB_PTR),y
    pha
    lda (TB_PTR2),y
    sta (TB_PTR),y
    pla
    sta (TB_PTR2),y
    iny
    bne !+
    inc TB_PTR+1
    inc TB_PTR2+1
    dex
!:
    cpy #<CON_BUF_SIZE
    bne _cs_swap
    txa
    bne _cs_swap                     // ends at the size's low byte in the last page
    lda GFX_VIS
    jmp view_apply
