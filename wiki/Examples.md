# Examples

The sample programs are on the disk and in the directory [`samples/`](../samples). To start one: `load("sieve")()`. To see its source code:
`load("less")(load("sieve"))`.

## Games and drawing

| Program | What it does | Time |
|---|---|---|
| `hamurabi` | govern Sumeria for ten years; from the BASIC game of 1978 | |
| `balls` | sprites, joystick, a custom charset and screen in bank 1, reserved with `heap`; RUN/STOP restores everything | |
| `cube` | a rotating cube that moves closer and farther away; `mc` mode and double buffering | 7 frames/s |
| `mcdemo` | multicolor demo from Admiral64, 65 lines | 1 s + loading 8 s |
| `sine` | a sine wave and axes in hires mode | |

## Tools

| Program | What it does |
|---|---|
| `shell` | a better command prompt, see [Shell and editor](Shell-and-editor.md) |
| `less` | a text pager for other programs, see [less](Shell-and-editor.md#less-the-pager) |

## Calculation
Times on an emulated PAL machine, the share of loading estimated. The time varies by a few percent (`sieve` up to 15 %) depending on whether an
instruction of the loop falls on the boundary of a 256-byte page.

| Program | What it does | Time | With [`qmath`](Memory.md#the-fast-math-module-qmath) |
|---|---|---:|---:|
| `crunch` | primes 1-1000 by division | 107 s | 91 s |
| `fibo` | fibo(16) with recursion | 3 s | 3 s |
| `mandelbrot` | 39x25 characters with integers | 96 s | 85 s |
| `neuron` | one neuron learns an AND gate in 100 rounds and prints the time, from Admiral64 | 20 s | 14 s |
| `nrl` | 10 x sum 1-1000 | 11 s | 11 s |
| `sieve` | Byte Sieve, 10 iterations | 267 s | 267 s |

![mandelbrot](images/mandelbrot.png)

How fast they are compared with BASIC V2 and Integer BASIC is on the page [Architecture](Architecture.md#comparison-with-basics).
