# Memory

Everything is in the same heap: data, program texts and compiled code. The garbage collector moves and frees them. The heap is 40 kB,
`$3000-$CFFF`, and it is never under the I/O area.

The compiler is at the top of the heap, and the heap takes its place too when other space runs out. The fast math module is in memory only on
request:

| In memory | Heap, bytes | |
|---|---:|---|
| compiler | 33,792 | the normal state |
| compiler and fast math | 28,342 | |
| fast math | 35,510 | the compiler made room for the program |
| neither | 40,960 | the compiler made room for the program |

About 1.7 kB of these always goes to names and the work area of the compiler, and 448 bytes to [`qdisk`](Disk.md#qdisk-faster-loading) if it is on (the
start screen then shows 40,512 bytes).

## When memory runs out
1. Free some: `del name`, `name = 0`, or everything at once with `reset()`. Remember the libraries and `qmath`.
2. Check `heap`: an area reserved by a program stays reserved after the program ends. `heap(0x3000)` returns it.
3. Put big work in a function, see below.

**A function can use the whole heap,** and so can any other single statement, such as a loop: `def main(): ...` and `main()`. The largest
`bytearray` is about 39 kB, with the fast math module 34 kB. The top-level statements of a program are compiled one at a time while it runs, so when
the variables hold more than 32 kB, the next statement gives a `MemoryError`.

- Variables do not get the last 1.25 kB: when memory is full, there is still room to compile `x = 0`.
- A constant keeps the whole statement in which it was written in memory for as long as the value is used.
- A garbage collection pause is under 0.1 s when there are few objects, and at most about 4.5 s when the whole heap is full of small objects.
- The [status display](Shell-and-editor.md#status-display) of the shell shows the free memory.

## The compiler
After making room, the compiler comes back by itself when it is needed and there is space. It is read from the disk the system was loaded from
(`COMPILER`, about 19 s on a 1541, 4 s with `qdisk`). If the disk is missing or is from another build, the prompt asks:
`insert system disk, press return`. In a program you get an `OSError`.

When the compiler is out and does not fit back, the prompt can only free memory: `reset()`, `del name`, `name = 0` and `heap(0x3000)`. Other lines
give the hint `MemoryError: del name or reset()`. This happens when the variables hold more than 32 kB (27 kB with the fast math module).

## The fast math module qmath
```python
qmath = load("qmath")()     # 16 blocks, 5 kB of heap
del qmath                   # the memory is freed at the next collection
```

`qmath` trades memory for speed: floats, `sin` etc., multiplication and division get faster, nothing else does.

- The results are the same, except for `sqrt`: the ROM calculates it with a logarithm, while the result of the module is always correctly
  rounded. So `sqrt(9) == 3` is `True` only with the module.
- It stays in memory for as long as some variable refers to it and does not make room by itself, so it can be the reason for a `MemoryError`.
  As a local variable of a function it is freed when the function ends.
- The file works only with the same build of the system, otherwise you get an `OSError`.

Its effect on the sample programs is on the page [Architecture](Architecture.md#comparison-with-basics).

## Memory map

| Area | Contents |
|---|---|
| `$02A7-$02FF`, `$0334-$03FF` | [free areas](Machine-code.md#free-memory-areas) for programs |
| `$0400-$07FF` | text screen |
| `$0800-$0EFF` | value stack and globals |
| `$0F00-$2FFF` | system core: opcode table, vectors, services, virtual machine, disk, display |
| `$3000` - lower limit | the program's own area, normally empty; reserved with [`heap`](Graphics.md#reserving-memory) |
| lower limit - `$CFFF` | names, work area and heap. The compiler is at the top, `$B400-$CFFF` |
| `$D000-$DFFF` | garbage collection, dictionaries, string methods, under the I/O area |
| `$E000-$FFF9` | integers, objects, prompt, errors, under the Kernal |
