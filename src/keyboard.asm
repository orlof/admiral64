// -----------------------------------------------------------------------------
// Minimal keyboard facade on top of KERNAL GETIN ($FFE4).
//
// KERNAL's IRQ (~60 Hz, fed by our irq_handler stub via SCNKEY) scans the
// keyboard matrix and drops decoded PETSCII into the 10-byte buffer at $0277.
// GETIN pops the next byte (0 if empty). KERNAL is normally banked OUT
// ($01=$34), so we briefly flip it in around each GETIN call.
//
// Only the owner of the shown console (CON_VIS, console.asm) reads keys; any
// other task waits by yielding — and polls its break request while it does,
// so KILL ends a task parked in INPUT/GETC/EDIT on a hidden console (there
// is no statement boundary to reach otherwise). Neither routine allocates.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// -----------------------------------------------------------------------------
// kbd_getchar — blocking: yield until this task's console is the shown one
// and GETIN returns a non-zero PETSCII byte, then return it in A. V4'.
//   out: A = PETSCII byte (never 0).
// -----------------------------------------------------------------------------
kbd_getchar:
    ldx ts_cur
    lda #0
    sta t_shell_retry,x              // interactive wait reached → this task's
                                     // shell restart (if any) succeeded
    preamble_args(0, 0)
kbd_getchar_spin:
    // A break request ends the wait (ERR_BREAK): KILL for a hidden task,
    // RUN/STOP for the visible one. Left unpolled here, a RUN/STOP pressed
    // at an idle prompt stayed latched and broke the NEXT command instead.
    jsr task_brk_check
    lda ts_cur
    cmp CON_VIS
    beq _kgc_read
_kgc_yield:
    jsr task_switch                  // (also serves a pending console switch)
    jmp kbd_getchar_spin
_kgc_read:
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
