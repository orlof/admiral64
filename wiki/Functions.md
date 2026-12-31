# Functions

These are always available. The libraries loaded from disk are on the pages [Graphics](Graphics.md) (`vic`, `hires`, `mc`, `sprites`, `sound`),
[Shell and editor](Shell-and-editor.md) (`edit`, `less`), [Disk](Disk.md) (`qdisk`) and [Memory](Memory.md) (`qmath`).

Square brackets mean an argument that can be left out.

## Output and input

| Function | What it does |
|---|---|
| `print(a, b, ...)` | prints the values separated by spaces. `end="..."` replaces the newline |
| `input([prompt])` | reads a line as a string |
| `key()` | the key pressed, or `""`; does not wait |
| `joy([port])` | joystick in port 1 or 2 (default 2). A sum: 1 up, 2 down, 4 left, 8 right, 16 fire |
| `cls()` | clears the screen |
| `at(x, y)` | moves the cursor: column 0-39, row 0-24 |
| `color(text, background, border)` | colors 0-15. `None` or a missing one changes nothing |

## Conversions

| Function | What it does |
|---|---|
| `int(x)` | integer from a number or a string, truncates towards zero |
| `float(x)` | float from a number or a string |
| `str(x)` | the value as a string |
| `chr(n)`, `ord(c)` | PETSCII code to character and back. `chr(13)` is a newline |
| `list([seq])`, `tuple([seq])` | a new list or tuple |
| `bytearray(x)` | `x` zero bytes, or the bytes in a list, for example `bytearray([1, 2])` |

## Sequences

| Function | What it does |
|---|---|
| `len(x)` | length |
| `range([start,] stop [, step])` | numbers; `stop` is not included |
| `min(...)`, `max(...)` | smallest and largest of a sequence or of the arguments |
| `sum(seq)` | sum |
| `sorted(seq)` | a new list in order; the keys of a dictionary |
| `enumerate(seq)` | a list of pairs `(index, value)` |

## Mathematics

| Function | What it does |
|---|---|
| `abs(x)` | absolute value |
| `sin(x)`, `cos(x)`, `tan(x)`, `atan(x)` | angles in radians |
| `exp(x)`, `log(x)`, `sqrt(x)` | `log` is the natural logarithm |
| `random()` | 0 <= x < 1, takes about 0.5 ms. The sequence depends on the moment of the RUN command. A number 1-6 is `int(random() * 6) + 1` |

A power can be calculated as `exp(y * log(x))`.

## Methods

| Type | Methods |
|---|---|
| List | `append(x)`, `insert(i, x)`, `pop([i])`, `remove(x)`, `index(x)`, `sort()`, `reverse()` |
| String | `find(s)` (-1 if not found), `index(s)` (`ValueError` if not found), `split([s])`, `join(seq)`, `upper()`, `lower()` |
| Dictionary | `get(k [, default])`, `pop(k)`, `keys()`, `values()`, `items()` |

`keys()`, `values()` and `items()` return a list. Sorting has no `key` or `reverse` arguments: use `sort()` and then `reverse()`.

## Disk

| Function | What it does |
|---|---|
| `save(name, value)` | saves a value and replaces an old file |
| `load(name)` | returns a saved value |
| `files()` | the contents of the disk as a list |
| `dos(command)` | sends a command to the disk drive |

More on the page [Disk](Disk.md).

## Memory and machine

| Function | What it does |
|---|---|
| `peek(address)` | one byte |
| `peek(start, end)` | an area as a `bytearray`; `end` is not included |
| `poke(address, value)` | writes one byte |
| `poke(address, bytearray)` | writes all the bytes |
| `sys(address)` | calls machine code at a fixed address; the ROMs are visible. No arguments and no value, see [Machine code](Machine-code.md) |
| `heap(address)` | moves the lower limit of the heap and reserves memory for the program, see [Graphics](Graphics.md#reserving-memory) |
| `ticks()` | clock, 1/60 s, 0-65535 |
| `wait([n])` | waits for the end of the frame (50/s, smooth motion) or `n`/60 s |

`poke(0x340, peek(0x2c0, 0x300))` copies sprite shape 3 to shape 0. Moving a kilobyte takes 0.02-0.03 seconds.

## Environment

| Function | What it does |
|---|---|
| `dir()` | the names of your variables and functions as a list. Running a name gives its value: `for n in dir(): print(n, n())` |
| `err()` | the latest error as text, see [Language](Language.md#errors) |
| `reset()` | ends all programs and clears the memory **without asking** |

`reset()` restores the state after startup, and unsaved work is lost. It can be called anywhere, also in a function or in the shell, and it
always ends at the system prompt `>>>`. All variables and libraries are removed, including `qmath` and the shell; only `qdisk` stays, if it is
on. The area reserved with `heap`, the text mode and the Kernal interrupt routine are restored, and sprites and sound are turned off. Colors,
the text on the screen and the contents of the [free memory areas](Machine-code.md#free-memory-areas) are kept. It works even when the memory is
full and the compiler is gone.
