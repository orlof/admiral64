# Shell and editor

The shell, the editor and the pager are programs on the disk. They use memory only when loaded.

## The system prompt
The prompt `>>>` is always in memory. Left and right, HOME and DEL stay on the line, and typing in the middle pushes the rest to the right.
The other comforts are in the shell.

## Shell
`load("shell")()` starts a better command prompt.

![The shell](images/shell.png)

**A command is just a word, without parentheses.** Everything else is the Admiral language; to see a variable of the same name, use for example
`print(files)`.

| Command | What it does |
|---|---|
| `files` | lists the disk |
| `vars` | your variables and their values, about a line of the start of a large value |
| `help` | help |
| `quit` | back to the system prompt |

| Key | What it does |
|---|---|
| left, right, HOME, DEL | move and delete on the line |
| up, down | history, the last 20 commands |
| CLR | clears the screen, keeps the line |
| RUN/STOP | cancels the line or interrupts the program; the shell goes on |
| F1 | status display off and on |

- A line can have 160 characters.
- A block is indented automatically, and DEL reduces the indentation. An empty line ends the block.
- A block is one item in the history: RETURN brings its lines for editing one at a time. An unfinished line comes back when you browse down
  again. Spaces at the start and end of a line are dropped, in a block only those at the end.
- The colors change with a `color(...)` command typed at the prompt. Color changes made by a program are undone when the program ends, fails or
  is interrupted. After graphics mode the text on the screen has a single color.
- If the output of `files` or `vars` does not fit on the screen, the shell loads [`less`](#less-the-pager) from the disk and shows the list
  page by page. If the disk does not have it or memory is low (below about 6 kB), the lines are printed directly. `less` takes 1.9 kB of memory
  until the next `load` or running out of memory frees it.
- The shell takes about 3.9 kB of memory, of which the status display is 0.5 kB. `quit` and `del shell` free it, and after `quit`, `shell()`
  starts it again. `reset()` removes the shell too.
- When memory is so low that the shell cannot work, you return to the system prompt.

The shell is an ordinary Admiral program, so you can edit it. The readable version is [`samples/shell.py`](../samples/shell.py); on the disk it
is without comments and extra spaces, so that it loads faster.

### Status display
The lower right corner shows the state of the machine, also while a program is running:

- **The word:** `KEY` waiting for a key, `RUN` running, `CMP` compiling, `DSK` disk, `GC` garbage collection.
- **The number** is the unallocated heap, `12K`. It includes the space of the modules, see [Memory](Memory.md). Dead objects are not included
  until a collection has freed them.
- **The bar** is the used heap. It grows to the right, and a collection comes when it is full. An area reserved with `heap` is included.
- **The vertical line** is the end of the bar after the last collection, that is, what survived. If the line moves to the right from one
  collection to the next, memory really is running out. There is no line before the first collection.

The display is on top of the text and cyan, so that it stands out; `poke(0xd02e, color)` changes the color until the next F1. The word changes at
once, the rest is updated twice a second. The shell loads the display from disk when it starts (about 2 s).

The display is an ordinary interrupt routine ([`lib/status.asm`](../lib/status.asm), see
[Custom interrupt routine](Machine-code.md#custom-interrupt-routine)), so you can put your own in its place. When on, it occupies sprite 7 and all
the numbered shapes 0-3 (`shape` and `sprite(7, ...)` turn it off) and slows programs down by about 1 %. In graphics mode and on a custom text
screen it is hidden. F1 and `quit` remove the routine, also your own. Without the file `status`, or when a custom interrupt routine is already
running, the shell starts without the display.

## Editor
```python
edit = load("edit")
p = edit()              # start from nothing
p = edit(p)             # edit a text
```

![The editor](images/editor.png)

`edit(text)` returns the edited text. The editor does not run anything: `p()` runs the program. After an error the cursor is on the line of the
error when the same text is opened again.

| Key | What it does |
|---|---|
| F1 | done, returns the edited text |
| F2, RUN/STOP | cancel, returns the original. If the text has changed, the editor asks for confirmation (Y) |
| F3 | cuts to the end of the line, at the end of the line the newline. HOME F3 F3 cuts the whole line |
| F4 | pastes. Successive cuts are collected (at most 1 kB) |
| F5, F6 | page down and up |
| HOME | start of the line |

- The clipboard is cleared when you leave the editor.
- About 18 kB of text fits in the editor, because the old text stays in memory while you edit. When the text is over about 14 kB, the compiler
  makes room and is read back from disk after editing.
- The editor is 8 blocks on disk and takes 1.8 kB of heap. `del edit` frees it.

## less: the pager
```python
less = load("less")
less(load("balls"))             # source code on the disk
less(chr(13).join(lines))       # a list must first be joined into text
```

| Key | What it does |
|---|---|
| space | next page |
| `b` | previous page |
| up, down | one line |
| HOME | start |
| `q`, RUN/STOP | quit |

The screen shows 24 lines at a time, and a line of more than 39 characters continues on the next one. The number of lines appears on the bottom
line once they have been counted. Anything but a string gives a `TypeError`. `less` is 5 blocks on disk and takes 1.1 kB of heap, 1.9 kB in use.
