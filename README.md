# Admiral 64

**A Python-like programming environment for the Commodore 64.** Admiral takes the place of BASIC V2: programs are written, compiled, run and saved on
the machine itself. The system is 6510 machine code, and the target is a standard PAL C64 with a disk drive.

**Video:** [what Admiral is, why it was made and how it works](https://youtu.be/J8n5YP8rCRU) (8 min)

| ![Shell](wiki/images/shell.png) | ![Editor](wiki/images/editor.png) | ![Multicolor graphics](wiki/images/mcdemo.png) |
|:---:|:---:|:---:|
| shell | editor | multicolor graphics |
| ![Hires graphics](wiki/images/sine.png) | ![Rotating cube](wiki/images/cube.png) | ![Game](wiki/images/balls.png) |
| hires graphics | rotating cube | sprites and a custom charset |

## Why
This software makes real something I have dreamed of for 15 years: a Python-like language for the C64. And not only a language, but a whole operating
environment, in the same way that BASIC was one on the C64. It should be faster, easier to use and more modern, but also elegant in its architecture, and
make use of what software engineering has learned in almost 50 years.

The fundamental question behind it is this: can we, with the knowledge of today, make a better operating environment for the C64? Or is the technology of
these small classics so unique that only the people of that time, at the leading edge of technology in their own moment, could understand the need and
answer it?

This project is a tribute to all the pioneers who left their mark on the computing of the early 1980s and cleared the way for the generations that
followed: the Internet, smartphones and AI. **C64 Forever!**

*Teppo Koskinen*

## What it looks like

```python
def collatz(n):
  k = 0
  while n != 1:
    n = n // 2 if n % 2 == 0 else 3 * n + 1
    k += 1
  return k

print([collatz(n) for n in range(1, 11)])

p = ["x": 1, "y": 2]            # a dictionary uses square brackets
p.x += 41                       # and works as an object
print(p)                        # ['x':42, 'y':2]

save("point", p)                # any value can be saved to disk
print(load("point").x)
```

A program is an ordinary string, and `()` runs it: `load("hamurabi")()` fetches a game from disk and starts it.

## Features
- **Language:** integers and floats, strings, lists, tuples, dictionaries, `bytearray`, functions and inner functions, list comprehensions,
  exceptions with line numbers
- **A 40 kB heap** with garbage collection. The compiler makes room when a program needs its place, and comes back from disk by itself
- **Tools on the machine:** a shell with history and a status display, a full-screen editor, a text pager
- **Graphics and sound:** hires and multicolor bitmaps, sprites, custom charsets, double buffering, SID, joysticks
- **Fast loading on a 1541:** the system starts in 18 seconds, and a program of 20 blocks loads in under four
- **Machine code:** a `bytearray` can be called, and your own libraries and system modules become part of the language

## Speed
The same program in seconds on a PAL machine:

| Program | BASIC V2 | Admiral |
|---|---:|---:|
| Byte Sieve, 10 iterations | 3295 | 267 |
| Mandelbrot with integers | 1567 | 187 |
| fibo(16) with recursion | 60 | 2.6 |
| 10 x sum 1-1000 | 41 | 11 |
| Neuron with floats | 32 | 21 |

The times were measured in the project's own emulator. Method, Integer BASIC and more figures:
[Architecture](wiki/Architecture.md#comparison-with-basics).

## How it works

[![Architecture](wiki/images/architecture.svg)](wiki/Architecture.md)

A Pratt parser compiles the text in one pass to bytecode for a stack machine. A sliding mark-compact garbage collector looks after a single heap, where
programs, bytecode, data and machine code libraries all live. Integers have 17 bits and turn into floats when they overflow, dictionaries use binary
search, and the fast math module multiplies with tables of quarter squares.

The page [Architecture](wiki/Architecture.md) explains the algorithms with cycle counts, and tells how a language made for the DCPU-16 of the game 0x10c in
2012 [ended up on the C64](wiki/Architecture.md#history).

## Getting started
**[Download the disk `admiral.d64`](https://github.com/orlof/admiral64/releases/latest/download/admiral.d64)** and use it in an emulator or on a real
PAL C64 with a 1541.

To build it yourself, you need [ACME](https://sourceforge.net/projects/acme-crossass/), Python 3.10+ and [VICE](https://vice-emu.sourceforge.io/).

```sh
make                              # makes the disk build/admiral.d64
make run                          # makes the disk and starts it in VICE
make run VICE_BIN=/path/to/bin    # if VICE is not in the default location
```

On the C64, start with `LOAD"*",8,1` and `RUN`. Then try these:

```python
load("shell")()                 # a better prompt; help shows the help, quit exits
load("mcdemo")()                # a drawing, any key exits
load("hamurabi")()              # govern Sumeria for ten years
```

[Getting started](wiki/Getting-started.md) takes you on from there.

## Documentation

| For users | For developers |
|---|---|
| [Getting started](wiki/Getting-started.md): startup and the first program | [Architecture](wiki/Architecture.md): algorithms, speed, history |
| [Language](wiki/Language.md): features, differences from Python, limits | [Machine code](wiki/Machine-code.md): libraries and interrupts |
| [Functions](wiki/Functions.md) and [objects](wiki/Objects.md) | [Modules](wiki/Modules.md): replacing system routines |
| [Shell and editor](wiki/Shell-and-editor.md) | [Development](wiki/Development.md): building, tests, source code |
| [Disk](wiki/Disk.md) and [memory](wiki/Memory.md) | |
| [Graphics, sound and joysticks](wiki/Graphics.md) | |
| [Examples](wiki/Examples.md) | |

## Status
Version 1.0. The language, editor, disk functions, graphics and sound are ready; a cartridge version (CRT) has not been made. The tests (`make test`)
run in the project's own emulator and compare the language with CPython.

## License
[MIT](LICENSE), copyright 2026 Teppo Koskinen.
