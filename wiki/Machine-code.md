# Machine code

## Calling
A `bytearray` that contains 6510 machine code can be called: `bytearray([169, 42, 160, 1, 56, 96])()` gives 298. A tuple `(code, offset)` starts
somewhere other than the beginning. A library is a dictionary in which many such pairs share the same code. Any `bytearray` is run if you call it,
and faulty code can crash the machine.

- **In:** `X` = position of the first argument, `A` = number of arguments. The type is in `$0808,x`, the low byte in `$0908,x`, the high byte in
  `$0a08,x`, and the next argument is at `x+1`. Type 0 is a number 0-65535, `$ff` a negative one (two's complement) and `$21` is `None`. Floats
  are rounded down. Missing arguments up to the sixth are `None`.
- **Out:** `rts`; `C=0` returns `None`, `C=1` the number `A + 256 * Y`. Error: `lda #43`, `jmp SYS_ERR` (`ValueError`).
- `d.name(...)` does not pass the dictionary to machine code as an argument.
- The code must not allocate memory itself. With the service `SYS_STR` the value of the call can be a string, and `SYS_TOP` collects garbage and
  restarts the call (examples: `lib/edit.asm`, `lib/qmath.asm`). `$01` is `$35`. The free zero page locations and the services are in the file
  [`lib/sys.inc`](../lib/sys.inc).
- **The addresses of the services changed when the heap grew to 40 kB** (`$C4xx` -> `$10xx`). Libraries made before that must be built again: an
  old library file now jumps into the heap and crashes the machine.

## Writing a library
Make a file `lib/name.asm` following the example of [`lib/sound.asm`](../lib/sound.asm):

- `; export name = label` exports a function to programs. `; export = label` makes the value of the file directly callable.
- `; py file.py` adds Admiral functions to the library as text (the name becomes the key).
- `!source "lib/sys.inc"` goes at the start and the label `libtab` at the end.

The code can freely use its own addresses (`jsr`, tables, variables, self-modification), because the call corrects them after the garbage
collector has moved the code. Only halves of an address (`#<label`, `#>label`) are forbidden.

`make` builds the libraries and puts them on the disk. `python3 tools/makelib.py` only checks them.

A [module](Modules.md) replaces the system's own routines.

## Free memory areas
Two areas are reserved for application programs. They can hold machine code, its variables or sprite shapes:

| Area | Bytes | Sprite shapes in text mode |
|---|---|---|
| **`$02A7-$02FF`** | 89 | 3 (`$02C0`) |
| **`$0334-$03FF`** | 204 | 0 (`$0340`), 1 (`$0380`), 2 (`$03C0`) |

- Admiral does not use the areas itself, `heap` does not affect them, and they are always visible.
- **Admiral does not guard the areas either, and is not responsible for conflicts there.** If two programs use the same place, the later one
  overwrites the earlier one, and if there was an active interrupt routine, the machine can crash. Compatibility is up to the authors of the
  programs and the user.
- Of the programs on the disk, the areas are used by `sprites` (shapes 0-3) and the status display, which takes them completely when it is on.
  **In the shell it is on from the start:** press F1 before running a program that writes to these areas.
- Other memory below `$3000` belongs to the system. A program reserves a larger area from the heap with [`heap`](Graphics.md#reserving-memory).

## Custom interrupt routine
The Kernal interrupt comes 60 times a second and jumps to the address in `$0314-$0315`. There is one routine at a time: a new one replaces the
previous one, also the shell's [status display](Shell-and-editor.md#status-display). This one counts interrupts at the address `$03FF`:

```python
poke(0x315, 0xea)                               # remove the old one before overwriting it
poke(0x314, 0x31)
poke(0x334, bytearray([0xee, 0xff, 0x03, 0x4c, 0x31, 0xea]))    # inc $03ff, jmp $ea31
poke(0x314, 0x34)                               # on: low byte first
poke(0x315, 0x03)
```

To remove it: the first two `poke`s, in this order.

- The routine must start at the address `$0334`, and the vector must be set in the order above. An interrupt can come between the `poke`s, and
  only then is the temporary address (`$EA34`) valid.
- End with `jmp $ea31`, which takes care of the clock, the cursor and the keys. `A`, `X` and `Y` are free, the zero page must not be changed.
- The Kernal and I/O are visible. The routine also runs during garbage collection, disk access and compilation, so it cannot refer to objects: the
  collector moves them. It exchanges data with the program in the bytes of the area (`peek` and `poke`).
- The routine stays on after the program ends and after an error. Remove it before using its place for something else.
- The data of the routine also fits in the area `$02A7-$02FF` (see [Free memory areas](#free-memory-areas)).

## Status information
These can be read but not changed. `peek` takes no memory: `peek(44) - peek(12)` is the free heap in pages of 256 bytes, and `208 - peek(158)` pages
are still used by the compiler.

| Address | Contents (name in the file `lib/sys.inc`) |
|---|---|
| `$0C` | lower limit of the heap, page (`hlim`) |
| `$2C` | bottom of the heap, page (`hp+1`); a collection comes when it meets the lower limit |
| `$9E` | upper limit of the heap, page (`htop`): `$D0` when the heap has got the space of all the modules |
| `$B3` | bottom of the heap after the last collection, 0 = none yet (`live`) |
| `$B2` | not 0: garbage collection running (`gcon`) |
| `$B6` | not 0: reading or compiling a line (`phase`) |
| `$98` | number of open files (Kernal) |
| `$CC` | 0: the cursor is blinking, waiting for a key (Kernal) |
