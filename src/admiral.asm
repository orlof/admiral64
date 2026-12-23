// -----------------------------------------------------------------------------
// Admiral — top-level assembler entry point.
//
// Produces admiral.prg. Tests load it into py65 and invoke routines directly
// by their labels. On real hardware, `boot` is the SYS-able entry: it switches
// BASIC ROM off (keeping KERNAL + I/O mapped), then runs the three inits.
// -----------------------------------------------------------------------------

#import "defs.asm"

* = $0801 "Stub"

// BASIC upstart stub: 10 SYS2233  → SYS $08B9 → label `cold`. The gap
// between the stub and $08B9 holds the fixed-address system table
// (systab.asm) that disk-loaded TYPE_CODE plugins link against.
// Layout: [link $080B][line 10][SYS $9E]["2233"][eol $00][eop $00 $00].
.byte $0B, $08, $0A, $00, $9E, $32, $32, $33, $33, $00, $00, $00

#import "systab.asm"

* = SYS_TAB_END "Code"
.if (* != $08B9) .error "kernel code must start at $08B9 (BASIC stub SYS target)"

// cold — the SYS / RESET entry. Defaults the heap config to text (full heap),
// then falls into boot. BITMAP(bool) sets GFX_CONFIG itself and JMPs to `boot`
// directly, preserving the chosen config across the warm restart.
cold:
    lda #0
    sta GFX_CONFIG

boot:
    // BITMAP reaches `boot` via JMP from deep in a builtin call chain, so the
    // HW stack would leak across these warm restarts — reset it. Harmless on
    // the cold path
    // (we never RTS back to BASIC; boot ends in `jmp shell_main`).
    ldx #$FF
    txs

    // Phase 1 banking: bank BASIC + KERNAL out, keep I/O. KERNAL ROM is no
    // longer mapped at $E000-$FFFF; the CPU's IRQ/NMI vectors at $FFFA-$FFFF
    // now read RAM. We must populate them before flipping $01, otherwise the
    // first IRQ jumps into uninitialized RAM.
    //
    // SEI guards the install window so a CIA1 timer-A IRQ (KERNAL has it
    // armed at boot) can't fire mid-edit. Writes to $FFFA-$FFFF go to
    // underlying RAM regardless of HIRAM (only reads are gated), so the STAs
    // below work even with KERNAL still mapped for reads.
    sei

    // IRQ dispatch — two paths, same as NMI:
    //
    //   $01=MEM_NORMAL/IO ($34/$35) → CPU reads RAM at $FFFE → irq_handler.
    //   $01=MEM_KERNAL/FP  ($36/$37) → CPU reads KERNAL ROM $FFFE = $FF48.
    //                       KERNAL pushes A/X/Y, then JMP ($0314) → our stub.
    //
    // The stub pops KERNAL's A/X/Y, then falls through to irq_handler so the
    // unified body sees identical state regardless of path. Without the
    // $0314 hook, IRQs that fire during a $36/$37 window land in KERNAL's
    // $EA31 — that runs the cursor flash + jiffy clock + SCNKEY but doesn't
    // poll RUN/STOP for us (t_brk), so break detection misses ticks.
    ldx #_boot_vec_end - _boot_vec - 4
!:
    lda _boot_vec,x
    sta W0
    lda _boot_vec+1,x
    sta W0+1
    ldy #0
    lda _boot_vec+2,x
    sta (W0),y
    iny
    lda _boot_vec+3,x
    sta (W0),y
    dex
    dex
    dex
    dex
    bpl !-
    jmp _boot_vec_end

// (vector address, target) pairs — see the notes on either side.
_boot_vec:
    .word $FFFE, irq_handler
    .word $0314, irq_kernal_stub
    .word $FFFA, nmi_handler
    .word $0318, nmi_handler
    .word $FFFC, cold            // RESET: re-enter in text config
    .word $0300, fp_rom_error    // BASIC's error vector (float.asm)
_boot_vec_end:

    // NMI dispatch — two paths because $01 may be MEM_NORMAL or MEM_KERNAL
    // when NMI fires:
    //
    //   $01=MEM_NORMAL → CPU reads RAM at $FFFA → straight to nmi_handler.
    //   $01=MEM_KERNAL → CPU reads KERNAL ROM $FFFA → KERNAL NMI start at
    //                    $FE43: SEI / JMP ($0318) → nmi_handler.
    //
    // KERNAL does NOT push A/X/Y before JMP ($0318) — its default handler at
    // $FE47 saves them itself. Both paths therefore arrive with identical
    // stack state (just [PC_lo, PC_hi, P] from the NMI hardware push), so a
    // single entry point works for both.

    // $01 = MEM_NORMAL ($34): BASIC out, KERNAL out, $D000-$DFFF is RAM
    // (HIRAM=0 AND LORAM=0 makes CHAREN moot — full RAM). Steady state.
    // Code that needs I/O temporarily flips to MEM_IO ($35); kbd-getchar
    // and irq_handler use $36 (KERNAL+I/O); FP wrappers use $37 (full ROM).
    lda #MEM_NORMAL
    sta $01

    jsr _heap_apply              // set HEAP_BASE/HEAP_TOP from GFX_CONFIG (before alloc)
    jsr alloc_init
    jsr task_boot0               // carve task 0's block; FSP/FP/RSP from it
    jsr rnd_init
    jsr task_init

    // Interrupts on only now: irq_handler walks the task tables (sleep
    // timers, break latches, CON_VIS) that task_init has just zeroed.
    cli

    // Screen must init AFTER the software stacks + heap — print_str runs as
    // a V4' routine and expects FS/RS to be live. BASIC is already banked
    // out above, so VIC / color-RAM writes won't get shadowed.
    jsr screen_init

    // Banner line 1: "    **** COMMODORE 64 ADMIRAL ****\n".
    lda #<STR_BANNER
    sta W0
    lda #>STR_BANNER
    sta W0+1
    rs_push(W0)
    jsr println_str

    // Banner line 2: "  64K RAM SYSTEM  " <heap-free> " HEAP BYTES FREE\n".
    // Compute heap-free into B0:B1 BEFORE the alloc_inline_int that follows —
    // the int allocation itself reduces the count by SIZEOF_HANDLE, and we
    // want the displayed number to reflect the pre-alloc state (the user-
    // relevant ceiling).
    sec
    lda NEXT_HANDLE
    sbc NEXT_DATA
    sta B0
    lda NEXT_HANDLE+1
    sbc NEXT_DATA+1
    sta B1

    lda #<STR_BANNER_2A
    sta W0
    lda #>STR_BANNER_2A
    sta W0+1
    rs_push(W0)
    jsr print_str

    // Inline int holding the 16-bit heap-free count (B0=lo, B1=hi; hi16 = 0).
    lda B0
    sta W2
    lda B1
    sta W2+1
    lda #0
    sta W3
    sta W3+1
    jsr alloc_inline_int
    rs_push(RV)
    jsr print_int

    lda #<STR_BANNER_2B
    sta W0
    lda #>STR_BANNER_2B
    sta W0+1
    rs_push(W0)
    jsr println_str

    // Paint a static cursor below the banner so the system looks alive.
    // (No blink yet — IRQ hook is future work.)
    jsr screen_show_cursor

    // Hand off to the shell (IMPORT "SH" + run). Never returns.
    jmp shell_main

// -----------------------------------------------------------------------------
// render_unflag_all — clear FLAG_RENDERING on every live handle.
// A panic inside STR / PRINT of a container (out of memory, typically)
// leaves the flag — the cycle guard — set on every container the render was
// inside, and each would print as "..." from then on. error_handler calls
// this: no render is in progress anywhere at that point (rendering never
// yields). clobbers: A, X, Y, W0.
render_unflag_all:
    lda RESERVED_HEAD
    ldx RESERVED_HEAD+1
_rua_loop:
    sta W0
    stx W0+1
    txa
    beq _rua_done                    // end of the list (no handle in page 0)
    ldy #H_FLAGS
    lda (W0),y
    and #$FF - FLAG_RENDERING
    sta (W0),y
    ldy #H_NEXT + 1
    lda (W0),y
    tax
    dey
    lda (W0),y
    jmp _rua_loop
_rua_done:
    rts

// -----------------------------------------------------------------------------
// panic_<code> — load A with the ERR_* code, then fall through to a shared
// `sta ERROR_CODE ; jmp error_handler` tail. Saves 4 bytes per use vs the
// inline 3-instruction panic. The `.byte $2C` between entries is `BIT abs`
// which consumes the next 2 bytes (`lda #N`) as a harmless absolute-address
// read, leaving A untouched and threading control through to the tail.
// -----------------------------------------------------------------------------
panic_break:
    // in: X = ts_cur (task_brk_check). The request is consumed — one press
    // (or KILL) breaks one task — and a SLEEP in progress is cancelled.
    // KILL's bit ($40) tells error_handler to skip the shell restart.
    lda t_brk,x
    and #EH_KILL
    sta eh_mode
    lda #0
    sta t_brk,x
    sta t_wake_lo,x
    sta t_wake_hi,x
    lda #ERR_BREAK
    .byte $2C
panic_stack:
    lda #ERR_STACK
    .byte $2C
panic_index:
    lda #ERR_INDEX
    .byte $2C
panic_overflow:
    lda #ERR_OVERFLOW
    .byte $2C
panic_task:
    lda #ERR_TASK
    .byte $2C
panic_arity:
    lda #ERR_ARITY
    .byte $2C
panic_disk:
    lda #ERR_DISK
    .byte $2C
panic_div_zero:
    lda #ERR_DIV_ZERO
    .byte $2C
panic_oom:
    lda #ERR_OOM
    .byte $2C
panic_name:
    lda #ERR_NAME
    .byte $2C
panic_syntax:
    lda #ERR_SYNTAX
    .byte $2C
panic_lex:
    lda #ERR_LEX
    .byte $2C
panic_type:
    lda #ERR_TYPE       // panic-helper terminal entry — fall through
    sta ERROR_CODE
    // falls through into error_handler

// -----------------------------------------------------------------------------
// error_handler — panic sink. Callers store an ERR_* code in ERROR_CODE then
// JMP here. We recover by:
//   1. Unwinding to the bases of the running task's own stacks — the same
//      way for every task, task 0 included: page 1 holds only this task's
//      image, so the HW stack restarts at $FF; FS at its end; RS at its end
//      less what the task keeps rooted for good — [root scope] in task 0
//      (pushed by shell_main), [body, scope] in a spawned task. Variables
//      defined before the panic survive with the scope.
//   2. Printing "?ERROR <hex>" so the user can tell what went wrong.
//   3. Running the task's shell again (shell_run) — or, for a spawned task
//      without a shell of its own, ending the task.
//
// A panic before shell_main has pushed the root scope (boot-time allocation)
// is not handled: it would point at a misconfiguration.
// -----------------------------------------------------------------------------
error_handler:
    ldx #$FF
    txs
    ldx ts_cur
    lda #1
    jsr _tb_end                      // W0 = this task's FS end
    lda W0
    sta FSP
    sta FP
    lda W0+1
    sta FSP+1
    sta FP+1
    lda #0
    sta FLOW                         // no BREAK / CONTINUE / RETURN under way
    jsr _tb_end                      // W0 = this task's RS end
    ldy #2                           // task 0 keeps [root scope]
    txa
    beq !+
    ldy #4                           // a spawned task keeps [body, scope]
!:
    sty RSP
    sec
    lda W0
    sbc RSP
    sta RSP
    lda W0+1
    sbc #0
    sta RSP+1
_eh_unwound:

    // Close any disk channels left open by an aborted save/load/dir/format/rm.
    // KERNAL CLOSE on an unopened lfn is a harmless no-op; calling both
    // unconditionally avoids stuck channels across panic recoveries.
    jsr disk_close_data
    jsr disk_close_cmd

    // Restore current scope to root. A panic mid-function-call (TYPE_STR
    // call via _llp_str_call) leaves CURRENT_SCOPE pointing at the leaked
    // function-local dict; without this reset, subsequent REPL turns can't
    // find names defined at top level. Also clear METHOD_RECEIVER in case
    // the panic hit between led_dot setting it and the call consuming it.
    lda ROOT_SCOPE
    sta CURRENT_SCOPE
    lda ROOT_SCOPE+1
    sta CURRENT_SCOPE+1
    lda #0
    sta METHOD_RECEIVER
    sta METHOD_RECEIVER+1

    jsr render_unflag_all
    lda #0

    // Clear the NMI inhibit so the next RESTORE press shows the banner again
    // even if the panic happened mid-save/load (between inc and dec). Also
    // clear NMI_PAUSED in case the panic hit during a banner busy-wait.
    sta PAUSE_BLOCKED
    sta NMI_PAUSED

    // How did we get here (eh_mode): a panic (0), KILL (EH_KILL: report, but
    // no shell restart) or EXIT (EH_EXIT: silent, no restart). Cleared before
    // anything can panic again, e.g. the restarted SH.
    lda eh_mode
    sta _eh_how
    lda #0
    sta eh_mode
    lda _eh_how
    cmp #EH_EXIT
    beq _eh_exit

    // Newline so the message starts on a fresh row regardless of how far
    // the panicking print got.
    lda #$0D
    jsr screen_put_char

    // "?ERROR " literal — six PETSCII bytes inline (no need for a static).
    lda #$3F                          // '?'
    jsr screen_put_char
    lda #$45                          // 'E'
    jsr screen_put_char
    lda #$52                          // 'R'
    jsr screen_put_char
    lda #$52                          // 'R'
    jsr screen_put_char
    lda #$20                          // ' '
    jsr screen_put_char

    // Hex of ERROR_CODE — single byte, two nibbles.
    lda ERROR_CODE
    sta _eh_last                      // kept for the result-channel send below
    pha
    lsr
    lsr
    lsr
    lsr
    jsr _err_nibble
    pla
    and #$0F
    jsr _err_nibble
    jsr _err_line                     // " IN <line>"

    lda #$0D
    jsr screen_put_char

    // Clear the code so a stray re-entry shows 00 instead of stale state.
    lda #0
    sta ERROR_CODE

    // Task 0 always goes back into its shell (shell_run falls back to
    // "?SH" + reboot when there is none). In a spawned task ROOT_SCOPE is
    // the task's scope: a task that bound SH restarts it on its own console
    // (retry-guarded; shell_run returns when it cannot), otherwise the task
    // ends. KILL skips the restart: it ends the task, shell or not.
    ldx ts_cur
    beq _eh_shell
    lda _eh_how
    bne !+
    jsr shell_run
!:
    ldx ts_cur
    // A spawned task dies: deliver -code (a negative INT, so it cannot be
    // mistaken for a body value) to its result channel, so RECV(T) joins
    // instead of blocking forever. Still on this task's stacks, RS unwound
    // to [body, scope], so the V4' calls are safe. Skipped on OOM: the
    // handle allocation would only panic again.
    lda _eh_last
    cmp #ERR_OOM
    beq _eh_texit
    lda t_res_lo,x
    sta W0
    lda t_res_hi,x
    sta W0+1
    rs_push(W0)
    lda #0
    sec
    sbc _eh_last                      // W2:W3 = -code (sign-extended)
    sta W2
    lda #$FF
    sta W2+1
    sta W3
    sta W3+1
    jsr alloc_inline_int
    rs_push(RV)
    jsr list_append
_eh_texit:
    jmp task_exit
_eh_exit:
    // EXIT(V): a spawned task delivers V like a RETURN from its body (RS is
    // unwound to [body, scope]; nothing allocates before task_deliver_rv
    // pushes V, so it stays valid). Task 0 runs its shell again, silently.
    ldx ts_cur
    beq _eh_shell
    lda eh_exit_val
    sta RV
    lda eh_exit_val+1
    sta RV+1
    jmp task_deliver_rv
_eh_last: .byte 0                     // ERROR_CODE as it was before the clear
_eh_how:  .byte 0                     // eh_mode as it was before the clear
eh_mode:  .byte 0                     // set by panic_break (KILL) / builtin_exit
eh_exit_val: .word 0                  // EXIT's value (builtin_exit)
_eh_shell:
    jmp shell_run

_err_nibble:
    cmp #$0A
    bcc !+
    clc
    adc #$07                          // 'A'-'0'-10 = 7
!:
    clc
    adc #$30                          // '0'
    jmp screen_put_char

// -----------------------------------------------------------------------------
// _err_line — " IN <n>" after the error code: the line, counted from 1, of
// the token the lexer stood at, within the source it was reading — a
// function's body, an EXEC string, a program. Nothing for the first line (a
// shell command is one line), and nothing when the lexer's cells do not
// describe a live source (checked, not trusted: the handle must be a string
// whose end is LEX_END, with the token inside it).
// Allocates nothing — this runs after ERR_OOM too. Clobbers A, X, Y, W0..W2,
// B0, B1.
// -----------------------------------------------------------------------------
_el_rts:
    rts
_err_line:
    lda LEX_SRC_HANDLE
    sta W0
    lda LEX_SRC_HANDLE+1
    sta W0+1
    ora W0
    beq _el_rts
    ldy #H_TYPE
    lda (W0),y
    cmp #TYPE_STR
    bne _el_rts
    jsr deref_W0_to_W2                // W2 = the text, A:X = its length
    clc
    adc W2
    tay
    txa
    adc W2+1
    cmp LEX_END+1
    bne _el_rts
    cpy LEX_END
    bne _el_rts                       // not the lexer's source any more
    lda LEX_END
    cmp LEX_TOKEN_START
    lda LEX_END+1
    sbc LEX_TOKEN_START+1
    bcc _el_rts                       // the token lies beyond the end
    // W1 = the line ends in [text, token).
    ldy #0
    sty W1
    sty W1+1
_el_scan:
    lda W2
    cmp LEX_TOKEN_START
    lda W2+1
    sbc LEX_TOKEN_START+1
    bcs _el_done
    lda (W2),y
    cmp #$0A
    beq !+
    cmp #$0D
    bne _el_next
!:
    inc W1
    bne _el_next
    inc W1+1
_el_next:
    inc W2
    bne _el_scan
    inc W2+1
    bne _el_scan                      // always
_el_done:
    lda W1
    ora W1+1
    beq _el_rts                       // the first line
    inc W1
    bne !+
    inc W1+1
!:
    lda #$20
    jsr screen_put_char
    lda #$49                          // 'I'
    jsr screen_put_char
    lda #$4E                          // 'N'
    jsr screen_put_char
    lda #$20
    jsr screen_put_char
    // W1 in decimal, no leading zeros: one digit per power of ten.
    lda #3
    sta B0                            // B0 = the power's index
    lda #0
    sta B1                            // B1 != 0: a digit is out
_el_pow:
    ldy #$30 - 1
    ldx B0
_el_sub:
    iny                               // Y = the digit, as a character
    sec
    lda W1
    sbc _el_pow_lo,x
    pha
    lda W1+1
    sbc _el_pow_hi,x
    bcc _el_digit
    sta W1+1
    pla
    sta W1
    bcs _el_sub                       // always
_el_digit:
    pla
    cpy #$30
    bne !+
    lda B1
    beq _el_skip                      // a leading zero
!:
    sty B1
    tya
    jsr screen_put_char
_el_skip:
    dec B0
    bpl _el_pow
    lda W1
    ora #$30
    jmp screen_put_char               // the ones
_el_pow_lo: .byte <10, <100, <1000, <10000
_el_pow_hi: .byte >10, >100, >1000, >10000

// -----------------------------------------------------------------------------
// Heap-config cells + selector. `cold` sets GFX_CONFIG=0 (text); BITMAP(bool)
// sets it from the arg's truthiness. _heap_apply (called by boot before
// alloc_init) reads it and sets HEAP_TOP — the handle-table ceiling alloc_init
// carves down from. These resident RAM cells survive the warm restart; they
// avoid ZP $FB-$FE (used by builtin_call/int_divmod) and the cassette buffer
// (used by the REPL).
// -----------------------------------------------------------------------------
GFX_CONFIG: .byte 0
HEAP_TOP:   .word 0
HEAP_BASE:  .word 0          // data-heap floor (alloc_init / gc_compact)
// Real-hardware data floor: the first page above the kernel. Nothing fixed
// sits between the code and the heap any more (task stacks live in blocks
// carved from the handle end), so every byte saved in the kernel is heap.
.label HEAP_BASE_DEFAULT = (kernel_end + $FF) & $FF00

_heap_apply:
    lda #<HEAP_BASE_DEFAULT
    sta HEAP_BASE
    lda #>HEAP_BASE_DEFAULT
    sta HEAP_BASE+1
    lda GFX_CONFIG
    bne _ha_gfx                        // graphics branch is long; do text first
    lda #<HEAP_HANDLE_START
    sta HEAP_TOP
    lda #>HEAP_HANDLE_START
    sta HEAP_TOP+1
    rts
_ha_gfx:
    lda #<HEAP_HANDLE_START_GFX
    sta HEAP_TOP
    lda #>HEAP_HANDLE_START_GFX
    sta HEAP_TOP+1
    // In graphics config, pre-populate the bitmap row-address table at
    // GFX_YTBL ($FF40): 25 words holding GFX_BITMAP_BASE + r*320 (r=0..24).
    // The table is deterministic, so building it once here saves every
    // graphics extension from doing it in its own SHOW. The region is part
    // of the reserved $DC00-$FFFF and is safe to write directly (it's RAM
    // at $01=$34; vectors $FFFA-$FFFF stay untouched above the table).
    ldx #0
    lda #<GFX_BITMAP_BASE
    sta $10                            // W0: running addr
    lda #>GFX_BITMAP_BASE
    sta $11
    ldy #25
_ha_yloop:
    lda $10
    sta GFX_YTBL,x
    lda $11
    sta GFX_YTBL+1,x
    clc
    lda $10
    adc #$40
    sta $10
    lda $11
    adc #$01
    sta $11
    inx
    inx
    dey
    bne _ha_yloop

    // Fill the screen RAM at $DC00-$DFE7 with $16 (high nibble = white, low
    // nibble = blue per 8x8 cell). VIC reads this for cell colors in BOTH
    // bitmap modes — mono uses it as fg/bg, multicolor as ink-1/ink-2 — so
    // initializing it here covers both modes with a sensible default.
    // (Color RAM at $D800 is multicolor-only and gets initialized by MC.SHOW.)
    // Plain RAM write at $01=$34 — no banking needed.
    lda #0
    sta $10
    lda #>GFX_MATRIX_BASE
    sta $11
    ldx #3
    ldy #0
    lda #$16
_ha_mpg:
    sta ($10),y
    iny
    bne _ha_mpg
    inc $11
    dex
    bne _ha_mpg
    ldy #0
_ha_mtail:
    sta $DF00,y
    iny
    cpy #$E8
    bne _ha_mtail
    rts

// -----------------------------------------------------------------------------
// irq_handler — RAM-resident IRQ vector. Two entry paths:
//
//   1. Direct, via $FFFE in RAM ($01 has HIRAM=0): hardware pushes only
//      [PC, P]; A/X/Y still hold pre-IRQ values. Enter at irq_handler and
//      our PHA/TXA/PHA/TYA/PHA saves them.
//
//   2. KERNAL, via $FFFE in ROM ($01 has HIRAM=1) → $FF48 → KERNAL pushes
//      A/X/Y → JMP ($0314) → irq_kernal_stub. The stub pops KERNAL's saves
//      back into the registers (so the values match path 1) and falls
//      through to irq_handler, which then re-saves them. Net stack/reg
//      state is identical for both paths past the fall-through.
//
// Body flips $01 to MEM_KERNAL ($36) so KERNAL ROM is mapped for the SCNKEY
// call (and I/O is on for the direct CIA1 STOP poll + $DC0D ack). We
// deliberately don't tail into KERNAL's full IRQ ($EA31): it ends with JMP
// $EA81 → A/X/Y pull + RTI, which would skip our $01 restore.
// -----------------------------------------------------------------------------
irq_kernal_stub:
    pla
    tay                              // pop KERNAL's Y
    pla
    tax                              // pop KERNAL's X
    pla                              // pop KERNAL's A — fall through with A live
irq_handler:
    pha
    txa
    pha
    tya
    pha
    lda $01
    pha
    lda #MEM_KERNAL                   // KERNAL+I/O for SCNKEY + CIA1 + $DC0D ack
    sta $01

    // Direct STOP-key poll BEFORE SCNKEY (SCNKEY mutates PRA during its scan
    // and KERNAL's $91 pipeline doesn't reliably reflect bare STOP holds in
    // our context). Row 7 / col 7 of the keyboard matrix is RUN/STOP: with
    // PRA = $7F (only row 7 driven low), PRB bit 7 is the STOP key — 0 if
    // pressed. Edge-latched through STOP_LAST: a press requests a break
    // (t_brk, task.asm) from the owner of the shown console only; a held
    // key does nothing more, and a release withdraws nothing (a KILL
    // request must not be cancelled either). The task sees the request at
    // its next statement boundary / wait loop (task_brk_check).
    lda #$7F
    sta $DC00                         // PRA = select row 7
    lda $DC01                         // PRB pin state
    eor #$FF                          // invert: pressed-bit becomes 1
    tax                               // X = pressed bits (bit7=STOP, bit5=C=, bit2=CTRL)
    and #$80                          // keep only bit 7 → $80 if pressed
    cmp STOP_LAST
    beq _irq_stop_same                // same level as last tick: no change
    sta STOP_LAST
    bcc _irq_stop_same                // A < old level: a release — nothing
    ldy CON_VIS
    ora t_brk,y                       // keep a pending KILL bit
    sta t_brk,y                       // press: break the shown console's owner
_irq_stop_same:

    // CTRL+C= chord shows the next console (con_next moves CON_VIS; the
    // screen copy happens at the next task_switch). CTRL and C= sit in
    // matrix row 7 (bit 2 = CTRL, bit 5 = C=), so the read above covers
    // them. Modifiers alone produce no PETSCII — nothing lands in the key
    // buffer. Edge-detected (rising) through CBM_LAST.
    txa
    and #$24
    cmp #$24                          // both down?
    bne _irq_cbm_up
    lda CBM_LAST
    bne _irq_cbm_done                 // still held → no repeat
    jsr con_next
    lda #$FF
    sta CBM_LAST
    bne _irq_cbm_done
_irq_cbm_up:
    lda #0
    sta CBM_LAST
_irq_cbm_done:

    // Preemptive multitasking time-slice: every TASK_SLICE_TICKS ticks,
    // request a task switch at the next statement boundary. task_switch
    // no-ops when task 0 is the only active task, so this is harmless in
    // the single-task REPL.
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

    jsr KERNAL_SCNKEY                 // populate $0277 buffer for kbd_getchar

    // F8 = "peek at the text REPL" toggle. KERNAL just decoded shift state and
    // wrote PETSCII into the buffer at $0277-$0280 (count at $C6). If F8
    // ($8C) is anywhere in the buffer, drop the whole buffer (F8 is consumed)
    // and flip VIC between the live state and the saved state — see
    // _vic_toggle below. Works from anywhere (REPL, mid-eval, mid-CALL)
    // because we ride the existing 60 Hz IRQ.
    ldx $C6
    beq _irq_no_tg
_irq_tg_scan:
    dex
    lda $0277,x
    cmp #$8C
    beq _irq_tg_hit
    cpx #0
    bne _irq_tg_scan
    beq _irq_no_tg
_irq_tg_hit:
    lda #0
    sta $C6
    jsr _vic_toggle
_irq_no_tg:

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
// _vic_toggle — swap VIC between live and saved state. Called from irq_handler
// at $01=$36 (KERNAL+I/O on). If currently in a bitmap mode ($D011 BMM set),
// captures the live VIC regs into SAVED_* and writes the text-mode values; if
// currently in text, restores SAVED_* to the VIC regs. The cells are seeded
// with the standard hi-res values, so a first toggle from a freshly booted
// graphics config takes the user straight to hi-res. After any HIRES.SHOW or
// MC.SHOW, the toggle round-trips correctly because the *current* registers
// are captured on the way out.
// -----------------------------------------------------------------------------
_vic_toggle:
    lda $D011
    and #$20                          // BMM bit
    beq _vt_to_gfx
    // currently graphics → save state, switch to text
    lda $D018
    sta SAVED_D018
    lda $D011
    sta SAVED_D011
    lda $D016
    sta SAVED_D016
    lda $DD00
    and #$03
    sta SAVED_DD00_BANK
    lda #$15
    sta $D018
    lda #$1B
    sta $D011
    lda #$C8
    sta $D016
    lda $DD00
    ora #$03
    sta $DD00
    rts
_vt_to_gfx:
    lda SAVED_D018
    sta $D018
    lda SAVED_D011
    sta $D011
    lda SAVED_D016
    sta $D016
    lda $DD00
    and #$FC
    ora SAVED_DD00_BANK
    sta $DD00
    rts

// Cells assembled with default hi-res values so the first text→gfx toggle
// after boot (or after the user has never SHOWN anything) lands in clean
// mono hi-res. Subsequent toggles capture whatever mode was actually live.
SAVED_D018:      .byte $78          // matrix $DC00, bitmap $E000
SAVED_D011:      .byte $3B          // BMM+DEN+RSEL, yscroll 3
SAVED_D016:      .byte $C8          // 40-col, MCM=0 (mono)
SAVED_DD00_BANK: .byte $00          // CIA2 bank bits = bank 3

// -----------------------------------------------------------------------------
// nmi_handler — RESTORE key = pause. Press RESTORE once to freeze execution
// (the border turns red); press it again to resume. (The status banner that
// used to overlay row 0 is gone — PLANS/multitasking.md stage 5; MEM() covers
// the heap figures.)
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
// and RTIs, freeing the first instance's wait loop.
//
// PAUSE_BLOCKED guard: while a disk operation is in flight, $01 may be set
// to MEM_KERNAL by a kjsr_* wrapper and the drive is mid-transfer; a pause
// there would time the bus out, so the press is silently ignored.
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

#import "plugin_rt.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"
#import "alloc.asm"
#import "gc.asm"
#import "int_util.asm"
#import "int_negate.asm"
#import "int_add.asm"
#import "int_sub.asm"
#import "int_mul.asm"
#import "int_pow.asm"
#import "int_bitwise.asm"
#import "int_shift.asm"
#import "int_divmod.asm"
#import "int_mod.asm"
#import "int_sgn.asm"
#import "float.asm"
#import "str_to_float.asm"
#import "val.asm"
#import "str.asm"
#import "array.asm"
#import "tuple.asm"
#import "list.asm"
#import "dict.asm"
#import "statics.asm"
#import "int_to_str.asm"
#import "screen.asm"
#import "console.asm"
#import "task.asm"
#import "keyboard.asm"
#import "print.asm"
#import "lexer.asm"
#import "int_parse.asm"
#import "scope.asm"
#import "rnd.asm"
#import "disk.asm"
#import "builtins.asm"
#import "assign.asm"
#import "parser.asm"
#import "repl.asm"

// -----------------------------------------------------------------------------
// End of the kernel. The heap floor (HEAP_BASE_DEFAULT) is the next page
// boundary above this label — there is no fixed ceiling any more: a bigger
// kernel simply means a smaller heap. `kernel_end` is also exported for the
// test harness, which hand-places scratch objects above the code
// (tests/test_str.py place_str asserts against it).
// -----------------------------------------------------------------------------
kernel_end:
