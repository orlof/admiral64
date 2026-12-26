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
 - a gap-buffer text editor (`IMPORT "EDIT"`, then `EDIT(s)` in either shell) for writing programs without leaving Admiral,
 - a 1541 floppy filesystem with object-graph `save()` / `load()`,
 - 32-bit signed integers (two's-complement, wraparound on overflow), 48-bit floats, lists, tuples, dicts, booleans, and `None`,
 - string escapes `\N` `\R` `\T` `\\` `\"` `\'` `\0` `\XNN`. **The language has one letter case**, the unshifted keyboard's: keywords, names, the `0X` / `0B` prefixes, hex digits, the `E` of an exponent and the escape letters. Any other letter outside a string or a comment is `?ERR 04` (inside them it is data); `HEX(255)` gives `0XFF`, in unshifted letters like everything else the kernel prints and readable back as a literal,
 - a mark-and-sweep garbage collector for the dynamic heap,
 - native 6510 extensions via `call()` — drop to machine code for inner loops (see [EXTENSIONS.md](EXTENSIONS.md)),
 - hi-res (320×200) and multicolor (160×200) bitmap graphics via a `BITMAP()` memory-mode switch plus on-disk drawing libraries (`hires`, `mc`, `text`) loaded as ready-to-use dicts,
 - two shells, each on a fullscreen console of its own (like two Linux virtual consoles), switched with F7 and time-sliced preemptively — see below.

Everything is written in 6510 assembly and assembles into one ~22 KB `admiral.prg`. There is no operating system underneath — Admiral *is* the operating system once it loads.

<h6>The shell</h6>

There is no kernel prompt: at boot the kernel does the equivalent of `IMPORT "SH"` and runs the shell it finds in `SYS["SH"]` — `examples/sh.admiral`, thirteen short lines of `INPUT` + `EXEC` (184 bytes). Replace the `sh` file on the disk to change it. What the kernel provides underneath:

 - `INPUT(prompt [, hist])` — the line editor, as any program uses it: one line of up to 64 characters that scrolls sideways when it is longer than the row (a `<` over the prompt's last character says there is more to the left). The optional `hist` is a list of strings that UP/DOWN recall (newest last); without it the keys do nothing. What you had typed before the first UP is kept and comes back when you DOWN past the newest entry. The shell appends each line to the global `HIST` itself, so the history is a plain list you can print, clear or save, and it survives an error.
 - `EXEC(src)` — runs `src` in the global scope and returns the last value (`NONE` for statements). The shell prints a non-`NONE` result and binds it to `_`, an ordinary global name.
 - `NONE` is a value like any other: `X = NONE` binds `X` (and shadows an outer `X` inside a function); `DEL X` unbinds it. Reading an unbound name is `?ERR 0B`. A missing dict key or attribute still reads as `NONE`.
 - After an error (`?ERR XX`) the kernel runs the shell again — as it does when the shell's program ends: it takes `SH` from the shell's own global scope first (so `SH = LOAD("MYSH")` switches shells for the session, on that console only), then from `SYS`. A shell that crashes or ends before it reads a key is not run again: `?SH` is printed, and after a key the kernel drops that console's own `SH`, loads `sh` from the disk afresh and runs it. That is also what happens at boot when the disk in the drive has no `sh`: put the right disk in and press a key. The other console is not disturbed by any of this.
 - Don't use `SH` as a variable name in the global scope: the restart would try to call it.

<h6>The language, briefly</h6>

Python's shape with PETSCII upper case: indented blocks, `IF` / `ELIF` / `ELSE`, `WHILE`, `FOR X IN seq`, `FOR I = 1 TO 10`, `BREAK`, `CONTINUE`, `RETURN`, `PASS`, `DEL`, `PRINT`. A function is a string, called with keyword arguments: `F = "RETURN X * 2"`, then `F(X=21)`.

 - One statement per line, or several with `;` between them — `A = 1; B = 2`. After a `:` the rest of the line is the body, `;` included: `IF X: A = 1; B = 2`. Anything else left on the line after a statement is a syntax error. Inside `( )` and `[ ]` a line end is only white space, so a call, a literal or a bracketed expression may run over several lines, indented any way you like.
 - Assignments chain (`A = B = 0`, `O.X = L[0] = 5`) and unpack (`A, B = B, A`; nested too: `A, (B, C) = 1, (2, 3)`); `+=` and the other `op=` forms work on names, attributes and elements. What is unpacked is a list or a tuple with exactly as many items as there are targets (else `?ERR 06`; a string or a dict is `?ERR 05`). In a comma list the names and elements are read once the whole list has been written out, after any calls in it: `T = X, F()` takes the `X` that `F` left behind. `=` is not allowed in a condition: `IF A = 1:` is a syntax error (write `==`).
 - `X IN C`, `X NOT IN C`, `IS`, `IS NOT`, `AND` / `OR` (short-circuit), `NOT`. Numbers compare by value whatever their type: `1 == 1.0`, `TRUE == 1`, `2 < 2.5`, `1.0 IN [1]` — and a dict has one entry for the keys `1`, `1.0` and `TRUE` (it keeps the key it was first given). Comparisons do not chain, and neither do `IN` and `IS` with them: `A < B < C` and `X IN L == TRUE` are syntax errors — write `A < B AND B < C`, `(X IN L) == TRUE`. `IS` compares identity, which is of use for containers, `NONE`, `TRUE` and `FALSE` only: two equal strings or floats are usually different objects. An integer from -16384 to 16383 is no object at all — the value is its own identity, so `5 IS 5` is `TRUE` and `ID(5)` is 11 (`2n + 1`) —, a wider one is an object (`70000 IS 70000` is `FALSE`). Use `==` for numbers.
 - The operators are the ones a C64 keyboard can type. Comparisons: `==`, `<>` (not equal), `<`, `<=`, `>`, `>=`. Bits: `A & B` (and), `A ! B` (or), `A ^ B` (xor), `^A` (not — the same key, in front of a value), `<<`, `>>`; each has its `op=` form, so `A != B` is "or `B` into `A`", not a comparison. There is no `!=` for "not equal", no `|` and no `~`. The arrow-up key is `^`, the arrow-left key `_`, and the pound key is the `\` of a string escape.
 - `/` between two integers is integer division (`7/2` is `3`, `7/2.0` is `3.5`); integers wrap at 32 bits, floats do not. Division rounds down and `%` takes the sign of the divisor, as in Python and for integers and floats alike: `-7 // 2` is `-4`, `-7 % 3` is `2`, `-7.0 // 2` is `-4.0`. An integer power with a negative exponent has no fraction to keep (`2 ** -1` is `0`; write `2 ** -1.0` for `.5`), a shift by a negative count is `?ERR 03`, and unary `-` / `+` take numbers only. A float always shows as one — `6/2.0` prints `3.0`, a large or small one with an exponent (`1E+10`) — and is not accepted as an index, whole number or not.
 - `DEL` removes a name (`DEL X`), an attribute or key (`DEL O.A`, `DEL D[K]`) or a list element (`DEL L[I]`, `DEL O.ROWS[-1]`).
 - Lists and dicts share the square brackets: `[1, 2]` is a list, `["A": 1, "B": 2]` a dict — the `:` after the first item makes it one — and the empty ones are `[]` and `[:]` (the C64 has no `{` `}`). A dict is shown the way it is written. Dicts double as objects: `O.A` reads the entry `"A"` — from `O`, or failing that along the prototype chain (the dicts linked under the key `"^"`: `P.CREATE()` makes an object whose prototype is `P`, and `["^": P, ...]` writes one out) — while `O["A"]`, `IN`, `KEYS()` and `LEN` see `O`'s own entries only. Any word may follow the dot (`O.IN`, `O.PRINT`), and a string called as `O.F()` gets the dict as `ME`. A key or attribute that is not there reads as `NONE`; a prototype chain that leads back into itself (`O["^"] = O`) is `?ERR 0A` once a lookup has to walk it. `FOR K, V IN D` walks the entries in key order, binding key and value; with one target (`FOR P IN D`) each entry comes as a new tuple `(key, value)` — a copy: changing the dict later does not change it.
 - Builtins come first and cannot be shadowed: `LEN(X)` is the builtin even when a variable is called `LEN`, and `O.KEYS()` is the dict method even when `O` has an entry `"KEYS"` (`LEN` and `O.KEYS` without the call read the variable and the entry).
 - A string function has no parameter list: an argument that is not passed is looked up like any other name, so a global of the same name is used if there is one. An assignment inside a function always makes a local — `G += 1` reads the global `G` and binds a local one.
 - Two loops. `FOR X IN C` walks a list, a tuple, a string (its characters) or a dict (its entries: `FOR K, V IN D`). `FOR I = A TO B` counts from `A` up to and including `B`; `STEP S` sets the step, a negative one counts down (`FOR I = 10 TO 1 STEP -1`), and a start already past the end runs nothing. `A`, `B` and `S` are integers, each evaluated once. The counter is an ordinary variable (or `O.A`, `L[0]`): the body may assign to it, which moves the loop, and after the loop it holds the first value past the end. There is no `RANGE`: a list of numbers is built with a loop and `APPEND`, a list of N equal values with `[0]*N`. `TO` and `STEP` are reserved words. The step wraps at 32 bits like all integer arithmetic, so a loop whose end is within one step of the largest (or smallest) integer does not end by itself.
 - A tuple of one element is written and shown with a comma: `(9,)`.
 - `STR(X)` is the text `PRINT` shows; `REPR(X)` quotes a string, the way a container shows its items: `['A',1]`. A container that contains itself, or one nested more than about 25 levels deep, shows as `[...]`.
 - Both C64 character sets, the C64's way. SHIFT+C= switches between upper case + graphics and lower + upper case, as `PRINT CHR(14)` / `PRINT CHR(142)` do from a program, and the choice stays across console and bitmap switches. A byte is the same byte in both sets, only its glyph differs: code is typed without SHIFT and reads in lower case in the second set (`print "Hello"`); SHIFT + letter is another character (`$C1-$DA`) — a graphics character in the first set, an upper-case letter in the second — and belongs in strings only (error `04` anywhere else). `S.UPPER()` shifts the letters and `S.LOWER()` unshifts them whichever set is shown, so in upper case + graphics `"ABC".UPPER()` is three graphics characters, and `S.LOWER()` is the way to fold what a user typed before comparing it. `S.ISALPHA()` accepts both kinds of letter.
 - Methods. Strings: `S.UPPER()`, `S.LOWER()`, `S.FIND(SUB [, START [, END]])` (the position, or `-1`), `S.SPLIT()` (the words: the runs between spaces and line ends — `\r` or `\n`) and `S.SPLIT(SEP)`, `S.REPLACE(OLD, NEW)`, `SEP.JOIN(LIST)` (a list or tuple of strings), `S.STARTSWITH(P)`, `S.ENDSWITH(P)`, `S.ISALPHA()`, `S.ISDIGIT()`. Lists: `L.APPEND(X)`, `L.POP()`, `L.INSERT(I, X)`. Dicts: `D.KEYS()`, `D.VALUES()`, `P.CREATE()`.
 - `RETURN` outside a function ends the program; `BREAK` and `CONTINUE` outside a loop are syntax errors. `RETURN` takes a value, not an assignment (`RETURN A = 5` is a syntax error). `TRY`, `EXCEPT`, `FINALLY` and `RAISE` are reserved words with nothing behind them yet.

<h6>The disk</h6>

One drive: the one Admiral was loaded from (device 8 otherwise). A file holds one object.

 - `SAVE("NAME", OBJ)` writes `OBJ` and everything it refers to — shared references and cycles included — replacing a file of that name. `LOAD("NAME")` gives the object back; `NONE`, `TRUE` and `FALSE` in it are the real ones (`X IS NONE` holds). A program is a string, so `F = LOAD("NAME")` then `F()` runs one, and `IMPORT "NAME"` loads a library into `SYS` once for both shells.
 - `DIR()` is a dict, `[name: blocks]`. `RM("NAME")` deletes a file, `FORMAT()` makes the disk an empty one called `ADMIRAL`.
 - A name is 1 to 16 characters.
 - `DOS(cmd)` sends any DOS command and returns the drive's status code as a number without raising an error: `DOS("R0:NEW=OLD")` renames, `DOS("V0")` validates, `DOS("I0")` initializes, `DOS("")` just reads the status. `DOS()` is the code the kernel read last — after a `?ERR 07` it says why: `62` no such file, `26` write protected, `72` disk full, `74` no disk in the drive, `255` no drive answered.
 - A file that is missing, cut short or not an Admiral object is `?ERR 07`, never a half-loaded object; so is a drive that is switched off (nothing hangs). `SAVE` gathers what it needs before it opens the file: running out of memory leaves the old file as it was.
 - The file format changed in this version (objects are numbered by position, three bytes less a record): files saved by an earlier kernel do not load.

<h6>Two shells, two consoles</h6>

Admiral always runs exactly two tasks, and both are shells: each has a fullscreen text console of its own (like two Linux virtual consoles), its own global scope, its own stacks and cursor. They are equals — the second one is started at boot, on the hidden console, and nothing starts or ends a task later. The heap, the disk and the system dict `SYS` are shared.

 - F7 shows the other console (it is the system's key, as F5 is: no program reads either, and they get through even when the keys typed ahead have filled the keyboard buffer). The hidden one keeps receiving its shell's output and comes back exactly as it was left. The first console is light green on dark green, the second the C64's own light blue on blue — border included — so you can see which shell you are talking to.
 - Only the shell of the shown console reads the keyboard: on the hidden one `INPUT`, `GETC()` and `EDIT` wait (without using any CPU time), `KEY()` returns `NONE`.
 - RUN/STOP breaks what runs on the shown console (error 8), and that shell starts again; the other one runs on.
 - The two are time-sliced: the jiffy IRQ asks for a switch about ten times a second and the interpreter honours it at the next statement boundary. A shell that waits at its prompt on the hidden console, or sleeps, costs the other one nothing.
 - `SLEEP(N)` — waits `N` jiffies (1/60 s; `N` = 0..65535, about 18 minutes at most) without consuming time slices. `SLEEP(0)` just lets the other shell have a turn.
 - `IMPORT "NAME"` loads the disk library `NAME` into `SYS` unless it is already there. A name not found in a shell's own scopes is looked up in `SYS` last, so after `IMPORT "EDIT"` both shells can call `EDIT(...)` and they share one copy. Assigning `EDIT = ...` only shadows it in that shell; `DEL SYS["EDIT"]` drops the shared copy. Share stateless services this way and `LOAD()` private copies of anything with mutable state. `SYS` is also the one place where the two shells can hand each other a value (`SYS["BOX"] = L`).
 - `EDIT` draws on the console of the shell that called it and leaves a blank screen behind; the other shell keeps running while you edit. Its keys: F1 saves (the text is the result), F2 cancels (the result is the text you came with), F3 cuts from the cursor to the end of the line — several in a row collect into one clipboard —, F4 pastes.
 - `BITMAP()` is a machine-wide restart: it wipes the workspace of both shells.
 - After `BITMAP(TRUE)` there is a third thing to look at: the bitmap. It belongs to neither shell — both draw into the same one. F5 shows and hides it over whichever console you are on (what you typed ahead of it is not lost); the keyboard and RUN/STOP stay with that console's shell while the bitmap is up (so a drawing program can read keys, and typing at a prompt is typing blind). F7 from the bitmap goes to the other console. A library's `SHOW()` brings the bitmap up itself when its shell is the one with the keyboard; from the other shell it only selects the mode. An error — a RUN/STOP break too — in the shell with the keyboard brings its console back, so the message is seen.

Start a long job on one console, press F7 and go on working on the other:

```
] LOAD("WTEST")()          # counts for ever; F7 — the other prompt
] 2 + 2                    # ...the counter goes on, hidden
4
```

**Atomicity guarantee.** A switch only happens between statements, never inside one, so every builtin and method call — `APPEND`, `POP`, a subscript assignment — is atomic with respect to the other shell. No locks exist and none are needed for a single statement; an invariant on a shared object that spans several statements (read, modify, write) is not protected.

<h6>Implementation Principles</h6>

 - "First have fun. Then make it work. Then make it right. Then make it fast."
 - This is, frankly, a toy. It exists for the intellectual fun of squeezing a modern-feeling language into 8-bit constraints and for the joy of wrestling with the 6510. It is **not** a performance-tuned production runtime — large stretches of the code could easily be made 2-5x faster or smaller with a profiler, an AST cache, and a few weekends.
 - Everything written in pure 6510 assembly (KickAssembler syntax).
 - Memory split, rounded:
   - ~50% heap (data + handles, ~33 KB across the upper-RAM gaps)
   - per shell a 2 KB software frame stack (FS) + a 512-byte software root stack (RS)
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
 - The 256-byte 6502 stack carries almost no payload. Admiral has two private software stacks — RS (handle root stack, scanned by GC) and FS (frame stack for calling convention) — living in a per-task block carved from the top of the heap (2 KB + 512 bytes for each of the two shells). Both are guarded: a recursion that runs too deep, or a comma tuple of more than about 200 items written out in the source, ends in `?ERR 0A`, not in the neighbour's memory. The hardware stack only carries 6502 return addresses and the occasional `pha` scratch.

None of this is novel — every C64 demo coder reaches for the same toolbox. The fun is in stacking the tricks together to mimic Python-like language with limited resources.

<h6>Status & Caveats</h6>

This is a personal-fun project, not a polished product:

 - The interpreter is one-pass and could be a lot faster.
 - Integers are fixed 32-bit and wrap on overflow (no arbitrary precision); only division by zero traps. Those from -8192 to 8191 cost no memory beyond the two bytes of the variable or list slot that holds them (a list of 1000 is 2 KB); a wider one takes an 8-byte handle. A string of at most two characters (codes 1..127) costs nothing beyond its slot either.
 - A file with a list, a tuple, a dict, an integer or a short string in it that an earlier version `SAVE`d does not `LOAD` any more (the references in the stream were renumbered for the small integers); plain programs and plugins — one string or one code object — are unchanged. `CODE()` blobs and plugins that read an integer argument must take it with `SYS_ARG_INT` now (see [EXTENSIONS.md](EXTENSIONS.md)).
 - Error reporting is minimal. You get a one-byte error code (`?ERR XX`) and a recovery to the prompt; there are no exceptions to catch. `?ERR 09` is the one that is not a program's own doing: the processor ran into a BRK — machine code (a `CODE()` blob, a plugin) went astray. The shell comes back, but memory may have been written over: save what you can and restart. In a program of more than one line the line is named too — `?ERR 0B IN 12` is line 12 of the function body (or `EXEC` string) that was running. The codes: `01` out of memory, `02` division by zero, `03` overflow (a float result out of range, `LOG`/`SQRT` of a negative number, `CHR` outside 0..255), `04` lexical (an illegal character, an unterminated string, a malformed number), `05` type (an operand or argument of the wrong type, an unknown method, text that is not a number in `INT`/`FLOAT`), `06` wrong number of arguments, `07` disk (`DOS()` gives the drive's own code), `08` break (RUN/STOP), `0A` stack overflow, `0B` unbound name, `0C` index (a subscript outside the list/tuple/string, `POP` from an empty list, `DEL` of a key that is not there), `0D` syntax (an unexpected or missing token, two statements on a line without `;`, a positional argument to a string function).
 - Subscripts are checked: `L[I]`, `S[I]` and `L[I] = X` take an integer from `-LEN` to `LEN-1` (negative counts from the end), anything else is error `0C`; slices clip like Python's, and either end may be left out: `L[2:]`, `S[:3]`, `L[:]` (a copy). A slice has no step and is not a target (`L[1:] = X` is error `05`). `L.INSERT(I, X)` clips too. `TRUE` and `FALSE` count as 1 and 0 in arithmetic. Tuples are immutable and have no methods.
 - RESTORE pauses everything (red border) until pressed again; that is the only debugger.
 - Bitmap graphics exist (hi-res + multicolor) but need a `BITMAP(TRUE)` restart into a smaller-heap memory config first; after that F5 flips between text and bitmap live. Multicolor ink 3 is one colour for the whole picture. No sprites, no sound, no virtual memory. Just enough to play with the language.
