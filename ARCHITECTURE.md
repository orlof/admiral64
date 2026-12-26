# Architecture

Structural reference for Admiral64: how the kernel is laid out in memory, how its routines call each other, how values, the heap and the garbage collector work, how source text becomes behaviour, and how tasks, consoles, the disk and plugins hang off that core.

> **What lives in this document.** Facts about the code as it is now: memory map, zero page, calling convention, value representation, allocator and GC mechanics, the interpreter pipeline, the task model, and which file owns what. Read it to *understand the codebase*.
>
> **What lives elsewhere:**
> - **`README.md`** — the language and the environment as a user sees them.
> - **`CLAUDE.md`** — working notes: build commands, gotchas, test fixtures.
> - **`EXTENSIONS.md`** — the plugin ABI in full, with worked examples.
> - **`ROADMAP.md`** — what is planned.
> - **`PLANS/*.md`** — design notes for individual features (`multitasking.md`, `pic-libraries.md`, `fixed-32-integers.md`, `admiral-shell.md`, …). They record decisions and their reasons; where a plan and this document disagree, the code and this document win.

## The system in one page

```
            examples/sh.admiral (the shell: INPUT + EXEC)        user programs
            ───────────────────────────────────────────────────────────────────
 language   lexer.asm → parser.asm (Pratt, evaluates as it parses) → assign.asm
            scope.asm (name lookup)        builtins.asm (functions + methods)
            ───────────────────────────────────────────────────────────────────
 values     int_*.asm   float.asm   str.asm   array.asm / list / tuple / dict
            val.asm (equality, ordering, truthiness)   print.asm (the renderer)
            ───────────────────────────────────────────────────────────────────
 runtime    preamble.asm + stacks.asm (V4' calling convention, FS and RS)
            alloc.asm + gc.asm + handle.asm (handles, heap, mark-sweep-compact)
            task.asm (two tasks, the switch)   admiral.asm (boot, panic, IRQ/NMI)
            ───────────────────────────────────────────────────────────────────
 devices    screen.asm + console.asm   keyboard.asm   disk.asm   float ↔ BASIC ROM
            plugin_rt.asm + systab.asm (jump table for disk-loaded machine code)
```

Five decisions shape everything else:

1. **Handle indirection.** Code holds *handles* (fixed 8-byte records), never data addresses. Data moves under compaction; handles do not.
2. **One GC-visible stack.** Every live handle is on the root stack RS (or in a handful of fixed root slots). Nothing else is scanned, so "is this handle rooted?" has a local answer.
3. **No AST.** The parser evaluates while it parses. A loop re-lexes its body each iteration; a function is a string that is lexed again on every call. Speed is traded for memory throughout.
4. **Panic, don't return errors.** A failing routine stores a code and jumps to `error_handler`, which reports it and restarts the task's shell from its ground state (`shell_run` → `task_ground`). No call site checks for failure.
5. **Everything banked out.** Steady state is `$01 = $34`: BASIC, KERNAL and I/O are all RAM. ROMs and I/O are mapped in only inside short brackets.

The whole kernel is one `admiral.prg` assembled from `src/admiral.asm`, which `#import`s every other module. Labels are global across modules. Every byte of kernel is a byte less heap: the data heap starts at `kernel_end` itself (no page rounding — the allocator and the collector take the floor as a plain word).

## Memory map

### Address space

| Range | Role |
|---|---|
| `$0000-$0001` | CPU port — bank configuration |
| `$0002-$0056` | **Our zero page** (all in use) — see the next section |
| `$0057-$008F` | BASIC floating-point workspace (FAC1 `$61`, FAC2 `$69`, CHRGET routine `$73-$8A`). The ROM also writes twelve bytes below `$48` that are the kernel's; every ROM FP call saves and restores exactly those (`_basic_zp_tab`, `float.asm`) |
| `$0090-$00FF` | KERNAL zero page (keyboard, IEC). Untouched |
| `$0100-$01FF` | 6510 hardware stack — the *running* task's; the other task's is in the rest image |
| `$0200-$03FF` | KERNAL workspace and vectors, with five areas of ours: `$0200-$0258` `DISK_BUF` (BASIC's input buffer: the file name or DOS command a disk operation hands to the KERNAL, which must be able to read it with its ROM banked in), `$02A8-$02C7` `OUT_BUF` (the first 32 bytes of a string being built by `STR` & co — scratch, see "The renderer"), `$02D0-$02D7` `KROOTS` (4 GC root slots), `$0300` BASIC's error vector → `fp_rom_error`, `$033C-$03DA` the datasette buffer (below) |
| `$0400-$07E7` | VIC-II text screen (screen codes) — the console that is currently shown |
| `$0801-$080C` | BASIC stub: `10 SYS2236` |
| `$0810-$081F` | Plugin ABI **data directory**: addresses of `NONE`, `TRUE`, `FALSE`, then the value words of 0 and 1 (`$0001`, `$0003`: small INTs, no addresses) |
| `$0820-$08BB` | Plugin ABI **jump table**: 52 three-byte `jmp` slots (`sys.inc`, `systab.asm`). Append-only |
| `$08BC … kernel_end` | Kernel code and its variables. Currently ends at `$59AA` (20 905 bytes) |
| `HEAP_BASE … NEXT_DATA` | Heap **data**, growing up. `HEAP_BASE` = `kernel_end` itself, no rounding (currently `$59AA`) |
| `NEXT_HANDLE … ceiling − $1930` | **Handle table**, growing down. Every handle is at an even address |
| `ceiling − $1930 … ceiling` | The **task area** (6 448 bytes — 6 447 and a pad byte that keeps the handle table even): the stacks of the two tasks, the rest image, the hidden console's cells |
| `$FFF8` | Handle ceiling in the text configuration |
| `$FFFA-$FFFF` | The CPU's vectors, in RAM: boot sets NMI (`$FFFA`) and IRQ / BRK (`$FFFE`). The ROM's copies are used when KERNAL is banked in — they lead back to us through `$0314` / `$0316` / `$0318` — and always for RESET: a reset maps the ROM in, so `$FFFC` in RAM is never read and never set |

The heap spans the RAM under BASIC ROM (`$A000`), the `$C000` gap, the RAM under I/O (`$D000`) and under KERNAL (`$E000`) — all plain RAM in the steady state. Handles and data share what is left between `HEAP_BASE` and the task area: 36 126 bytes now. **The rule: at least 32 KB in the text configuration** — an `.errorif` in `admiral.asm` fails the build when the kernel or the task area grows past it.

`BITMAP(TRUE)` restarts the system with the ceiling at `$DC00` (`HEAP_HANDLE_START_GFX`), leaving `$DC00-$FFFF` to a colour matrix, an 8000-byte bitmap and a row table for the graphics libraries (`plugins/gfx/`). `_heap_apply` moves the ceiling (`GFX_CONFIG`), builds the row table, fills the matrix and clears the bitmap. Drawing is user-space code; showing the bitmap is the kernel's (see *Consoles*: the view).

### The datasette buffer (`$033C-$03D9`)

Tape is never used, so its buffer holds state that must not depend on the PRG's zero fill:

| Range | Content |
|---|---|
| `$033C-$0376` | `FIN_BUF` (`defs.asm`): the text of a number while the BASIC ROM's `FIN` reads it — up to `FIN_MAX` (58) bytes, right-aligned against a 0 at `FIN_END` (`$0376`). Scratch inside `str_to_float.asm`; nothing yields while it is in use, so the two tasks share it |
| `$0377-$0382` | Set by `task_boot0`: `t_blk` (the two stack blocks, the rest image `ts_img`, the hidden console's cells `con_base`), `fs_floor` / `rs_floor` (the stack guards of the running task) |
| `$0383-$0393` | Cleared by `task_init` — every other variable of `task.asm`, none of them in the PRG image: `ts_cur`, `ts_sp_tmp`, `TASK_SWITCH_PENDING`, `TASK_TICKS`, the IRQ's RUN/STOP edge latch `STOP_LAST`, then `t_shell_retry`, `t_wake`, `t_brk`, `t_kwait` (one entry per task), `ts_hwsp`, `ts_two` |
| `$0394-$0399` | The view (`sys.inc`, an address the graphics plugins use): `GFX_VIS`, `VIC_ON` — cleared by `task_init` with the tables —, `GFX_CONFIG` (set by `cold` / `BITMAP`, survives the warm boot), `GFX_MODE`, `GFX_BG`, `GFX_INK3` (set by `_heap_apply` on a graphics boot) |
| `$039A-$03C7` | Free |
| `$03C8-$03D9` | The lexer's state outside zero page: `indent_stack` (16), `indent_depth`, `lex_pdepth` (per task: part of the context) |

`task_init` clears its tables in one loop; `lexer_init` sets the lexer's bytes. `$03DA` is free; `$03DB` is `FLOW`, the parser's control-flow byte (see the parser); `$03DC-$03FD` is free (the test harness puts its `parser_eval` stub there).

### `$01` banking

| Value | Name | Mapped in | Used for |
|---|---|---|---|
| `$34` | `MEM_NORMAL` | nothing | steady state |
| `$35` | `MEM_IO` | I/O | VIC registers, colour RAM, CIA1 |
| `$36` | `MEM_KERNAL` | KERNAL + I/O | disk routines, `GETIN`, `SCNKEY`, the IRQ body |
| `$37` | `MEM_FP` | BASIC + KERNAL + I/O | BASIC ROM floating-point routines |

A `jsr` into ROM without the flip lands in whatever RAM sits at that address. `inc $01` / `dec $01` are used where A, X and Y must survive the flip. Interrupts arrive in either state: with KERNAL out, the CPU reads the RAM vectors and enters our handler directly; with KERNAL in, the ROM's stub jumps through `$0314` / `$0318`, which boot points at the same handlers (`_boot_vec`, `admiral.asm`).

## Zero-page register file

Names are `.const`s in `src/defs.asm`.

| Name | Addr | Size | Purpose |
|---|---|---|---|
| `FSP` | `$02` | 2 | Frame stack pointer |
| `RSP` | `$04` | 2 | Root stack pointer |
| `FP` | `$06` | 2 | Frame base of the current routine (set by `preamble`) |
| `SB` | `$08` | 2 | Plugin state base: the running plugin's locals block on FS |
| `GC_END` | `$0A` | 2 | The end of the RS range `gc_mark_rs_range` walks |
| `LH` | `$0C` | 2 | Library handle: the running plugin's `TYPE_CODE` handle |
| `RV` | `$0E` | 2 | Return value — volatile |
| `W0..W3` | `$10-$17` | 4×2 | Word registers: pointers and 16-bit scalars |
| `B0..B7` | `$18-$1F` | 8×1 | Byte registers; `B0..B3` / `B4..B7` double as 32-bit integer operands |
| `NEXT_HANDLE` | `$20` | 2 | Next free handle slot (grows down) |
| `NEXT_DATA` | `$22` | 2 | Next free data byte (grows up) |
| `ALLOC_SIZE`, `ALLOC_TYPE` | `$24`, `$26` | 2, 1 | `alloc`'s inputs |
| `ERROR_CODE` | `$27` | 1 | Set before `jmp error_handler` |
| `FREE_HEAD` | `$28` | 2 | Free-handle list |
| `ALLOC_GC_TRIED` | `$2A` | 1 | One GC retry per allocation |
| `RESERVED_HEAD`, `RESERVED_TAIL` | `$2B`, `$2D` | 2, 2 | Live-handle list (empty: head 0, tail `RES_ANCHOR`) |
| `GC_DEST` | `$2F` | 2 | Compaction destination; also `mem_copy_down`'s destination |
| — | `$30` | 1 | Scratch (`REPLACE`) |
| `RV2` | `$31` | 2 | Scratch outside the saved register file (the dict a `dict_find` walk is in, the lexer's string copy) — volatile |
| `SCREEN_ROW`, `SCREEN_COL` | `$33`, `$34` | 1, 1 | Cursor |
| `LEX_SRC_HANDLE` … `LEX_INDENT_CURRENT` | `$35-$41` | 13 | Lexer state: source handle, four payload pointers, token kind, indent |
| `CURRENT_SCOPE`, `ROOT_SCOPE` | `$42`, `$44` | 2, 2 | Scope dicts |
| `METHOD_RECEIVER` | `$46` | 2 | Set by `obj.name`, consumed by the call that follows |
| `GC_COUNTER` | `$48` | 1 | Allocations until a mark + sweep is due (held at 1 while the free list is not empty) |
| `PAUSE_BLOCKED`, `NMI_PAUSED` | `$49`, `$4A` | 1, 1 | RESTORE pause state |
| `CON_VIS`, `CON_ON` | `$4B`, `$4C` | 1, 1 | Console the user wants shown / console whose cells are in `$0400` |
| `TB_PTR`, `TB_PTR2` | `$4D`, `$4F` | 2, 2 | Task-block pointers (transient) |
| `PIC_TGT` | `$51` | 2 | Plugin trampolines: the pointer at the inline operand (transient). `$53` / `$54` are free |
| `NAME_TAB` | `$55` | 2 | `name_scan`'s table cursor (transient) |
| `PIC_A`, `PIC_X`, `PIC_Y`, `PIC_P`, `PIC_LO` | `$57`-`$5B` | 1 each | Plugin trampolines: the caller's registers while the return address is rewritten on the HW stack, and a low byte in waiting (transient; BASIC's FP work area otherwise) |

Three groupings matter:

- **Per task** — `$02-$1F` and `$31-$47`. A task switch swaps exactly these (plus the lexer's non-ZP state and the line editor) with the rest image.
- **Shared** — `$20-$30` and `$48-$4C`: one heap, one screen.
- **Not safe across a ROM float call** — `$4E` and above: BASIC's `FPWRT` parks an exponent at `$4E-$52`. Only transient pointers live there. `CON_VIS`/`CON_ON` are below it and not among the bytes `float.asm` saves and restores around a ROM call (`_basic_zp_tab`) — the IRQ writes `CON_VIS`, and a restore would undo that.

**Register discipline (V4').** `W0..W3` and `B0..B7` are preserved across every V4' call. `RV`, `RV2` and `A` are volatile: read them before the next call. Leaf helpers document their own clobbers.

## Stacks and the task area

| Stack | Where | Pointer | GC-visible | Holds |
|---|---|---|---|---|
| HW stack | `$0100-$01FF` | S | no | Return addresses, a few `pha` scratch bytes |
| **FS** — frame stack | task area | `FSP`, base `FP` | no | 20-byte V4' frames, lexer snapshots, the HW-stack spill of a call, plugin locals, a parked word |
| **RS** — root stack | task area | `RSP` | **yes** | Handles: arguments, intermediates, anything that must survive an allocation |

Both software stacks grow down; a push pre-decrements. There is no fixed stack region — the stacks are in the **task area**, carved once at boot from the handle end of the heap (`task_boot0`: `NEXT_HANDLE -= TASK_AREA_SIZE`). The compactor never touches anything above `NEXT_HANDLE`, so the area needs no handle and no GC special case.

| Offset (`TA_*`) | Size | Content |
|---|---|---|
| `TA_IMG` `$000` | 327 | The **rest image**: the hardware stack (256, indexed by the stack address's low byte) and the context (71) of the task that is *not* running |
| `TA_CON` `$147` | 1000 | The cells of the hidden console |
| `TA_BLK1` `$52F` | `$A00` | Task 1: FS 2 KB, then RS 512 B (256 handles) |
| `TA_BLK0` `$F2F` | `$A00` | Task 0: the same |

The context is one contiguous run inside the image, defined once by the three loops of `_ts_ctx_swap` in `task.asm` — one per segment (`.errorif`s tie the `IMG_*` offsets to them):

| Offset | Size | Content |
|---|---|---|
| `IMG_ZPSAVE` `$100` | 53 | Zero page `$02-$1F`, `$31-$47` |
| `IMG_INDENT` `$135` | 18 | Lexer state outside ZP: `indent_stack`, `indent_depth`, `lex_pdepth` |

That is all of it — 71 bytes, about 2 000 cycles a swap (27-29 a byte: `Y` is the offset into the image all the way, each loop addresses its segment as `(address − offset),y`, `X` carries the byte across). What lives only while one routine runs stays out: the line editor keeps the line on its task's FS and its state in `INPUT`'s register file (`lineedit.asm`), both of which are per task by nature.

There is one image, not one per task: of two tasks exactly one rests, so a switch *swaps* the live state with the image in place.

Both stacks are guarded. FS gives out room in bulk only through `fs_carve` (a frame, a lexer snapshot — one per loop and per call —, the HW-stack spill of a call): it moves `FSP` and panics below `fs_floor` before a byte is written. `fs_floor` is `FS_MARGIN` (64 bytes) above the bottom of the running task's block — the room of the `fs_push` words nobody checks, a few per builtin call being parsed, a nesting the HW stack bounds; a TYPE_CODE payload, which carves its locals unchecked, is only called with `FSP` two pages above the floor's (257 bytes or more). `rs_check` — called where RS grows without a frame: an item of a sequence literal, a function call — compares `RSP` against `rs_floor` (the end of FS plus `RS_MARGIN`, 64 bytes: the pushes between two checks). Either one panics with `ERR_STACK` rather than let a stack run into its neighbour. The sizes come from measurement: the deepest test programs use 740 bytes of FS and 96 of RS; a call level costs 70–170 bytes of FS and 10–18 of RS; the one thing that fills RS is a comma tuple written out in the source (2 bytes an item, so about 200 items).

## Values

### Value words

Whatever holds a value — a register (`W0`, `RV`), an RS entry, a slot of a list, tuple or dict — holds a 16-bit **value word**:

| Word | Is |
|---|---|
| `0` | Nothing: an empty slot, the end of a list |
| even, non-zero | The address of a **handle** (below). Every handle is at an even address: the table is carved in 8-byte steps from an even ceiling, the statics are `.align 2`, and `.errorif`s hold both |
| odd, low bits `11` | A **small INT**: `4n + 3` for n = -8192..8191 (0 is `$0003`, 1 is `$0007`, -1 is `$FFFF`). No handle, no allocation, nothing for the collector to see |
| odd, low bits `01` | A **short string**: 0..2 characters of `$01-$7F`, `(c1 << 9) \| (c2 << 2) \| 1`, 0 = no character (`""` is `$0001`). The unsigned order of the words is the order of the strings |

Nothing may read through a value word before it knows the word is a handle. The type is asked with `w0_type` / `w1_type` / `rv_type` (handle.asm: an odd word is `TYPE_INT` or `TYPE_STR` by bit 1, anything else `(Wn),H_TYPE`; C and X survive), never with a bare `ldy #H_TYPE / lda (W0),y`; a routine that knows it holds an object — it just allocated it, or checked its type — reads through it as before. The words `$0001..$00FF` are `""` and the integers 0..63: a zero high byte does not mean "no value" — test the whole word.

A small INT is its own identity: `5 IS 5` is `TRUE` and `ID(5)` is 23. The form is decided by the value alone, in one place (`alloc_int_x`), so equal small integers are always the same word; an integer outside the range is an object as before and `70000 IS 70000` is `FALSE`. `PLANS/small-ints.md` has the design and its measurements.

The same holds for strings (`PLANS/short-strings.md`): whatever makes a string — a literal, a slice, `+`, `CHR`, `STR`, a method — hands back the word when the text fits (`str_short`, `str_norm`), and every reader takes either form, since a `TYPE_STR` handle may hold a short text (a record `LOAD` read, EDIT's buffer). A reader gets at the bytes with `deref_W0_to_W2` / `deref_W1_to_W3`, which unpack a word into the next of eight places in `SS_BUF` (`$02E0-$02FF`): **that pointer is good for the next seven derefs only**, is read-only, and does not survive a yield. Text that must be an object — a source being lexed, a lazy `TYPE_NAME` — is boxed (`str_box_rs`, `_span_str_box`). `dict_find` compares a stored short key with the first two characters of the key searched for (`DF_KEY`) as words.

### Handle (8 bytes)

| Offset | Name | Meaning |
|---|---|---|
| 0 | `H_PTR` | Address of the data block — or, for `TYPE_INT`, the value's low 16 bits |
| 2 | `H_SIZE` | Bytes reserved for the block, header included — or the value's high 16 bits |
| 4 | `H_NEXT` | Link in the reserved or the free list |
| 6 | `H_TYPE` | Type tag |
| 7 | `H_FLAGS` | `FLAG_MARKED` `$80` (GC; `$40` is free), `FLAG_RENDERING` `$10` (cycle guard while `STR`/`PRINT` renders a container; `render_unflag_all` clears it after a panic), `FLAG_LAZY` `$20` (a tuple whose items may still be lazy targets — see "Lazy values"). The rest are free |

**Handles never move.** Only the block a handle points at moves, and only in `gc_compact`.

### Data block

```
[len_lo, len_hi, payload ...]        O_LEN = 0, O_HEADER = 2
```

`O_LEN` is the *used* count — bytes for a string, elements for a container. `H_SIZE` is the *capacity*. They coincide for immutable objects and diverge for lists and dicts, which keep slack.

### Type tags

| Tag | Value | Representation |
|---|---|---|
| `TYPE_INT` | `$20` | 32-bit two's complement. -8192..8191: no handle at all, the value word is `4n + 3` ("Value words"). Wider: **inline in the handle**, no data block |
| `TYPE_STR` | `$21` | Raw bytes (PETSCII by convention). 0..2 characters of `$01-$7F`: no handle, the text is in the value word ("Value words"). Callable: a string is a function body |
| `TYPE_BOOL` | `$22` | The statics `TRUE` / `FALSE`; one payload byte |
| `TYPE_NONE` | `$23` | The static `NONE` |
| `TYPE_TUPLE` | `$24` | N handle words. Immutable, no methods |
| `TYPE_LIST` | `$25` | N handle words, capacity ≥ N |
| `TYPE_DICT` | `$26` | Entries kept sorted by key, flat in one block: two slots each, key then value (`O_LEN` counts the slots) |
| `TYPE_FLOAT` | `$27` | 5 bytes, Microsoft BASIC packed format |
| `TYPE_BUILTIN` | `$29` | Reserved; no such handle exists at run time (builtins resolve by name table) |
| `TYPE_REF` | `$2A` | Lazy `obj.attr`: `(receiver, name)` |
| `TYPE_SUB` | `$2B` | Lazy `obj[i]`: `(container, index)` |
| `TYPE_NAME` | `$2C` | Lazy bare name; laid out like a string |
| `TYPE_CODE` | `$2D` | Position-independent 6510 code, callable |

`TYPE_REF`, `TYPE_SUB` and `TYPE_TUPLE` share the two-or-more-handles payload, so the collector traces them with the same code.

### Integers

Fixed 32-bit, signed, wrapping mod 2³² — a decision recorded in `PLANS/fixed-32-integers.md`. Only division by zero traps (and a negative shift count: `ERR_OVERFLOW`); float → int conversion wraps too. **An integer has two forms**: -16384..16383 is a value word of its own (above), anything wider is a `TYPE_INT` handle with the value inline. The makers pick the form by the value and every reader takes either — a handle that holds a small value is legal (`LOAD`'s placeholders are such) and equal to the word. An operation loads its operands into `B0..B3` and `B4..B7` (`int_load_a`, `int_load_b` — a small word is sign-extended, a handle copied; INT, or BOOL as 1/0, anything else `ERR_TYPE`), computes in place and returns through `alloc_int_b0` / `alloc_int_x`: a word when the result fits, else a handle — nothing from the data heap either way. `int_add` and `int_sub` add or subtract two odd words as they are (the tag bits cancel: `a + b - 1`, `a - b + 1`) and take the long way only when the 16-bit result overflows or an operand is no small word; `led_plus` jumps straight there for two small words. Every binary operation (`int_add`, `int_sub`, `int_mul`, `int_div`, `int_mod`, `int_pow`, the bitwise ones, the shifts) builds **no frame**: `int_enter2` takes both operands off RS, and the operation runs in the caller's register file, all of which it may clobber — what the parser's LEDs want. A caller with something to keep parks it on RS (`RND`).

The arithmetic itself is on raw values, so a routine that multiplies or divides more than once makes one object, at its end: `mul32` (`int_mul.asm`; shift-add that stops when the multiplier runs out of bits) and `divmod32` (`int_divmod.asm`; restoring division of the magnitudes that skips the dividend's leading zero bytes, then the signs). **Division is floored**, like Python's and like the float operations: the quotient rounds toward minus infinity and the remainder has the divisor's sign (`-7 // 2` is `-4`, `-7 % 3` is `2`); `/` on two integers is the same operation. `int_div` and `int_mod` are `divmod32` plus one allocation each. `int_pow` squares through `mul32` with its running power in `OUT_BUF`; a negative exponent gives 0 (1 or -1 for those bases, `ERR_DIV_ZERO` for 0). A literal is accumulated by `int_parse` (one loop for decimal, `0x` and `0b`; X = the bits a digit, 0 for decimal): the first digit goes into the zeroed accumulator as it is, and a decimal is multiplied in one byte while the value is below 26.

### Floats

`float.asm` wraps the BASIC ROM: operands into FAC1/FAC2, the ROM routine through one shared envelope (`basic_op` → `_fp_basic_xy` / `_fp_basic_envelope`: save the ROM's zero-page writes, set `ARISGN`, bank in, call, bank out, restore), FAC1 packed into a new object. `FIN` parses text (`str_to_float.asm`), `FOUT` prints.

- **Text to float** has two entries and no frame: `str_to_float` (RS top = the string of `FLOAT("...")`) and `float_parse` (W2 / A = a span — `nud_float` passes the literal as it lies in the source, so a literal is one allocation: the FLOAT). `FIN` reads through `CHRGET` with the ROMs banked in, so the text cannot stay in the heap: it is copied into `FIN_BUF`, right-aligned against a 0 at `FIN_END`, `TXTPTR` set to its start, and `CHRGOT` + `FIN` run through the shared envelope (`_s2f_rom`). `FIN` stops at the first byte that is no part of a number: `TXTPTR` anywhere but `FIN_END` is `ERR_TYPE`, as is a text without a single digit (which `FIN` would call 0) or one longer than `FIN_MAX`. What is left of `FIN`'s leniency: blanks are skipped anywhere, an `E` without digits is `E0`. The exponent's `E` is `$45` only, in the lexer too — no case is folded. A literal costs about 1 150 cycles plus the ROM's share, which is the bulk: ~3 800 for `1.5`, ~20 000 for `3.14159` (a `DIV10` per decimal place); more than 38 digits overflow in `FIN` whatever the value.

- **The binary operations take any two numbers and build no frame.** `float_add` / `_sub` / `_mul` / `_pow` are an address and one shared body (`_fp_binop`); `float_div`, `float_floordiv` and `float_mod` share `_fp_load_divide`. An operand that is an INT or a BOOL is put into the FAC by hand (`_num_w0_to_fac1` / `_fac2`: its magnitude as the mantissa of a number with exponent `$A0`, shifted up until the top bit is set — exact, a few hundred cycles), so mixed arithmetic makes no conversion object: `A + F` is one allocation. They clobber `W0`, `W2`, `B0..B5` of the caller. `int_to_float` (what `FLOAT()` calls) is the same loader plus the allocation.
- **No ROM where none is needed.** `float_neg` flips the sign byte; `float_cmp` compares sign, exponent and mantissa — it never subtracts, so `1E38 > -1E38` cannot overflow, and it allocates nothing.
- **The ROM's zero page.** The FP code keeps its own state at `$4E-$72` but also writes twelve bytes below `$48` that are the kernel's (`$07`, `$12`, `$22-$2A`, `$47`); `_basic_zp_save` / `_basic_zp_restore` bracket every call with exactly those (`_basic_zp_tab`, ~220 cycles each way where saving all of `$02-$47` took 987). `tests/test_operators.py` walks the ROM from every `BASIC_*` entry of `defs.asm` and compares the whole of `$02-$47` around every call of a set of programs, so a new entry that writes a new byte fails a test, not a program.
- **FAC1's rounding byte** (`FACOV`, `$70`) is cleared wherever FAC1 is loaded from an object: the ROM leaves the last operation's residue there and `FADDT` / `FMULTT` would take it for bits of the new operand.

A ROM error — overflow, illegal quantity, division by zero — would normally print a BASIC error and drop to `READY.`. BASIC leaves through the vector at `$0300`, which boot points at `fp_rom_error`: it restores `$01` and zero page and panics with `ERR_DIV_ZERO` or `ERR_OVERFLOW`.

### Containers share one substrate

Tuple, list and dict — and the two-slot lazy targets `TYPE_REF` / `TYPE_SUB` — have the same payload, N handle words, and the same code, in `array.asm`. `list.asm` and `tuple.asm` hold only a constructor each (`list_alloc`, the plugin table's; `tuple_from_rs`). There are no framed get / set / len routines: an element is read and written through the leaves below, behind `array_index`, and the length is `deref_W0_to_W2`'s A:X.

**Capacity and what lies past `O_LEN`.** A block has `(H_SIZE − 2) / 2` slots, `O_LEN` of them in use. The rest means nothing: it is never read, never traced (`gc_mark` walks `O_LEN` slots) and never initialised — and a new container's slots are not initialised either. Every allocation in the kernel fills its slots before anything else can allocate, or sets `O_LEN` to 0 (`array_new_cap`); only `list_alloc`, which promises a plugin N nulls, zeroes them. A new routine that allocates between `_array_alloc_init` and the fill must zero the slots itself (`mem_zero_w2`).

| Operation | Notes |
|---|---|
| `_array_alloc_init`, `_array_alloc_init_w`, `seq_new` | The one allocator: N slots of a type, or `ALLOC_SIZE` payload bytes of a type (`TYPE_STR` too). `O_LEN` set, `GC_DEST` = the payload, slots as they are. No frame, no W/B register |
| `list_new`, `array_new_cap` | An empty list with room for `ARRAY_CAP0` (4) items; an empty container of a type with room for A items (`dict_alloc`'s body) |
| `array_index` | The one checked subscript: an INT, negative counts from the end, `ERR_INDEX` outside the length. Read, write, `DEL` and string indexing all use it |
| `array_at_w`, `array_set_leaf_w`, `array_slot_w` | Element access at a 16-bit index (leaves, unchecked): the slot's address straight from `H_PTR` — no deref, the length is not read, `W2` is kept. `slot_w2` is the same from a payload pointer already in `W2` |
| `list_append` | With room: the item stored and `O_LEN` raised in A / X / Y, `RV`, `GC_DEST` and the allocator's cells — no frame, no W/B register, about 170 cycles. Full: `array_insert` at index `$FFFF` |
| `array_insert` (`_ains_core`, `_ains_n`) | Open a gap (`mem_copy_up`) and store; the index is a plain word in `RV`, one past the end is the end. V4'. `_ains_n` is the body with the gap's size in A: one slot, or two for a dict's entry |
| `array_del`, `array_del_n` | Close the gap (`mem_copy_down`): one slot, or A slots in one move (a dict's entry is two). The index is a plain word in `RV`; one past the end does nothing. V4' |
| `_array_grow` | Double the capacity through `heap_realloc`, at least `ARRAY_CAP0` slots; a block that cannot be doubled within 64 KB is `ERR_OOM`. No frame of its own (`heap_realloc`'s keeps the caller's registers) |
| `array_slice`, `seq_part`, `str_part` | 16-bit, Python clipping; one body for lists, tuples and strings |
| `array_merge`, `array_repeat`, `array_find` | `+`, `*`, `IN` for lists, tuples and strings. `*` multiplies with `mul32` and derefs its source once |

`array_slice`, `array_merge`, `array_repeat` and `array_find` have no frame: each has one caller, a LED handler, and runs in its expression context — W0..W3 / B0..B7 are scratch, the operands are taken off RS at the end. A plugin reaches `array_repeat` through `array_repeat_f`, which builds the frame its slot promises. Lists, tuples and strings differ in two places only: `seq_new` halves `O_LEN` for a container, and the callers double their counts into bytes.

A **dict** is the same array with a binary search on top (`dict_find`, in `val_cmp`'s key order): O(log n) lookup, O(n) insert and delete. **Its entries lie flat in its own block** — `key 0, value 0, key 1, value 1, …`, two slots an entry, and `O_LEN` counts the slots. An entry is no object: it costs 4 bytes and no handle, an insert allocates nothing while the dict has room, and to everything that treats a container as a row of handles — the collector's marker, `val_cmp` / `val_eq` (slot by slot is the order of the (key, value) pairs), `SAVE` / `LOAD`, the allocator, `_array_grow` — a dict is a list of even length. Only what shows an *entry* to a program knows about the two slots: `dict.asm`, `LEN` (half of `O_LEN`), `KEYS` / `VALUES` (every other slot), the renderer (`:` before an odd slot), `DEL` (`array_del_n` with two slots) and `FOR … IN`: with a target of two items — `FOR K, V IN D` — key and value are bound straight from the slots, each with its own `assign_x` and no tuple; any other target gets a fresh `(key, value)` tuple per entry, which nothing in the dict refers to. `dict_find` works in byte offsets: an entry's place (what it leaves in `RV`) is its offset from the first entry, a multiple of 4. An update writes the value slot and keeps the key that is there (`D[TRUE] = X` on a dict with the key `1` changes the value of `1`). **A miss is a flag, never a value**: `dict_search` / `dict_find` / `dict_chain` answer in Z, so `NONE` is an ordinary storable value and there is no "missing" object (no `dict_get`: a caller searches, then takes `dict_val`); `dict_attr` / `dict_proto` follow the prototype link `"^"` for attribute lookup — the key and the walk (`dict_chain`) by which a call's scope reaches the root scope: an object's prototype and a scope's parent are one mechanism, and since `^` is no identifier no assignment to a name can make a link (it used to be `_`, the name the shell binds its last result to) — `O.A` only: a subscript `D[K]` (`sub_read`) reads the dict's own entries, like `IN`, `KEYS` and `LEN`; both read an absent key as `NONE` (`rv_none`). A chain is followed for 255 links: one that leads back into itself (`O["^"] = O`) is `ERR_STACK`, not a loop that nothing could break. A new dict has room for 4 entries (`DICT_CAP0`: 16 bytes of slots), a call's scope for 8 (`SCOPE_CAP0`), so binding the arguments and the first locals allocates nothing at all; `dict_alloc` builds no frame (`array_new_cap`).

**Three entries to a store.** `dict_set_x` (RS: dict, key, value) has no frame: it searches, then writes the value into the entry it found or falls into `dict_ins_x`, which opens two slots at the place the search missed at and stores key and value there (`_ains_n` — the list insert itself, told to open two slots; there is one insert routine in the kernel). It runs in its caller's register file — `W0..W3` / `B0..B6` are clobbered, `B7` is kept (an rbp, a counter), `W0` comes back as the value — and is what the hot paths call: a call's keyword arguments (`scope_set_x`), a dict literal, `c[k] = v` (`sub_write`). `dict_ins_x` alone (A:X = the place) is for a caller that has searched already: `nud_name` and `obj.NAME = expr` find a new name absent with their own `dict_find` and insert it there — one search, not two — and a call scope's `^` link goes to place 0 of the empty dict with no search at all (`scope_push_child`). `dict_set` is the framed shell around `dict_set_x`, for a plugin (`SYS_DICT_SET`) and for callers that keep registers across it (`assign` through `scope_set`). A call builds one frame, its own.

**The search has no frame.** `dict_find` is a leaf that works in the register file of the V4' body calling it. A string key — nearly every key there is: names, attributes — is given as *bytes and a length*, not as an object, and compared with the stored keys by `str_cmp`; one probe is about 300 cycles. Against a stored key that is no string the type *classes* decide, as in `val_cmp`: a number is below every string whatever its tag (`TYPE_BOOL` and `TYPE_FLOAT` are numbered above `TYPE_STR`), everything else above. Any other key type goes through `val_cmp`, one frame per probe. `dict_search` takes a key handle and picks the mode (`dict_key`); `dict_val` fetches the value of the entry found.

| Routine | In | Does |
|---|---|---|
| `dict_find` | W0 = dict; B6 = 0: W2 = key bytes, B0:B1 = length; B6 ≠ 0: W2 = key handle | Binary search. A = 1 hit / 0 miss, RV = the entry's place or the insertion point (a byte offset, 4 an entry), W1 = the dict's block. Keeps the key and B7 |
| `dict_search` | W0 = dict, W1 = key handle | `dict_key` + `dict_find` |
| `dict_chain` | A:X = dict, the key as for `dict_find` | `dict_find`, then the same in the dict stored under the link key `"^"`, for as long as that is a dict |
| `dict_slot`, `dict_val`, `dict_put_rs` | RV = place, W1 = block | W3 = the entry (key at `O_HEADER`, value at `O_HEADER + 2`); RV = its value; the value on RS top into it |

### Equality, ordering, truth (`val.asm`)

- **Numbers are one class.** INT, BOOL (1 / 0) and FLOAT compare by value with each other, in both routines: `1 == 1.0`, `TRUE == 1`, `2 < 2.5`, and therefore `1.0 IN [1]` and `D[1.0]` finding the key `1`. `type_class` maps a type tag to its comparison class (`is_num_type` asks only "a number?").
- `val_cmp` — `$FF` / `0` / `1`. A frameless front (it uses `A`, `Y`, `RV` and `GC_DEST`, no W/B register) decides what needs no look at a payload: two INTs — every `I < N` — straight from their handles (about 200 cycles); two values of different classes from the class tags (numbers first, then the other types by tag: `X == NONE`, `K != ""`); one object compared with itself. Everything else takes the V4' body: two numbers without a FLOAT as 32-bit integers, with one through `float_cmp`, strings bytewise (`str_cmp`), containers element-wise with the shorter one first.
- `val_eq` — `val_cmp`, and "equal" when it says neither less nor greater: one definition of equality for `==`, `IN`, `INDEX` and the dict keys.
- `str_cmp` — the leaf under both: two byte strings given as pointer + 16-bit length (W2 / B0:B1 and W3 / B2:B3), unsigned bytes, the shorter one first on a common prefix. No frame; about 75 cycles for a short name.
- `val_truthy` — NONE false; INT by value; BOOL and FLOAT by their first payload byte; anything else by length.

`val_cmp` and `val_eq` keep the W/B file and allocate nothing (`dict_search`, the sort and the sequence compare hold raw pointers across them; `SYS_VAL_CMP` is plugin ABI).

Neither comparison nor arithmetic promotes in the parser: `num_pair` only looks whether one of the two operands is a FLOAT and sends the pair to the float or the integer routine, which type-check where they read (`ERR_TYPE` for anything that is no number). Dict keys are kept in `val_cmp` order, so the numeric keys of a dict are one ordered run before its strings.

## Calling convention (V4')

```asm
my_routine:
    preamble_args(H)          // H handle args on RS
    // body: owns W0-W3 and B0-B7, pushes freely, calls anything
    jmp postamble             // result in RV and/or A
```

### Frame (`FRAME_SIZE` = 20 bytes on FS, found through `FP`)

| Offset | Content |
|---|---|
| 0..15 | Caller's `W0-W3`, `B0-B7` |
| 16..17 | `RSP` as it was before the caller pushed the handle arguments |
| 18..19 | Caller's `FP` |

`FSP` at entry is `FP + 20`: it is not stored. `preamble` writes the frame through `FSP` while `FP` is still the caller's, so nothing but A waits on the HW stack; only `preamble` and `postamble` read through `FP`.

**Arguments are handles on RS.** There are no FS arguments: a word that is not a handle travels in a register the preamble leaves alone — A, or `RV` (the index of `array_insert` / `array_del_n`).

**Callee pops.** `postamble` puts `RSP` back where it was before the caller pushed its arguments, `FSP` where it was at the call and `FP` to the caller's frame, so the arguments and every intermediate the body left on either stack are swept together. The caller pushes, calls and reads `RV` — no cleanup. `RV` is not on a stack, so a result passes straight through nested returns.

`postamble_return_none`, `postamble_set_rv_ax`, `postamble_peek_rv`, `postamble_pop_rv`, `postamble_a_zero` … are entries that set the result and fall into `postamble`.

### Builtins and methods

A builtin receives its arguments **on RS**, the first one deepest — `a, b` for `F(a, b)`, `obj, a, b` for `obj.M(a, b)` — and their count in `ARGC` (an operand cell of `_preamble_call`, written by `_call_dispatch` just before it jumps to the implementation). No tuple is built. `preamble_call(MIN, MAX)` frames them as the frame's RS arguments (so `postamble` drops them), checks the count (`ERR_ARITY`; a call takes 127 arguments at most) and leaves `W3` = `RSP + 2·count − $100` and `B7` = the count; `arg_get(i, dst)` reads argument `i` at `(W3), ARGV_Y0 − 2·i` (`ARGV_Y0` = `$FE`). `preamble_call_0_0`, `preamble_call_1_1_w0` (also returns A = the argument's type) and `preamble_call_2_2_w0_w1` cover the common shapes.

`W3` points into RS, which never moves: it stays valid across allocations and collections, and the arguments are rooted where they lie until `postamble`. A body that reuses `W3` or `B7` reads what it needs first.

**A small builtin builds no frame.** `_call_dispatch` is itself frameless and runs in expression context, where `W0..W3` / `B0..B7` are scratch — so a builtin that is a few instructions long (`LEN`, `ORD`, `CHR`, `TYPE`, `ID`, `BOOL`, `ABS`, `CMP`, `INT`, `FLOAT`, `STR`, `REPR`, `PEEK`, `POKE`, `KEY`, `GETC`, `GLOBALS`, `LOCALS`, `MEM`, `list.APPEND`, `list.POP`) opens with `args0` / `args1` / `args2` — `ERR_ARITY` unless `ARGC` matches, the arguments off RS into `W0` (and `W1`) — computes, leaves `RV` and returns with `rts`; most end in the allocation of their result (`alloc_int_a`, `alloc_int_ax`, `alloc_int_sa`, `alloc_int_b0`, `str_alloc_1_b0`). An argument taken off RS is no longer a root, so it is read before anything allocates; a builtin that needs it longer checks the arity with `argc_is` and leaves it on RS — for a routine that consumes it (`list_append`, `val_cmp`, `float_to_int`) or as the root while `val_str` allocates. A frame costs about 760 cycles: a third of what `LEN(S)` used to take.

### The renderer and the output sink (`print.asm`)

One routine writes the text of any value: `render` (W0 = the value) walks it and hands every byte to `out_char`, which jumps through a patched vector to the current sink.

| Sink | Used by | What it does |
|---|---|---|
| `screen_put_char` | `print_value` (PRINT) | Straight to the console: nothing is allocated, however large the container |
| `_out_count` | `STR`, `REPR`, `HEX`, the string builders — first run | Counts the bytes in `ALLOC_SIZE`, keeps the first `OUT_SMALL` (32) in `OUT_BUF` (`$02A8`) |
| `_out_store` | — second run | Writes into the string `out_str` allocated at the exact size |

`out_begin` … `out_str` bracket a *producer*: a text of up to 32 bytes — a number, a small list — is copied out of `OUT_BUF` after one run; for a longer one `out_str` returns C = 1 and the producer runs once more, into the string. So a string is built with one allocation and no intermediate strings (it was one `array_merge` per piece: `STR` of a list of 250 numbers took 19 M cycles and 11 collections, now 0.65 M and one allocation). Nothing between `out_begin` and the end may allocate, yield or print: the vector is global and the second run writes through a raw pointer. `render` allocates nothing — an INT's digits wait on the HW stack (`div10_b0` divides a byte at a time and skips leading zero bytes), a FLOAT's text is FOUT's at `$0100`, with `.0` added when it has neither a `.` nor an exponent (`3.0`, never `3`) — and fetches every item through its container's handle, so the collection `out_str` may run between the two runs does not disturb it.

A container saves the enclosing one's place (4 bytes + the return address) on the HW stack. One that is met again inside itself (`FLAG_RENDERING`), or nested deeper than the stack has room for (`HW_STACK_MIN + 16`: about 25 levels), is written `[...]` / `(...)` — never an error. A dict is written in square brackets like a list, `['A':1]`; what tells an empty one from an empty list is its colon, `[:]`, as the comma tells `(1,)` from `1` (`_r_close`).

`val_str` / `val_repr` (the value on RS top, where it stays as the root) are `STR` and `REPR`; `+` with a string calls `val_str` directly. `str_build` (`str.asm`) packages the bracket for a builtin: the code after `jsr str_build`, up to its `rts`, is the producer, and the builtin leaves through `postamble` with the string — `UPPER`, `LOWER`, `REPLACE`, `JOIN`, `HEX`. A producer loads its pointers itself on every run, from the arguments on RS (`rs_peek_at`; `W3` is its own).

### Leaf helpers

A routine may skip the frame when it does not allocate, calls no V4' routine, and states its inputs, outputs and clobbers in its header. Leaves run inside a V4' body, which already owns the W/B file as scratch.

### Shared building blocks

The routines below exist so that a sequence is written once. Reach for them before writing the instructions inline — each replaced 5–20 copies of the same bytes.

| Routine (file) | What it does |
|---|---|
| `deref_W0_to_W2`, `deref_W1_to_W3`, `deref_RV_to_W2` (handle) | Handle → payload pointer, A:X = length |
| `block_w0_to_w2` (handle) | W2 = W0's data block; A = low byte of `O_LEN`, Y = 0 |
| `deref_W0_len_b0` (handle) | `deref_W0_to_W2`, length also in B0:B1 |
| `hptr_size_w0_to_w2w3` (handle) | W2 = `H_PTR`, W3 = `H_SIZE` in one 4-byte copy |
| `rv_to_w0`, `rs_peek_w0_type` (handle) | W0 = RV; W0 = RS top with A = its type tag |
| `rs_dup`, `rs_over` (stacks) | Push a copy of RS top / RS[1] |
| `rs0_deref_w2`, `rs1_deref_w2` (stacks) | W0 = RS top / RS[1], then deref to W2 |
| `rs_peek2_w0_w1` (stacks) | The two operands of a binary routine: W0 = RS[1], W1 = RS top |
| `rs_push_const_ax` (stacks) | Push an immediate word on RS |
| `preamble_call_0_0`, `preamble_call_1_1_w0` (preamble) | Builtin openers |
| `args0`, `args1`, `args2`, `argc_is`, `rv_w0` (builtins) | Openers of a frameless builtin: arity check, arguments off RS; RV = W0 |
| `alloc_int_a`, `alloc_int_ax`, `alloc_int_sa` (alloc) | An INT from A (0..255), A:X (0..65535), a signed byte in A — a value word in `RV`; only A:X of `$4000` or more takes a handle |
| `w0_type`, `w1_type`, `rv_type`, `rs_peek_w0_type` (handle) | A = the type of a value word (`TYPE_INT` for an odd one), Z by a compare of the caller's; C and X kept |
| `arg_int_x` (int_util) | The value word at zero-page X → its low 16 bits in place, A = the low byte, X += 2; INT or `ERR_TYPE` (`SYS_ARG_INT`: a payload's integer arguments) |
| `out_char`, `out_begin`, `out_str`, `out_screen`, `out_bytes`, `out_mem` (print) | The output sink: one byte; collect a string / finish it; to the screen; the bytes of a string / of a memory range |
| `out_hex_a`, `out_dec_ax`, `out_dec_b0` (print) | A byte as two hex digits; A:X / B0..B3 in decimal — through the sink, no object, nothing allocated (the error report, the banner, `HEX`) |
| `kmsg` (shell) | One of the kernel's own texts (`MSG_*`) to the screen: the banner, `?ERR `, ` IN `, `?SH` |
| `task_ground` (shell), `_tb_stacks` (task) | The running task back to where its shell starts; both stacks of task X empty |
| `heap_free_ax` (builtins) | A:X = the free bytes between data and handles, no collection |
| `render`, `val_str`, `val_repr`, `print_value` (print) | The text of a value through `out_char`; as a string (RS top); on the screen |
| `str_build` (str) | The rest of a builtin as the producer of a string |
| `str_pair`, `str_scan`, `str_at` (str) | Haystack + needle loaded; the next match; a match at this place |
| `str_part`, `seq_part` (array) | A new string / a new sequence of a given type from a part of one: offset + count |
| `seq_new` (array) | A new STR / LIST / TUPLE of `ALLOC_SIZE` payload bytes, `GC_DEST` at its payload: what a routine that fills by copying starts with |
| `list_new`, `array_new_cap` (array) | An empty list / an empty container of a type, with room; no frame, no W/B register |
| `_is_seq_type` (array) | Z = 1 for a STR / LIST / TUPLE type tag |
| `div10_b0` (int_util) | B0..B3 /= 10, A = the remainder; byte-wise, leading zero bytes are free |
| `dict_put_rs` (dict) | The value on RS top into the entry `dict_find` found: what a store into a bound name or an existing key comes to (`assign`, `nud_name`, `dict_set_x`) |
| `dict_set_x`, `dict_ins_x`, `scope_set_x` (dict, scope) | A dict store with no frame (keeps `B7`, `W0` = the value); the insert alone at the place the caller's own search left in `RV`; a name bound in the current scope the same way |
| `name_find` (assign) | The entry of a name (a `TYPE_NAME` handle) in the current scope, as `dict_find` returns it |
| `eval`, `eval_rv`, `eval_top` (assign) | Force a possibly lazy handle: RS top taken off / `RV` / RS top in place (a LED's left operand). A value costs the type test; nothing builds a frame |
| `assign` (assign) | Store through any target: RS `[target, value]`, `W0` = the value afterwards, `B7` kept, no frame |
| `_arg_cell` (builtins) | Arguments 0 and 1 as a screen cell, clipped |
| `scr_row_offset_to_w2`, `scr_row_offset_to_w2_a`, `scr_blank_row_a` (screen) | W2 = the cells of the cursor's row / of row A on the running task's console (Y is kept); that row filled with spaces |
| `_disk_name`, `_disk_cmd`, `_disk_end` (builtins) | A checked file name; a DOS command with its status; close + status |
| `kbd_getin` (keyboard) | One non-blocking KERNAL `GETIN` with the bank flip; leaf |
| `int_enter2` (int_util) | Entry of a frameless binary integer operation: both operands off RS into B0..B3 / B4..B7 |
| `alloc_int_b0`, `alloc_int_x` (alloc), `int_post_b0` (int_util) | Box B0..B3 (or the four ZP bytes at X) as an INT; the same, then the V4' return |
| `mul32` (int_mul), `divmod32` (int_divmod) | 32-bit multiply / floored divide + remainder on raw values in B0..B7: no RS, no allocation |
| `num_pair` (parser) | The two operands of an arithmetic operator: Z = 1 when one is a FLOAT |
| `_num_w0_to_fac1`, `_num_w0_to_fac2` (float) | Any number (INT / BOOL / FLOAT) in W0 into FAC1 / FAC2, no allocation, no ROM |
| `int_load_a`, `int_load_b` (int_util) | W0 → B0..B3, W1 → B4..B7, either form of an INT, type-checked |
| `shl_b0`, `neg_b0`, `int_abs_b0` (int_util) | 32-bit shift, negate, absolute value of B0..B3 |
| `array_index` (array) | Checked subscript |
| `array_at_w`, `array_set_leaf_w` (array) | Read / store the element at a 16-bit index of the container in W0 |
| `array_slot_w`, `slot_w2` (array) | Where a slot is: from the handle (W3 = block + 2·index, the slot at offset `O_HEADER`) / from a payload pointer in W2 (W3 = the slot) |
| `array_slice` (array) | Slices for lists, tuples and strings |
| `mem_zero_w2`, `mem_copy_down`, `mem_copy_up` (mem) | Page-wise fill / forward copy / backward copy (a destination above its source) |
| `alloc_str` (alloc), `_fp_alloc` (float), `str_alloc_1_b0` (str) | Allocation with the type preset |
| `str_char` (str) | One byte of a string (W2 = its bytes, A:X = the offset) as a fresh 1-char string: `S[i]`, `FOR C IN S` |
| `tuple_from_rs`, `seq_from_rs` (tuple) | The top N words of RS as a tuple / as an object of type X (`TYPE_REF`, `TYPE_SUB`); no frame |
| `expr_value`, `expr_value_0`, `expr_value_comma` (parser) | Parse one expression and force it to a value; W/B are clobbered |
| `expr_sub`, `expr_sub_value`, `expr_sub_value_comma` (parser) | The same for a caller that keeps a counter or a flag in B7 |
| `_want_lazy` (parser) | After a name, `o.a` or `c[i]`: must it stay a lazy target, or is it only read? |
| `_name_span`, `_span_str` (parser) | The current name token as bytes + length; a span of the source as a `TYPE_STR` |
| `sub_read` (assign) | `container[key]` without a lazy object: W0, W1 → RV (a dict's own entries; no prototype chain) |
| `sub_write` (assign) | `container[key] = value` from RS `[container, key, value]`; `W0` = the value afterwards |
| `dict_attr`, `dict_proto` (dict) | A name / a key along the `"^"` prototype chain, no frame |
| `rv_none`, `rv_true`, `rv_false`, `rv_bool_a`, `_rv_set_ax` (parser) | Set `RV` to a static / to A:X and return |
| `fs_carve` (preamble) | `FSP` -= A, `ERR_STACK` below `fs_floor` and nothing written: every block FS gives out — a frame, a lexer snapshot, the HW-stack spill |
| `_lbp_cur` (parser) | Binding power of the current token |
| `need_str_w0`, `need_str_w1`, `need_str_a` (builtins) | `ERR_TYPE` unless a string (a handle; a type tag in A) |
| `name_scan1`, `name_scan2` (builtins) | Find a name in one bucket of a static name table (payload of 1 / 2 bytes): the keywords, the builtins, the methods. No frame, no W/B register |
| `builtin_lookup`, `method_lookup` (builtins) | A name's bytes + length → the impl address in W3: first-letter index + `name_scan2`; one bucket of whole names for a method table |
| `str_cmp` (val) | Order two byte strings given as pointer + length; no frame |
| `dict_find`, `dict_search`, `dict_chain`, `dict_val` (dict) | Frameless dict search by key bytes or key handle; the `"^"` chain walk (scopes and prototypes); the value of the entry found |
| `_ains_core`, `_ains_n` (array) | `array_insert` without its frame, in the caller's register file; `_ains_n` opens A bytes — 4 for a dict's entry (`dict_ins_x`) |
| `scope_find` (scope) | A name's value from its bytes: scope chain, then `SYS` |
| `_ts_ctx_swap` (task) | The per-task context, defined once — a loop per segment — and swapped with the rest image |
| `_tb_stacks` (task) | A task's two stacks empty: `FSP` = `FP` = the end of its FS, `RSP` = the end of its RS (the boot, `task_ground`) |
| `rs_check`, `fs_check` (preamble) | The stack guards: `ERR_STACK` when `RSP` / `FSP` is under the running task's floor |
| `render_unflag_all` (admiral) | Clear the cycle-guard flag on every handle after a panic |

## Allocator (`alloc.asm`)

Data is bump-allocated upward from `HEAP_BASE`; handles are carved downward from the ceiling or reused from a free list. Every handle is on exactly one list through `H_NEXT`:

- **Reserved** (`RESERVED_HEAD` … `RESERVED_TAIL`) — live handles, appended at the tail. Since `NEXT_DATA` only grows, the list is in `H_PTR`-ascending order — the property compaction relies on. Every link is written through "the handle before"; `RES_ANCHOR` (`RESERVED_HEAD − H_NEXT`, a zero-page address read as a handle) is the one before the first and the tail of an empty list, so the append, the relink and the sweep have no empty-list or head case.
- **Free** (`FREE_HEAD`) — LIFO.

| Routine | Does |
|---|---|
| `alloc` | `ALLOC_SIZE` + `ALLOC_TYPE` (zero page, set immediately before the call) → `RV`. Takes a free handle or carves one, bumps `NEXT_DATA`, appends to the reserved list. No frame: A, X, Y, `RV` and the allocator's own zero page only, so W0..W3 / B0..B7 of the caller survive as they did when it had one |
| `alloc_str` | `alloc` with `TYPE_STR` |
| `alloc_inline_int`, `alloc_int_b0`, `alloc_int_x` | W2:W3 / B0..B3 / the four zero-page bytes at X → an INT in `RV`: the value word `2n + 1` when the value is -16384..16383 (no handle, no tick towards a collection), else a `TYPE_INT` handle. No data, no frame |
| `alloc_int_box`, `alloc_int_zbox` | Always a handle: the four bytes at X / the value 0. For an INT that must be an object — `LOAD`'s placeholder, which a later record retypes in place |
| `heap_realloc` | Resize the object on RS top to `ALLOC_SIZE` bytes. Larger: in place when it is the topmost block, otherwise a new block at `NEXT_DATA`, copy and `_relink_to_tail`; returns A = 0 instead of panicking when there is no room. Smaller: `H_SIZE` is lowered, which cannot fail — the tail of the topmost block is free at once (`NEXT_DATA` comes down, and the block is still the topmost when it grows again), the tail of a buried one at the next compaction. List growth and the editor's buffer use it (the editor returns its buffer cut to the text), and `LOAD` turns a placeholder into an object with it: an inline INT 0 reads as an empty block, so it gets a fresh one |
| `_relink_to_tail` | Move a handle whose `H_PTR` just became the highest to the tail of the reserved list, keeping the list sorted. A walk from `RES_ANCHOR` finds the handle before it; the append is `_handle_take`'s |

**Room check.** `need = ALLOC_SIZE + O_HEADER (+ SIZEOF_HANDLE when the free list is empty)` must fit in `NEXT_HANDLE − NEXT_DATA`. On failure the allocator runs `gc_collect` once and checks again; a second failure is `ERR_OOM`. Callers never test the result.

**Throttle.** The handle table never shrinks — a handle's address is the object's identity — so dead handles must come back to the free list before the table grows over the data heap's room for good. A mark + sweep (no compaction) is *due* 256 allocations after the last one and runs at the first allocation that then finds the free list empty (`_alloc_tick`; `GC_COUNTER` is held at 1 meanwhile). The period is therefore max(256, handles in the table − live handles): a table that has been bigger than the live set pays for itself in collections not run, and the table grows exactly as it would with a collection every 256th allocation, because a handle is carved only with the free list empty and fewer than 256 allocations since the last collection. Only this path and the out-of-memory retry build a frame (the collector uses the W/B file); the other allocations cost about 230–300 cycles each.

**The no-GC window.** `alloc` returns its handle in `RV` only. Root it with `rs_push(RV)` before the next call that can allocate — until then nothing references it.

**No cached pointers.** Compaction moves data. A payload pointer (`W2`, `W3`, the builtin's `W3` argument pointer) is valid only until the next call that can allocate; derive it again from the handle afterwards.

## Garbage collector (`gc.asm`)

`gc_collect` = mark, sweep, compact.

1. **Mark** — a depth-first walk from every root that sets `FLAG_MARKED`, with pointer reversal (Deutsch–Schorr–Waite): no stack, no worklist, no byte added to any object.
   - *Roots* (`task_gc_mark_all`): the RS of both tasks (the live `RSP` for the running one, the `RSP` in the rest image for the other), then the four `KROOTS` slots. Scopes, the lexer's source string and a shell's body are roots because they sit on that task's RS.
   - *Walk* (`gc_mark_w3`, one call per root): the slots of the current container are read from the last one down. An odd word is a small INT — no handle, nothing to mark — and is stepped over like an empty slot (`_gm_visit` for a root, `_gm_slot` for a slot). A leaf child is just marked; an unmarked container child (`TUPLE`, `LIST`, `DICT`, `REF`, `SUB`) is marked and becomes the current one. The way back is kept in the container that is left: the slot gets the handle of that container's own parent, `O_LEN` gets the byte offset of the slot, and the length waits in the block's last two bytes when the block has slack (`H_SIZE > 2 + 2·O_LEN`; bit 0 of the saved offset says so) — a full block's length is simply `(H_SIZE − 2) / 2`. A level needs three words and a container has two to lend (the slot, whose content is in a register, and `O_LEN`); the third comes from the capacity `H_SIZE` records. When the slots run out the parent's `O_LEN` and slot are put back and its scan goes on.
   - Every live container is entered once and every slot read once: a run costs O(live slots), whatever the depth or the allocation order, and garbage is never looked at (18 000 cycles in the profile programs; the list-scanning marker it replaced took 78 000 there and 4.3 M for 150 nested lists). The price is ~600 cycles per container entered, so a wide structure full of small containers is no faster than before.
   - While a walk runs, the containers between the root and the current one have a wrong `O_LEN` and one wrong slot. Nothing else may read a container during `gc_mark` — no interrupt handler does — and an unused capacity slot may be left holding a stale length. The collector clobbers W0..W3 and B0..B7; every caller is framed or reloads.
2. **Sweep** — one walk of the reserved list: survivors lose their mark and stay, the rest go to the free list. A survivor that follows a survivor is linked to it already; a link is written only after garbage (about 60 cycles a surviving handle).
3. **Compact** — one walk in list order, sliding each block down to `GC_DEST` and updating `H_PTR`; `NEXT_DATA` ends at the packed top. Inline ints are skipped — they have nothing to move. No sorting: the list is already in address order.

Statics (`statics.asm`) are handles inside the kernel image; they are on neither list, so sweep and compact never see them.

**The lexer's pointers** (`LEX_PTR`, `LEX_END`, `LEX_TOKEN_START/END`) are absolute addresses into the source string. `gc_collect` converts them to offsets before compaction and back afterwards (`_lex_to_offsets` / `_lex_from_offsets`); the task switch does the same for a task that is switched out, and `lexer_save` stores offsets. Nothing else in the kernel keeps a raw heap pointer across an allocation.

## Panics (`admiral.asm`)

A failing routine jumps to a `panic_<name>` entry — a `$2C`-skip chain that loads the code and falls into `error_handler`. The handler:

1. restarts the hardware stack at `$FF` — and touches neither FS nor RS: after `ERR_STACK` they may be anywhere;
2. closes what the aborted operation left open: the disk channels (which clears the pause inhibit), the renderer's cycle flags, a string collector's hold on the output sink;
3. prints `?ERR XX` (`kmsg` + `out_hex_a`), and ` IN n` after it when the error is not on the first line of the source the lexer was reading — the line within the function's body, the `EXEC` string or the program (`_err_line`: it checks that the lexer's cells still describe a live string, counts the line ends up to the current token and prints the number with `out_dec_ax`, without allocating, since this runs after `ERR_OOM` too);
4. jumps to `shell_run`, whose first act is `task_ground`: both stacks of the running task empty (`_tb_stacks`, the routine the boot uses) but for RS = `[root scope]`, the root scope current, `FLOW` and `METHOD_RECEIVER` cleared. The same entry serves a shell whose body simply ended, so there is one place that defines the state a shell starts from.

The other task is not involved: its stacks, its console and its shell stay as they are.

| Code | Name | Raised by |
|---|---|---|
| `$01` | `ERR_OOM` | Allocation after a GC retry; a string result longer than 64 KB |
| `$02` | `ERR_DIV_ZERO` | `divmod32` (`/`, `//`, `%`), `0 ** -n`; float division by zero |
| `$03` | `ERR_OVERFLOW` | Any other BASIC ROM float error (`EXP(1000)`, `LOG(-1)`, `SQRT(-1)`); `CHR` outside 0..255; a negative shift count. Integer arithmetic otherwise never raises it |
| `$04` | `ERR_LEX` | The lexer: an illegal character, an unterminated string, a malformed number, indentation too deep |
| `$05` | `ERR_TYPE` | Wrong operand or argument type, unknown method, text that is not a number in `INT` / `FLOAT` |
| `$06` | `ERR_ARITY` | Wrong number of arguments |
| `$07` | `ERR_DISK` | The drive's status is an error, no drive answers, a file is missing, a stream on `LOAD` or the directory is cut short or malformed. `DOS()` returns the drive's own code |
| `$08` | `ERR_BREAK` | RUN/STOP, taken at `task_brk_check` |
| `$09` | `ERR_BRK` | The CPU executed a BRK — it ran into data: machine code (a plugin, a `CODE()` blob) gone astray, a lost return address. `irq_handler` sees the B flag in the pushed status (KERNAL banked out), the KERNAL's own entry leaves through `$0316` (banked in); both reach `irq_brk`, which restores the bank and panics instead of returning into the garbage |
| `$0A` | `ERR_STACK` | Frame stack under `fs_floor`, root stack under `rs_floor`; expression nesting past the hardware stack |
| `$0B` | `ERR_NAME` | Unbound name |
| `$0C` | `ERR_INDEX` | Subscript out of range, `POP` from an empty list, `DEL` of a missing key |
| `$0D` | `ERR_SYNTAX` | The parser: an unexpected or missing token, anything but a line end or `;` after a statement, `BREAK` / `CONTINUE` outside a loop, a positional argument to a user function |

## Interpreter

### Lexer (`lexer.asm`)

A pull tokenizer over a `TYPE_STR`. One current token lives in zero page as a kind plus a start/end span into the source; the parser asks for the next with `lexer_next` / `lexer_advance` and materializes a name or string only when needed (`lexer_get_token_as_string`).

**No frames.** The lexer is called once per token, so none of its routines builds a V4' frame and none touches `W0..W3` / `B0..B7`: they work in A, X, Y and the lexer's own cells, with `LEX_TOKEN_END` as scratch while a token is being scanned (the keyword lookup adds `NAME_TAB`, `name_scan`'s cursor). A token costs about 250 cycles; a frame alone would cost 760. `lexer_get_token_as_string` makes its one allocation first and then only copies, so it needs no frame and no rooting either.

- **Reading.** `_lex_cur` returns the byte at `LEX_PTR`, or 0 at `LEX_END`; `_lex_next_char` steps first. Every scanner is written against those two, so "end of source" is just a char that matches nothing — and a NUL byte in the text ends the source the same way.
- **Dispatch.** One 128-byte table, `lex_class`, holds per character two flag bits (identifier char, hex digit) and a 6-bit code. A code below `LEX_NH` indexes eight handlers (end, newline, comment, string, letter, digit, `.`, illegal). Any other code *is* a token kind: punctuation is emitted straight from the table, and one routine, `_lh_op`, derives every operator form from the kind of the bare operator — `op=` is the kind plus a constant, `<=` `>=` the kind plus one, `<>` (not equal) is the one pair of two different chars, and `**` `//` `<<` `>>` come from a four-entry table. The operators are the chars a C64 keyboard has: bitwise OR is `!` (so `!=` is the OR-assignment, not a comparison), and `^` is XOR as an infix and NOT as a prefix — the parser tells the two apart by position (`nud_caret` / `led_caret`), as it does for `-`. `|` and `~` are no tokens. `.errorif`s pin the token numbering this relies on.
- **One letter case.** The letters the lexer knows are `$41-$5A`, what an unshifted C64 keyboard types and what the pack tools store on the disk: in keywords and names, the `0X` / `0B` prefixes, the hex digits `A-F`, the `E` of an exponent and the escape letters. Nothing folds a case — `lex_class` has no entry above `_` (`$5F`), so `$60-$7F` outside a string or a comment is `ERR_LEX`, as a byte above `$7F` is. Inside a string or a comment any byte is data.
- **Escapes.** `\N` `\R` `\T` `\\` `\"` `\'` `\0` `\XNN` (`_lex_esc_find`: one table, no fold).
- **Keywords.** A generated table bucketed by first letter (`kw_idx` / `kw_tab`, see "Static name tables" below). A one-char name, and a name whose first letter starts no keyword, are settled by the index alone; any other identifier is compared against that letter's records — one to four, most of them rejected by their length byte — by `name_scan1`. The check costs about 150 cycles per identifier of two letters or more (it was about 360 when the table was grouped by length and a record was skipped char by char).
- **Lines.** A line end (LF or CR) is `TK_NEWLINE`; `_lex_next_line` then runs on to the first line with content, blank and comment-only lines being transparent, and `_lex_set_indent_target` turns that line's column into a depth through `indent_stack`. `lexer_next` emits one `TK_INDENT` / `TK_DEDENT` per call until the current depth meets it. The end of the source counts as a line at column 0. **Inside brackets a line end is white space**: while `lex_pdepth` (the `(` and `[` open at the current token) is non-zero, `_lh_newline` consumes the line end, the blank and comment lines after it and the next line's indentation, and goes on to the next token — no `TK_NEWLINE`, no change of depth. The parser therefore knows nothing about layout inside a literal or a call, and every bracket of the language is one the lexer counts — the reason a dict literal is written in `[ ]`.
- **Skipping.** `lexer_skip_block` skips an indented block as text: a block is its *logical* lines for as long as they start at its depth or deeper, and those are measured rather than tokenized. A logical line ends at the first line end outside brackets — `_lex_skip_text` counts `(` `[` `)` `]` and steps over strings (with their `\` escapes) and comments, so a statement that runs over several lines is skipped whole, however its continuation lines are indented: the same rule `_lh_newline` applies when the block runs. It costs 3–15 % more than the plain line scan it replaced (50–59 cycles a char; a token costs ~250). What is skipped is not checked for lexical errors, with one exception: a source that ends with a bracket open is `ERR_LEX`, since an unclosed `[` in an arm that is not taken would otherwise swallow the rest of the program without a word.
- **Snapshots.** `lexer_save` pushes the whole state as one 31-byte block on FS: 13 bytes of zero page with the four pointers turned into offsets, 18 bytes of indent and nesting state. `lexer_reload` returns to the snapshot and keeps it — a loop returns to its head this way for every iteration — `lexer_restore` returns and pops, `lexer_drop` pops unused. Loops and function calls nest by stacking snapshots.

### Parser (`parser.asm`)

A Pratt parser with no tree: `nud_*` (prefix) and `led_*` (infix) handlers take operands from RS and return a value in `RV`. Dispatch is by tables indexed by token kind, each only as long as the token numbering needs (`defs.asm` orders the keywords for it): the prefix handlers (`nud_lo/hi`, up to `TK_NONE_KW`), the infix handlers (`led_lo/hi`, `TK_LPAREN`..`TK_NOT`), the binding powers (`lbp_table`, every token) and the statement handlers (`std_lo/hi`, from `TK_IF`). A token with no handler is `ERR_SYNTAX`.

**Expression context — no frames.** The handlers and the parser loop itself build no V4' frame; only the call of a user function or a plugin does (`_llp_framed`). The contract: a handler is entered with `B7` = the rbp of the expression it is in; `W0..W3` and `B0..B7` are scratch but survive no nested expression; a NUD leaves RS as it found it, a LED consumes the left operand from RS top; the result is in `RV`. The rbp waits on the HW stack (`expr_a` puts it back in `B7` before every handler), so a handler may end in any routine that clobbers the whole register file — the integer operations do. A handler that needs something across a nested expression keeps it on RS, on the HW stack, or in `B7` through `expr_sub`.

- **`expr_a`** (A = rbp) is the parser: the NUD of the current token, then LEDs while the next token binds tighter. `expr_value` and its fixed-power entries are `expr_a` with `LBP_FORCE` set, which makes `expr_a` force a lazy result (`eval_rv`) before it returns. `expr_sub*` is the same for a caller that keeps `B7` — an item counter (`led_comma`, the list / tuple / argument loops through `_item_push`) or a flag.
- **The HW stack.** Expression nesting is HW-stack nesting now — about 5 bytes per parenthesis level, 7 per operator level, more per call. Two limits keep it safe (`defs.asm`): `expr_a` panics with `ERR_STACK` when S is below `HW_STACK_MIN` ($40; the rest belongs to the deepest leaf chain, the KERNAL and an IRQ), and a call of a user function moves the whole stack to FS when S is below `HW_SPILL` ($C0) and starts the body on an empty one (`_llp_str_call`; `[bytes, n]` on FS, checked with `fs_check`, put back after the body). So recursion depth is bounded by FS alone, as it was with frames — and deeper than before, since a level costs less FS.
- **Binding powers are even.** Bit 0 of the rbp (`LBP_FORCE`) says the caller wants a value; `expr_value` and `infix_eval` set it. An odd rbp binds exactly like the even one below it, so the loop is unchanged — the bit is read by `_want_lazy` and at the end of `expr_a`.
- **`nud_name`** usually allocates nothing. It advances the lexer first, because what the name is depends on the next token, and `_want_lazy` decides. A name that is only read — the usual case — is looked up straight from the bytes of the source text (`scope_find`). `NAME = expr` and `NAME op= expr` are done right there as well, with no name object: the name's place waits on the HW stack as its distance from `LEX_END` (which neither a compaction nor a call in the RHS changes), the value is written into the pair of the current scope's dict (`dict_find`), and only a name that is not bound there yet gets its object and goes through `dict_set`. An item of a comma tuple, and a name that ends an expression whose caller did not set `LBP_FORCE` (an item of `(A, B)`), become a lazy `TYPE_NAME`, since either may turn out to be a target. Before `(` a builtin becomes the static marker `BUILTIN_FN` carrying the impl address for `led_lparen`, which dispatches it without a frame (`_call_dispatch`).
- **`led_dot`, `led_lbrack`** ask `_want_lazy` too: `O.A` and `C[I]` that are only read give the value at once (`dict_attr` with the name's source bytes; `sub_read`) — no name string, no `TYPE_REF` / `TYPE_SUB`, no frame. Only a possible target is built as a lazy object.
- **`skip_expr_a`** (A = rbp, frameless, `B5`/`B6` only) walks tokens without evaluating, for short-circuit `AND`/`OR` and the conditions of arms that can no longer run. A bracketed part — a call, a subscript, a literal — is skipped to its closer by the lexer's own count: the first token at which `lex_pdepth` is back to what it was before the opener. **`skip_suite`** skips a suite: a block through the lexer's `lexer_skip_block`, an inline body token by token. Untaken `IF`/`ELIF`/`ELSE` arms and loop exits use it.
- **Statements** — `parser_stmt` dispatches `IF`, `WHILE`, `FOR`, `BREAK`, `CONTINUE`, `PASS`, `RETURN`, `DEL`, `PRINT`, `CLS`, `IMPORT` (one compare: the statement keywords are the last tokens), else an expression statement. It is also the preemption point: it checks `TASK_SWITCH_PENDING` and the break request first. Every statement runs with no frame ("statement context": the callers of `parser_stmt` keep nothing in the register file across it) — `parser_suite` and the loops included; a loop keeps its state on RS (`FOR ... IN`: target and container) and the HW stack (the index). `FOR ... IN` binds its target through `assign_x`: from the second iteration on the name is bound, and its value goes straight into the pair `dict_find` returns — no `dict_set`, no frame. The counting loop `FOR target = A TO B [STEP S]` keeps `[target, end, step]` on RS and nothing else: the target is the counter. After the body its value is read back, `STEP` added (`int_add`, so INTs only, wrapping at 32 bits) and the sum stored, then compared with `END` (`val_cmp`; the step's sign says which side is past it — `END` itself is in). For a name bound in the current scope that is one `name_find`: the value comes out of the entry and the sum goes back into it (the scope's block is looked up again after the sum, which allocates; the entry's index does not change). Any other single target is read by `eval` and written by `assign_x`. There is no list and no `RANGE`: an iteration allocates the counter's INT and nothing else. Only `IMPORT`'s loader (`import_rs`) is framed.
- **Where a statement ends.** A simple statement must be followed by a line end, the end of the source, `;` or — after an inline `IF` body — `ELIF` / `ELSE`; anything else is `ERR_SYNTAX` (`stmt_end`). `A = 1 B = 2` used to run as two statements. `;` separates statements on a line, in a block and in an inline suite (`IF X: A = 1; B = 2` — the whole rest of the line is the body). `run_stmts` is the one statement loop: `parser_exec` and a function call both use it.
- **Assignment** is an expression of the lowest precedence whose value is used only by another assignment: the right-hand side is parsed at `LBP_RHS`, and an assignment parsed at that power returns the stored value (`A = B = 1`, `X = L[0] = 5`); anywhere else it returns `NONE`, so a statement has no value for the shell to print. A condition and `RETURN`'s value are parsed at `LBP_ASSIGN`, which makes `IF A = 1:` and `RETURN A = 5` syntax errors.
- **`DEL target`** parses its target like the left side of an assignment and removes exactly that: a name from the current scope (`ERR_NAME`), `O.A` / `D[K]` from the dict (`ERR_INDEX`), `L[I]` from the list — also through a path (`DEL O.L[-1]`).
- **Loops** take one lexer snapshot at the loop head and return to it (`lexer_reload`) for each iteration.
- **Control flow** is one byte, `FLOW` (`$03DB`): `BREAK`, `CONTINUE` and `RETURN` set it, every suite stops as soon as it is non-zero, and the loop (`_loop_flow`) or the call (`run_stmts`) it belongs to clears it. `RETURN`'s value stays in `RV`. Nothing is allocated, and a statement's result is never tested for being a control marker. `BREAK` / `CONTINUE` that reach the end of a function body or of the program are `ERR_SYNTAX`; a top-level `RETURN` ends the program. The byte is 0 whenever a task can be switched out — at a statement boundary and inside an expression — so one cell serves every task; `task_init` and `error_handler` clear it.
- **List and dict literals** share `[` (`nud_lbrack`): `[]` and `[a, b]` are lists, `[:]` and `[k: v, ...]` dicts. The first item is parsed before anything is allocated; a `:` after it makes it the first key. Each container then has its own loop (`list_append` / `dict_set` per item, the container rooted on RS), so `[1, 2: 3]` and `[1: 2, 3]` are `ERR_SYNTAX` at the token that does not fit. `<`, `>`, `<<`, `>>` are operators and nothing else — `_lbp_cur` is a table read. (Until 2026-12 a dict was written `<k: v>`: the parser had to tell a closing `>` from a comparison by nesting depth, split `>>` in two, and tell the lexer that a line end inside one was white space. All of that is gone.)
- **Slices** are `led_lbrack`'s: `c[a:b]` pushes `[container, start, stop]` for `array_slice`. An end that is left out is a constant — the word of 0 (`SMALL_INT_0`) for the start, `INT_MAX` for the stop, which `array_slice` clips to the length like any bound past the end — so `c[a:]`, `c[:b]` and `c[:]` allocate the slice and nothing else. In NUD position `[:]` is the empty dict; the two never meet.
- `X NOT IN C` is an operator of its own (`led_not`, the comparison level); `NOT X IN C` still works.
- Nothing of the comparison level chains: after its right operand a comparison (`<` `<=` `>` `>=` `==` `<>`), `IN` / `NOT IN` and `IS` / `IS NOT` check the next token (`_cmp_end`), and another operator of the level is `ERR_SYNTAX` — `A < B < C` would otherwise compare the truth value of `A < B` with `C`, and `X IN L == TRUE` would be no clearer.
- After a `.` any keyword is an attribute name (`O.IN`, `O.PRINT`).
- `TRY`, `EXCEPT`, `FINALLY` and `RAISE` are lexed as keywords but have no statement behind them (reserved: `ERR_SYNTAX`).

Entry point: `parser_exec` (run a body in the current scope; used by the shell runner, `EXEC` and task start). The tests' `parser_eval` — the same in a fresh root scope — is a stub the harness writes into free RAM (`conftest._install_parser_eval`); the kernel has no such routine.

### Lazy values (`assign.asm`)

`A.B`, `A[I]` and a name produce a lazy handle — `TYPE_REF`, `TYPE_SUB`, `TYPE_NAME` — only where they may be a target that something else stores through (`_want_lazy`: before `op=`, as an item of a comma tuple, at the end of an unforced expression: `DEL`, a `FOR` target); anything that is only read is evaluated on the spot (see `nud_name`, `led_dot`, `led_lbrack`). `eval` forces a lazy one to a value — a `TYPE_REF` along the prototype chain like `O.A` itself (`led_dot` builds one for a dict only), a `TYPE_SUB` through `sub_read`; `assign` stores through one. That is what lets the same parse serve augmented assignment, tuple unpacking (`A, B = B, A`), `FOR` targets and `DEL`.

A plain `=` needs no lazy object at all: `NAME = expr` is done by `nud_name`, `obj.NAME = expr` by `led_dot` (`_attr_assign`: both write into the entry `dict_find` found, or insert a new key where it missed — `dict_ins_x`) and `c[i] = expr` by `led_lbrack` through `sub_write` (`assign.asm`; `dict_set_x` or `array_index` + a store). None of the three builds a frame.

A tuple built from an expression list may hold lazy items (`A, B = ...`), so `led_comma` / `nud_lparen` mark it `FLAG_LAZY` (`H_FLAGS`); `eval` walks only a marked tuple, replaces its items by their values and clears the mark. A tuple that is a value — from a variable, a call, a container — passes through `eval`'s frameless front untouched.

**Nothing here builds a frame.** `eval` has three entries — RS top taken off, `eval_rv` for a handle already in `RV`, and `eval_top`, which forces RS top where it lies (every LED that goes on with its left operand on RS: the operators, `[`, `.`, a call) — and hands anything that is not lazy straight back after a type test. A lazy name is `scope_find` on its bytes, a `TYPE_REF` is `dict_proto`, a `TYPE_SUB` falls into `sub_read`, the routine `led_lbrack` uses directly; a lazy tuple is walked with its index on the HW stack and itself on RS (an item's read may allocate), and a tuple inside it is one more turn on the HW stack. `assign` is the mirror image: a name is searched for once in the current scope (`name_find`) and its entry gets the value (`dict_put_rs`), or a new entry is inserted where the search missed (`dict_ins_x`); a `TYPE_REF` / `TYPE_SUB` is unpacked onto RS for `sub_write`; a tuple is a pattern — the value must be a list or a tuple of the same length (`ERR_ARITY`, compared as words) — assigned item by item by `assign` itself. Both run in their caller's register file (W0..W3 / B0..B6 are scratch there), keep `B7`, and `assign` / `sub_write` leave `W0` = the value for `_assign_rv`.

**A lazy object never becomes a value.** Nothing stores one in a container or binds a name to one: `eval` would take it for a target and read through it. So a name that `assign` binds for the first time (an item of `A, B = ...`, a `FOR` target) gets a `TYPE_STR` copy of the name as its key (`str_part`), never the `TYPE_NAME` itself — which, for a `FOR` target, is used again on every turn. Every key of a scope is a string, whatever bound it; `dict_find`, the renderer and `val_cmp` know no stored `TYPE_NAME`. And a string is no target: `"X" = 1` is `ERR_TYPE`.

One consequence of the lazy items is visible: the names and elements of a comma list are read when the list is forced, after every call in it has run — `T = X, F()` sees the `X` that `F` left behind (a list literal `[X, F()]` reads `X` first: its items are forced one by one).

### Scopes (`scope.asm`)

A scope is a dict from name to value. `scope_find` searches `CURRENT_SCOPE`, then follows the `^` key to the parent (a function's scope links to the task's root scope), then looks once in the system dict `SYS` (`KROOT_SYS`, created on first use; `IMPORT` loads libraries into it) and its parents. A miss is `ERR_NAME`. `X = NONE` binds `X`; `DEL X` unbinds.

`scope_find` takes the name as bytes and a length (W2, B0:B1) and builds no frame: it is `dict_chain` over the scope and then over `SYS`. `nud_name` calls it with a pointer into the source text, `eval` with a lazy name's payload. Reading a variable of the root scope costs about 1 000–1 500 cycles, and one more search per scope level from inside a function.

### Calls

`F(...)` looks at what `F` is:

- **A name that is a builtin** — `nud_name` finds it in the generated table (`builtin_lookup`) when a `(` follows and passes the implementation's address on in the static marker `BUILTIN_FN`; the arguments are evaluated onto RS and the implementation is called (`_call_dispatch`). The table is consulted before the scopes, so a variable named like a builtin can be read but the call still reaches the builtin. No object represents a builtin, and a builtin is a builtin only as a name directly before `(`: `(LEN)(X)` reads the variable `LEN`. Any other callee is an ordinary operand — `(O.F)()`, `(L[0])()` call the string they evaluate to (without `ME`: only `O.F()` binds the receiver).
- **A string** — a function. A child scope is created, the arguments are bound **by keyword** (`F(X=2)`), the caller's lexer state is saved on FS, the body is lexed and run statement by statement until it ends or returns, and everything is restored.
- **`TYPE_CODE`** — machine code, entered through the plugin runtime with up to six arguments in the W/B file.

**Methods.** `obj.NAME` on a string, list or dict consults that type's name table (`str_methods`, `list_methods`, `dict_methods` — the record format and the scan of the builtins, through `method_lookup`); the type's method comes first, as a builtin does before a variable of its name, and a dict then looks in itself and its prototype chain: a function found there is called with `ME` bound to the dict. So `O.KEYS()` is the method whatever `O` holds under `"KEYS"`, and `O.KEYS` without the call reads the entry. `METHOD_RECEIVER` carries the receiver from the `.` to the call.

**Static name tables.** `tools/build_tst.py` generates all of them into `tst_builtins.asm` — the keywords, the builtins, one method table per type — in one format, and one routine scans them (`name_scan1` / `name_scan2`, for a payload of one or two bytes). Adding a keyword, a builtin or a method is one line in the tool plus the implementation.

A table is bucketed by **first letter**. A bucket is a run of records ended by a 0:

```
.byte len, chars 1 .. len-1, payload
```

The first letter chose the bucket, so it is not stored: the length byte stands in its place, `record[y]` lines up with `name[y]`, and the payload starts at `record[len]`. A record of another length is rejected by one compare and skipped by one add; the chars are compared from the last one down. Inside a bucket the records keep the order of the tool's lists — the common names first, since a hit ends the scan.

| Table | Index | Payload |
|---|---|---|
| Keywords (`kw_idx`, `kw_tab`) | one byte per letter: the bucket's offset, 0 = none | the token kind |
| Builtins (`builtin_idx_lo/hi`) | the bucket's address per letter, high byte 0 = none | `>impl, <impl` — the high byte first: it is never 0, so it is the hit flag too |
| Methods (`str_methods`, `list_methods`, `dict_methods`) | none: one bucket of whole names, length byte `len + 1`; the caller passes `name - 1` and `len + 1` | `>impl, <impl` |

`name_scan` takes the pointer to the name as a zero-page *address* and patches it, the length and the payload size into its own operands; with the cursor in `NAME_TAB` it touches no W/B register, which is what lets the lexer call it. The first letter is a good key for these sets (2.2 records per builtin lookup on the example programs, 7 at most; length, the previous key, gave 28 and 50 because 35 of the 50 builtins are three or four letters long). A builtin lookup is 130–380 cycles, and a user function's name costs 25–280 to rule out — either was up to 1 800. See `PLANS/name-lookup.md` for the measurements and the alternatives (a perfect hash, a length index, builtins in `SYS`).

### The shell is a program

There is no REPL in the kernel. `shell_main` creates the root scope and `SYS`, imports `SH` from disk and falls into `shell_run`, which runs it as a body. `examples/sh.admiral` is that shell: a loop around `INPUT` and `EXEC` with history and the last-result variable `_`. The kernel supplies only the line editor behind `INPUT` (`ledit_read`, `lineedit.asm`). Both tasks run it: `shell_run` looks `SH` up in the task's own root scope first, then in `SYS`. After a panic, or when the body ends, the shell is run again from the ground state (`task_ground`); a shell that fails before it ever waits for a key is not retried (`t_shell_retry`): the task prints `?SH`, waits for a key, unbinds an `SH` of its own, loads the system one from the disk afresh (`import_force_rs`) and tries again. Nothing reboots — the other shell's session must survive this one's trouble.

## Tasks (`task.asm`)

Exactly two tasks, and both are shells: task 0 and task 1, each with its own console, root scope and stacks, on one heap and one `SYS`. Nothing creates or ends a task at run time, so there is no task state, no slot allocation and no exit path. (The model before 2026-12 had four slots, `SPAWN`, channels, `KILL` and `EXIT`; `PLANS/multitasking.md` describes that one.) A task is an interpreter context: its stacks, its zero-page file, its hardware stack, its lexer and line-editor state.

- **Start.** `task_boot0` carves the task area and puts the boot code on task 0's stacks. `task_boot1` — called by `shell_main` once the root scope and `SYS` exist — allocates task 1's root scope, writes a blank context into the rest image — all zero but `ROOT_SCOPE` and an `RSP` with `[root scope]` on RS, the dict's GC root until the task runs — and a hardware-stack image that returns into `task1_entry` (clear the console, `shell_run`), and sets `ts_two`. The rest of a task's ground state (`FSP` / `FP`, `CURRENT_SCOPE`) is `task_ground`'s, which `shell_run` begins with: it is set in one place, for both tasks. Until then task 0 is alone: `task_switch` only serves the console.
- **Context.** `_ts_ctx_swap` has one loop per segment of a task's context. A new per-task variable at a fixed address outside those is a new loop there (and a new `IMG_*` row). The W/B file is part of it, which is what keeps a caller's registers across a wait: `kbd_getchar` and `SLEEP` build no frame.
- **Switch** (`task_switch`). Clear the request (`TASK_SWITCH_PENDING`), serve a pending console switch; if the other task can run (`ts_pick_next`): turn the lexer's pointers into offsets, swap the context with the rest image (`_ts_ctx_swap`), turn the offsets back into pointers (the source string may have moved since this task last ran), give the task a full time slice and its stack guards, then — interrupts off, no `jsr` — swap the hardware stack with its image. S is first set to the *deeper* of the two stack tops and only the bytes above it are exchanged, so an NMI in the middle pushes below everything live on either side.
- **When.** At statement boundaries only: the jiffy IRQ sets `TASK_SWITCH_PENDING` every `TASK_SLICE_TICKS` (6) ticks — and at once on F7 and F5, so the screen follows within a statement of the key — and `parser_stmt` acts on it. Blocking operations give way in a loop: `kbd_getchar`, `SLEEP`. A builtin therefore runs atomically.
- **Runnable.** Not sleeping (`t_wake` = 0), and not waiting for a key on the hidden console (`t_kwait`, set by `kbd_getchar` around its `task_switch`) — or with a break request pending. An idle shell is therefore never switched to: the busy one keeps the whole CPU.
- **Break.** `t_brk[x]` is a request. The IRQ sets it for the task of the shown console on a RUN/STOP *press*. `task_brk_check` — at every statement, in every wait loop — turns it into `ERR_BREAK`, and the shell starts again.

### Interrupts (`admiral.asm`)

- **IRQ** (jiffy, ~60 Hz): poll RUN/STOP directly from the CIA, count the time slice and the `SLEEP` timers down, run KERNAL's `SCNKEY` (which also flips the character-set bit of `$D018` on SHIFT+C=), then take the system's two keys out of the key buffer when the scan has just appended one: F7 (`con_next`) and F5 (`GFX_VIS ^= 1` in the graphics configuration). Both are eaten in either configuration and with one task or two — no program gets them; every other function key is a program's. The buffer has an eleventh place for them (`KBD_XMAX` = 11, set by `task_init`; `$0281`, the KERNAL's unused bottom-of-memory pointer): when a busy program has left ten keys unread, F7 and F5 still get through, and any other key that lands there is dropped by the same code, as the KERNAL would have dropped it — `GETIN` never sees more than ten. It only writes bytes — no allocation, no screen copy.
- **NMI** (RESTORE): pause everything with a red border until pressed again; ignored while a disk channel is open (`PAUSE_BLOCKED`, set by `disk_open` and cleared by `disk_close_*`).

## Consoles (`console.asm`, `screen.asm`)

One fullscreen 40×25 text console per task; console N belongs to task N, for good. Nothing names a console: a task prints on its own, and there is no call that opens or closes one (`SYS_CONSOLE`, the plugin slot from the time a task had to ask, is an `rts`). Two zero-page bytes: `CON_VIS`, the console the user wants shown and the only one whose task reads keys, and `CON_ON`, the console whose cells are actually in `$0400`. The cells of the other one are in the task area (`con_base`).

- F7 only flips `CON_VIS`, clears `GFX_VIS` and ends the running task's slice (`con_next`, in the IRQ). `con_service` — the first thing `task_switch` does — acts when `CON_VIS ≠ CON_ON`: it swaps the 1000 screen cells with the hidden ones in place, then applies the view, which refills colour RAM.
- `screen.asm` writes through `scr_row_offset_to_w2`, which picks `$0400` or the hidden cells *on every row access* (`ts_cur == CON_ON`): the row tables hold the screen's own addresses, and `con_base` — the hidden cells' distance from `$0400` — is added for the hidden console only. No pointer is cached, and the hidden cells are not a heap object, so neither the GC nor a switch leaves anything to refresh.
- Keyboard: `kbd_getchar` serves a pending switch itself (`con_service`) and gives way until `ts_cur == CON_ON` — so a task that got a key from it has its cells in `$0400` (the one case in which a plugin may write the screen directly; `EDIT` itself goes through the row slot). `KEY()` goes by `CON_VIS` and returns `NONE` on the hidden console.
- **The view.** In the graphics configuration the VIC shows either the text screen or the bitmap. There is one bitmap and it belongs to neither task: both draw into it. `GFX_VIS` is the view wanted, `VIC_ON` the view applied; `con_service` compares them after the cell swap and calls `view_apply` (screen.asm), the only code that writes the VIC mode registers, the CIA2 bank bits and colour RAM. Text: bank 0, `$D018` = `$15`, and the colours of the console in `$0400` (`CON_ON`) — its background, and its text colour in colour RAM and in the border: console 0 is light green on dark green (`COLOR_BG` / `COLOR_FG`), console 1 the C64's own light blue on blue (`COLOR1_*`), so the screen says which shell it is. Bitmap (the border stays as the console under it set it): bank 3, `$D018` = `$78`, `$D016` = `GFX_MODE`, `$D021` = `GFX_BG`, colour RAM = `GFX_INK3`. Colour RAM cannot be moved and both views need it, so it is refilled on every change — which is why multicolor ink 3 is one colour, not one per cell.
- **The character set** is bit 1 of `$D018` and nothing else: 0 = upper case + graphics, 1 = lower + upper case. The kernel keeps no copy and never reads it to decide anything — a byte is the same byte in both sets (`petscii_to_screen_code` has one mapping), and `UPPER` / `LOWER` / `ISALPHA` go by PETSCII's letters (`$41-$5A` unshifted, `$C1-$DA` shifted) whichever set is shown. Three writers: the KERNAL's `SCNKEY` on SHIFT+C= (its own edge detection, in the IRQ), `screen_put_char` on `CHR(14)` / `CHR(142)` (no cell written), and `view_apply`, which carries the bit over in both views — `$15 | bit`, `$78 | bit`; the bitmap view ignores it — so a console or view switch keeps the set. The line editor takes `$20-$7E` and `$A0-$FF`; the lexer refuses a byte above `$7F` outside a string (`ERR_LEX`).
- Who changes `GFX_VIS`: F5 (IRQ; toggles, over whichever console), F7 (clears: it always shows a console), `error_handler` (clears, when the failing task is the one with the keyboard — the message is on its console), and the graphics libraries' `SHOW` (sets / clears, only when the calling task has the keyboard). A library that changes `GFX_MODE` or `GFX_INK3` stores `VIEW_STALE` in `VIC_ON`, and the view is applied again.
- Under the bitmap nothing else changes: both tasks print on their consoles, `CON_VIS` still names the task that reads keys and that RUN/STOP breaks, and that task's cells are in `$0400`.

## Disk (`disk.asm`)

KERNAL calls to one device (`disk_dev`: the one the program was loaded from, `disk_init`; 8 otherwise), each bracketed by the bank flip. One channel is open at a time: a sequential file or the directory (`$`) on logical file 2, the command channel on 15.

- **One way in, one way out.** `disk_open` (name length and offset in `DISK_BUF`, secondary address) does SETNAM / SETLFS / OPEN / CHKIN-or-CHKOUT in a single bank bracket; `disk_close_data` / `disk_close_cmd` do CLOSE + CLRCHN. `PAUSE_BLOCKED` is theirs, so every operation has it. `error_handler` closes both channels after every panic.
- **Names** are built in `DISK_BUF` by `disk_file` (`@0:NAME,S,W`; a read starts one byte in, at `0:NAME,S,R`) and `disk_name` (`S0:NAME` for `RM`) — the KERNAL reads the name with its ROM over the heap.
- **Errors.** The KERNAL reports "device not present" in the carry of OPEN / CHKIN / CHKOUT and would otherwise go on with the keyboard as input and the screen as output: `disk_open` panics (`disk_status` = 255). A stream is read with `disk_rd`, which looks at the KERNAL's status byte first: once the last byte is read, or the drive has sent nothing, the KERNAL answers `$0D` for ever, so reading on is `ERR_DISK` (`disk_fail`: close, fetch the drive's status, panic). After a transfer `disk_end` reads the status; 20 or more is `ERR_DISK`. The code read last stays in `disk_status` for `DOS()`.
- **Commands.** `disk_cmd` opens the command channel with the command as its name, decodes the two status digits and drains the line. `RM`, `FORMAT`, `DOS(cmd)` and the status read are that one routine.

`SAVE` / `LOAD` serialize an object graph, cycles and shared references included:

```
REF                       the object saved
{ TYPE, body } …          one record per object, in the order of the first REFs
0                         the end

body:  INT    4 bytes               FLOAT   5 bytes
       STR, CODE   LEN (2), LEN bytes
       TUPLE, LIST, DICT   LEN (2), LEN REFs — the children, last to first
                           (a dict: its slots, 2 an entry — value, key, …)

REF (2 bytes):  0 = the object of the next record nothing has referred to yet
                odd = a small INT or a short string: the value word itself, no record
                2, 4, 6 = NONE, FALSE, TRUE
                2n = entry n - 1 of the list: the first record's object is 8
```

A REF is a value word in which a list index stands where the handle would: odd words are the same integers and short strings on disk as in memory. Both sides keep the same list — `NONE`, `FALSE`, `TRUE`, then every object in the order of its first REF — and an even REF `2n` is entry `n - 1` of it. Records carry no number, the singletons need no record and come back as the statics, and no REF can point forward. `SAVE` writes an INT record only for an integer outside the small range; `LOAD` takes any value in one. A stream of one STR or CODE record (what the build tools write) has no REF but the leading 0, so it is the same bytes as before small INTs; a stream with containers or integers saved by an older kernel is not readable (its REFs 1..3 are small INTs now).

- **`LOAD`** indexes the list. A REF 0 appends an inline-INT placeholder (`alloc_int_zbox`: a handle, whatever the value); the object's record later gives that same handle its value, or a payload and its type (`_dld_morph`, through `heap_realloc`), so earlier references hold. O(N). A record nothing refers to, a REF past the list, a REF 0 whose record never comes, an unknown type or a stream that ends early is `ERR_DISK`.
- **`SAVE`** runs two passes, because the file is opened save-and-replace and a panic in mid-stream would leave half a file in place of the old one. `_dsv_collect` builds the list — the only allocation — looking every child up by its handle (`_dk_find`, linear: O(N²) compares, about 16 s of CPU for 1000 objects). `_dsv_emit` then writes the stream holding raw pointers into the list; a first REF is recognised without a search (it is the list's next unreferenced entry), so only a second or later REF to an object is looked up.

`examples/*.admiral` are packed into this format at build time by `tools/pack_str_record.py` (one string each) and `tools/pack_object.py` (dicts with embedded code).

## Plugins (`plugin_rt.asm`, `systab.asm`, `sys.inc`, `pic.inc`)

A plugin is a `TYPE_CODE` object: machine code loaded from disk (`EDIT`, `SORT`, the graphics primitives) or built at run time with `CODE()`. `EXTENSIONS.md` is the full contract; the architecture in brief:

- **One fixed interface.** Plugins call the kernel only through the jump table at `$0820` and read five words from `$0810` — the addresses of `NONE`, `TRUE`, `FALSE` and the value words of 0 and 1. The table is append-only.
- **Arguments are value words.** A payload gets what the caller wrote: a handle, or the odd word of a small INT or a short string. It takes an integer with `SYS_ARG_INT` (slot 51: the word in an argument register becomes the low 16 bits, either form accepted, nothing allocated) and tests bit 0 before it reads a type through anything else.
- **Never pinned.** The payload is position-independent and may move while it runs. `LH` holds the plugin's *handle*; the trampolines (`sys_lcall`, `sys_ljmp`, …) derive the current base from it on every use. Slots that can allocate are reached through `SYS_GATE`, which keeps a payload-relative return address on the stack. A trampoline moves nothing on the HW stack: the caller's A, X, Y and P wait in zero page (`PIC_A`…), the return address is rewritten where it lies and the way out is an `rts` — a call and its return cost ~250 cycles, a gated call ~240 on top of the slot's own.
- **State.** Mutable state lives in a locals block on FS addressed through `SB`; long-lived heap objects are parked in `KROOTS` slots 1–3.
- **Build.** `tools/build_plugin.py` assembles each plugin at three base addresses and fails on any byte that depends on the load address, and rejects a bare `jsr` to a gated slot.

## Deferred work and known limits

- **Disk speed.** `SAVE` searches its work list linearly (see "Disk"); a mark bit per object would make it O(N). Transfers go through the KERNAL's serial routines, about 400 bytes a second.
- **Exceptions.** `TRY` / `EXCEPT` / `FINALLY` / `RAISE` are tokens without statements.
- **Skipped blocks are not lexed.** An illegal character or an unterminated string in an untaken `IF` arm is reported only when the arm runs (unbalanced brackets are reported: `ERR_LEX` from a skipped block, `ERR_SYNTAX` from a skipped expression).
- **Indentation** that returns to a column between two open levels opens a new level instead of being an error.
- **GC cost.** A mark + sweep costs about 66 cycles a live handle to mark and 55 a handle to sweep, and with a live set that only grows one runs every 256 allocations: 4 % of the cycles of a loop of temporaries over a small live set, 16 % with 1 000 live integers, 23 % with 2 500. A period that scales with the live set is not implemented (see `PLANS/optimization-todo.md`, J2), and the handle table never shrinks (J3).
- **`_relink_to_tail`** walks the singly linked reserved list to find the predecessor — O(N) per list growth and per loaded container (28 cycles a handle; under 0.5 % of the cycles of a program that appends 400 strings, since growth is geometric).
- **Quadratic corner**: `SAVE`'s search for an object it has already listed (`_dk_find`).
- **Buffers inside the image**: `_basic_zp_buf` (12 bytes) is zero-filled bytes in the PRG that could live in free low RAM.
- **Floats are truncated, not rounded, when packed**: `_fp_pack_from_fac1` drops FAC1's rounding byte where BASIC's own `MOVMF` rounds to nearest, so a result can be one unit in the last place below what BASIC V2 would store.
- **Stale plugin slots** cannot be reclaimed — the table is ABI.

## File layout

| Path | What |
|---|---|
| `src/admiral.asm` | Entry: BASIC stub, `cold` / `boot` (vectors, banner), heap configuration, the import list, `kernel_end` |
| `src/defs.asm` | Constants only: zero page, handle and object layout, type tags, token kinds, error codes, task-block layout, banking modes, ROM entry points |
| `src/systab.asm`, `src/sys.inc` | The plugin jump table and its public addresses |
| `src/pic.inc` | Macros for plugin code (`lcall`, `ljmp`, `scall`, locals) |
| `src/plugin_rt.asm` | Plugin trampolines and the allocation gate |
| `src/stacks.asm` | FS/RS macros and their subroutine forms; peek helpers |
| `src/preamble.asm` | `preamble`, `postamble` and their entry variants; `preamble_call` and the argument helpers; the stack guards (`fs_carve`, `fs_check`, `rs_check`) |
| `src/handle.asm` | Handle → payload helpers |
| `src/alloc.asm` | Allocator, `heap_realloc`, reserved-list maintenance |
| `src/gc.asm` | Mark, sweep, compact |
| `src/mem.asm` | `mem_copy_down`, `mem_copy_up`, `mem_zero_w2` |
| `src/int_util.asm`, `src/int_*.asm` | 32-bit integer helpers and one file per operation (`add`, `sub`, `mul`, `divmod`, `pow`, `negate`, `bitwise`, `shift`), `int_parse` |
| `src/float.asm`, `src/str_to_float.asm` | Floats over the BASIC ROM; text → float |
| `src/str.asm` | String allocation, the substring search (`str_scan`), `str_build` |
| `src/array.asm`, `src/list.asm`, `src/tuple.asm`, `src/dict.asm` | The container substrate, two allocators, and the dict's search layer |
| `src/val.asm` | `val_eq`, `val_cmp`, `val_truthy` |
| `src/statics.asm` | Static handles (each at an even address): `TRUE`, `FALSE`, `NONE`, `INT_MAX`, `FLOAT_ONE`, the strings the renderers and scopes need |
| `src/lexer.asm` | Tokenizer, indent tracking, block skip, snapshots |
| `src/parser.asm` | Expressions, statements, calls, method dispatch, `IMPORT` |
| `src/assign.asm` | `eval` and `assign` over lazy values |
| `src/scope.asm` | Scope chain and `SYS` |
| `src/builtins.asm` | Builtin functions and methods; the static name lookup (`name_scan`, `builtin_lookup`) |
| `src/tst_builtins.asm` | Generated name tables: keywords, builtins, methods |
| `src/shell.asm` | What runs a task: `shell_main`, `shell_run`, `task_ground`; `panic_*` and `error_handler`; `kmsg`, the kernel's own texts |
| `src/lineedit.asm` | The line editor behind `INPUT` (`ledit_read`): no cells of its own — the line on FS, the state in the caller's register file |
| `src/task.asm` | The two tasks: the task area, the context swap, the switch, `SLEEP`, break requests, GC roots of both tasks |
| `src/console.asm`, `src/screen.asm` | Consoles; text output and scrolling |
| `src/keyboard.asm` | `GETIN` behind the console ownership rule; the IRQ handler (two entries, BRK) and the NMI handler |
| `src/print.asm`, `src/rnd.asm` | The renderer and the output sink (`render`, `out_char`, `val_str`, `print_value`), raw numbers through it (`out_hex_a`, `out_dec_ax`); the 8-bit PRNG behind `RND` |
| `src/disk.asm` | Drive access and object-graph serialization |
| `plugins/*.asm`, `plugins/gfx/*.asm` | Disk-loaded plugins: `EDIT`, `SORT`, graphics primitives |
| `examples/*.admiral` | Admiral programs put on the disk image — `sh` (the shell), `help`, `asm`, `hires`, `mc`, `text`, … |
| `tools/build_tst.py` | Generates `tst_builtins.asm` |
| `tools/build_plugin.py` | Builds and verifies plugins |
| `tools/pack_str_record.py`, `tools/pack_object.py` | Pack examples into `SAVE` format for the disk image |
| `tests/conftest.py` | The py65 harness: boots like the kernel, fixtures `h`, `hfp` (ROMs loaded), `hd` (mocked drive), `hde` (with `EDIT`) |
| `tests/test_*.py` | About 2320 tests per subsystem; `test_regressions.py` holds one per fixed bug, `test_names.py` covers name lookup, every entry of the static name tables, direct assignment, dict key order and the HW-stack limits |
| `tools/profile.py` (`make profile`) | Cycles, frames, GC runs and handles for eight small programs in py65; `--frames` / `--routines` break them down, `--save` / `--compare` diff against a baseline |

Where the bytes are (25 949 total, by the file of the routine): builtins 4.5 KB, parser 3.9 KB, array 1.5 KB, disk 1.5 KB, task 1.5 KB, lexer 1.2 KB, admiral 1.1 KB, float 1.0 KB, repl 0.9 KB, alloc 0.7 KB, val 0.7 KB, the name tables 0.7 KB, gc 0.7 KB, dict 0.6 KB, everything else 0.5 KB or less each.

Where the time goes: `preamble` + `postamble` cost 680 cycles per V4' call. They were 37–49 % of all cycles in typical programs while every operator, literal, allocation and statement built a frame; with the allocator, the expression parser, the integer operations, name / attribute / subscript reads and stores, every statement, the builtin call's arguments and the container operations (append, slice, `+`, `*`, `IN`, a new dict) frameless they are 0.2–8 %, and the same programs run in 40–50 % of the cycles (`make profile`; the December 2026 numbers are in `PLANS/optimization-todo.md`). A routine on a hot path that can do without a frame is worth far more than any amount of tightening inside a framed one. What is left: one frame per new dict entry (`dict_set`), two per call of a user function (the call, its scope's `^` link), one per builtin call that is not a small one, two when a list or a dict has to grow; the collector (6–9 %); and the lexer, which is paid again for every pass over a loop body.

## Glossary

| Term | Meaning |
|---|---|
| **handle** | Fixed-address 8-byte record that names a value |
| **data block** | Variable-length storage a handle points at: 2-byte length, then payload |
| **payload** | The bytes of a data block after the length |
| **root** | A handle the collector starts from: anything on an active task's RS, a task's channels and console buffer, the `KROOTS` slots |
| **static** | A handle assembled into the kernel image; never collected, never moved |
| **lazy value** | A `TYPE_NAME` / `TYPE_REF` / `TYPE_SUB` handle standing for a place rather than its content. A name becomes one only where it may be assigned to |
| **V4'** | The kernel's calling convention: `preamble` / `postamble`, callee pops both stacks |
| **leaf** | A routine without a frame that does not allocate |
| **GATE** | A jump-table slot that may allocate; plugins must call it through `scall` |
| **task area** | The memory above the handle table: each task's FS and RS, the rest image, the hidden console's cells |
| **rest image** | The hardware stack and the context of the task that is not running; a switch swaps it with the live state |
| **context** | What a switch swaps besides the hardware stack: zero-page file, lexer state, line editor |
| **console** | A task's 40×25 text screen — in `$0400` when shown, in a heap buffer when hidden |
| **SMC** | Self-modifying code: patching an operand at run time (dispatch `jsr`s, the float envelope, the context copy) |
| **`$2C` skip** | `BIT abs` used to jump over a 2-byte instruction, chaining entry points that differ in one load |

Toolchain: KickAssembler builds the PRG and a VICE label file; py65 runs the tests against that image with every address as RAM (no banking, no interrupts); VICE's `c1541` writes the disk image.
