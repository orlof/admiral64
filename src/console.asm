// -----------------------------------------------------------------------------
// console.asm — the two consoles: one fullscreen text console per task.
//
// Console N is task N's, for good: a task prints on its own console and
// nowhere else. A console is a 25x40 cell image. One of the two is on the
// VIC screen ($0400) — CON_ON — and the cells of the other, the hidden one,
// are in the task area (TA_CON; con_base, task.asm). A switch (con_service)
// swaps the two images in place and refills colour RAM (it is global).
// screen.asm picks the image on every row access from ts_cur and CON_ON, so
// nothing caches a pointer.
//
// Keyboard: the task of CON_VIS (the console the user asked for) is the
// only one that reads keys (kbd_getchar, KEY()). The IRQ's CTRL+C= chord
// flips CON_VIS (con_next: one byte); the swap happens at the next
// task_switch, i.e. a statement boundary or a wait — never inside the IRQ.
//
// Until task 1 exists (ts_two; task_boot1) there is one console and the
// chord does nothing.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// -----------------------------------------------------------------------------
// con_next — CON_VIS := the other console. One byte: called from the IRQ.
// Clobbers A.
// -----------------------------------------------------------------------------
con_next:
    lda ts_two
    beq con_open                     // (rts) task 1 is not there yet
    lda CON_VIS
    eor #1
    sta CON_VIS
// con_open — SYS_CONSOLE, a slot of the plugin ABI (sys.inc) from the time a
// task had to ask for a console. Every task has one now: nothing to do.
con_open:
    rts

// -----------------------------------------------------------------------------
// con_service — make $0400 show CON_VIS. Fast rts when it already does.
// Otherwise swap the screen with the hidden cells — what was shown becomes
// the hidden console — and refill colour RAM. Works on TB_PTR / TB_PTR2
// (task.asm's transient pointers) and the HW stack only, so it runs in
// anybody's register file; never allocates. Called first thing in
// task_switch. Clobbers A, X, Y.
// -----------------------------------------------------------------------------
con_service:
    lda CON_VIS                      // read once: the IRQ may flip it again
    cmp CON_ON
    beq con_open                     // (rts)
    sta CON_ON
    lda #<SCREEN_BASE
    sta TB_PTR
    lda #>SCREEN_BASE
    sta TB_PTR+1
    clc
    lda con_base_lo
    adc #O_HEADER
    sta TB_PTR2
    lda con_base_hi
    adc #0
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
    jmp screen_color_fill
