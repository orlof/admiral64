# Architecture

How Admiral is built, how fast it is and where it came from:

1. [The big picture](#the-big-picture)
2. [Techniques](#techniques)
3. [What things cost](#what-things-cost)
4. [Comparison with BASICs](#comparison-with-basics)
5. [History](#history)

## The big picture

![Architecture: disk, heap, system RAM, ROMs and chips](images/architecture.svg)

Source text is compiled to bytecode on the machine, one top-level statement at a time, and a virtual machine runs it. Text, bytecode, data, machine
code libraries and the modules of the core are all objects in one heap, and one garbage collector moves and frees them. The compiler itself lives at
the top of the heap and gives its place away when a program needs it.

The exact addresses are in the [memory map](Memory.md#memory-map) and the files in [source code](Development.md#source-code).

## Techniques

| Problem | Technique | Source |
|---|---|---|
| Expressions | Pratt parser (precedence climbing) | `front.asm` |
| Code generation | single-pass compiler without a syntax tree, forward jumps by backpatching | `front.asm`, `peep.asm` |
| Execution | stack-based bytecode, self-modifying fetch loop in the zero page, superinstructions | `main.asm`, `fast.asm`, `fast2.asm` |
| Values | tagged three-byte values in parallel arrays, sign in the type tag | `main.asm` |
| Large integers | 17-bit integers that are promoted to floats and demoted back | `main.asm`, `intmath.asm` |
| Memory | tracing mark-compact garbage collection, sliding (LISP 2 style) | `gc.asm` |
| Dictionaries | sorted array and binary search | `dict.asm` |
| Lists | dynamic array that grows by half; `sort()` is Shellsort | `objects.asm` |
| Names | interned to one byte, conservative collection of unused names | `names.asm` |
| Inner functions | variables of the outer function read from its live stack frame | `main.asm` |
| Exceptions | stack of handlers | `errors.asm` |
| Fast multiplication | quarter-square tables | `qmath.asm`, `qmath2.asm` |
| Square root | digit-by-digit method, correctly rounded | `qmath.asm` |
| Random numbers | X ABC generator | `romfn.asm` |
| Saving values | object graph serialization | `image.asm` |
| Optional system parts | vectors that a module takes over; an overlay for the compiler | `mem.asm`, `module.asm` |
| Machine code in a moving heap | relocation table, applied lazily at the call | `mc.asm` |
| Lines | Bresenham's algorithm, specialized loops, pixels combined by byte | `hiline.asm`, `mcline.asm` |
| Fast loading | timed two-bit serial protocol, code in the drive | `qdisk.asm`, `drive.asm` |

### Compiler
**Pratt parser.** Every binary operator has a priority in a table: comparisons 4, `|` 5, `^` 6, `&` 7, shifts 8, `+ -` 9 and `* / // %` 10. One
routine reads an operand and then takes operators for as long as they bind at least as tightly as its caller asked. `not`, `and`, `or` and
`a if c else b` are handled above it by recursive descent.

**One pass, no syntax tree.** The parser writes bytecode as it reads tokens. A jump forward does not know its target yet, so the unfilled operands
form a linked list through the code itself, and the list is filled when the target is reached (backpatching). In conditions `and` and `or` become
jumps and leave no value behind. Two places look at the text more than once: the body of a function is scanned first to find its local names, and
`a if c else b` is compiled again when the `if` turns up after `a`.

**Position-independent bytecode.** Jumps are relative, so the garbage collector can move code while it runs. A table of address and line deltas after
the code gives the line numbers of errors and costs nothing during normal running.

### Virtual machine
**The fetch loop** is in the zero page, in the place of the CHRGET routine of BASIC. It modifies itself: the bytecode pointer is the operand of an
`lda`, and the opcode is the low byte of an indirect `jmp` to the opcode table. Fetching and dispatching an opcode takes 19 cycles, and 3 more for the
jump back to the loop.

**Values** are three bytes: type, low and high byte. The value stack and the globals are three parallel arrays, so one index register reaches a whole
value. Integers, booleans, `None` and strings of one character fit in the value itself and take no heap.

**Superinstructions.** The two most useful patterns are single opcodes: the end of a counting `for` loop, and a comparison followed by a jump. A
constant operand is combined with addition at compile time (peephole optimization). A larger set of combinations was measured and removed: it was
faster but took 1.7 kB more memory.

### Integers that become floats
The type byte of an integer is `$00` or `$ff`, which is also its sign. An integer therefore has 17 bits, -65536...65535, and covers both addresses and
negative numbers. The type codes of other values are chosen so that adding two type bytes shows from one result whether both were integers and whether
the sum still fits. Adding two integers takes 61 cycles after the dispatch.

When the result does not fit, it becomes a long integer, which is a five-byte float of the BASIC ROM with a type tag of its own. Its mantissa has 32
bits, so long integers are exact up to 32 bits. When a later result fits in 17 bits again, it turns back into a short one. There is no separate
long integer arithmetic at all: the float routines do that work.

### Garbage collection
The collector is a tracing **mark-compact** collector that slides the live objects together, in the style of LISP 2:

1. **Mark** everything that can be reached from the globals and the value stack.
2. **Compute** the new address of each live object into its header.
3. **Update** all references to the new addresses, including return addresses into bytecode.
4. **Slide** the objects, keeping their order.

After that the free memory is one block, and allocating is only a subtraction and a comparison.

- **No memory is reserved for marking.** The mark stack uses the free part of the value stack. If it overflows, the object is only flagged, and
  the heap is scanned again for flagged objects. The predecessor of this system had no mark stack at all: it used the pointer reversal of
  **Deutsch, Schorr and Waite**, which keeps the way back in the objects themselves. That was also tried here
  and measured: marking became 5-34 % slower and a whole collection 1-13 % slower, and the code grew by 49 bytes. An explicit stack is cheaper per
  container, and even a full one costs only a few scans of the heap.
- An object has four bytes of overhead: its size and room for the new address.
- A pause is under 0.1 s when there are few objects, and at most about 4.5 s when the heap is full of small ones.
- The tests also run with a build where every allocation starts a collection. That finds pointers that were not updated.

### Data structures
**Dictionaries** are sorted arrays of key and value pairs. The search is a binary search whose step is halved each round, with direct comparison for
integers and strings. There are no empty slots as in a hash table and no hash values to calculate, and iteration is always in key order. The price is
adding a key: the pairs after it have to move.

**Lists** get room for half as many items again when they fill up, so `append` is fast on average. `sort()` is Shellsort: it needs no extra memory, but
items that compare equal do not keep their order.

**Names** are replaced with one byte when a program is read. When all 253 are in use, the names that no value and no code refers to are freed. The code is
scanned without decoding it, so a chance match can keep a name but never free one that is needed.

**Inner functions** can only be called, not passed on as values. The outer function is therefore always running, and its variables can be read directly
from the stack: no closure objects are needed. It costs about 0.14 ms more than a local variable.

### Programs are values
A string can be called. `load("hamurabi")()` reads the text of a program from disk and runs it. If the text is a single `def` without a name, the
call behaves like a function: it is compiled on the first call, and the bytecode is cached until memory runs out. This is how an object with
methods can be saved to disk: a function cannot be saved, but its text can.

A `bytearray` can also be called, and then it is 6510 machine code. The same syntax thus runs source text, compiled functions and machine code. `save`
follows the references of a value and writes the whole object graph, so shared parts stay shared and cycles work. `load` reads the objects
straight into the heap and corrects their addresses.

### Modular core
The system is divided into parts that need not be in memory all the time:

| Part | Size | How it is connected |
|---|---:|---|
| Compiler | 7 kB | overlay at the top of the heap; read back from disk when it is needed again |
| `qmath`, fast math | 5.5 kB | takes over the opcodes and vectors of arithmetic |
| `qdisk`, fast loader | 0.4 kB | takes over the vector that reads a block |
| `edit`, the editor | 1.8 kB | a library |

A module lives for as long as a variable refers to it. `del qmath` puts the original routines back at the next collection. You can write your own:
[Modules](Modules.md).

**Machine code libraries** (`hires`, `mc`, `vic`, `sprites`, `sound`, `status`) are heap objects too, and the collector moves them. Each has a table of the
addresses inside its code. The call compares the present address with the one the code was last corrected for and applies the table only if the
library has moved. Libraries can therefore use plain `jsr`, tables and self-modifying code.

### Fast math
`qmath` multiplies with **quarter squares**: `a*b = (a+b)²/4 - (a-b)²/4`. The squares are in 2 kB of tables, so an 8 x 8 bit product is two table look-ups
for each byte of the result, about 45 cycles. For floats the high byte of one product and the low byte of the next are added in the same carry chain,
an idea by Repose from the [multiply_test](https://github.com/TobyLobster/multiply_test) collection.

The results are the same as those of the BASIC ROM to the last bit, except that `sqrt` is more accurate. Average cycles of the routine alone:

| Routine | BASIC ROM | `qmath` |
|---|---:|---:|
| multiply | 1550 | 750 |
| divide | 2290 | 1880 |
| `sin` | 24,400 | 13,000 |
| `exp` | 21,200 | 10,000 |
| `log` | 20,400 | 11,400 |
| `tan` | 47,400 | 25,100 |
| `sqrt` | 47,800 | 3000 |

The ROM calculates `sqrt` with a logarithm and an exponential. The module finds the root one bit at a time with additions and shifts.

### Graphics
Lines use **Bresenham's algorithm**. The `hires` library has separate loops for horizontal, gentle and steep lines, and the drawing instruction is
patched into the loop. Pixels of the same byte are collected and written together; inside a byte, a step of a gentle line without a row change takes 9
cycles. A line from corner to corner of the hires bitmap takes 24 ms, where the first version took 134 ms.

### Fast loading
`qdisk` makes loading from a 1541 about three times as fast as the Kernal does.

- **Two bits at a time.** A byte is sent as four pairs on the CLK and DATA lines, 11 cycles apart, with no handshake in between. The C64 reads the lines in
  a window of four cycles and avoids the raster lines where the VIC stops the processor, so the screen stays on.
- **The interleave of the disk sets the limit.** A block must be sent in 28 ms, or the next sector has already passed the head and the drive waits for a
  whole turn. A block takes 25 ms.
- **The drive loads its own part.** The 244 bytes of drive code are a file that the drive reads into its own memory with the `&` command of its
  DOS, so they take no room in the heap.
- Every block has a checksum. When something goes wrong, and on drives other than the 1541 family, the file is read with the Kernal.

Startup takes 18 s instead of 56 s, and `hamurabi` (20 blocks) loads in 3.7 s instead of 13.7 s.

## What things cost
Processor cycles of a whole statement, measured in a loop of 2000 rounds in the project's own emulator. Reading the variables and storing the result
are included, the loop is not. All variables are global. 1000 cycles are about one millisecond; with the screen on, the VIC takes some 6 % more.

| Statement | Core | With `qmath` |
|---|---:|---:|
| `r = a` | 145 | 145 |
| `r = a + 5` | 215 | 215 |
| `if a < b: pass` | 263 | 263 |
| `r = a + b`, integers | 304 | 304 |
| `r = ba[50]`, `bytearray` | 381 | 381 |
| `r = l[2]`, list | 429 | 430 |
| `r = c * e`, both under 256 | 577 | 349 |
| `r = a % b`, integers | 781 | 535 |
| `r = f(a)`, `def f(n): return n` | 564 | 564 |
| `r = x + y`, floats | 1037 | 984 |
| `r = x * y`, floats | 1904 | 1436 |
| `r = x / y`, floats | 3346 | 2379 |
| `r = d.name`, 3 keys | 1121 | 1121 |
| `r = big[150]`, 200 keys | 1618 | 1628 |
| `r = sin(x)` | 24,452 | 13,481 |
| `r = sqrt(x)` | 49,518 | 3636 |

## Comparison with BASICs
The same work in seconds on a PAL machine without loading, compilation included for Admiral (`python3 bench/compare.py`):

| Program | BASIC V2 | Integer BASIC | Admiral | Admiral + `qmath` |
|---|---:|---:|---:|---:|
| `sieve` | 3295 | 385 | 267 | 267 |
| `mandelbrot`, 79 columns | 1567 | 139 | 187 | 167 |
| `fibo` | 60 | 8.3 | 2.6 | 2.6 |
| `nrl` | 41 | 14.8 | 11.2 | 10.5 |
| `neuron` | 32 | - | 21 | 14 |

- BASIC V2 and Admiral were run in the project's own emulator with the screen on. The time of Admiral is the median of seven memory positions.
- **Integer BASIC is calculated, not run on a C64.** It is `int` from the 6502BIOS repository, and the cycles of its 6502 build have been converted
  to seconds (917,000 free cycles per second after the share of the VIC and the interrupt). Printing to the screen is not included: 1-2 s in
  `mandelbrot`.
- `mandelbrot` has 79 columns for all, because the figure of `int` is for that; the program on the disk draws every other one.
- The BASICs have no local variables, so there `fibo` is a `GOSUB` with its own stack in arrays. The numbers of `int` end at 32767, so its `nrl`
  calculates the sum in two parts. It has no floats or `exp`, so `neuron` is missing.

Admiral is faster than BASIC V2 in all five: 23 times in `fibo`, which is all function calls, but only 1.5 times in `neuron`, where the BASIC ROM
calculates the floats for both (2.3 times with `qmath`). Integer BASIC knows only 16-bit integers. Its calculated time is better in `mandelbrot`, which
is almost pure integer arithmetic, and Admiral is faster in the other three.

## History
*By the author.*

**2012: DCPU-16.** Development started 14 years ago, when I published the first version of [Admiral](https://github.com/orlof/dcpu-admiral) for the DCPU,
the fictional computer of the game 0x10c. It was already a Python-like language with a shell and an editor on the machine itself.

**Many versions for the 6502, none released.** I started a 6502 version at that same time, and over the years it grew into several versions. All of
them stayed unpublished. I was not satisfied with their usability or speed, and they had bugs that I could not track down. The way programs were run
went through three stages:

1. **Direct interpreter.** The first version had no intermediate form at all: the lexer fed tokens straight to the parser, which executed them. This left
   the maximum amount of memory free for programs, and I still like the purity of this version. The truth is, however, that it was slower than BASIC V2.
2. **Token stream.** In the second version I sped up the lexer by caching the token stream of code that had been run once, in binary form. The parser then
   executed this stream directly. It ran up to twice as fast as the first version and about 1.3 times as fast as BASIC V2. It could also run two
   Admiral consoles at the same time with pre-emptive multitasking.
3. **Bytecode.** In the last version the parser was split into two parts, a compiler and an executor. The compiler translates the token stream into
   bytecode, and the executor runs it. This is the version you are reading about.

The same two programs in all three, as speed compared with BASIC V2:

| Version | `fibo` | `mandelbrot`, 79 columns |
|---|---:|---:|
| Direct interpreter | 0.9 | 0.6 |
| Token stream | 1.3 | 1.3 |
| Bytecode | 23 | 8 |

The first two rows are cycles counted in a simulator without the screen, the last one is from the table of seconds above.

**2026: finished with AI.** All the earlier 6502 versions grew from my original one, in which I wrote every line of assembly by hand. This year I
decided to try finishing Admiral with the help of AI. At last my dream of a Python-like language for the C64 passed my own quality bar. Two insights
from the AI mattered most:

1. **Bytecode instead of a token stream.** The step from the second stage to the third made the same two programs 17 and 7 times as fast.
2. **Short integers, with floats as the long ones.** The AI replaced long integers with short ones and used floats as the long integers. Shorter code
   gave fast word-sized arithmetic, integers that work and automatic conversion to floats. I think that was ingenious.

Smaller improvements were fixing a few bugs that had been really hard to find, and adding the fast disk loader.

**What was left out.** The core of the bytecode version needs so much memory that pre-emptive multitasking had to be dropped. Choosing between programs
that run many times faster and multitasking was hard. In the end the bytecode version felt architecturally more elegant, and multitasking was perhaps
more of a boost to my own ego than something really useful :-)
