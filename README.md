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

 - an interactive shell that is itself an Admiral program on the disk (`sh`, imported at boot — edit it to change the prompt or add startup commands); the kernel supplies the line editor and history recall (`INPUT(prompt [, hist])`), the shell does the rest (auto-printing of expressions, `_`, `HIST`; BASIC-style `PRINT X,` suppresses the newline),
 - a Python-inspired language with dynamic typing, first-class strings-as-functions, and `me`-bound methods inside dicts,
 - a gap-buffer text editor (`IMPORT "EDIT"`, then `EDIT(s)` from any task) for writing programs without leaving Admiral,
 - a 1541 floppy filesystem with object-graph `save()` / `load()`,
 - 32-bit signed integers (two's-complement, wraparound on overflow), 48-bit floats, lists, tuples, dicts, booleans, and `None`,
 - string escapes `\n` `\r` `\t` `\\` `\"` `\'` `\0` `\xNN`, the letter in either case — `\N` and `\X4A` are what the unshifted keyboard types; `HEX(255)` gives `0XFF`, upper case like everything else on the screen and readable back as a literal,
 - a mark-and-sweep garbage collector for the dynamic heap,
 - native 6510 extensions via `call()` — drop to machine code for inner loops (see [EXTENSIONS.md](EXTENSIONS.md)),
 - hi-res (320×200) and multicolor (160×200) bitmap graphics via a `BITMAP()` memory-mode switch plus on-disk drawing libraries (`hires`, `mc`, `text`) loaded as ready-to-use dicts,
 - preemptive multitasking (up to four tasks) with `SPAWN()` and list-backed channels (`SEND` / `RECV` / `SLEEP`) — see below,
 - consoles: fullscreen text screens, one per task (like Linux virtual consoles), switched with CTRL+C= — see below.

Everything is written in 6510 assembly and assembles into one ~26 KB `admiral.prg`. There is no operating system underneath — Admiral *is* the operating system once it loads.

<h6>The shell</h6>

There is no kernel prompt: at boot the kernel does the equivalent of `IMPORT "SH"` and runs the shell it finds in `SYS["SH"]` — `examples/sh.admiral`, thirteen short lines of `INPUT` + `EXEC` (184 bytes). Replace the `sh` file on the disk to change it. What the kernel provides underneath:

 - `INPUT(prompt [, hist])` — the line editor, as any program uses it. The optional `hist` is a list of strings that UP/DOWN recall (newest last); without it the keys do nothing. The shell appends each line to the global `HIST` itself, so the history is a plain list you can print, clear or save, and it survives an error.
 - `EXEC(src)` — runs `src` in the global scope and returns the last value (`NONE` for statements). The shell prints a non-`NONE` result and binds it to `_`, an ordinary global name.
 - `NONE` is a value like any other: `X = NONE` binds `X` (and shadows an outer `X` inside a function); `DEL X` unbinds it. Reading an unbound name is `?ERR 0B`. A missing dict key or attribute still reads as `NONE`.
 - After an error (`?ERR XX`) the kernel runs the shell again: task 0 takes `SH` from its global scope first (so `SH = LOAD("MYSH")` switches shells for the session), then from `SYS`. A spawned task is restarted only if it bound `SH` in its own scope. A shell that crashes before it reads a key is not retried; task 0 then prints `?SH`, waits for a key and reboots — which is also what happens when the disk in the drive has no `sh` (`BITMAP()` re-imports from whatever disk is in).
 - `EXIT()` in task 0 ends the running shell and starts it afresh, silently; globals are kept.
 - Don't use `SH` as a variable name in the global scope: the restart would try to call it.

<h6>The language, briefly</h6>

Python's shape with PETSCII upper case: indented blocks, `IF` / `ELIF` / `ELSE`, `WHILE`, `FOR X IN seq`, `BREAK`, `CONTINUE`, `RETURN`, `PASS`, `DEL`, `PRINT`. A function is a string, called with keyword arguments: `F = "RETURN X * 2"`, then `F(X=21)`.

 - One statement per line, or several with `;` between them — `A = 1; B = 2`. After a `:` the rest of the line is the body, `;` included: `IF X: A = 1; B = 2`. Anything else left on the line after a statement is a syntax error.
 - Assignments chain (`A = B = 0`, `O.X = L[0] = 5`) and unpack (`A, B = B, A`); `+=` and the other `op=` forms work on names, attributes and elements. `=` is not allowed in a condition: `IF A = 1:` is a syntax error (write `==`).
 - `X IN C`, `X NOT IN C`, `IS`, `IS NOT`, `AND` / `OR` (short-circuit), `NOT`. Numbers compare by value whatever their type: `1 == 1.0`, `TRUE == 1`, `2 < 2.5`, `1.0 IN [1]` — and a dict has one entry for the keys `1`, `1.0` and `TRUE` (it keeps the key it was first given). Comparisons do not chain: `A < B < C` is a syntax error, write `A < B AND B < C`. `IS` compares identity, which is of use for containers, `NONE`, `TRUE` and `FALSE` only: two equal numbers or strings are usually different objects.
 - `/` between two integers is integer division (`7/2` is `3`, `7/2.0` is `3.5`); integers wrap at 32 bits, floats do not. A float always shows as one — `6/2.0` prints `3.0`, a large or small one with an exponent (`1E+10`) — and is not accepted as an index, whole number or not.
 - `DEL` removes a name (`DEL X`), an attribute or key (`DEL O.A`, `DEL D[K]`) or a list element (`DEL L[I]`, `DEL O.ROWS[-1]`).
 - Dicts are written `<"A": 1, "B": 2>` and double as objects: `O.A` reads the entry `"A"` — from `O`, or failing that along the prototype chain (the dicts linked under the key `"^"`: `P.CREATE()` makes an object whose prototype is `P`, and `<"^": P, ...>` writes one out) — while `O["A"]`, `IN`, `KEYS()` and `LEN` see `O`'s own entries only. Any word may follow the dot (`O.IN`, `O.PRINT`), and a string called as `O.F()` gets the dict as `ME`. A key or attribute that is not there reads as `NONE`. `FOR K, V IN D` walks the entries as (key, value) pairs.
 - Builtins come first and cannot be shadowed: `LEN(X)` is the builtin even when a variable is called `LEN`, and `O.KEYS()` is the dict method even when `O` has an entry `"KEYS"` (`LEN` and `O.KEYS` without the call read the variable and the entry).
 - A string function has no parameter list: an argument that is not passed is looked up like any other name, so a global of the same name is used if there is one. An assignment inside a function always makes a local — `G += 1` reads the global `G` and binds a local one.
 - A tuple of one element is written and shown with a comma: `(9,)`.
 - `STR(X)` is the text `PRINT` shows; `REPR(X)` quotes a string, the way a container shows its items: `['A',1]`. A container that contains itself, or one nested more than about 25 levels deep, shows as `[...]`.
 - Methods. Strings: `S.UPPER()`, `S.LOWER()`, `S.FIND(SUB [, START [, END]])` (the position, or `-1`), `S.SPLIT()` (the words: the runs between spaces and line ends — `\r` or `\n`) and `S.SPLIT(SEP)`, `S.REPLACE(OLD, NEW)`, `SEP.JOIN(LIST)` (a list or tuple of strings), `S.STARTSWITH(P)`, `S.ENDSWITH(P)`, `S.ISALPHA()`, `S.ISDIGIT()`. Lists: `L.APPEND(X)`, `L.POP()`, `L.INSERT(I, X)`. Dicts: `D.KEYS()`, `D.VALUES()`, `P.CREATE()`.
 - `RETURN` outside a function ends the program; `BREAK` and `CONTINUE` outside a loop are syntax errors. `RETURN` takes a value, not an assignment (`RETURN A = 5` is a syntax error). `TRY`, `EXCEPT`, `FINALLY` and `RAISE` are reserved words with nothing behind them yet.

<h6>Multitasking and channels</h6>

`SPAWN(F)` starts the callable string `F` as a new task and returns at once. Up to four tasks run round-robin: the jiffy IRQ asks for a switch about ten times a second and the interpreter honours it at the next statement boundary, and a task blocked on the keyboard yields to the others. Each task has its own scope, stacks and cursor; the heap is shared.

Scopes are isolated, so values are passed explicitly — except for the system dict `SYS`, which every task sees:

 - `IMPORT "NAME"` loads the disk library `NAME` into `SYS` unless it is already there. A name not found in a task's own scopes is looked up in `SYS` last, so after `IMPORT "EDIT"` every task can call `EDIT(...)`, and all of them share one copy. Assigning `EDIT = ...` in a task only shadows it there; `DEL SYS["EDIT"]` drops the shared copy. Share stateless services this way and `LOAD()` private copies of anything with mutable state.

 - `SPAWN(F, ENV)` — the dict `ENV` becomes the task's global scope as is. The parent keeps its reference, so everything in it is shared with the task.
 - `SEND(Q, X)` — appends `X` to the list `Q`.
 - `RECV(Q)` — removes and returns the first element of `Q`, blocking (without consuming time slices) while it is empty. RUN/STOP (or `KILL`) breaks a wait that nobody will ever satisfy.
 - `SPAWN()` returns a result channel: the value of the task's last statement, or of its `RETURN`, is sent there when the body ends, so `RECV(T)` joins the task. A task that dies with an error sends the negated error code instead (`-2` for a division by zero), so a join never hangs.
 - `SLEEP(N)` — blocks for `N` jiffies (1/60 s) without consuming time slices.
 - `YIELD()` — gives the rest of the current slice away.
 - `KILL(T)` — asks the task whose result channel is `T` to stop: it breaks (error 8, `BREAK`) at its next statement, even out of a `RECV`, a `SLEEP` or a key wait on a hidden console, and `RECV(T)` then returns `-8`. The task ends even if it runs a shell (see the `SH` restart above). A `T` of a task that already ended is ignored.
 - `TASKS()` — a list with one entry per task slot: the result channel of each active spawned task, `NONE` for a free slot and for task 0 (which has no channel). `KILL(TASKS()[2])` ends task 2.
 - `EXIT(V)` — ends the running task at once, from any depth: `V` (default `NONE`) is sent to its result channel as if the body had returned it, and its console closes. In task 0, `EXIT()` ends the running shell and starts it afresh, silently. Unlike an error, `EXIT` in a spawned task never restarts `SH`.

```
Q = []
D = []
SPAWN("WHILE 1:\n  SEND(D, RECV(Q) * 2)", <"Q": Q, "D": D>)
SEND(Q, 21)
RECV(D)                    # 42
```

<h6>Consoles</h6>

A console is a fullscreen text screen of its own, like a Linux virtual console. Every task prints on one: at boot there is only console 0, the shell's, and a spawned task prints on its parent's console until it opens its own.

 - `CONSOLE()` — gives the running task a console of its own and shows it, blank, with the cursor at the top left (a no-op in a task that already has one). The console is the task: a task has at most one, and it goes away when the task ends.
 - CTRL+C= shows the next console (in task order, wrapping). A hidden console keeps receiving its owner's output in a buffer and comes back exactly as it was left; the screen you leave is kept the same way.
 - Only the owner of the shown console reads the keyboard: elsewhere `INPUT`, `GETC()` and `EDIT` wait, `KEY()` returns `NONE`.
 - RUN/STOP breaks the owner of the shown console only (one press, one task); a task on another console runs on until you switch to it — or `KILL` it from where you are. A task that bound `SH` (like SHWIN) restarts its shell after the break, as task 0 does: RUN/STOP interrupts the running command, `EXIT()` closes the shell.
 - `EDIT` runs on the task's own console (it opens one if needed) and leaves a blank screen behind; the other tasks keep running while you edit.
 - When the shown console's task ends, the next console is shown. Tasks that printed on it move to console 0.

```
T = SPAWN("CONSOLE()\nWHILE 1:\n  PRINT \"TICK\"\n  SLEEP(60)")
                           # the ticker's console shows; CTRL+C= brings this one back
KILL(T)                    # from here, once you are back
```

`T = SPAWN(LOAD("SHWIN"))` opens a second shell on a console of its own; type `EXIT()` there to close it (or `KILL(T)` from the main shell). `BITMAP(TRUE)` is still a machine-wide mode, not a console.

**Atomicity guarantee.** A task switch only happens between statements, never inside one, so every builtin and method call — `SEND`, `RECV`, `APPEND`, `POP`, a subscript assignment — is atomic with respect to other tasks. No locks exist and none are needed for a single statement; an invariant that spans several statements (read, modify, write) is not protected. `FOR X IN Q` while another task appends is safe: the loop re-reads the length every iteration and may see the new items. Channels are plain lists, so an unread channel grows without bound.

<h6>Implementation Principles</h6>

 - "First have fun. Then make it work. Then make it right. Then make it fast."
 - This is, frankly, a toy. It exists for the intellectual fun of squeezing a modern-feeling language into 8-bit constraints and for the joy of wrestling with the 6510. It is **not** a performance-tuned production runtime — large stretches of the code could easily be made 2-5x faster or smaller with a profiler, an AST cache, and a few weekends.
 - Everything written in pure 6510 assembly (KickAssembler syntax).
 - Memory split, rounded:
   - ~50% heap (data + handles, ~33 KB across the upper-RAM gaps)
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
 - Error reporting is minimal. You get a one-byte error code (`?ERR XX`) and a recovery to the prompt; there are no exceptions to catch. In a program of more than one line the line is named too — `?ERR 0B IN 12` is line 12 of the function body (or `EXEC` string) that was running. The codes: `01` out of memory, `02` division by zero, `03` overflow (a float result out of range, `LOG`/`SQRT` of a negative number, `CHR` outside 0..255), `04` lexical (an illegal character, an unterminated string, a malformed number), `05` type (an operand or argument of the wrong type, an unknown method, text that is not a number in `INT`/`FLOAT`), `06` wrong number of arguments, `07` disk, `08` break (RUN/STOP, `KILL`), `09` no free task, `0A` stack overflow, `0B` unbound name, `0C` index (a subscript outside the list/tuple/string, `POP` from an empty list, `DEL` of a key that is not there), `0D` syntax (an unexpected or missing token, two statements on a line without `;`, a positional argument to a string function).
 - Subscripts are checked: `L[I]`, `S[I]` and `L[I] = X` take an integer from `-LEN` to `LEN-1` (negative counts from the end), anything else is error `0C`; slices clip like Python's. `L.INSERT(I, X)` clips too. `TRUE` and `FALSE` count as 1 and 0 in arithmetic. Tuples are immutable and have no methods.
 - A dict literal closes at the first `>` on its own level, so a comparison inside one goes in parentheses (`<"OK": (A > B)>`), and a literal directly followed by `==` needs a space (`<1: 2> == D`).
 - RESTORE pauses everything (red border) until pressed again; that is the only debugger.
 - Bitmap graphics exist (hi-res + multicolor) but switching into them is a `BITMAP()` into a smaller-heap memory config, not a live mode flip. No sprites, no sound, no virtual memory. Just enough to play with the language.
