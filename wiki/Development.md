# Development

## Tools
You need ACME, Python 3.10+, a C compiler and an installation of VICE. From VICE the command line tools `c1541` and `petcat` and the ROM files are
used; the ROMs are not in the repository. `exomizer` is optional: with it the system is packed (115 -> 81 blocks) and loads faster.

| Environment variable | Contents |
|---|---|
| `VICE_BIN` | directory of the VICE programs, default `/Applications/vice-arm64-gtk3-3.10/bin` |
| `C64_ROMS` | directory of the ROM files, by default from the VICE installation |

## Commands

| Command | What it does |
|---|---|
| `make` | builds what has changed and makes the disk `build/admiral.d64` |
| `make run` | the same, and starts the disk in VICE |
| `make test` | tests; `make test T="gfx editor"` runs only some |
| `make bench` | speed comparison with BASIC V2 |
| `make wiki` | publishes the directory `wiki/` to the GitHub wiki |
| `make clean` | removes build files but not disks |
| `python3 tools/run.py program.py` | runs a program in the project's own emulator |
| `python3 tools/profile.py program.py` | shows which system routines the cycles of a program go to |
| `python3 bench/compare.py` | the sample programs and the BASICs, see [Architecture](Architecture.md#comparison-with-basics) |

`save` writes to the same disk the system was started from. When the disk is made again, a changed disk is kept as `build/admiral-<time>.d64`.

## Testing
The tests open no windows: [`tools/emu.c`](../tools/emu.c) is the project's own C64 emulator (6510, banking, raster, timer, real ROMs, drives 8 and
9 as directories of the host). It does not model the processor of the 1541, the timing of the serial bus or sound, so changes to those should be
tried by hand in VICE or on a real machine.

| Test | What it checks |
|---|---|
| `tests/test.py` | runs the others and compares the language tests with CPython |
| `tests/stress.py` | the same programs with a build where every allocation starts a garbage collection, and code and data move during the run |
| `tests/strcall.py`, `tests/texts.py` | calling text |
| `tests/qmath.py` | the fast math module against the BASIC ROM bit by bit (`sqrt` against the correctly rounded root), moving and removing it |
| `tests/fused.py` | random programs against CPython, with and without the module |
| `tests/modules.py` | the compiler making room and coming back |
| `tests/qload.py` | moving and removing `qdisk`, and returning to the Kernal |
| `tests/vectors.py`, `tests/irq.py` | the examples on the pages [Modules](Modules.md) and [Machine code](Machine-code.md) |

`python3 tests/qdisk.py` runs startup and `load` with `qdisk` in VICE (window minimized, sound off) with different drives and with errors. It is not
part of `make test`: every case starts VICE, which takes the focus of the screen. Run it only when startup or disk reading changes, and give the cases
you need (`python3 tests/qdisk.py "load 1541"`).

## Documentation
The source of this documentation is the directory `wiki/` in the main repository, so it changes in the same commit as the code. Links are written so
that they also work in the repository: pages as `Language.md#numbers` and files as `../lib/sound.asm`.

`python3 tools/wiki.py` checks the links. `make wiki` checks them and publishes the pages. Publishing replaces the whole wiki, so do not edit pages in
the browser; if that has happened, publishing stops and tells you.

## Design decisions
- The PRG is the main version. A CRT is an alternative that copies exactly the same system image to RAM; it has not been made yet.
- The user has `$3000-$CFFF` (40 kB), the system is below it at `$0F00-$2FFF` and above it from `$D000` to `$FFFF`. The heap is never under the I/O
  area. A program can raise the lower limit of the heap (`heap`) and get a fixed area in VIC bank 1.
- The compiler is at the top of the heap and makes room when a program needs its place, see [Memory](Memory.md#the-compiler).
- The editor and the fast math module are loaded from disk on request, and deleting the variable frees them.
- `$01`: `$34` normal running (only RAM), `$35` I/O and machine code of programs, `$36` Kernal, `$37` floats of the BASIC ROM.
- Floats are calculated by the BASIC ROM. The fast math module gives the same bits but faster; only `sqrt` is more accurate with it.
- **One shared memory:** source text is an ordinary string, and compiled code is an object in the heap among others. The garbage collector moves and
  frees both. Names are at the start of the memory; unused ones are freed when 253 symbols are in use (`src/names.asm`).
- A value = type, lo, hi. The type `$00/$ff` of an integer is also its sign (-65536...65535); on overflow it becomes a 5-byte number and changes back
  when the value fits again.
- If space allows, the language may get f-strings and simple classes. No generators, decorators or inheritance.

The algorithms are on the page [Architecture](Architecture.md) and the memory map on the page [Memory](Memory.md#memory-map).

## Source code

### The system, `src/`

| Location | Files |
|---|---|
| Always in memory, `$0F00-$2FFF` | `main.asm` virtual machine, `fast.asm` combined opcodes, `module.asm` removing and reading the compiler, `disk.asm` and `files.asm` disk functions, `image.asm` saving and loading values, `lexer.asm` and `names.asm` parts of the compiler |
| `$D000-$DFFF`, under I/O | `gc.asm` garbage collection, `dict.asm`, `strings.asm`, `fast2.asm`, `exec.asm` running text, code objects and line numbers, `peep.asm` combining opcodes |
| `$E000-$FFF9`, under the Kernal | `intmath.asm` integers, `mem.asm`, `objects.asm` strings and lists, `item.asm` items, `repl.asm` prompt, `errors.asm` exceptions, `front3.asm` parts of the compiler |
| Compiler, `$B400-$CFFF` | `front.asm` and `front2.asm` expressions and statements, `func.asm` and `func2.asm` functions, `block.asm` reading blocks, `names2.asm` names |
| Fast math module, in the heap | `qmath.asm` floats, `qmath2.asm` fast versions of opcodes and attaching them; loading is in `lib/qmath.asm` |
| Only at startup | `intro.asm` start screen, initialization and turning `qdisk` on |
| Others | `romfn.asm` rarely needed opcodes, `gfx.asm` lower limit of the heap, display mode, screen and input, `mc.asm` machine code calls, `pyfuncs.asm` functions in bytecode |
| Sources of tables | `ops.txt` opcodes, `tokens.txt` keywords |

### Other directories

| Directory | Contents |
|---|---|
| `lib/` | machine code libraries. `hires` and `mc` are made from the source `draw.asm`, with the lines in `hiline.asm` and `mcline.asm`. The editor is `edit.asm`, the fast loader `qdisk.asm` |
| `boot/` | startup: `boot.asm` loader, `drive.asm` the drive's part, `qdisk.inc` addresses they share |
| `samples/` | the sample programs on the disk |
| `tools/` | `build.py` makes the file `build/admiral.prg`, `makelib.py` the libraries and `makedisk.py` the disk: system, compiler, sample programs and libraries |
| `tests/`, `bench/` | tests and speed measurements |
