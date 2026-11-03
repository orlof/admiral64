// -----------------------------------------------------------------------------
// Minimal keyboard facade on top of KERNAL GETIN ($FFE4).
//
// KERNAL's IRQ (~60 Hz, fed by our irq_handler stub via SCNKEY) scans the
// keyboard matrix and drops decoded PETSCII into the 10-byte buffer at $0277.
// GETIN pops the next byte (0 if empty). KERNAL is normally banked OUT
// ($01=$35), so we briefly flip it in around each GETIN call.
//
// Both routines are V4' so callers use a uniform preamble/postamble contract.
// Neither allocates, so no GC implications.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// -----------------------------------------------------------------------------
// kbd_getchar — blocking: spin on GETIN until it returns a non-zero PETSCII
// byte, then return it in A.
//   in:  (no args)
//   out: A = PETSCII byte; 0 only for a fullscreen desktop's owner (EDIT):
//        "your desktop is back, repaint it".
// -----------------------------------------------------------------------------
kbd_getchar:
    ldx ts_cur
    lda #0
    sta t_shell_retry,x              // interactive wait reached → this task's
                                     // shell restart (if any) succeeded
    preamble_args(0, 0)
kbd_getchar_spin:
    // A pending desktop repaint (focus change, a task's window closed, EDIT
    // left) runs here, in whichever task is waiting for a key.
    jsr wm_idle_paint
    // Only the focused task reads the keyboard; others yield and wait.
    lda ts_cur
    cmp TASK_FOCUS
    beq _kgc_read
_kgc_yield:
    // WM off + a fullscreen desktop (EDIT without the WM): no yield, EDIT
    // is modal there. task_switch is a cheap no-op when this is the only
    // task. (Preemption only fires at parser_stmt boundaries, and an idle
    // prompt has none.)
    lda WM_FLAGS
    and #3
    cmp #2
    beq kbd_getchar_spin
    jsr task_switch
    jmp kbd_getchar_spin
_kgc_read:
    // The owner of a fullscreen desktop that just came back on screen gets
    // a 0 "key": repaint yourself (wmcore.asm desktops).
    lda DESK_REDRAW
    beq _kgc_getin
    lda WM_FLAGS
    and #2
    beq _kgc_getin
    lda #0
    sta DESK_REDRAW
    jsr screen_color_fill
    lda #0
    jmp postamble
_kgc_getin:
    // Steady-state $01 = MEM_NORMAL ($34). Two INCs → $36 (KERNAL+I/O in)
    // for the GETIN call; two DECs back to $34.
    inc $01
    inc $01
    jsr KERNAL_GETIN
    pha                              // save returned byte across the bank flip
    dec $01
    dec $01
    pla
    beq _kgc_yield                   // no key: let the others run meanwhile
    jmp postamble                    // postamble preserves A across the restore loop

// -----------------------------------------------------------------------------
// kbd_poll — non-blocking: one GETIN read, return whatever it gave.
//   in:  (no args)
//   out: A = PETSCII byte (may be 0 when buffer empty).
// -----------------------------------------------------------------------------
kbd_poll:
    preamble_args(0, 0)
    inc $01
    inc $01
    jsr KERNAL_GETIN
    pha
    dec $01
    dec $01
    pla
    jmp postamble
