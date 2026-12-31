# Getting started

## What you need
- A PAL C64 with a 1541 disk drive, or the [VICE](https://vice-emu.sourceforge.io/) emulator. Admiral is also made to work with other drives
  and on NTSC machines, but there the disk is read at Kernal speed.
- To make the disk: [ACME](https://sourceforge.net/projects/acme-crossass/), Python 3.10+ and VICE's command line tool `c1541`.
  [exomizer](https://bitbucket.org/magli143/exomizer/) is optional: with it the system is packed and loads faster.

## Making the disk
```sh
make            # makes the disk build/admiral.d64
make run        # makes the disk and starts it in VICE
```

If VICE is not in `/Applications/vice-arm64-gtk3-3.10/bin`, give its location: `make run VICE_BIN=/path/to/bin`. The other commands are on the
page [Development](Development.md).

## Starting up
```
LOAD"*",8,1
RUN
```

![The start screen](images/start.png)

- Starting takes about 18 s on a 1541. The first file on the disk is a small fast loader, which prints a dot for every four blocks read.
- `NO FAST LOAD, PLEASE WAIT` means that fast loading does not work with the drive (1581, SD2IEC, NTSC machine) or that there was a transfer
  error. The system is then read with the Kernal, which takes about a minute on a 1541.
- `LOAD"ADMIRAL",8` and `RUN` works without the loader. It also takes about a minute, and [`qdisk`](Disk.md#qdisk-faster-loading) is then off.

## First commands
The prompt `>>>` evaluates an expression and shows its value. An empty line ends a block.

```python
1 + 2 * 3
name = "world"
print("hello", name)
for i in range(3):
  print(i, i * i)

[i * i for i in range(10)]
```

The shell on the disk is a nicer prompt, with history, colors and automatic indentation:

```python
load("shell")()
```

The command `help` shows the shell's help and `files` lists the disk, see [Shell and editor](Shell-and-editor.md).

## Running a sample program
```python
load("mcdemo")()        # multicolor picture, any key exits
load("hamurabi")()      # govern Sumeria for ten years
```

A program is an ordinary string. `load` returns it and `()` runs it. RUN/STOP interrupts. All programs: [Examples](Examples.md).

## Your own program
```python
edit = load("edit")     # the editor, from disk
p = edit()              # write a program, F1 returns the text
p()                     # run it
p = edit(p)             # edit it: after an error the cursor is on the line of the error
save("mine", p)         # save it to disk
load("mine")()          # run it straight from disk
```

Turning the power off loses everything that has not been saved.

## Keyboard
Some of Python's characters are missing from the C64 keyboard:

| Character | Key |
|---|---|
| `_` | left arrow |
| <code>&#124;</code> | shift + minus |
| `^` | up arrow |
| `\` | pound |
| `~` | none: bitwise not is `^x` |
| `{ }` | none: a dictionary is written in square brackets, `[1: 2, "a": 3]` |

All differences from Python are on the page [Language](Language.md#differences-from-python).
