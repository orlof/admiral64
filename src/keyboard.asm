// -----------------------------------------------------------------------------
// The keyboard: a facade on top of KERNAL GETIN ($FFE4), and the two
// interrupt handlers — the timer IRQ, which scans the keys (irq_handler), and
// RESTORE's NMI (nmi_handler) — at the end of the file.
//
// The IRQ (~60 Hz) runs the KERNAL's SCNKEY, which scans the keyboard
// matrix and drops decoded PETSCII into the 10-byte buffer at $0277.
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
// $0400 and GETIN returns a non-zero PETSCII byte, then return it in A.
//   out: A = PETSCII byte (never 0). CON_ON = ts_cur.
//   clobbers: X, Y. W0..W3 / B0..B7 are kept — with no frame: nothing here
//   writes them, and across a switch they travel in the task's context
//   (task.asm _ts_ctx_swap). The line editor and EDIT rely on it.
// -----------------------------------------------------------------------------
kbd_getchar:
    ldx ts_cur
    lda #0
    sta t_shell_retry,x              // interactive wait reached → this task's
                                     // shell restart (if any) succeeded
kbd_getchar_spin:
    // A break request ends the wait (ERR_BREAK). Left unpolled here, a
    // RUN/STOP pressed at an idle prompt stayed latched and broke the NEXT
    // command instead.
    jsr task_brk_check
    // F7 may have given this task the keyboard since the last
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
    beq _kgc_yield                   // no key: let the other task run meanwhile
    rts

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

// -----------------------------------------------------------------------------
// irq_handler — the 60 Hz timer interrupt, and what it carries: RUN/STOP, the
// time slice, the SLEEP timers, the KERNAL's key scan, the system's two keys
// (F5 = the bitmap view, F7 = the other console).
// Two ways in (boot points both vectors here, admiral.asm):
//
//   irq_handler — $FFFE in RAM ($01 = MEM_NORMAL / MEM_IO: no KERNAL). The
//                 CPU pushed PC and P; A, X, Y are saved here.
//   irq_kernal  — $0314, when the KERNAL ROM was mapped ($01 = MEM_KERNAL /
//                 MEM_FP): its $FF48 has pushed A, X, Y in the same order
//                 and sent a BRK to $0316, so it enters after ours.
//
// A BRK is no interrupt: the CPU ran into a $00 — data. Both ways lead to
// irq_brk, which panics with ERR_BRK instead of returning into the garbage.
//
// The body flips $01 to MEM_KERNAL ($36) so KERNAL ROM is mapped for the
// SCNKEY call (and I/O is on for the direct CIA1 STOP poll + $DC0D ack). We
// deliberately don't tail into KERNAL's full IRQ ($EA31): it ends with JMP
// $EA81 → A/X/Y pull + RTI, which would skip our $01 restore.
// -----------------------------------------------------------------------------
// irq_brk — a BRK instruction ($FFFE with B set, or the KERNAL's $0316).
// There is nothing to return to: restore the bank, let interrupts back in
// and panic — error_handler resets the stacks and restarts the task's shell.
irq_brk:
    lda #MEM_NORMAL
    sta $01
    cli
    jmp panic_brk

irq_handler:
    pha
    txa
    pha
    tya
    pha
    tsx
    lda $0104,x                       // P as the CPU pushed it
    and #$10
    bne irq_brk                       // B: a BRK instruction
irq_kernal:
    lda $01
    pha
    lda #MEM_KERNAL                   // KERNAL+I/O for SCNKEY + CIA1 + $DC0D ack
    sta $01

    // Direct STOP-key poll BEFORE SCNKEY (SCNKEY mutates PRA during its scan
    // and KERNAL's $91 pipeline doesn't reliably reflect bare STOP holds in
    // our context). Row 7 / col 7 of the keyboard matrix is RUN/STOP: with
    // PRA = $7F (only row 7 driven low), PRB bit 7 is the STOP key — 0 if
    // pressed. Edge-latched through STOP_LAST: a press requests a break
    // (t_brk, task.asm) from the task of the shown console only; a held
    // key does nothing more, and a release withdraws nothing. The task sees
    // the request at its next statement boundary / wait loop (task_brk_check).
    lda #$7F
    sta $DC00                         // PRA = select row 7
    lda $DC01                         // PRB pin state
    eor #$FF                          // invert: pressed-bit becomes 1
    and #$80                          // keep only bit 7 → $80 if pressed
    cmp STOP_LAST
    beq _irq_stop_same                // same level as last tick: no change
    sta STOP_LAST
    bcc _irq_stop_same                // A < old level: a release — nothing
    ldy CON_VIS
    sta t_brk,y                       // press: break the shown console's task
_irq_stop_same:

    // Preemptive multitasking time-slice: every TASK_SLICE_TICKS ticks,
    // request a task switch at the next statement boundary (F5 and F7 below
    // make the same request at once). task_switch
    // returns at once when the other task cannot run (it waits for a key on
    // the hidden console, or sleeps), so an idle shell costs next to nothing.
    dec TASK_TICKS
    bne _irq_no_slice
    lda #TASK_SLICE_TICKS
    sta TASK_TICKS
    lda #1
    sta TASK_SWITCH_PENDING
_irq_no_slice:

    // SLEEP timers: 16-bit countdown per task; ts_pick_next treats a task
    // with a non-zero t_wake as not runnable until this reaches 0.
    ldx #MAX_TASKS-1
_irq_wake:
    lda t_wake_lo,x
    bne _irq_wake_dec
    lda t_wake_hi,x
    beq _irq_wake_next
    dec t_wake_hi,x
_irq_wake_dec:
    dec t_wake_lo,x
_irq_wake_next:
    dex
    bpl _irq_wake

    jsr KERNAL_SCNKEY                 // one new key at most, appended at KBD_BUF

    // The system's two keys (console.asm): F5 = the bitmap view on / off,
    // F7 = the other console. SCNKEY appends at most one PETSCII byte to the
    // key buffer and this runs after every scan, so a new one is the buffer's
    // last byte. It is taken out — what was typed before it stays — in either
    // configuration and with one task or two: no program gets these keys.
    // (The function keys do not repeat, so a held key is one press.)
    //
    // The buffer has one place more than a program can use (KBD_XMAX =
    // KBD_ROOM + 1, task_init), so the two get through when a busy program
    // has left ten keys unread — the moment to look at the other console.
    // Any other key that lands in that place is dropped, as the KERNAL would
    // have dropped it.
    ldx KBD_N
    beq _irq_keys_done
    sec
    lda KBD_BUF - 1,x
    sbc #KEY_F5                       // 0 = F5, 1 = F7, 2.. = any other key
    cmp #2
    bcc _irq_take
    cpx #KBD_ROOM + 1
    bcc _irq_keys_done                // an ordinary key, and room for it
_irq_take:
    dec KBD_N
    lsr                               // F5: A = 0, C = 0. F7: A = 0, C = 1
    bne _irq_keys_done                // the key past the tenth: dropped
    bcs _irq_f7
    // F5 flips GFX_VIS, in the graphics configuration only: without it
    // there is no bitmap to show. Two bytes — the view and the request for
    // a task_switch (con_service): the view follows at the next statement.
    lda GFX_CONFIG
    beq _irq_keys_done
    sta TASK_SWITCH_PENDING           // (non-zero)
    lda GFX_VIS
    eor #1
    sta GFX_VIS
    bcc _irq_keys_done                // (always: C is the lsr's)
_irq_f7:
    jsr con_next                      // CON_VIS ^= 1 and the same request
_irq_keys_done:
    .errorif KEY_F7 != KEY_F5 + 1, "irq_handler tells F5 from F7 by one subtraction"

    lda $DC0D                         // ack CIA1 timer-A IRQ source
    pla
    sta $01                           // restore prev bank
    pla
    tay
    pla
    tax
    pla
    rti

// -----------------------------------------------------------------------------
// nmi_handler — RESTORE key = pause. Press RESTORE once to freeze execution
// (the border turns red); press it again to resume. (MEM() covers the heap
// figures the old status banner showed.)
//
// Both entry paths ($FFFA direct via RAM, $0318 via KERNAL ROM's JMP) arrive
// with identical stack state: only [PC_lo, PC_hi, P] from the NMI hardware
// push. KERNAL's $FE43 entry is just SEI / JMP ($0318) — it does NOT push
// A/X/Y, so we save what we use ourselves.
//
// Second-press detection is a software flag, not CIA2: RESTORE on the C64
// is wired directly to /NMI through a 555 monostable, bypassing CIA2 ICR
// entirely — there is no flag bit that latches "RESTORE was pressed". So
// the first invocation sets NMI_PAUSED=1 and busy-waits for it to flip;
// the second invocation re-enters via NMI, sees NMI_PAUSED!=0, clears it
// and RTIs, freeing the first instance's wait loop. (The main program never
// sees NMI_PAUSED set: while it is, the CPU is in the loop below.)
//
// PAUSE_BLOCKED guard: while a disk channel is open (disk_open … disk_close_*)
// $01 may be MEM_KERNAL and the drive is mid-transfer; a pause there would
// time the bus out, so the press is silently ignored.
// -----------------------------------------------------------------------------
nmi_handler:
    pha
    lda NMI_PAUSED
    beq _nmi_first                   // 0 → first press: pause
    // Second press while paused: clear the flag and RTI; the first
    // instance's wait loop then exits.
    lda #0
    sta NMI_PAUSED
    beq _nmi_exit
_nmi_first:
    lda PAUSE_BLOCKED
    bne _nmi_exit                    // disk I/O in flight — ignore
    lda $01
    pha
    lda #MEM_IO                      // I/O at $D000 — steady-state $34 has no I/O
    sta $01
    lda $D020
    pha
    lda #2                           // red border = paused
    sta $D020
    lda #1
    sta NMI_PAUSED
_nmi_wait:
    lda NMI_PAUSED
    bne _nmi_wait
    pla
    sta $D020
    pla
    sta $01
_nmi_exit:
    pla
    rti
