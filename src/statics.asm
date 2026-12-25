// -----------------------------------------------------------------------------
// Static handles + objects. Fixed-address constants baked into the assembled
// binary. They live in the code region (well below HEAP_HANDLE_START), so
// `alloc` never returns one and they're never on the RESERVED or FREE lists —
// `gc_sweep` and `gc_compact` naturally skip them.
//
// GC notes:
//   - `gc_mark` sees statics when they appear on RS and will OR `FLAG_MARKED`
//     into their H_FLAGS byte. This is benign: sweep never reads that bit for
//     handles not on the reserved list, so it just accumulates harmlessly.
//   - H_PTR of a static always points at the static's own object (in-image
//     address). Compact never visits the static, so H_PTR is never updated.
//
// Convention: each static is a pair of back-to-back labels — `INT_N:` is the
// handle address (what callers pass as a handle); `INT_N_OBJ:` is the heap
// object the handle points at.
// -----------------------------------------------------------------------------

#importonce
#import "defs.asm"

// The one inline-int static: the 32-bit value lives in H_PTR (lo16) + H_SIZE
// (hi16), just like a heap-allocated inline int. No _OBJ payload. gc_compact
// skips TYPE_INT, and statics aren't on the reserved list anyway. (0 and 1
// need no object: they are the value words SMALL_INT_0 / SMALL_INT_1.)

// INT_MAX — the largest INT: the stop of an open slice `a[n:]` (led_lbrack),
// which array_slice clips to the container's length.
    .align 2
INT_MAX:
    .word $FFFF
    .word $7FFF
    .word 0
    .byte TYPE_INT
    .byte 0

// TRUE / FALSE — bool singletons. Payload byte distinguishes them (so a
// hypothetical freshly-allocated bool would still byte-compare correctly),
// but in practice val_eq's handle-identity short-circuit catches both.
    .align 2
TRUE:
    .word TRUE_OBJ
    .word 3                  // O_HEADER + 1
    .word 0
    .byte TYPE_BOOL
    .byte 0
TRUE_OBJ:
    .word 1
    .byte 1

    .align 2
FALSE:
    .word FALSE_OBJ
    .word 3
    .word 0
    .byte TYPE_BOOL
    .byte 0
FALSE_OBJ:
    .word 1
    .byte 0

// NONE — the singleton none value. Empty payload; equality is type-and-handle.
    .align 2
NONE:
    .word NONE_OBJ
    .word 2                  // O_HEADER + 0
    .word 0
    .byte TYPE_NONE
    .byte 0
NONE_OBJ:
    .word 0                  // O_LEN = 0

// FLOAT_ONE — packed 1.0. Exp = $81 (excess-128 form of 2^0 = 1); mantissa
// MSB byte $00 (sign clear; hidden bit implicit); rest zero.
    .align 2
FLOAT_ONE:
    .word FLOAT_ONE_OBJ
    .word 7
    .word 0
    .byte TYPE_FLOAT
    .byte 0
FLOAT_ONE_OBJ:
    .word 5
    .byte $81, $00, $00, $00, $00

// Pre-allocated TYPE_STR singletons for print rendering of bool / None.
// Bytes are PETSCII uppercase ($41-$5A) — matches the platform's native
// keyboard / disk encoding.
    .align 2
STR_TRUE:
    .word STR_TRUE_OBJ
    .word 6                  // O_HEADER + 4
    .word 0
    .byte TYPE_STR
    .byte 0
STR_TRUE_OBJ:
    .word 4
    .byte $54, $52, $55, $45  // "TRUE"

    .align 2
STR_FALSE:
    .word STR_FALSE_OBJ
    .word 7
    .word 0
    .byte TYPE_STR
    .byte 0
STR_FALSE_OBJ:
    .word 5
    .byte $46, $41, $4C, $53, $45  // "FALSE"

    .align 2
STR_NONE:
    .word STR_NONE_OBJ
    .word 6
    .word 0
    .byte TYPE_STR
    .byte 0
STR_NONE_OBJ:
    .word 4
    .byte $4E, $4F, $4E, $45  // "NONE"

// TYPE_CODE renders as the fixed string "<code>" — same shape STR(true),
// STR(none) etc. take (render, print.asm).
    .align 2
STR_CODE:
    .word STR_CODE_OBJ
    .word 8                  // O_HEADER + 6
    .word 0
    .byte TYPE_STR
    .byte 0
STR_CODE_OBJ:
    .word 6
    .byte $3C, $43, $4F, $44, $45, $3E  // "<CODE>"

// Built-in functions and methods are not first-class values in admiral —
// they're never stored, passed as arguments, or returned from expressions.
// Resolution is purely a parse-time operation: `nud_name` and `led_dot`
// see the `(` after the name and dispatch through `_call_dispatch`
// (parser.asm).
//
// BUILTIN_FN — the one TYPE_BUILTIN handle. nud_name returns it for a builtin
// name followed by `(`, with the impl address written into its H_PTR;
// led_lparen, which expr_a runs next, takes the address and drops the
// handle. It exists only between those two routines (no allocation, no yield
// point, no other name in between), so one static is enough for any nesting.
    .align 2
BUILTIN_FN:
    .word 0                  // H_PTR: impl address (written by nud_name)
    .word 0
    .word 0
    .byte TYPE_BUILTIN
    .byte 0

// (A container's brackets, separators and quotes are bytes of the renderer:
// `[1,2]`, `(1,)`, `['A':1]` — no space after a separator, on a 40-column
// screen every column counts; square brackets for a dict too, the C64
// character ROM has no `{` `}`. See render, print.asm.)

// The link key "^" (PETSCII up-arrow): a function call's scope maps it to
// ROOT_SCOPE and scope_find walks it; an object maps it to its prototype
// (CREATE) and `O.A` walks it — the same walk, dict_chain, which compares
// against this string's byte. Not an identifier, so no program name can
// bind, read or shadow it ("_", the shell's last result, is an ordinary
// name).
    .align 2
STR_PARENT:
    .word STR_PARENT_OBJ
    .word 3                  // O_HEADER + 1
    .word 0
    .byte TYPE_STR
    .byte 0
STR_PARENT_OBJ:
    .word 1
    .byte $5E                 // "^"

// System dict name: SYS["SYS"] = SYS, so the name SYS resolves in every
// scope through the implicit SYS lookup (scope_find).
    .align 2
STR_SYS:
    .word STR_SYS_OBJ
    .word 5                  // O_HEADER + 3
    .word 0
    .byte TYPE_STR
    .byte 0
STR_SYS_OBJ:
    .word 3
    .byte $53, $59, $53       // "SYS"

// Receiver-binding key: `ME`. led_lparen's str-call binds `ME` to the
// method's receiver dict when called via attribute access (`obj.method(...)`).
// Mirrors Admiral's STR_ME (parser.dasm16:2046).
    .align 2
STR_ME:
    .word STR_ME_OBJ
    .word 4                  // O_HEADER + 2
    .word 0
    .byte TYPE_STR
    .byte 0
STR_ME_OBJ:
    .word 2
    .byte $4D, $45            // "ME"

// Every handle is at an even address: an odd value word is a small INT
// (defs.asm, "Value words").
.errorif ((INT_MAX | TRUE | FALSE | NONE | FLOAT_ONE | STR_TRUE | STR_FALSE | STR_NONE | STR_CODE | BUILTIN_FN | STR_PARENT | STR_SYS | STR_ME) & 1) != 0, "a static handle is at an odd address"
