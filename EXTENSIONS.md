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
- **`arg1..arg6`** — 0 to 6 positional arguments. Each argument's **handle
  address** is placed in one of the ZP registers below.
- **Returns** — end with `clc; rts` and the 16-bit value in `W0` (zero-
  extended to a non-negative inline integer 0..65535), or `sec; rts` with a
  handle address in `W0` to return that value verbatim. A set carry with a
  non-handle in `W0` panics `ERR_TYPE` — so always `clc` before a plain
  return; carry is otherwise whatever your last instruction left.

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

Each arg slot holds the **handle address** of the argument. How you read the
data depends on the argument's type:

- **Integer** — the value lives *inline* in the handle: 4 little-endian bytes at
  `(slot)+0..3` (low byte first). For a small int just read the low byte:

  ```asm
  ldy #0
  lda (W1),y          ; low byte of int arg 1
  ```

- **String** (or list/dict/tuple) — the handle's first two bytes are a pointer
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
reads it and hands back a non-negative inline int. If your routine is a pure
side-effect (e.g. plotting a pixel), wrap the user-facing method body to
discard the result — see how the wrappers in `examples/hires.admiral` end with
`RETURN NONE` to keep the REPL quiet.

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
     the kernel root slots and the fixed WM scratch block (see the plugin
     section).

2. **Handles are stable, payload addresses are not.** You may call the
   kernel through the `SYS_*` slots. Allocation may run the garbage
   collector, and compaction moves heap payloads — the one you are editing,
   and **your own code's**. Nothing is pinned. Two consequences:
   - Slots marked `GATE` in `src/sys.inc` (`SYS_STR_ALLOC`,
     `SYS_ARRAY_REPEAT`, `SYS_HEAP_REALLOC`, `SYS_SCREEN_LOCK/UNLOCK`,
     `SYS_KBD_GETCHAR` (other tasks run, and may collect, while it waits), the
     `SYS_DICT_*`/`SYS_LIST_*`/`SYS_ALLOC*` services, `SYS_WM_ON`) may
     allocate and must be
     called with `scall(SYS_X)` (= `jsr SYS_GATE ; .word SYS_X`), never a
     bare `jsr`: the gate keeps only a payload-relative return offset on the
     hardware stack, so the call returns into your code wherever the GC
     left it. `tools/build_plugin.py` rejects a bare `jsr` to a `GATE` slot.
     Non-allocating slots are called with a plain `jsr`.
   - After any call that may allocate, every absolute pointer into a heap
     payload is stale — including `W0` and `lptr` results pointing into your
     own code. Re-derive heap pointers from their handle
     (`SYS_DEREF_W0_TO_W2`), as `plugins/edit.asm` does after its save-time
     allocation, and recompute `lptr` pointers. Handles you hold must be
     rooted on RS, or the collector frees the object.

3. **Balance the hardware stack.** Every `PHA`/`PHP` paired before `RTS`. The
   dispatcher pushes the return address; an unbalanced routine returns into
   garbage.

4. **Own your banking.** Steady state is `$01 = $34` (BASIC/KERNAL/I/O all
   banked *out*; the heap can live under those ROMs). Plain RAM and zero page
   are reachable as-is. To touch I/O — VIC (`$D000-$D02E`), color RAM
   (`$D800`), SID, CIA — flip `$01` to `$35` (or `$36` for KERNAL) yourself
   and restore it before returning. Reads/writes of the bitmap region in
   graphics mode are plain RAM and need no flip.

---

## Worked examples

**Return a constant** — `LDA #42 ; STA W0 ; LDA #0 ; STA W0+1 ; RTS`:

```
F = CODE("\xA9\x2A\x85\x10\xA9\x00\x85\x11\x60")
F()                          -- 42
```

**Double an int argument** — `arg1` is in `W1`:

```
;  LDY #0 ; LDA ($12),Y ; ASL ; STA $10 ; LDA #0 ; STA $11 ; RTS
F = CODE("\xA0\x00\xB1\x12\x0A\x85\x10\xA9\x00\x85\x11\x60")
F(21)                        -- 42
```

**Add two int arguments** — `arg1` in `W1`, `arg2` in `W2`:

```
;  LDY #0 ; LDA ($12),Y ; CLC ; ADC ($14),Y ; STA $10 ; LDA #0 ; STA $11 ; RTS
F = CODE("\xA0\x00\xB1\x12\x18\x71\x14\x85\x10\xA9\x00\x85\x11\x60")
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
bank-3 bitmap; the heap ceiling drops from `$FFF8` to `$DC00` (~21 KB heap).
`BITMAP(FALSE)` returns to the full-heap text config. BITMAP is a warm restart
(the workspace is wiped — `SAVE` first; programs/data persist on disk).

Graphics memory (graphics config only):

| Region | Address | Use |
|--------|---------|-----|
| Screen RAM | `$DC00–$DFE7` | per-8×8-cell fg/bg colors (1000 B) |
| Bitmap | `$E000–$FF3F` | 320×200 pixels (8000 B) |
| Row table + scratch | `$FF40–$FFF9` | 25-word bitmap-row table + draw scratch |
| Vectors | `$FFFA–$FFFF` | IRQ/NMI/RESET (untouched) |

Three disk libraries provide the modes — each a dict of methods over native
`TYPE_CODE` primitives. The primitives are ordinary plugins (`plugins/gfx/*.asm`,
one routine per file, built by `tools/build_plugin.py`); the library source
(`examples/hires.admiral`) `LOAD`s them into its dict at pack time and
`tools/pack_object.py` `SAVE`s the result as the one disk file:

Two ways to invoke each operation:
- **Wrapper method** (e.g. `H.COLOR`) — a `TYPE_STR` lambda that returns NONE
  (so the REPL stays quiet). String-lambdas bind args by **keyword**:
  `H.COLOR(FG=1, BG=6)`. Positional `H.COLOR(1, 6)` errors with ERR_LEX.
- **Native slot** (e.g. `H._COLOR`) — the underlying `TYPE_CODE`, callable
  positionally and a touch faster: `H._COLOR(1, 6)`. Returns the 16-bit `W0`
  the routine left, which the REPL will auto-print (often a stale pointer).

```
BITMAP(TRUE)                 -- enter the graphics config (do this first)
H = LOAD("HIRES")            -- mono 320x200 — file IS the dict, no ()
H.SHOW()                     -- VIC -> hi-res (row table at $FF40 pre-built)
H.COLOR(FG=1, BG=6)          -- kwarg form, REPL-quiet
H.CLEAR()                    -- zero the bitmap   (CLS is a reserved word)
H.PLOT(X=160, Y=100)         -- set a pixel
H.DRAW(X0=0, Y0=0, X1=319, Y1=199)   -- Bresenham line
H.TEXT(COL=5, ROW=3, S="HELLO")      -- glyphs from char ROM (charset 0); colour from matrix
LOAD("TEXT").SHOW()          -- restore the text display
```

Multicolor (160×200, 4 colors per cell — `00`=`$D021` bg, `01`/`10` from the
screen RAM, `11` from color RAM):

```
M = LOAD("MC")
M.SHOW()
M.COLOR(C01=1, C10=2, C11=7)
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
`IMPORT "EDIT"` to share one copy between tasks). They use the exact same frame and dispatch path,
and the same rule: the payload is **position-independent and read-only**.
No fixups, no relocation, no self-modification — one copy may be executing
in several tasks at once.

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
| `lcall(label)` | `jsr SYS_LCALL ; .word label - lib_base` | call `base+off`; A X Y P reach the callee intact and come back intact. The callee's `rts` returns through `sys_lret`, which rebases the return offset (5 bytes, ~250 cycles round trip) |
| `ljmp(label)`  | `jsr SYS_LJMP ; .word label - lib_base`  | jump to `base+off`, return address dropped; A X Y P preserved |
| `bra(label)`   | `clv ; bvc label` | unconditional branch within ±127 bytes, no kernel call |
| `scall(SYS_X)` | `jsr SYS_GATE ; .word SYS_X` | call a `GATE`-marked kernel slot through the same relocation-safe frame |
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
panic along with the rest of the stacks. `plugins/edit.asm` is the worked
example: 103 bytes of editor state including the clipboard.

### Long-lived state: kernel root slots and fixed RAM

A plugin whose state must outlive one call — and one task — keeps it in heap
objects and parks their handles in the **kernel root slots**: eight handle
words at `KROOTS` (`$02D0`, `src/sys.inc`), which the collector marks as
roots. Write the handle, write 0 to release; the object stays alive even if
no scope refers to it. Slots `KROOT_MAP`, `KROOT_CURBUF`, `KROOT_WINDOWS`,
`KROOT_ROOT` and `KROOT_PAINTER` (0-4) belong to the window manager and are
read by kernel hooks; 5 (`KROOT_SYS`) is the system dict `SYS`; 6-7 are free. The 40 bytes at `WM_SCRATCH` (`$02A8`) are shared
scratch: `WMS_IX..IH` (the output of `SYS_WM_INTERIOR`), `WMS_CUR` (the
running task's current window handle) and `WMS_PLUGIN` (30 bytes for the WM
plugin's temporaries). A routine that never yields — no `GETC`, no blocking
call — may use such a block across tasks exactly like a kernel static;
`plugins/wmcore.asm` does, `plugins/edit.asm` (which blocks on keys) uses
FS locals instead. `WM_PENDING_ADDR` (`$02A7`, `PEEK(679)`) is the kernel's
"desktop needs a repaint" flag; the WM plugin's `REFRESH` clears it. The kernel
runs that REFRESH itself from the keyboard wait: `SYS_WM_ON` registers the
calling core in root slot 4 (`KROOT_PAINTER`), and `wm_idle_paint` calls it
with argc 0 (`B6 = 0`).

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
   constants (`src/sys.inc`, table at `$0810-$08DF` — fixed, append-only;
   61 of 64 slots in use).
3. Never `jsr`/`jmp`/`lda`/`sta` an internal label directly; no
   `#<label`/`#>label`; no variables or SMC inside the payload; `scall` for
   `GATE` slots. `tools/build_plugin.py` assembles at three bases and fails
   the build on any byte that depends on the load address, naming the
   offending label (`entry+1`), and on any bare `jsr` to a `GATE` slot.
4. Structure: `#import "defs.asm"`, `"sys.inc"`, `"pic.inc"`, the
   `cmdLineVars` base preamble, and the 3-byte header — copy the top of
   `plugins/sort.asm`.

Build: `python3 tools/build_plugin.py plugins/foo.asm build/plugin_foo.bin`

### Worked example: the window manager (`plugins/wmcore.asm`)

The desktop is a plugin. `examples/wm.admiral` is a dict whose methods
(`WINDOW USE CLOSE AT ATTR CUR REFRESH TOP`) are keyword wrappers over one
native core `_C(op, ...)` — `LOAD("WMCORE")`, 2 KB — packed together by
`tools/pack_object.py` into the disk object `WM`. The core keeps every
window as an ordinary dict (`X Y W H T BUF R C O`), the z-order list and the
owner map in root slots 0-3, uses the `SYS_WM_*` slots for the kernel's
read side (interior geometry, index lookup, the scroll blit, the focused
task's window) and does the painting — borders, MAP rebuild, colour pass —
itself. The kernel keeps only what its own hooks need (`src/wmcore.asm`):
the write-through target cache, switch-in reattach, a dying task's window
removal, panic recovery, and the repaint flag.
(`make` does this for every `plugins/*.asm` and writes each record to the
disk image as a SEQ file named after the source).
