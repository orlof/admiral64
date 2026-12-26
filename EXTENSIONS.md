# Writing native extensions for Admiral64

Admiral has a value type, `TYPE_CODE`, whose payload is **position-independent
6510 machine code**. Call it like any other function: `f(args)` and Admiral
JSRs into the bytes. This lets you drop down to native speed for inner loops
(graphics, fast scans, hardware pokes) without rebuilding the interpreter.

```
DOUBLE = CODE("\xA0\x00\xB1\x12\x0A\x85\x10\xA9\x00\x85\x11\x60")
PRINT(DOUBLE(21))             -- 42
```

A `TYPE_CODE` value is your bytes wrapped in the **unified plugin frame**:
`CODE(s)` prepends a 3-byte header (`jsr SYS_LENTER`), so every payload — a
hand-written blob, an `A.GO()` product, or a `build_plugin.py` image — is
called through one and the same dispatch path. Your bytes are untouched and
run with `W0` = their own first byte and `LH` (`$0C/$0D`) = your code's
handle, so nothing changes for your code except the return convention below.
Build one from a string literal with `CODE("\xNN...")`, generate one with
the `asm.admiral` assembler (`A.GO()` returns `TYPE_CODE`), or `LOAD` it
from disk. `TYPE_CODE` records saved under an older framing fail with
`ERR_TYPE` when called — re-create them with `CODE()` and re-save.

---

## Calling: `code(arg1, ..., arg6)`

- **`code`** — any `TYPE_CODE` value. Admiral SMC-patches a JSR with the
  payload's first byte and jumps to it.
- **`arg1..arg6`** — 0 to 6 positional arguments. Each argument's **value
  word** is placed in one of the ZP registers below: a handle address (even),
  or — for an integer -8192..8191 or a string of 0..2
  characters — an odd word, which is the value itself and no address (see "Reading arguments").
- **Returns** — end with `clc; rts` and the 16-bit value in `W0` (zero-
  extended to a non-negative integer 0..65535), or `sec; rts` with a value
  word in `W0` — a handle address, or an argument handed straight back — to
  return that value verbatim. A set carry with anything else in `W0` panics
  `ERR_TYPE` — so always `clc` before a plain return; carry is otherwise
  whatever your last instruction left.

| Slot | Holds |
|------|-------|
| `W0` (`$10:$11`) | **your code's own load address** (handy for `JMP (zp)` loops) |
| `W1` (`$12:$13`) | arg 1 handle |
| `W2` (`$14:$15`) | arg 2 handle |
| `W3` (`$16:$17`) | arg 3 handle |
| `B0:B1` (`$18:$19`) | arg 4 handle (16-bit indirect via `(B0),Y`) |
| `B2:B3` (`$1A:$1B`) | arg 5 handle (16-bit indirect via `(B2),Y`) |
| `B4:B5` (`$1C:$1D`) | arg 6 handle (16-bit indirect via `(B4),Y`) |
| `B6`, `B7` (`$1E`, `$1F`) | arg count (`B6`), free scratch |

More than 6 args → `ERR_ARITY`. The call dispatcher itself is in `parser.asm`
(`_llp_code_call`); the `CODE(str)` factory is `builtin_code` in `builtins.asm`.

---

## The ABI

### Zero-page pseudo-registers (the "safe set")

Your routine may freely use these as scratch — Admiral's state does **not** live
here across a code call:

| Name | ZP addr | Width |
|------|---------|-------|
| `W0`..`W3` | `$10`..`$17` | 16-bit each |
| `B0`..`B7` | `$18`..`$1F` | 8-bit each (contiguous, so `B0:B1` and `B2:B3` work as 16-bit indirect ptrs) |

`A`, `X`, `Y` are scratch too. **Do not touch any other zero-page address** —
`$02-$06` (stack pointers), `$20-$2F` (allocator), `$42-$46` (scope), and the
BASIC FP workspace (`$57-$70`) are load-bearing. Staying inside `W`/`B`/`A`/`X`/
`Y` is the whole contract.

### Reading arguments

Each arg slot holds the argument's **value word**. A value word is a handle
address — always even — or a *small INT*: an integer -8192..8191 is the odd
word `4n + 3` and has no handle at all (0 is `$0003`, 1 is `$0007`, -1 is
`$FFFF`) — or a *short string*: 0..2 characters of `$01-$7F` are the odd word
`(c1 << 9) | (c2 << 2) | 1`. Bit 1 tells the two apart. **Never read through a slot before you know it is a handle**: the
odd words point into zero page.

- **Integer** — call `SYS_ARG_INT` (`$08B9`, slot 51 of the jump table) with
  `X` = the slot's zero-page address. It replaces the word in the slot with
  the integer's low 16 bits — whichever form the integer came in — and returns
  the low byte in `A` and `X` moved on to the next slot, so consecutive
  integer arguments are a row of calls. Anything that is no INT is `ERR_TYPE`.
  It clobbers `Y` and allocates nothing.

  ```asm
  ldx #W1             ; $12
  jsr SYS_ARG_INT     ; W1 = arg 1 (16 bits), A = its low byte, X = W2
  jsr SYS_ARG_INT     ; W2 = arg 2
  ```

  (Before small INTs an argument was always a handle and the value was read at
  `(slot),y`. A blob written that way must be changed: its slots now hold odd
  words for most integers.)

- **String** — either form: `SYS_DEREF_W0_TO_W2` gives a pointer to the bytes
  and the length of both (read-only; good until the eighth deref after it).
- **A longer string** (or list/dict/tuple) — a handle (test bit 0 of the slot's low byte
  if the caller may pass anything). The handle's first two bytes are a pointer
  to the heap object; the object's payload starts `O_HEADER` (2) bytes in, with
  a 16-bit length at offset 0:

  ```asm
  ldy #0
  lda (W1),y : sta $30        ; H_PTR lo  (use any free ZP for the deref ptr)
  iny
  lda (W1),y : sta $31        ; H_PTR hi
  ; ($30)+0..1 = length, ($30)+2.. = bytes
  ```

### Returning a value

Leave a 16-bit result in `W0` (`$10` lo, `$11` hi) and `RTS`. The dispatcher
reads it and hands back a non-negative integer. If your routine is a pure
side-effect (e.g. plotting a pixel), wrap the user-facing method body to
discard the result — see how the wrappers in `examples/hires.admiral` end with
`RETURN NONE` to keep the shell quiet.

---

## The rules

1. **Position-independent.** The blob can sit anywhere in the heap, so:
   - Branches (`BNE`, `BCC`, …) are fine — they're PC-relative.
   - **No `JSR`/`JMP` to your own labels** and no absolute references into your
     own bytes — the absolute address isn't known until load time. Use the
     `src/pic.inc` macros (`lcall`, `ljmp`, `bra`, `lptr`) or, in a
     hand-written blob, `W0` (your own load address) + an assembly-time
     offset to build an indirect-JMP target. See
     [Big loops](#big-loops-using-w0) below.
   - Absolute addressing to *fixed* locations is fine: hardware registers
     (`$D000`+), KERNAL, zero page.
   - Keep no variables and no self-modifying code inside the blob: the
     payload is read-only and may be shared between tasks. Mutable state
     goes in ZP registers, RS-rooted heap objects, an FS-locals block, or
     the kernel root slots (see the plugin section).

2. **Handles are stable, payload addresses are not.** You may call the
   kernel through the `SYS_*` slots. Allocation may run the garbage
   collector, and compaction moves heap payloads — the one you are editing,
   and **your own code's**. Nothing is pinned. Two consequences:
   - Slots marked `GATE` in `src/sys.inc` (`SYS_STR_ALLOC`,
     `SYS_ARRAY_REPEAT`, `SYS_HEAP_REALLOC`,
     `SYS_KBD_GETCHAR` (the other task runs, and may collect, while it waits), the
     `SYS_DICT_*`/`SYS_LIST_*`/`SYS_ALLOC*` services) may
     allocate and must be
     called with `scall(SYS_X)` (= `jsr SYS_GATE ; .word SYS_X`), never a
     bare `jsr`: the gate keeps only a payload-relative return offset on the
     hardware stack, so the call returns into your code wherever the GC
     left it. `tools/build_plugin.py` rejects a bare `jsr` to a `GATE` slot.
     Non-allocating slots are called with a plain `jsr`.
   - After any call that may allocate, every absolute pointer into a heap
     payload is stale — including `W0` and `lptr` results pointing into your
     own code. Re-derive heap pointers from their handle
     (`SYS_DEREF_W0_TO_W2`), as `plugins/edit.asm` does after every key
     wait and every growth of its buffer (`edit_rebase`), and recompute
     `lptr` pointers. Handles you hold must be
     rooted on RS, or the collector frees the object.

3. **Balance the hardware stack.** Every `PHA`/`PHP` paired before `RTS`. The
   dispatcher pushes the return address; an unbalanced routine returns into
   garbage.

4. **Own your banking.** Steady state is `$01 = $34` (BASIC/KERNAL/I/O all
   banked *out*; the heap can live under those ROMs). Plain RAM and zero page
   are reachable as-is. To touch I/O — sprites, SID, CIA — flip `$01` to `$35`
   (or `$36` for KERNAL) yourself and restore it before returning. The VIC's
   mode registers (`$D011`, `$D016`, `$D018`, `$D021`), the CIA2 bank bits and
   color RAM (`$D800`) are the kernel's: it rewrites them whenever the view
   changes (see *The view* below) — all but bit 1 of `$D018`, the character
   set, which it carries over: set or clear that bit and it stays. Reads/writes of the bitmap region in
   graphics mode are plain RAM and need no flip.

---

## Worked examples

**Return a constant** — `LDA #42 ; STA W0 ; LDA #0 ; STA W0+1 ; RTS`:

```
F = CODE("\xA9\x2A\x85\x10\xA9\x00\x85\x11\x60")
F()                          -- 42
```

**Double an int argument** — `arg1`'s value word is in `W1`; `SYS_ARG_INT`
(`$08B9`) makes it the integer and leaves the low byte in `A`:

```
;  LDX #$12 ; JSR $08B9 ; ASL ; STA $10 ; LDA #0 ; STA $11 ; RTS
F = CODE("\xA2\x12\x20\xB9\x08\x0A\x85\x10\xA9\x00\x85\x11\x60")
F(21)                        -- 42
```

**Add two int arguments** — `arg1` in `W1`, `arg2` in `W2` (the second call
finds `X` at `W2` already):

```
;  LDX #$12 ; JSR $08B9 ; JSR $08B9 ; LDA $12 ; CLC ; ADC $14 ; STA $10 ;
;  LDA #0 ; STA $11 ; RTS
F = CODE("\xA2\x12\x20\xB9\x08\x20\xB9\x08\xA5\x12\x18\x65\x14\x85\x10\xA9\x00\x85\x11\x60")
F(30, 12)                    -- 42
```

---

## Big loops: using `W0`

If your routine's per-iteration body is more than ±127 bytes, a backward
branch from the loop tail to the loop top can't reach. You can't use
`JMP loop_top` either — that's an absolute address into your own relocatable
code.

The fix: `W0` carries your own load address on entry. Add an assembly-time
constant offset to compute a pointer to your loop label, store it in fixed
RAM, and finish each iteration with `JMP (zp)` — an indirect jump through
fixed RAM, which *is* PI-safe.

```asm
routine_start:
        clc
        lda W0
        adc #<(loop_top - routine_start)
        sta DLOOP            ; some fixed RAM cell (e.g. in the graphics
        lda W0+1             ; reserved region, or any non-load-bearing addr)
        adc #>(loop_top - routine_start)
        sta DLOOP+1
        ; … one-time setup; W0 may be repurposed now …
loop_top:
        ; … big iteration body, branches anywhere inside …
        jmp (DLOOP)          ; only "JMP" PI code is allowed to use
```

The worked example is `HIRES_DRAW` in `plugins/gfx/hires_draw.asm` — see how it uses one
`DLOOP` cell for both the dispatch relay (`hd_x_relay`) and the loop tail.
It also shows what replaces self-modifying code: the routine it was ported
from patches its three pixel writes per draw mode, this one keeps the mode
in a zero-page byte and tests it at each write.

---

## Authoring

- **By hand**: write the bytes as a `\xNN` string literal, then wrap with
  `CODE(...)` to mark it callable.
- **With the assembler**: `asm.admiral` (a two-pass 6510 assembler written in
  Admiral) turns assembly text into a `TYPE_CODE` value — write `LDA`, `STA`,
  labels and branches instead of hex. `A.GO()` returns `TYPE_CODE` directly,
  ready to call.
- **From disk**: `SAVE` a `TYPE_CODE` value (or a dict containing one), `LOAD`
  it in later sessions. See `tools/pack_object.py` for how the graphics
  extensions get pre-baked dicts with `TYPE_CODE` slots straight onto the disk.

See `PLANS/call-and-assembler.md` for the design rationale.

---

## Graphics: hi-res & multicolor bitmap

Bitmap graphics live in a separate **memory configuration** entered with
`BITMAP(TRUE)` (a core builtin). That reserves the top ~9 KB of RAM for a VIC
bank-3 bitmap; the heap ceiling drops from `$FFF8` to `$DC00` (~24 KB heap, for both shells).
`BITMAP(FALSE)` returns to the full-heap text config. BITMAP is a warm restart
(the workspace is wiped — `SAVE` first; programs/data persist on disk). The
restart comes up on the text console with a cleared bitmap behind it.

### The view

There is one bitmap and both shells share it: either can draw into it and
neither owns it. What the VIC shows — a text console or the bitmap — is the
user's choice, and the kernel applies it:

- **F5** shows / hides the bitmap, over whichever console you are on. The
  keyboard and RUN/STOP stay with that console's shell while the bitmap is
  up, so a drawing program can read keys.
- **F7** always goes to a console: from the bitmap, to the other one.
- An error (a RUN/STOP break too) in the shell that has the keyboard brings
  its console back.
- `SHOW()` of a library selects the mode and — when its shell is the one
  with the keyboard — brings the bitmap up. From the other shell it only
  selects the mode: a background program does not take the screen.
  `LOAD("TEXT").SHOW()` leaves the bitmap the same way.

The libraries never write a VIC register. The bitmap view is described by
three bytes (`src/sys.inc`) which the kernel puts in place whenever the
bitmap comes on show (`view_apply`, at the caller's next yield point — within
a time slice):

| Cell | Address | Meaning |
|------|---------|---------|
| `GFX_VIS` | `$0394` | the view wanted: 0 text, 1 bitmap |
| `VIC_ON` | `$0395` | the view applied; store `$FF` to have it applied again |
| `GFX_CONFIG` | `$0396` | non-zero in the graphics config (read only) |
| `GFX_MODE` | `$0397` | `$D016`: `$C8` hi-res, `$D8` multicolor |
| `GFX_BG` | `$0398` | `$D021` of the bitmap view (multicolor ink 0); blue from boot |
| `GFX_INK3` | `$0399` | color RAM of the bitmap view (multicolor ink 3) |

Color RAM is shared with the text view and refilled on every change of view,
so ink 3 is one colour for the whole picture. From Admiral:
`POKE(920, 0)` then `POKE(917, 255)` gives the multicolor view a black
background.

Graphics memory (graphics config only):

| Region | Address | Use |
|--------|---------|-----|
| Screen RAM | `$DC00–$DFE7` | per-8×8-cell fg/bg colors (1000 B) |
| Bitmap | `$E000–$FF3F` | 320×200 pixels (8000 B) |
| Row table + scratch | `$FF40–$FFF9` | 25-word bitmap-row table + draw scratch |
| Vectors | `$FFFA–$FFFF` | NMI / IRQ, set by the boot (untouched by the graphics configuration) |

Three disk libraries provide the modes — each a dict of methods over native
`TYPE_CODE` primitives. The primitives are ordinary plugins (`plugins/gfx/*.asm`,
one routine per file, built by `tools/build_plugin.py`); the library source
(`examples/hires.admiral`) `LOAD`s them into its dict at pack time and
`tools/pack_object.py` `SAVE`s the result as the one disk file:

Two ways to invoke each operation:
- **Wrapper method** (e.g. `H.COLOR`) — a `TYPE_STR` lambda that returns NONE
  (so the shell stays quiet). String-lambdas bind args by **keyword**:
  `H.COLOR(FG=1, BG=6)`. Positional `H.COLOR(1, 6)` errors with ERR_SYNTAX (`?ERR 0D`).
- **Native slot** (e.g. `H._COLOR`) — the underlying `TYPE_CODE`, callable
  positionally and a touch faster: `H._COLOR(1, 6)`. Returns the 16-bit `W0`
  the routine left, which the shell will auto-print (often a stale pointer).

```
BITMAP(TRUE)                 -- enter the graphics config (do this first)
H = LOAD("HIRES")            -- mono 320x200 — file IS the dict, no ()
H.SHOW()                     -- the bitmap is hi-res, and on show (F5 hides it)
H.COLOR(FG=1, BG=6)          -- kwarg form, shell-quiet
H.CLEAR()                    -- zero the bitmap   (CLS is a reserved word)
H.PLOT(X=160, Y=100, MODE=1) -- MODE: 1 sets the pixel, 0 clears it, -1 flips it
H.DRAW(X0=0, Y0=0, X1=319, Y1=199, MODE=-1)  -- Bresenham line; flipped, the
                             -- same DRAW again puts back what was there
H.TEXT(COL=5, ROW=3, S="HELLO", MODE=1, BGMODE=0)
                             -- glyphs from char ROM (charset 0); colour from
                             -- the matrix. MODE is for the letter's pixels,
                             -- BGMODE for the rest of its cell: 1 sets,
                             -- 0 clears, -1 leaves what is there (a text
                             -- does not flip). 1 and 0: an opaque letter
LOAD("TEXT").SHOW()          -- back to the text console (what F5 does)
```

Multicolor (160×200, 4 colors per cell — `00`=`$D021` bg, `01`/`10` from the
screen RAM, `11` from color RAM):

```
M = LOAD("MC")
M.SHOW()
M.COLOR(C00=0, C01=1, C10=2, C11=7)     -- the four inks; 00 is the background
M.PLOT(X=80, Y=100, INK=2)              -- ink 0..3
M.DRAW(X0=0, Y0=0, X1=159, Y1=199, INK=3)
M.TEXT(COL=5, ROW=3, S="HI", INK=2, BG=0)  -- ink/bg 0..3; 3-MC-px-wide glyphs
```

> `hires` / `mc` / `text` on the disk are **serialized dicts** containing both
> `TYPE_CODE` slots (`_SHOW`, `_PLOT`, …) and `TYPE_STR` wrappers (`SHOW`,
> `PLOT`, …) — `LOAD` deserializes the object and you use it directly; the
> primitives in `plugins/gfx/` never ship as separate disk files. Other
> examples (`asm`, `master`, `mastermind`) ship as `TYPE_STR` source you call
> with `()` to execute. The build picks the right packer per file
> (`OBJECT_EXAMPLES` in the Makefile).

---

## Plugins — disk-loaded builtins (`plugins/*.asm`)

Everything above describes `CODE()`-framed blobs you write by hand. Larger
extensions are assembled from source with KickAssembler and shipped as
**plugin images** by `tools/build_plugin.py` (`SORT = LOAD("SORT")`,
`IMPORT "EDIT"` to share one copy between the two tasks). They use the exact same frame and dispatch path,
and the same rule: the payload is **position-independent and read-only**.
No fixups, no relocation, no self-modification — one copy may be executing
in both tasks at once.

### Payload layout

| Offset | Contents |
|--------|----------|
| +0     | `jsr SYS_LENTER` — signature the dispatcher probes; sets `W0` = entry |
| +3     | entry point |

### Addressing your own bytes: `LH` and `src/pic.inc`

The dispatcher sets `LH` (`$0C/$0D`) to the address of your code's
**handle**. Handles never move, so every trampoline re-derives the payload
base from it on the fly; that is what lets the GC move an executing plugin.
`src/pic.inc` wraps the kernel trampolines (`plugin_rt.asm`):

| Macro | Emits | Notes |
|-------|-------|-------|
| `lcall(label)` | `jsr SYS_LCALL ; .word label - lib_base` | call `base+off`; A X Y P reach the callee intact and come back intact. The callee's `rts` returns through `sys_lret`, which rebases the return address (5 bytes, ~250 cycles round trip) |
| `ljmp(label)`  | `jsr SYS_LJMP ; .word label - lib_base`  | jump to `base+off`, return address dropped; A X Y P preserved (~130 cycles) |
| `bra(label)`   | `clv ; bvc label` | unconditional branch within ±127 bytes, no kernel call |
| `scall(SYS_X)` | `jsr SYS_GATE ; .word SYS_X` | call a `GATE`-marked kernel slot through the same relocation-safe frame (~240 cycles on top of the slot's own) |
| `lptr(label, zp)` | 14-byte `base + off → zp` | for `lda (zp),y` access to internal constant tables; valid until your next allocating call |
| `loff(label)`  | `label - lib_base` | jump-table entries; load A/X and `jmp SYS_LJMP_AX` |

Keep hot loops within branch range; `lcall` is for the cold path.

### Mutable state: FS locals via `SB`

Nothing may be written into the payload, so a plugin keeps its state in
ZP registers, in RS-rooted heap objects, or in an **FS-resident locals
block**: `locals_alloc(n)` at entry reserves `n` bytes on this task's frame
stack and points `SB` (`$08/$09`) at them; `locals_free(n)` before the
final `rts` releases them. Declare offsets with `.label name = off` and
address them through `SB` with the pic.inc macros (`lds`/`sts`/`cmps` for
bytes, `ldws`/`stws`/`cmpws`/`cmpss`/`movss`/`incws`/`decws` for words —
all clobber Y). The block is per task for free (FS is per task), invisible
to the GC (no handles live there — root those on RS), and released by any
panic along with the rest of the stacks. `n` is 255 at most and needs no
check: the kernel calls a payload only when 257 bytes or more of FS are
free (`ERR_STACK` otherwise) — one block per call; the framed kernel
routines a payload calls after it check for themselves. `plugins/edit.asm` is the worked
example: 87 bytes — the clipboard and a few scalars; what its inner loops
work on (six pointers into the text) stays in the ZP registers, which the
kernel calls it makes (`SYS_KBD_GETCHAR`, `SYS_HEAP_REALLOC`) keep.

### Long-lived state: kernel root slots and fixed RAM

A plugin whose state must outlive one call — and one task — keeps it in heap
objects and parks their handles in the **kernel root slots**: four handle
words at `KROOTS` (`$02D0`, `src/sys.inc`), which the collector marks as
roots. Write the handle, write 0 to release; the object stays alive even if
no scope refers to it. Slot 0 (`KROOT_SYS`) is the system dict `SYS`; 1-3
are free for plugins.

### The screen

Text output goes to the running task's console: the screen while that
console is the shown one, else the hidden console's cells. A plugin must therefore
write text through the `SYS_SCREEN_*` slots and `SYS_SCR_ROW_W2_A` (W2 = the
row's base wherever it lives) rather than into `$0400` directly — unless it
has just received a key from `SYS_KBD_GETCHAR`, which only the task whose
cells are in `$0400` gets. (`plugins/edit.asm` does not use the exception:
it draws and scrolls through `SYS_SCR_ROW_W2_A` — a console's 25 rows are
one run of 1000 bytes wherever they are.)
A whole-screen plugin simply draws: each of the two tasks has a console of
its own, always. (`SYS_CONSOLE`, the slot a task once asked for a console
with, is kept in the table and does nothing.)

### Calling convention (one ABI for everything)

- in: `W1..W3`/`B0:B1`/`B2:B3`/`B4:B5` = arg handles, **`B6` = arg count**,
  `LH` = your code's handle, `W0` = entry address. Args are rooted on RS
  for the duration of the call. Nothing is pinned: your payload may move
  during any allocating call, which is why those go through `scall`.
- out: **carry clear** → `W0` = 16-bit int; **carry set** → `W0` = a
  handle returned verbatim (this is how `EDIT` returns a STR). The
  dispatcher validates the handle's type tag — a forgotten `clc` panics
  `ERR_TYPE` instead of corrupting the GC roots.
- The dispatcher saves and restores the caller's `LH` and `SB` around every
  call, so plugins may call plugins. `SYS_LENTER` clobbers A X Y;
  `SYS_LJMP_AX` clobbers A, Y and C.

### Rules for plugin source

1. Define `lib_base:` as the first label, holding the `jsr SYS_LENTER`.
2. Call the kernel **only** through the `SYS_*` jump-table slots and read
   kernel statics only through the `SYSD_*` directory and the fixed RAM
   constants (`src/sys.inc`, table at `$0810-$08BB` — fixed, append-only;
   52 slots). Six slots are retired (4, 8, 37, 42, 44, 47 — once
   `SYS_POSTAMBLE_ARG0_RV`, `SYS_ARG_GET_RV`, `SYS_DICT_GET`,
   `SYS_LIST_GET`, `SYS_LIST_LEN`, `SYS_FS_PUSH_AX`):
   they have no name in `sys.inc` and end in `ERR_NAME`. Slot 47 pushed an
   FS argument, and there are none any more: `SYS_LIST_DEL` takes its index
   as a plain word in `RV`, `SYS_PREAMBLE` ignores `Y`. A list's length
   and slots are `SYS_DEREF_W0_TO_W2`'s A:X and `W2`.
3. Never `jsr`/`jmp`/`lda`/`sta` an internal label directly; no
   `#<label`/`#>label`; no variables or SMC inside the payload; `scall` for
   `GATE` slots. `tools/build_plugin.py` assembles at three bases and fails
   the build on any byte that depends on the load address, naming the
   offending label (`entry+1`), and on any bare `jsr` to a `GATE` slot.
4. Structure: `#import "defs.asm"`, `"sys.inc"`, `"pic.inc"`, the
   `cmdLineVars` base preamble, and the 3-byte header — copy the top of
   `plugins/sort.asm`.
5. **A value word is not always a handle.** An argument, a list / tuple /
   dict slot and anything a kernel slot returns in `RV` is a value word: 0
   (empty), an even handle address, or an odd word — a small INT, `4n + 3`
   for -8192..8191, or a short string, with no object behind it. Test bit 0 before reading a
   type through a word (`plugins/sort.asm`, `plugins/edit.asm`), take an
   integer argument with `SYS_ARG_INT`, and leave everything else to the
   kernel: `SYS_VAL_CMP`, `SYS_VAL_TRUTHY` and the container slots take
   either form. `SYSD_INT0` / `SYSD_INT1` hold the value words of 0 and 1
   (`$0003`, `$0007`), `SYS_ALLOC_INLINE_INT` returns the small form
   whenever the value fits.

Build: `python3 tools/build_plugin.py plugins/foo.asm build/plugin_foo.bin`

### Worked example: the editor (`plugins/edit.asm`)

`EDIT` is a plugin (1.7 KB): a gap-buffer editor whose gap is the cursor.
The text is one RS-rooted string `[BS, BE)`: the bytes left of the cursor
`[BS, GS)`, the gap, the bytes right of it `[GE, BE)`. Moving the cursor
moves bytes across the gap, so there is no cursor apart from the gap, and
the start of the cursor's line (`LN`) and of the view (`VS`) are plain
pointers below `GS` — only the drawing steps over the gap. The six pointers
live in `W0`..`B5` for the whole session; the clipboard and a few scalars
are an FS-locals block.

- **Memory.** The buffer is the seed's length plus 1 KB, grown by 1 KB with
  `SYS_HEAP_REALLOC` when the gap is used up (a full heap drops the key, it
  does not panic). F1 allocates nothing: it moves the gap to the end, sets
  `O_LEN` and cuts the block to the text with the same slot — the buffer
  *is* the result, and the cut tail is free at the next collection.
- **The collector.** It waits for keys through `SYS_KBD_GETCHAR`, so the
  other task runs — and may collect — while it waits; after every key and
  every growth `edit_rebase` shifts the pointers by the distance the
  payload moved (read from the handle).
- **The screen.** It draws on the console of the task that called it. A
  handler marks the rows it changed (`B6`..`B7`), scrolls the cells itself
  when a line appears or the view moves (`edit_scroll`), and `edit_refresh`
  draws the marked rows before the next key — a typed character costs one
  row, RETURN a scroll and two rows.

`IMPORT "EDIT"` makes it available to both tasks through `SYS`.
(`make` does this for every `plugins/*.asm` and writes each record to the
disk image as a SEQ file named after the source).
