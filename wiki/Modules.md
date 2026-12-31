# Modules

A module is a [machine code library](Machine-code.md#writing-a-library) that replaces routines of the system for as long as some variable refers to it.
The modules on the disk are [`qmath`](Memory.md#the-fast-math-module-qmath) (math) and [`qdisk`](Disk.md#qdisk-faster-loading) (reading from disk). All
the addresses that can be replaced are on one page:

| Address | Name | What is called through it |
|---|---|---|
| `$0F00` + 2 * opcode number | `optab` | the opcodes of the virtual machine. The number is the position of the opcode in the file `src/ops.txt`, so it can change from build to build |
| `$0FD0` | `vload` | next block of the open file into memory (`lataa`, `src/disk.asm`): `load` and the return of the compiler |
| `$0FD2` | `vlend` | loading ended or was interrupted |
| `$0FD4` | `vadd` | floating point sum. `X` = top of the stack, the numbers are at `X-2` and `X-1`, `A/Y` = the routine in the BASIC ROM (`farith`, `src/main.asm`) |
| `$0FD6` | `vsub` | floating point difference, likewise |
| `$0FD8` | `vmul` | floating point product, likewise |
| `$0FDA` | `vdiv` | integer division: `t1:t0 / t3:t2` -> `t1:t0`, remainder `r3:r2` (`src/intmath.asm`) |
| `$0FDC-$0FED` | | free for new vectors |
| `$0FEE-$101D` | `SYS_...` | services that libraries call (`lib/sys.inc`). These are not replaced |

The locations of the vectors from `$0FD0` on do not change.

## Example
A module does not write to the vectors itself but gives the system a table. This complete module changes the border color for every block read from
disk:

```asm
; export = l_blink
!source "lib/sys.inc"
l_blink lda addr                ; p = the function of the module, the system does the rest
        sta p
        lda addr+1
        sta p+1
        jmp SYS_MOD             ; the value of the call is the function
addr    !word module

        !word module-BASE+$8000 ; tells the collector where the object starts. Always just before the function
module  !byte 0, 0, OP_PNONE, OP_RET    ; a function that returns None
        !word IDENT             ; the system build the module was made for
        !byte <vload            ; table: low byte of the vector and new address, several pairs if needed
prev    !word block             ; when attached, this holds the previous value of the vector
        !byte 1                 ; an odd byte ends the table

block   inc $d020
        lda prev                ; continue to what was in the vector before
        sta jump+1
        lda prev+1
        sta jump+2
jump    jmp $ffff
libtab
```

As the file `lib/blink.asm` it goes on the disk with the other libraries. It is used like any other module:

```python
blink = load("blink")()     # on
load("hamurabi")
del blink                   # off at the next garbage collection
```

## Rules
- **Removing and moving is the system's job.** The collector detaches all modules, moves the objects, corrects the modules' own addresses and
  attaches again those that are still referred to. When the last one goes, the vector has the system's own routine again.
- **There can be four modules at a time,** the fifth gives a `MemoryError`. If two replace the same vector, the one attached last is in effect and
  gets the address of the previous one in its table. They can be removed in any order. Calling the same module again does not attach it twice.
- **Do not call code that allocates memory** (`jsr`), because the collector can move the module from under the return address. Jump to it last
  (`jmp`).
- **Bank:** `vload` and `vlend` are run with `$01` = `$36` (Kernal and I/O visible), the others with `$34` (only RAM).
- The file works only with the system build it was made for, otherwise you get an `OSError`. `make` always builds the libraries again.
- `tests/vectors.py` builds and runs the example above from this page.
