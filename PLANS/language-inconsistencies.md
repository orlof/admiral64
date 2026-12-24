# Language inconsistencies — findings and open decisions

Recorded 2026-12-23, after the parser review round (frameless statements, `FLOW`,
`ERR_SYNTAX`, numbers comparing by value, builtin arguments on RS).

Everything under "Findings" was observed by running the source shown through the
kernel in py65 on that day's build (25 836 bytes, top `$6CEB`, heap from `$6D00`,
**21 bytes to the page end**). The byte figures under "Fixes" are estimates from
reading the code, not measurements.

"Position" is the recommendation given at the time. Decided and done so far
(2026-12-23, same day): fixes 1–5 below, `D[K]` as a plain lookup, and "a
variable must not shadow a builtin" — see "Done". The three questions are
still open, except where a fix settles a part of one.

The tables under "Findings" show the behaviour **before** those fixes.

## Findings

### Calls

| Source | Result | Why it is inconsistent |
|---|---|---|
| `LEN("AB")` / `F(X=1)` / `H._COLOR(1, 6)` | all work | Three kinds of callable, two conventions that do not cross: builtins and TYPE_CODE take positional arguments only, a string function keyword arguments only |
| `F = "RETURN 1"` then `F(1)` | `?ERR 0D` | A positional argument to a string function is a syntax error |
| `F = "RETURN X"`, `X = 9`, `F()` | `9` | No arity check: a missing argument silently reads a global of the same name |
| `F(X=1, Y=2)` with `F = "RETURN X"` | `1` | An unknown keyword is accepted |
| `F(X=1, X=2)` | `1` | A duplicate keyword is no error; the first one wins (the bind loop pops RS from the top) |
| `F = LEN` | `?ERR 0B` | A builtin is not a value; a string function is |
| `M = L.APPEND` | `?ERR 05` | Same for methods |
| `LEN = "RETURN 5"` then `LEN("ABCD")` | `4` | Before `(` a builtin name beats a variable … |
| `O = <"KEYS": "RETURN 5">` then `O.KEYS()` | `5` | … but after `.` the dict's own key beats the method |
| `O.F()` / `O["F"]()` / `(O.F)()` / `G = O.F; G()` | `ME` bound only in the first | `O.F` and `O["F"]` read the same value, but only the dot-call binds the receiver |

### Numbers

| Source | Result | Why it is inconsistent |
|---|---|---|
| `3.0 == 3`, `PRINT 3.0`, `REPR(3.0)` | `TRUE`, `3.0`, `3.0` | **Fixed 2026-12-23**: a whole-number float is written with `.0` (it was `3`, indistinguishable from an INT in output). It is still one dict key with `3` … |
| `L[1.0]`, `RANGE(3.0)` | `?ERR 05` | … but is not accepted as an index or a count |
| `7/2`, `1/2`, `7/2.0`, `7//2.0` | `3`, `0`, `3.5`, `3` | `/` is integer division on integers |
| `2**-1`, `2.0**-1` | `0`, `.5` | |
| `2147483647 + 1 == 2147483647 + 1.0` | `FALSE` | INT wraps, FLOAT does not (`-2147483648` vs `2.14748365E+09`) |
| `3 > 2 > 1`, `2 == 2 == 2` | `FALSE`, `FALSE` | Comparisons do not chain: the intermediate `TRUE` is compared as the number 1 (`1 < 2 < 3` happens to be `TRUE`) |
| `1 < "A"`, `NONE < 0` | `TRUE`, `FALSE` | Ordering across types succeeds silently, while `1 + "A"` is `?ERR 05` |
| `INT(1E10)` | `1410065408` | Conversion wraps (documented) |

### A thing that is not there

| Source | Result |
|---|---|
| unbound name | `?ERR 0B` |
| `L[5]` on a one-element list | `?ERR 0C` |
| `D["X"]`, `D.X` for an absent key | `NONE` |
| `DEL D["X"]`, `DEL O.X` for an absent key | `?ERR 0C` |
| `O.N += 1` for an absent attribute | `?ERR 05` (`NONE + 1`) |
| `O.F()` for an absent attribute | `?ERR 05` |

### Dicts as objects

| Source | Result | Why it is inconsistent |
|---|---|---|
| `P = <"X": 1>`, `O = <"_": P>`: `O.X`, `O["X"]` | `1`, `1` | Both reads climb the prototype chain (`sub_read` → `dict_proto`, by design) … |
| `"X" IN O`, `O.KEYS()`, `LEN(O)` | `FALSE`, `['_']`, `1` | … but membership, keys and length do not |
| `FOR K,V IN O`, `LOCALS()` in a function | `_` / `^` listed | The internal links are ordinary entries |
| `FOR E IN D` vs `X IN D` | pairs vs keys | Iteration yields `(key, value)` tuples, membership tests keys |
| `D = <1: "A">`, `D[TRUE] = "B"`, `PRINT D` | `<TRUE:'B'>` | Equal keys are one entry, and an update replaces the key's spelling with the last one written (`dict_set` rewrites key and value; `nud_name`'s own store keeps the key) |

### Smaller ones

- `T = (9,)` prints as `(9)`, which reads back as an integer.
- `IS` is handle identity: `1 IS 1` and `"A" IS "A"` are `FALSE`, `A IS A` and `TRUE IS TRUE` are `TRUE`.
- `G += 1` inside a function reads the global and writes a local (`F()` → 2, `G` still 1).
- `A, B = "XY"` is `?ERR 05`, though `FOR C IN "XY"` iterates and `A, B = [1, 2]` unpacks.
- `PRINT` is a statement whose trailing comma suppresses the line end; elsewhere a trailing comma makes a tuple. `PRINT 1,2` prints `1 2`, `PRINT (1,2)` prints `(1,2)`.
- A function inside a function does not see the outer one's locals (a call's scope links to the root scope only). Known design, listed for completeness.
- `RETURN A = 5` assigns and returns `NONE` — the one place where `=` is still accepted inside something that wants a value. In parentheses, a list, an argument, a keyword value, a condition and `PRINT` it is `?ERR 0D` (or `?ERR 0B` when the name is unbound and read first).

## The three questions

### Positional arguments for string functions

Position: **implement**, as a tuple `ARGS` bound by the call, the way `ME` is.
`X, Y = ARGS` names them with what exists already, and a wrong count is already
`?ERR 06` (`A,B = 1,2,3`). No new syntax; user objects can then offer the same
interface as builtin methods; a callback can be called without knowing its
parameter names.

- Sketch: in `_llp_str_call`, positional arguments first (Python's rule), pushed
  with `_item_push`; then `tuple_from_rs` and one ordinary `("ARGS", tuple)`
  pair in front of the keyword pairs. Telling `F(X)` from `F(X=1)` needs a look
  past the name token (the raw bytes after it will do).
- Cost: roughly 100 bytes, so one page of heap as things stand.
- Not solved by it: the silent fallback of a missing argument to a global. That
  needs declared parameters — a second way to define a function — and is not
  proposed.
- Open detail: whether `ARGS` is bound when no positional argument is given
  (binding always costs a `dict_set` frame per call).

### Does an assignment return a value

Position: **keep the current rule.** An assignment is a statement; the chain
`A = B = 1` is its special form (the RHS at `LBP_RHS`), as in Python. A value
everywhere would bring back the `IF A = 1:` trap and make the shell print every
assignment. Fix the one leak: `RETURN A = 5` should be `?ERR 0D`.

### The dict keys `1`, `1.0` and `TRUE` are one key

Position: **keep.** A dict is a sorted array searched with the comparison `==`
uses; if the keys differed, `K IN D` / `D[K]` would disagree with `K == key`.
The float mantissa is 32 bits, so every INT converts exactly and the comparison
has no rounding traps. Change one thing: an update should keep the original
key (as Python does) instead of taking the spelling of the last one written.

## Done (2026-12-23)

After these the kernel is 25 846 bytes, top `$6CF5`, heap still from `$6D00`
(11 bytes to the page end); 2517 tests pass.

| What | Now |
|---|---|
| 1. `dict_set` keeps the key | `D = <1: "A">`, `D[TRUE] = "B"` → `<1:'B'>`; `<TRUE: 1, 1: 2>` → `<TRUE:2>` |
| 2. `RETURN` at `LBP_ASSIGN` | `RETURN A = 5` → `?ERR 0D` |
| 3. No chained comparisons | `1 < 2 < 3`, `2 == 2 == 2`, `1 < 2 IN L` → `?ERR 0D`; `(1<2) < 3` and `A < B AND B < C` as before |
| 4. One-element tuple | `(9,)` prints as `(9,)` |
| 5. Documentation | README "The language, briefly"; `help.admiral` "GOOD TO KNOW" |
| `D[K]` plain | `O["X"]` reads `O`'s own entries (like `IN` / `KEYS` / `LEN`); `O.X` still climbs `_`. A lazy `O.X` (tuple item, `op=` target) climbs too: `eval` reads a `TYPE_REF` through `dict_proto`, a `TYPE_SUB` through `sub_read` |
| Builtins are not shadowed | On a call `O.NAME(...)` the type's method comes before the dict's own entry: `O.KEYS()` is the method even when `O` has `"KEYS"`; `O.KEYS` without the call reads the entry. (`LEN(...)` was already so.) A user object can therefore not define a callable `KEYS`, `VALUES` or `CREATE` |

Later the same day: **the prototype link is `"^"`, not `"_"`** — the key a call's
scope already links to the root scope with, and the same walk (`dict_chain`;
`dict_link` and the `"_"` static are gone, −22 bytes: 25 824 bytes, 33 to the
page end, 2522 tests). `_` is an ordinary name again, so the shell's last result
(`GLOBALS()["_"]`) is no prototype of the globals; `^` is no identifier, so no
assignment to a name can make a link. `P.CREATE()` is unchanged; a literal
writes `<"^": P>`; the prototype is read as `O["^"]`; `LOCALS().X` in a function
reads a global `X`. An object saved to disk with a `"_"` link loses its
inheritance. In the findings above, read `"^"` for the `_` link from here on.

The bytes came from the renderers in builtins.asm: the container handle waits
on FS instead of the HW stack (one push in `_bstr_seq_setup` instead of three
copies of the PHA sequence), and the three recursion markers share a tail.

## Done (2026-12-24): the operator round

A review of the operator implementation, then its fixes; pinned by
`tests/test_operators.py`. The visible changes:

| What | Before | Now |
|---|---|---|
| `-7 // 2`, `-7 / 2`, `-7 % 3`, `7 % -3` (integers) | `-3`, `-3`, `-1`, `1` (truncated; the float operations floored) | `-4`, `-4`, `2`, `-2`: floored like Python, the same rule for INT and FLOAT (the user's decision) |
| `1E38 == -1E38`, `1E38 < -1E38` | `?ERR 03` (the comparison subtracted) | `FALSE`: `float_cmp` compares sign, exponent, mantissa |
| `X IN L == TRUE`, `1 IS 1 IS TRUE`, `A < B IN C` | parsed as a chain, with the truth value as an operand | `?ERR 0D`, like `A < B < C` (finding 3 of 2026-12-23 covered the six comparisons only) |
| `1 << -1`, `-8 >> -1` | `0`, `-1` (the count read as huge) | `?ERR 03` |
| `1 ** -1`, `(-1) ** -3`, `0 ** -1` | `0`, `0`, `0` | `1`, `-1`, `?ERR 02`; `2 ** -1` is still `0` |
| `+"ABC"`, `+[1]`, `+TRUE` | `ABC`, `[1]`, `TRUE` | `?ERR 05`, `?ERR 05`, `1` |
| `(1 +` *line end* `2)`, `F(A=1,` *line end* `B=2)`, `L[` *line end* `0]` | `?ERR 0D` (only after `(` `[` `<` `,` `:` of a literal) | a line end anywhere inside brackets is white space |
| `{`, `}`, `@` | tokens nothing used: `?ERR 0D` | not tokens: `?ERR 04` |
| a float result | could differ in its last bit with the operation before it (the ROM's rounding byte `$70` was never cleared) | the same bits every time |

Not changed, and worth knowing: a float is truncated, not rounded to nearest,
when it is stored (BASIC rounds). (`L[2:]` / `L[:2]` were still `?ERR 0D`
here; see the bracket round below.)

## Done (2026-12-24): the bracket round

One pair of brackets for lists and dicts, pinned by `tests/test_brackets.py`.
The examples above this section are written in the syntax of their day:
read `<k: v>` as `[k: v]` and `<>` as `[:]`.

| What | Before | Now |
|---|---|---|
| a dict literal | `<"A": 1>`, empty `<>` | `["A": 1]`, empty `[:]` — the `:` after the first item makes a `[` a dict. `<...>` is `?ERR 0D`: no transition period (the user's decision), so a saved function body that builds a dict the old way has to be edited |
| a dict shown by `PRINT` / `STR` / `REPR` | `<'A':1>`, `<>` | `['A':1]`, `[:]` — it reads back as what it is |
| `<"OK": A > B>`, `<1: X >> 1>` | `?ERR 0D`: `>` closed the literal, a comparison or shift needed brackets of its own | `["OK": A > B]` just works: `<` `>` `<<` `>>` are operators wherever they stand |
| `<1: 2>==D` | `?ERR 0D` (the lexer read `>=`) | `[1: 2]==D` |
| `[1, 2: 3]`, `[1: 2, 3]` | — | `?ERR 0D`: a list or a dict, not both |
| `L[2:]`, `L[:2]`, `L[:]` | `?ERR 0D` | the rest, the start, a copy; the missing end costs no object. `L[1:NONE]` stays `?ERR 05`, there is no step |
| a skipped block (`IF 0:` …) with a statement over several lines | the continuation lines had to be at least as deep as the block, or the block ended there (`?ERR 0D`) | a block is skipped by its logical lines, brackets followed as when it runs; strings and comments are stepped over |
| `IF 0:` … `X = [1,` and the source ends | the block was skipped | `?ERR 04`: an unclosed bracket would swallow the rest of the program |
| `X = 1 OR (` and the source ends | accepted, the rest of the program taken for the bracket's inside | `?ERR 0D` |

What it cost: the kernel is 14 bytes larger (22 523), the per-task context one
byte smaller (`lex_dict_lvl` is gone), skipping a block 3–15 % slower per
char. What went: `nud_dict_lt`, `_dict_split_rshift`, `LBP_DICT` and the
depth test in `_lbp_cur`, the dict case of `skip_expr_a` and its own bracket
count.

## Fixes that fit without giving up a heap page

(As proposed; 1–5 are done, see above.)

The budget is the 21 bytes left in the page; a fix that saves bytes extends it.

| # | Fix | Bytes (est.) | Notes |
|---|---|---|---|
| 1 | `dict_set` keeps the existing key on an update | −15 | Drop the second `_ds_put` in the hit path (`dict.asm`). Makes it agree with `nud_name`'s direct store. Do this first: it pays for the rest |
| 2 | `RETURN` parses its value at `LBP_ASSIGN` | +2 | `stmt_return`: `lda #LBP_ASSIGN / jsr expr_value` instead of `jsr expr_value_0`. `RETURN 1,2` still works (comma binds tighter) |
| 3 | A second comparison in a row is `ERR_SYNTAX` | +10 | In the shared tail of `led_lt` … `led_neq`: after `infix_eval`, `_lbp_cur == LBP_CMP` → `panic_syntax`. Catches `a < b < c`, `a == b == c`; `IN` / `IS` chains are not covered |
| 4 | A one-element tuple renders as `(9,)` | +15..20 | `_bstr_render_seq`'s close: one extra `,` for a TYPE_TUPLE of length 1 |
| 5 | Documentation only | 0 | README / `help.admiral`: `/` on integers, comparisons do not chain, `FOR` over a dict yields pairs, a missing argument falls back to a global, `G += 1` in a function makes a local, equal numeric keys, duplicate keywords, `IS` |

1–4 together come to about +12..17 bytes: inside the budget, with little to spare.
Measure after each (`make prg`, `tools/profile.py`).

Also small, but a design choice rather than a fix:

- `D[K]` as a plain lookup without the prototype climb. **Done.** The estimate
  (+5 bytes) missed that a lazy `O.A` was forced through the same routine and
  must keep the climb: `_ev_sub` now tells REF from SUB (+17 bytes).
- Which side wins a name clash (`LEN(...)` vs `O.KEYS()`). **Decided: the
  builtin, always** — a variable (or a dict entry) does not shadow one.

## Fixes that cost a page (or need savings found first)

- `ARGS` (about 100 bytes).
- An error for a duplicate keyword argument.
- `ERR_TYPE` for `<` `>` between different type classes (the operators only;
  `val_cmp` must keep its total order for dict keys). About 15–20 bytes: fits
  alone, not together with 2–4.
- `ME` for `O["F"]()`; prototype-aware `IN` / `KEYS`; whole-number floats as
  indices; unpacking a string; a float repr that shows `3.0`; arity checks for
  string functions.

Positions given by the user on these (2026-12-23, after the commit `2fefda6`):

- Ordering across type classes (`1 < "A"`): probably nothing wrong with it, if
  the language defines the order. Not a fix to make unless that changes.
- An error for a duplicate keyword argument: not important.
- Whole-number floats as indices: **not wanted** — `L[1.0]` is an error in
  Python too. Not an inconsistency to fix.
- A float that renders as `3.0`: wanted. Estimate from reading `float_to_str`
  (float.asm): about +26 bytes (note a `.` or `E` while measuring the FOUT
  text, append `.0` when there was none), so it fits in the 33 bytes left.
  **Implemented 2026-12-23** in `_r_float` (print.asm): +26 bytes, as
  estimated. A text with an exponent (`1E+10`) is left as it is.

Budget since the pointer-reversal marker (gc.asm, 2026-12-23): the kernel is
25 949 bytes, the heap starts at `$6E00` and **164 bytes are left in the
page** — `ARGS` (about 100) and the `3.0` rendering (about 26) both fit.

Where savings might still come from (seen while reading, not measured): merging
`_bstr_list` / `_bstr_tuple` into one table-driven opener and the hand-rolled
element fetch in `_bstr_render_seq` (builtins.asm); the `lda / jsr
screen_put_char` pairs that print `?ERR ` and ` IN ` (admiral.asm).

## Open: integer overflow — the counting loop, and the language (2026-12-24)

Recorded on the day `FOR T = A TO B [STEP S]` replaced `RANGE` (kernel 23 130
bytes, top `$6259`, heap from `$6300`, 167 bytes to the page end). **Not fixed,
by the user's decision: the fix depends on a question about the whole
language, below.**

### The problem (observed in py65)

The loop's step is an ordinary integer addition, and integers wrap at 32 bits
(`fixed-32-integers.md`, "Confirmed semantics"). When `counter + STEP` does not
fit, the counter wraps to the other end of the range, is on the near side of
`END` again, and the loop goes on:

| Source | Result |
|---|---|
| `FOR T = 2147483646 TO 2147483647: ...` | never ends by itself: after `2147483647` the counter is `-2147483648` |
| `FOR T = 2147483000 TO 2147483600 STEP 500: ...` | the same (`2147483500 + 500` wraps) |
| `FOR T = -2147483647 TO -2147483648 STEP -1: ...` | the same, downwards |

So does any loop whose `END` is less than one `STEP` away from the end of the
INT range, and a body that assigns such a value to the counter. RUN/STOP breaks
it. The removed `RANGE` ended its list at that point instead.
`tests/test_builtin_round.py` (`test_for_to`, the case with `N==4: BREAK`)
pins the wrap as it is now: a fix changes that test.

### Fixing the loop alone

One test covers both directions: the 6510's V flag after the last `adc` of the
sum. `int_add` loses it today — it goes straight on to `alloc_int_b0`. Two
ways to get at it (estimates from reading the code, not assembled):

| Way | Bytes (est.) | Cost elsewhere |
|---|---|---|
| The 4-byte add becomes a subroutine that `int_add` and the loop both call; the loop looks at V before it allocates | 25–30 | every integer addition in the language: +12 cycles (about 2 %) |
| The loop gets its own copy of the add (`int_enter2`, 25 bytes of `adc`, `bvs`, `alloc_int_b0`) | about 40 | none |

Either fits the page; the loop's iteration grows by less than 20 cycles.

What should happen on overflow — the recommendation given was **end the
loop**, not raise an error:

- The true next value is past `END` in the step's direction whenever the sum
  does not fit, so the loop has visited all of its values: `FOR T = X TO
  2147483647` is a well-defined loop, and an error would kill it only after
  all the work is done.
- It matches the rest of the language as it stands (integers wrap, only
  division by zero traps): an `ERR_OVERFLOW` here would be the only integer
  overflow error there is.
- It is what `RANGE` did.

Its one wart: after such a loop the counter cannot be "the first value past
`END`" (there is none) — it would keep its last value.

### The question this waits for (user, 2026-12-24)

**Should every integer operation in the language be overflow-checked?** The
answer decides the fix:

- **No — integers keep wrapping** (the decision recorded in
  `fixed-32-integers.md`: smallest, hardware-native, bit and hash idioms
  work). Then the loop is the special case: fix it alone, as above, and end
  the loop quietly.
- **Yes — overflow becomes `ERR_OVERFLOW` everywhere.** Then the loop needs
  nothing of its own: its step goes through the checked `int_add` and the
  only decision left is whether the loop turns that error into its normal end
  (reasons above) or lets it through. What "everywhere" covers — the first
  plan for 32-bit integers already listed it, per routine
  (`fixed-32-integers.md`, the implementation table): `+` and `-` (V after
  the chain), unary minus and `ABS` of `-2147483648`, `*` (the high 32 bits
  of the product), `**` (each multiply), `<<` (bits shifted out), `INT(float)`
  out of range, and literals that do not fit (`0xFFFFFFFF` is `-1` today).
  Not estimated. It also changes visible behaviour that is documented and
  tested as wrapping (README "Status & Caveats", `INT(1E10)`, the hash-style
  uses of `*` and `<<`), and it would settle the finding above that
  `2147483647 + 1 == 2147483647 + 1.0` is `FALSE`.

Nothing is decided and nothing is implemented.

