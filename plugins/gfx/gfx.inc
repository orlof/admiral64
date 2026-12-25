// -----------------------------------------------------------------------------
// gfx.inc — shared constants for the graphics primitives in plugins/gfx/*.asm.
//
// Each file in this directory is one TYPE_CODE plugin: `lib_base: jsr
// SYS_LENTER` followed by a single position-independent routine. They are
// built by tools/build_plugin.py (three-base assembly, PIC verification) but
// are NOT written to the disk image on their own: tools/pack_object.py seeds
// them onto the pack-time disk so examples/{text,hires,mc}.admiral can
// `LOAD("HIRES_PLOT")` etc. and SAVE the assembled dict as one file.
//
// CALL convention (the TYPE_CODE ABI, parser.asm _llp_code_call): after the
// SYS_LENTER signature, W0 = this routine's own entry address. Args (up to 5)
// arrive as value words in W1, W2, W3, B0:B1, B2:B3 ($12..$1B): a handle, or
// a small INT (an odd word — defs.asm, "Value words"), so nothing is read
// through one as it comes. An integer argument goes through SYS_ARG_INT
// first (X = the register's address; it leaves the low 16 bits of the value
// in the register, the low byte in A and X at the next register — a row of
// `jsr SYS_ARG_INT` takes the arguments in order; ERR_TYPE unless an INT).
// A string argument is a handle. Return: C clear -> W0 is a 16-bit int result; C set
// -> W0 is a handle. These routines all end `clc / rts` (result ignored by
// the Admiral-level wrappers). Routines may clobber W0..W3 / B0..B7 / A / X /
// Y. They write plain RAM ($01=$34); the TEXT routines bank in char ROM.
//
// Draw mode: HIRES_PLOT and HIRES_DRAW take it as their last argument — the
// low byte of an int: 0 clears the pixels, 1 ($01-$7F) sets them, -1
// ($80-$FF) flips them. HIRES_TEXT takes two, mode and bgmode: one for the
// glyph's pixels, one for the rest of the cell — 0 clears, 1 sets, -1 is
// transparent (what is there stays); a text has no flip. The MC routines
// take an ink where these take a mode: the pixel's value, 0..3, ink 0 being
// the background. No routine has a default for an argument left out, or
// checks the count: the wrappers (examples/*.admiral) always pass them all.
//
// The VIC is the kernel's (sys.inc, "The view"): no routine here writes a
// VIC register, the CIA2 bank bits or colour RAM. The SHOW routines set
// GFX_MODE and ask for the view in GFX_VIS, MC_COLOR leaves ink 3 in
// GFX_INK3, and the kernel applies it all at the next yield point. The
// bitmap is one, shared by both tasks; F5 shows and hides it.
//
// Position-independence: only relative branches internally (bra() from
// pic.inc for the unconditional ones); the DRAW routines reach their >127-byte
// loop bodies through `jmp (DLOOP)` with DLOOP = W0 + (label - entry). All
// other absolute addresses are FIXED targets (VIC regs, bitmap, matrix, row
// table) — safe to relocate.
//
// Memory (graphics config, BITMAP(TRUE)): bitmap $E000-$FF3F, color matrix
// $DC00-$DFE7, row table $FF40 (25 words: bitmap address of each char row,
// $E000 + r*320), DRAW scratch $FF72-$FF7B.
// -----------------------------------------------------------------------------
#importonce
#import "defs.asm"

.const BITMAP = GFX_BITMAP_BASE     // $E000
.const MATRIX = GFX_MATRIX_BASE     // $DC00
.const YTBL   = GFX_YTBL            // $FF40

// HIRES_DRAW / MC_DRAW scratch in the free $FF72+ gap (above the 50-byte row
// table). 6 bytes for the args (read once at entry, then dead), 2 for the
// Bresenham error term (live across the loop), 2 for the loop-relay vector.
// Fixed cells are safe: preemption only switches tasks at parser_stmt
// boundaries (task.asm), and these routines never yield, so one DRAW call
// always runs to completion before any other task can touch them.
.const ARG_X0   = $FF72       // word
.const ARG_Y0   = $FF74       // byte
.const ARG_X1   = $FF75       // word
.const ARG_Y1   = $FF77       // byte
.const DERR     = $FF78       // word, signed
.const DLOOP    = $FF7A       // word — x/y-loop indirect-JMP target
