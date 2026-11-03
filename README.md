---

<h1>ADMIRAL/C64 - Operating Environment for the Commodore 64</h1>

Admiral is an easy-to-use all-in-one operating environment, ported from its
original DCPU-16 home to the Commodore 64. It requires no toolchains and
comes bundled with an efficient high-level programming language. Admiral's
mix of straightforward design and a few well-chosen architectural tricks
make it a comfortable little playground for scripting and rapid
experimentation on the C64.

---

<i>yes, it's hard to write code with 40 columns and 25 rows...<br>
yes, it's hard to fit IDE, runtime and application software into 64K<br>
...and yes, it's hard to coax a 1 MHz 6510 into running a garbage-collected,
dynamically-typed language at all!<br>

But we did not enlist on this old breadbin because it is fast, but because
it is small.</i>

---

What this is

Admiral64 is a self-hosted environment that boots from a `.PRG` on disk and gives you:

 - an interactive REPL with line editing and auto-printing of expressions (BASIC-style `PRINT X,` suppresses the newline),
 - a Python-inspired language with dynamic typing, first-class strings-as-functions, exceptions, and `me`-bound methods inside dicts,
 - a gap-buffer text editor (`IMPORT "EDIT"`, then `EDIT(s)` from any task) for writing programs without leaving Admiral,
 - a 1541 floppy filesystem with object-graph `save()` / `load()`,
 - 32-bit signed integers (two's-complement, wraparound on overflow), 48-bit floats, lists, tuples, dicts, booleans, and `None`,
 - a mark-and-sweep garbage collector for the dynamic heap,
 - native 6510 extensions via `call()` — drop to machine code for inner loops (see [EXTENSIONS.md](EXTENSIONS.md)),
 - hi-res (320×200) and multicolor (160×200) bitmap graphics via a `BITMAP()` memory-mode switch plus on-disk drawing libraries (`hires`, `mc`, `text`) loaded as ready-to-use dicts,
 - preemptive multitasking (up to four tasks) with `SPAWN()` and list-backed channels (`SEND` / `RECV` / `SLEEP`) — see below,
 - overlapping text windows (`IMPORT "WM"`), each task printing into its own — see below.

Everything is written in 6510 assembly and assembles into one ~30 KB `admiral.prg`. There is no operating system underneath — Admiral *is* the operating system once it loads.

<h6>Multitasking and channels</h6>

`SPAWN(F)` starts the callable string `F` as a new task and returns at once. Up to four tasks run round-robin: the jiffy IRQ asks for a switch about ten times a second and the interpreter honours it at the next statement boundary, and a task blocked on the keyboard yields to the others. Each task has its own scope, stacks and cursor; the heap is shared.

Scopes are isolated, so values are passed explicitly — except for the system dict `SYS`, which every task sees:

 - `IMPORT "NAME"` loads the disk library `NAME` into `SYS` unless it is already there. A name not found in a task's own scopes is looked up in `SYS` last, so after `IMPORT "WM"` every task can call `WM.WINDOW(...)`, and all of them share one copy. Assigning `WM = ...` in a task only shadows it there; `DEL SYS["WM"]` drops the shared copy. Share stateless services this way and `LOAD()` private copies of anything with mutable state.

 - `SPAWN(F, ENV)` — the dict `ENV` becomes the task's global scope as is. The parent keeps its reference, so everything in it is shared with the task.
 - `SEND(Q, X)` — appends `X` to the list `Q`.
 - `RECV(Q)` — removes and returns the first element of `Q`, blocking (without consuming time slices) while it is empty. RUN/STOP breaks a wait that nobody will ever satisfy.
 - `SPAWN()` returns a result channel: the value of the task's last statement, or of its `RETURN`, is sent there when the body ends, so `RECV(T)` joins the task. A task that dies with an error sends the negated error code instead (`-2` for a division by zero), so a join never hangs.
 - `SLEEP(N)` — blocks for `N` jiffies (1/60 s) without consuming time slices.
 - `YIELD()` — gives the rest of the current slice away.

```
Q = []
D = []
SPAWN("WHILE 1:\n  SEND(D, RECV(Q) * 2)", <"Q": Q, "D": D>)
SEND(Q, 21)
RECV(D)                    # 42
```

<h6>Windows</h6>

The window manager is a disk library, not part of the kernel: `IMPORT "WM"`. The desktop is one per system, and so is `ROOT` (it lives in `SYS`).

 - `P = WM.WINDOW(X=5, Y=3, W=20, H=8, T="LOG")` — opens a bordered window (outer rect in screen cells, title `T`) and makes it the current output target; omit `T` for a borderless one. The first window starts the desktop: the screen as it was becomes the fullscreen window `ROOT`.
 - `WM.USE(P=P)` — route `PRINT` and the prompt into `P`; `WM.CUR()` is the current window. Each task has its own current window, and a new task starts in `ROOT`.
 - `WM.AT(P=P, X=0, Y=0)` moves `P`'s cursor (the live cursor only when `P` is your own current window: another task's cursor lives in that task, and `P.R`/`P.C` are read when it next `USE`s `P`); `WM.ATTR(P=P, X=0, Y=0, W=10, F=1)` reverses ten cells of row 0 (`F=2` clears); `WM.CLOSE(P=P)`; `WM.TOP(P=P)` puts `P` on top.
 - `WM.REFRESH()` repaints everything (a window is a dict with `X Y W H T BUF R C O`, so you may edit it and refresh; `O` is the task that opened it, and a task's windows close with it). The focused task's window is white, the rest green; CTRL+C= cycles the keyboard focus and raises the focused task's window. Only the focused task reads keys: `INPUT`, `GETC()` and `EDIT` wait, `KEY()` returns `NONE`. RUN/STOP breaks the focused task only (one press, one task); a background task runs on until you give it the focus.
 - After a focus change, a task's exit or leaving `EDIT` the desktop repaints itself as soon as some task runs a statement or waits for a key (`PEEK(679)` is non-zero while a repaint is pending).
 - **Desktops.** The windows form one desktop; each `EDIT` session gets a fullscreen desktop of its own. CTRL+SHIFT+C= (press C= last) cycles the desktops: the EDIT sessions in task order, then the window desktop (only when some task there can take the keyboard). Other tasks keep running while you edit; their window output waits in the window buffers and appears when the window desktop comes back. Without the window manager `EDIT` stays modal: everything else waits until you leave it.

`UI = LOAD("UI")` adds menus and dialogs on top: `UI.POPUP(T="FILE", I=["LOAD","SAVE"], X=2, Y=2, W=12)`, `UI.ALERT(...)`, `UI.ASK(...)`; `SPAWN(LOAD("SHWIN"))` opens a second shell in a window.

**Atomicity guarantee.** A task switch only happens between statements, never inside one, so every builtin and method call — `SEND`, `RECV`, `APPEND`, `POP`, a subscript assignment — is atomic with respect to other tasks. No locks exist and none are needed for a single statement; an invariant that spans several statements (read, modify, write) is not protected. `FOR X IN Q` while another task appends is safe: the loop re-reads the length every iteration and may see the new items. Channels are plain lists, so an unread channel grows without bound.

<h6>Implementation Principles</h6>

 - "First have fun. Then make it work. Then make it right. Then make it fast."
 - This is, frankly, a toy. It exists for the intellectual fun of squeezing a modern-feeling language into 8-bit constraints and for the joy of wrestling with the 6510. It is **not** a performance-tuned production runtime — large stretches of the code could easily be made 2-5x faster or smaller with a profiler, an AST cache, and a few weekends.
 - Everything written in pure 6510 assembly (KickAssembler syntax).
 - Memory split, rounded:
   - ~50% heap (data + handles, ~30 KB across the upper-RAM gaps)
   - 1 KB software root stack (RS) + 1 KB software frame stack (FS)
   - the rest is interpreter code under $8000
 - Direct one-pass Pratt-parser interpreter — no bytecode, no AST cache. Slow, but compact and obvious.
 - Mark-and-sweep GC handles reference cycles.
 - Floppy `save` / `load` walks the live object graph, so cycles and shared references round-trip safely.

<h6>C64-Specific Tricks</h6>

The C64 hands you 64 KB of address space and then immediately covers most half of it of it with ROM. The interpreter is built around making that ROM appear and disappear at exactly the moments it helps:

 - Steady state keeps BASIC ROM, KERNAL ROM, and the I/O page banked out. The full upper RAM is plain read/write memory for the heap.
 - Floating point is borrowed from BASIC.
 - Disk I/O and keyboard reads are borrowed from KERNAL.
 - I/O page only when we actually need it.
 - The 256-byte 6502 stack carries almost no payload. Admiral has two private software stacks — RS (handle root stack, scanned by GC) and FS (frame stack for calling convention) — living in a per-task block carved from the top of the heap (2 KB + 1 KB for the shell task). The hardware stack only carries 6502 return addresses and the occasional `pha` scratch.

None of this is novel — every C64 demo coder reaches for the same toolbox. The fun is in stacking the tricks together to mimic Python-like language with limited resources.

<h6>Status & Caveats</h6>

This is a personal-fun project, not a polished product:

 - The interpreter is one-pass and could be a lot faster.
 - Integers are fixed 32-bit and wrap on overflow (no arbitrary precision); only division by zero traps.
 - Error reporting is minimal. You get a one-byte error code and a recovery to the prompt.
 - RESTORE pauses everything (red border) until pressed again; that is the only debugger.
 - Bitmap graphics exist (hi-res + multicolor) but switching into them is a `BITMAP()` into a smaller-heap memory config, not a live mode flip. No sprites, no sound, no virtual memory. Just enough to play with the language.
