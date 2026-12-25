// -----------------------------------------------------------------------------
// Admiral — top-level assembler entry point.
//
// Produces admiral.prg: the BASIC stub, the plugin jump table (systab.asm),
// the boot (`cold` is the stub's SYS target, `boot` the warm restart BITMAP
// jumps to), the heap configuration, then every module by #import — the
// import list at the end of this file IS the link. Tests load the PRG into
// py65 and call routines by their labels.
// -----------------------------------------------------------------------------

#import "defs.asm"

* = $0801 "Stub"

// BASIC upstart stub: 10 SYS2236  → SYS $08BC → label `cold`. The gap
// between the stub and $08BC holds the fixed-address system table
// (systab.asm) that disk-loaded TYPE_CODE plugins link against.
// Layout: [link $080B][line 10][SYS $9E]["2236"][eol $00][eop $00 $00].
.byte $0B, $08, $0A, $00, $9E, $32, $32, $33, $36, $00, $00, $00

#import "systab.asm"

* = SYS_TAB_END "Code"
.if (* != $08BC) .error "kernel code must start at $08BC (BASIC stub SYS target)"

// vec(addr, target) — point the vector at `addr` to `target`.
.macro vec(addr, target) {
    lda #<target
    sta addr
    lda #>target
    sta addr + 1
}

// cold — the SYS entry. Defaults the heap config to text (full heap), then
// falls into boot. BITMAP(bool) sets GFX_CONFIG itself and JMPs to `boot`
// directly, preserving the chosen config across the warm restart.
cold:
    lda #0
    sta GFX_CONFIG
    jsr disk_init                // the drive: the device we were loaded from

boot:
    // BITMAP reaches `boot` via JMP from deep in a builtin call chain, so the
    // HW stack would leak across these warm restarts — reset it. Harmless on
    // the cold path (we never RTS back to BASIC; boot ends in `jmp shell_main`).
    ldx #$FF
    txs

    // The vectors, before the ROMs go: with $01 = MEM_NORMAL the CPU reads
    // $FFFA-$FFFF from RAM, and the first IRQ would jump into whatever lies
    // there. SEI guards the window against the CIA1 timer the KERNAL left
    // armed. (Writes to $FFFA-$FFFF reach the RAM under the ROM whatever
    // $01 says — only reads are banked.)
    //
    // Each interrupt has two ways in, because $01 may be anything when it
    // comes:
    //   KERNAL out ($34 / $35)  the CPU reads the RAM vector: $FFFE / $FFFA.
    //   KERNAL in  ($36 / $37)  the ROM's vector runs the ROM's entry, which
    //                           leaves through $0314 (IRQ, after pushing
    //                           A / X / Y), $0316 (BRK) or $0318 (NMI,
    //                           nothing pushed).
    // keyboard.asm has the handlers. Without the $0314 hook an IRQ inside a
    // KERNAL bracket would run the ROM's own $EA31 and miss RUN/STOP.
    //
    // There is no RESET vector to set: a reset puts the 6510's port back to
    // inputs, the KERNAL ROM is mapped and the CPU reads ITS $FFFC — the
    // machine restarts in BASIC.
    sei
    vec($FFFE, irq_handler)
    vec($0314, irq_kernal)
    vec($0316, irq_brk)
    lda #<nmi_handler
    sta $FFFA
    sta $0318
    lda #>nmi_handler
    sta $FFFB
    sta $0319
    vec($0300, fp_rom_error)     // BASIC's error vector (float.asm)

    // $01 = MEM_NORMAL ($34): BASIC out, KERNAL out, $D000-$DFFF is RAM
    // (HIRAM=0 AND LORAM=0 makes CHAREN moot — full RAM). Steady state.
    // Code that needs I/O temporarily flips to MEM_IO ($35); the keyboard,
    // the disk and irq_handler use $36 (KERNAL+I/O); FP wrappers use $37
    // (full ROM).
    lda #MEM_NORMAL
    sta $01

    jsr _heap_apply              // set HEAP_BASE/HEAP_TOP from GFX_CONFIG (before alloc)
    jsr alloc_init
    jsr task_boot0               // carve the task area; FSP/FP/RSP = task 0's stacks
    jsr rnd_init
    jsr task_init

    // Interrupts on only now: irq_handler walks the task tables (sleep
    // timers, break latches, CON_VIS) that task_init has just zeroed.
    cli

    // The screen, then the banner — kmsg and the number go straight to the
    // screen, nothing is allocated:
    //     **** COMMODORE 64 ADMIRAL ****
    //  64K RAM SYSTEM  <free> HEAP BYTES FREE
    jsr screen_init
    jsr out_screen
    ldx #MSG_BANNER
    jsr kmsg
    jsr heap_free_ax             // what the heap has before anything is in it
    jsr out_dec_ax
    ldx #MSG_FREE
    jsr kmsg

    // A cursor below the banner while the shell loads: the system is alive.
    jsr screen_show_cursor

    // Hand off to the shell (IMPORT "SH" + run). Never returns.
    jmp shell_main

// -----------------------------------------------------------------------------
// Heap-config cells + selector. `cold` sets GFX_CONFIG=0 (text); BITMAP(bool)
// sets it from the arg's truthiness. _heap_apply (called by boot before
// alloc_init) reads it and sets HEAP_TOP — the handle-table ceiling alloc_init
// carves down from. GFX_CONFIG is a fixed cell (sys.inc: the graphics
// plugins read it) that no boot step but `cold` clears, so it survives the
// warm restart.
// -----------------------------------------------------------------------------
HEAP_TOP:   .word 0
HEAP_BASE:  .word 0          // data-heap floor (alloc_init / gc_compact)
// Real-hardware data floor: the first byte above the kernel. Nothing fixed
// sits between the code and the heap (task stacks live in blocks carved from
// the handle end) and nothing wants the floor on a page boundary — alloc and
// gc take it as a plain word — so every byte saved in the kernel is a byte
// of heap.
.label HEAP_BASE_DEFAULT = kernel_end
// The rule: without the graphics mode the heap — handle table and data
// together — is 32 KB. What the kernel and the task area (defs.asm) leave
// between HEAP_BASE and the handle ceiling must be that much.
.errorif ((HEAP_HANDLE_START | HEAP_HANDLE_START_GFX | TASK_AREA_SIZE | SIZEOF_HANDLE) & 1) != 0, "handles must be at even addresses: an odd value word is a small INT"
.errorif HEAP_HANDLE_START - TASK_AREA_SIZE - HEAP_BASE_DEFAULT < $8000, "the text-config heap must be at least 32 KB: shrink the kernel or the task area"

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
    sta W0                             // W0: running addr
    lda #>GFX_BITMAP_BASE
    sta W0+1
    ldy #25
_ha_yloop:
    lda W0
    sta GFX_YTBL,x
    lda W0+1
    sta GFX_YTBL+1,x
    clc
    lda W0
    adc #$40
    sta W0
    lda W0+1
    adc #$01
    sta W0+1
    inx
    inx
    dey
    bne _ha_yloop

    // The bitmap view as a boot leaves it: mono hi-res, background blue,
    // ink 3 the text colour (sys.inc; the libraries' SHOW / COLOR change it).
    ldx #2
!:
    lda _ha_view,x
    sta GFX_MODE,x
    dex
    bpl !-

    // The matrix $DC00-$DFE7 := $16 (high nibble white, low nibble blue per
    // 8x8 cell: fg/bg in mono, ink 1 / ink 2 in multicolor), then the bitmap
    // $E000-$FF3F := 0 — it held heap data until now, and F5 shows it before
    // any program has cleared it. One run: the 24 bytes between the two are
    // nobody's. Plain RAM at $01=$34 — no banking needed.
    inx                                // X = 0
    stx W0
    lda #>GFX_MATRIX_BASE
    sta W0+1
    ldy #0
    ldx #>(GFX_BITMAP_BASE - GFX_MATRIX_BASE)
    lda #$16
    jsr _ha_fill                       // $DC00-$DFFF
    ldx #>($FF00 - GFX_BITMAP_BASE)
    tya                                // 0
    jsr _ha_fill                       // $E000-$FEFF
    ldy #$3F
!:
    sta $FF00,y                        // the last 64 bytes: the row table is next
    dey
    bpl !-
    rts
// _ha_fill — X pages from (W0) := A. In: Y = 0. Out: Y = 0, A kept.
_ha_fill:
    sta (W0),y
    iny
    bne _ha_fill
    inc W0+1
    dex
    bne _ha_fill
    rts
_ha_view: .byte GFX_HIRES, $06, COLOR_FG
.errorif GFX_BG != GFX_MODE + 1 || GFX_INK3 != GFX_MODE + 2, "_ha_view is GFX_MODE, GFX_BG, GFX_INK3"
.errorif GFX_BITMAP_BASE + 8000 != $FF40 || GFX_YTBL != $FF40, "_heap_apply clears the bitmap up to the row table"

#import "plugin_rt.asm"
#import "stacks.asm"
#import "preamble.asm"
#import "handle.asm"
#import "mem.asm"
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
#import "float.asm"
#import "str_to_float.asm"
#import "val.asm"
#import "str.asm"
#import "array.asm"
#import "tuple.asm"
#import "list.asm"
#import "dict.asm"
#import "statics.asm"
#import "screen.asm"
#import "console.asm"
#import "task.asm"
#import "keyboard.asm"
#import "print.asm"
#import "lexer.asm"
#import "tokstream.asm"
#import "int_parse.asm"
#import "scope.asm"
#import "rnd.asm"
#import "disk.asm"
#import "builtins.asm"
#import "assign.asm"
#import "parser.asm"
#import "lineedit.asm"
#import "shell.asm"

// -----------------------------------------------------------------------------
// End of the kernel, and the heap's floor (HEAP_BASE_DEFAULT) — there is no
// fixed ceiling: a bigger kernel simply means a smaller heap. `kernel_end`
// is also exported for the test harness, which hand-places scratch objects
// in the pages above the code (tests/test_str.py place_str asserts against
// it).
// -----------------------------------------------------------------------------
kernel_end:
