// -----------------------------------------------------------------------------
// Minimal keyboard facade on top of KERNAL GETIN ($FFE4).
//
// KERNAL's IRQ (~60 Hz, fed by our irq_handler stub via SCNKEY) scans the
// keyboard matrix and drops decoded PETSCII into the 10-byte buffer at $0277.
// GETIN pops the next byte (0 if empty). KERNAL is normally banked OUT
// ($01=$34), so we briefly flip it in around each GETIN call.
//
// Only the task of the shown console (CON_VIS, console.asm) reads keys. A
// task waiting for one gives way on every empty poll, marked t_kwait
// (task.asm): on the hidden console it is then not runnable at all, so an
// idle shell takes no time from the other task. Neither routine allocates.
//
// kbd_getchar promises more than KEY(): a task that got a key from it has
// its console's cells in $0400 (a plugin may write the screen directly on
// the strength of that). So it serves a pending console switch itself before
// it looks at the keyboard, and goes by CON_ON — where the cells are — not
// by CON_VIS, which the IRQ may have just flipped.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"
#import "stacks.asm"
#import "preamble.asm"

// -----------------------------------------------------------------------------
// kbd_getchar — blocking: yield until this task's console is the one in
// $0400 and GETIN returns a non-zero PETSCII byte, then return it in A. V4'.
//   out: A = PETSCII byte (never 0). CON_ON = ts_cur.
// -----------------------------------------------------------------------------
kbd_getchar:
    ldx ts_cur
    lda #0
    sta t_shell_retry,x              // interactive wait reached → this task's
                                     // shell restart (if any) succeeded
    preamble_args(0, 0)
kbd_getchar_spin:
    // A break request ends the wait (ERR_BREAK). Left unpolled here, a
    // RUN/STOP pressed at an idle prompt stayed latched and broke the NEXT
    // command instead.
    jsr task_brk_check
    // The chord may have given this task the keyboard since the last
    // task_switch (it ran on, hidden): its cells are not in $0400 yet.
    jsr con_service
    ldx ts_cur
    cpx CON_ON
    beq _kgc_read
_kgc_yield:
    ldx ts_cur
    inc t_kwait,x                    // waiting for a key: runnable only while shown
    jsr task_switch                  // (also serves a pending console switch)
    ldx ts_cur
    dec t_kwait,x
    jmp kbd_getchar_spin
_kgc_read:
    jsr kbd_getin
    beq _kgc_yield                   // no key: let the others run meanwhile
    jmp postamble                    // postamble preserves A across the restore loop

// -----------------------------------------------------------------------------
// kbd_getin — one KERNAL GETIN read, non-blocking. Leaf: no frame.
//   out: A = PETSCII byte, 0 (Z set) when the buffer is empty.
// Steady-state $01 = MEM_NORMAL ($34). Two INCs → $36 (KERNAL+I/O in) for
// the call; two DECs back to $34.
// -----------------------------------------------------------------------------
kbd_getin:
    inc $01
    inc $01
    jsr KERNAL_GETIN
    pha                              // the byte, across the bank flip
    dec $01
    dec $01
    pla
    rts
