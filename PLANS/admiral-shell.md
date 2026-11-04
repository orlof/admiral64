# Admiral shell as the root shell (kernel REPL removal)

Status: approved and implemented 2026-11-04 on branch feature/wm-multitasking (PRG top $7FAA → $7F74).


## Context

Admiral64 boots into a kernel REPL written in assembly (`repl_loop`, `src/repl.asm:127`). A user-level shell written in Admiral already exists (`examples/shell.admiral`: `WHILE 1: EXEC(INPUT("] "))`), and panic recovery already restarts it when the global `SHELL` is bound (`repl_try_shell`, `src/repl.asm:225`). The two paths are almost the same code: `INPUT()` uses the kernel line editor `_rpl_read_line`, `EXEC()` uses `repl_bind_print`. What differs is bolted on for historical reasons (the kernel REPL came first):

- History: the ring (`repl_hist_slots`, 2 slots in the cassette buffer) is **saved only by `repl_loop`** (`repl.asm:149`); `INPUT()` recalls it but never adds to it. The Admiral shell therefore has no working history.
- `EXEC()` auto-prints and binds `_` in the kernel — and does it in the **caller's** scope: `builtin_exec` (`src/builtins.asm:1651-1657`) restores `CURRENT_SCOPE` before calling `repl_bind_print`, whose `scope_set` writes into `CURRENT_SCOPE`. From inside `SHELL()` that is the shell's local scope, so `_` is unreachable from the next line (root → SYS lookup never sees a child scope). `test_exec_binds_underscore` doesn't catch it because there the caller *is* the root scope. **Bug.**
- Panic fallback is the kernel prompt; `EXIT()` in task 0 "drops back to the kernel prompt" (README).

Goal: one shell path instead of two. The kernel keeps the line editor, error handling and task machinery; **all shell policy** (prompt, history, `_`, auto-print format) is Admiral code on disk, replaceable by the user by writing a different `sh` file. The kernel contains no Admiral source at all — only the 2-byte name constant `"SH"`.

Kernel size: PRG top is `$7F7D` (131 bytes below `$8000`). The change is net negative (estimate −150…−200 B).

## Design (decided in discussion)

### 1. Boot and restart: the kernel calls the import routine, then runs the body

`stmt_import` (`src/parser.asm:1167-1194`) = evaluate name + (`sys_dict` → `dict_get` → if NONE: `load_w0` + `dict_set`). Split the second half into `import_rs` (name handle on RS → RV = library; name consumed). `stmt_import` calls it after `eval`; boot calls it with a static handle `STR_SH_NAME` (same pattern as `STR_SHELL_NAME`, `repl.asm:254`; static handles as dict keys are already used for `STR_PARENT`).

New routine `shell_run` (in `repl.asm`, replaces `repl_loop` + `repl_try_shell`):

1. Look up `SH`: `dict_get` on `ROOT_SCOPE`, then `dict_get` on `SYS` (`KROOTS+2*KROOT_SYS`, see `scope_get` `_sg_sys`). Two non-panicking lookups — **not** `scope_get`, which panics on a miss inside the error handler. Root first so `SH = LOAD("MYSH")` overrides for the session.
2. Not found / `t_shell_retry` already set → fallback (below).
3. Set `t_shell_retry[ts_cur] = 1` (cleared by `kbd_getchar`/`KEY()` at the first interactive wait, as now).
4. Create a child scope: `dict_alloc` + `^` → `ROOT_SCOPE`, `CURRENT_SCOPE` = child. This is the prologue of `_llp_str_call` (`parser.asm:2960-2975`); factor it into `scope_push_child` and use it in both places. Without it the shell's own variables (`L`, `R`) would land in the user's globals.
5. Push the body handle on RS, `jsr parser_exec` — precedent: `task_bootstrap` (`src/task.asm:555-565`) runs a task body the same way, no call expression needed. `parser_exec` handles `RETURN` (`ctrl_unwrap_rv`).
6. If the body returns (deliberate `RETURN`): loop to 1 (a shell that returns is restarted like after `EXIT`).

Boot (`repl_main`, renamed `shell_main`): `scope_new_root`, `sys_dict`, take the `repl_rec_*` snapshot (**before** the import so an `ERR_DISK` panic unwinds correctly), `rs_push_const(STR_SH_NAME)`, `jsr import_rs`, fall into `shell_run`. `BITMAP()` → `boot` → same path, re-imports from whatever disk is in the drive.

Fallback (`shell_run` step 2, task 0 only): print `?SH` (reuse `_err_nibble`-style putchar sequence or the `?ERR` printer with a dedicated code), `jsr kbd_getchar`, `jmp boot`. Covers: `sh` missing on the disk currently inserted (disk swapped before `BITMAP()`), `sh` broken (panics before its first key wait → `t_shell_retry` guard trips on the second attempt). ~25 bytes, no embedded shell.

### 2. Restart rule per task

- **Task 0** is the shell task by definition: `error_handler` always goes to `shell_run` (root → SYS lookup).
- **Spawned task**: restart only if **its own** `ROOT_SCOPE` binds `SH` (`dict_get` on root only, as today). With a SYS-wide lookup every crashed background task would start a shell on its parent's console. SHWIN becomes `CONSOLE()`, `SH = SYS["SH"]`, `SH()` — one shared copy, no second `LOAD`.
- `KILL`: unchanged (`EH_KILL` skips the restart).
- `EXIT()` in task 0: currently "back to the kernel prompt" (`_eh_exit` → `_eh_repl`). New: silent restart of the shell (fresh child scope, root variables kept) — the shell's "logout = new login". Spawned task: unchanged (delivers V, exits).

### 3. `INPUT(prompt, hist)` — history as a user-level list

`builtin_input` (`src/builtins.asm:~2040`): `preamble_call(0, 1)` → `(0, 2)`. Arg 1 (optional) is a `TYPE_LIST` of `TYPE_STR`; anything else → `panic_type`. The editor recalls from it on UP/DOWN:

- `_rrl_hist_up/_down` (`repl.asm:487-510`): `repl_hist_count` → `O_LEN` of the list (read via `deref`; low byte, cap recall depth at 255). `repl_hist_view` stays per task (it is in the `t_ledit` image).
- `_rpl_hist_load`: element `O_LEN - view` of the list (handle pointer at payload offset `O_HEADER + 2*i`, `src/array.asm` header); copy its bytes into `repl_line_buf`, clamped to `REPL_LINE_CAP` (64); `pos = len`.
- **GC safety**: `kbd_getchar` yields; other tasks may run `gc_collect` and move objects. Hold only the list *handle* (stable; rooted by the args tuple on RS) and deref on every recall — never cache a payload pointer across the key loop.
- **Passing the handle to `_rpl_read_line`** (must be per task: two shells can sit mid-INPUT at once): `builtin_input` `fs_push`es the handle word (0 = no history) before `jsr _rpl_read_line` and pops it after; the UP/DOWN handlers peek it from FS top. FS is per task, and `_rpl_read_line` has no preamble frame of its own (its callees `kbd_getchar`/screen routines pop theirs before returning), so FS top is INPUT's word at every recall. This avoids touching the `t_ledit` image: `TB_LEDIT` is exactly 72 B (`defs.asm:386`, `TB_STACKS = $19C` right after it), so adding a word there would shift the task block layout and sizes.
- Delete `_rpl_hist_save`, `_rpl_hist_addr*`, `repl_hist_slots`, `repl_hist_count/head`, `REPL_HIST_SLOTS/SLOT_SZ`. The shell appends itself.

The shell keeps the list where it survives a panic restart (each restart gets a fresh child scope): `GLOBALS()["HIST"]` — the task's root scope, so per shell/task, inspectable and clearable by the user.

### 4. `EXEC(src)` returns the value

`builtin_exec`: drop the `repl_bind_print` call, return `parser_exec`'s RV (`jmp postamble` with RV intact — RV is outside the saved W/B region and survives `lexer_restore`/`fs_pop`, as it does today). `NONE` for statements and NONE-valued expressions, as before. The shell decides:

```
R = EXEC(L)
IF R != NONE:
  GLOBALS()["_"] = R
  PRINT R
```

`GLOBALS()` (`builtins.asm:1247`) returns `ROOT_SCOPE`, so `_` lands where the next `EXEC` line can see it — this fixes the bug above. `PRINT R` reproduces today's auto-print (`print_value`: strings unquoted); `PRINT REPR(R)` would be the Python look — the shell's choice. `repl_bind_print` is deleted; `STR_UNDERSCORE` stays (`dict.asm:307` and `builtins.asm:3259` use it as the prototype link).

### 5. Rename `SHELL` → `SH`

Global name `SH`, disk file `sh`, `examples/shell.admiral` → `examples/sh.admiral`, kernel constants `STR_SH_NAME`. `STR_SHELL_CALL` (`"SHELL()"`) is deleted (step 1 needs no source). README notes the collision risk: a root-scope `SH = 5` breaks the restart (lookup finds 5 → type panic → guard → `?SH` → reboot).

### 6. Cassette buffer: task tables replace the history ring

`$033C-$037B` keeps `repl_line_buf` (its per-task image lives in the task block; the live copy must stay here). `$037C-$03FD` (130 B) freed by the ring. Move the 18 `.fill MAX_TASKS` task tables (`src/task.asm:52-88`, 72 B → `$037C-$03C3`) there as `.label t_state = $037C` etc. `task_init` (`task.asm:222-239`) clears 13 of them; `t_hwsp`, `t_func_lo/hi`, `t_blk_lo/hi` are not cleared and today rely on the PRG's zero fill — outside the image they start as garbage on real hardware, so **extend the `task_init` clear loop to all 18** (5 more `sta`, ~15 B). `task_boot0` writes `t_blk[0]` *before* `task_init` runs (`admiral.asm:108-110`): either move the clear ahead of `task_boot0` or exclude `t_blk` from the loop — check which reads of `t_blk` precede the first write for free slots. GC roots (`t_scr_*`) are location-independent; tests read every table by symbol (`h.sym`), never by address. Note for the reader: the saving reaches the heap only when `kernel_end` crosses a page boundary (`HEAP_BASE` is page-rounded); the immediate benefit is headroom under `$8000`.

Do **not** touch `$0259-$0293` (KERNAL file tables + keyboard buffer, used by the disk driver) or `$0314-$0333` (KERNAL vectors; ROM IRQ goes through `($0314)` while `$01=$36`). Other free areas if ever needed: `$0200-$0258` (BASIC input buffer; BASIC is banked out and never re-entered, FP `FOUT` builds at `$0100`), `$02A7-$02CF`, `$02D8-$02FF`, `$0334-$033B`.

## New `examples/sh.admiral`

```
# SH - THE ADMIRAL SHELL. IMPORTED BY THE KERNEL AT BOOT AND RESTARTED
# AFTER AN ERROR. REPLACE THIS FILE ON THE DISK TO CHANGE THE SHELL.
G = GLOBALS()
IF NOT ("HIST" IN G): G["HIST"] = []    # `IN` on dicts and `NOT` exist (lexer.asm:1909/1914, asm.admiral uses `E IN ME.LBL`)
H = G["HIST"]
WHILE 1:
  L = INPUT("] ", H)
  IF L != "":
    H.APPEND(L)
    R = EXEC(L)
    IF R != NONE:
      G["_"] = R
      PRINT R
```

Keep comments short: the packed record stores them (`tools/pack_str_record.py` does not strip), and the source lives in the heap. Cap `H` (e.g. drop `H[0]` past 20 entries) — note the per-entry heap cost (~8 B handle + 2 + len).

`examples/shwin.admiral`: `CONSOLE()`, `SH = SYS["SH"]`, `SH()`.

## Implementation steps (each leaves `make test` green)

Order chosen so the kernel REPL keeps working in VICE until the last kernel step.

0. This document (`PLANS/admiral-shell.md`) is the plan of record; update it as decisions change.
1. **EXEC returns RV** (`builtin_exec`); update `tests/test_exec_shell.py` (`test_exec_returns_none` → returns value; `_` tests: bind via `GLOBALS()["_"]` in the test source, add a test that `_` works from inside a called function's EXEC — the bug case). `repl_bind_print` stays for `repl_loop` until step 4.
2. **INPUT(prompt, hist)** + delete the ring. `tests/test_repl.py`: `_drive_read_line` (`:37-97`) gains a `hist` parameter that builds a list of `place_str` strings and pushes its handle on FS before entering `_rpl_read_line`; `_save_to_history` (`:319-326`) and the ring-state tests (`:329-345`) go; recall tests (`:348-407`, `:286-300`) are re-expressed on the list (newest = last element). Add: no list (word 0) → UP is a no-op; non-list / non-STR element → `panic_type` (keep `test_parser.py:4551` `INPUT(42)` passing); >64-char entry clamps; recall after a GC moved the list (allocate garbage + `gc_collect` between keys via the `kbd_getchar` hook). `test_parser.py:4502-4562, 4767` INPUT tests stay valid (1-arg form). The kernel REPL loses history at this step (transitional, removed in step 4 anyway).
3. **Rename**: `examples/shell.admiral` → `sh.admiral` (new body above), `shwin.admiral`; `STR_SHELL_NAME` → `STR_SH_NAME` ("SH"); fixtures that pack examples by name and uppercase them: `tests/test_exec_shell.py:94-112` (`shell_record`, `files[b"SHELL"]`, `'SHELL = LOAD("SHELL")'`) and `tests/test_console.py:570-579` (`hx`: `("shell","shwin","wtest")` → `("sh","shwin","wtest")`); `README.md`/`CLAUDE.md` mentions (full list in step 6). Verify the lexer skips the `#` comment lines of the packed record (it does for today's `shell.admiral`).
4. **Kernel boots into the shell**: `import_rs` split, `scope_push_child` split, `shell_run` + fallback, `shell_main`; delete `repl_loop`, `repl_try_shell`, `repl_bind_print`, `STR_SHELL_CALL`, `_eh_repl`; `error_handler` task-0 tail (`admiral.asm:352-363`) and `_eh_exit` (`:390-395`) → `shell_run`. Tests:
   - Stop-symbol updates: `test_boot.py:28,74` (`repl_main` → `shell_main`); `test_parser.py:4573-4614`, `test_disk.py:625-647` (stop at `repl_loop` → `shell_run`); `test_console.py:423-440` `test_exit_in_task0_drops_to_the_kernel_prompt_silently` → "restarts the shell silently" (stop at `shell_run`, assert no `?ERR` on screen, `eh_mode == 0`).
   - `test_exec_shell.py::_run_shell` (`:104-129`): keep seeding `repl_rec_*` by hand (conftest `_boot` ends at `task_init` and never runs `shell_main`), bind via `SH = LOAD("SH")`; or drive `shell_main` directly with the `hd` mock providing `sh` — pick whichever keeps the step count sane.
   - New: boot without `sh` on the mock disk → `?SH` on screen, then a key → PC reaches `boot`; panic restart keeps `GLOBALS()["HIST"]` and the next UP recalls; `SPAWN("FOO")` panics without opening a shell (`t_scr` of the task stays 0, no `] ` on console 0); SHWIN (`test_console.py:582-593`) still restarts after a panic; `EXIT()` in a spawned shell still ends it (`test_console.py:409-420`).
   - Name-only `SHELL` bindings in tests → `SH`: `test_console.py:336-340, 378-384, 482`, `test_task.py:292-300, 778-787` (`test_task.py:226-237` uses b"SHELL" only as text — leave).
5. **Task tables → `$037C`** (`.label`s in `task.asm`, `task_init` clears all 18); tests read them by symbol, so none change. Re-run the py65 colour-RAM-overlap case noted in memory (`test_console` with 3 task blocks) to be sure nothing moved under it.
6. Docs (every mention found by the sweep):
   - `README.md:28` (REPL → shell), `:55-56` (`KILL`/`EXIT` wording; task-0 `EXIT` = silent shell restart), `:68`, `:73`, `:83` (SHWIN), `:108`, `:118`; add `INPUT(prompt, hist)` and `EXEC` → value, the `SH` file/name, the collision note, `HIST`.
   - `CLAUDE.md:7, 60, 62, 80` (pipeline line for `repl.asm`: "line editor + shell runner (`shell_main`/`shell_run`)"; consoles paragraph: "restarts a bound `SH`"); memory map: cassette buffer now `repl_line_buf` + task tables.
   - `EXTENSIONS.md:102, 257-267` ("keep the REPL quiet" / auto-print — now the shell prints, `EXEC` doesn't).
   - `examples/help.admiral:33` (`SPAWN(LOAD("SHWIN"))` text), `:45` (EXEC).
   - `TODO:14-22` (pääshell / SHELL restart) — delete or mark done. `ROADMAP.md:43,110-112` and `ARCHITECTURE.md:8,11,355` get a one-line touch. `PLANS/multitasking.md` §6 (325-348, "Shell Admiral-koodiksi") gets a pointer to the new plan.
   - `make prg` size recorded in the commit message.

## Verification

- `make prg`: top below `$7F7D` (expect ≈ `$7F00` or lower); `python3 -c` size check from CLAUDE.md.
- `make test` (~5 min, py65).
- VICE (`make` → `build/admiral.d64`, true-1541): boot shows `] ` prompt; `6*7` prints `42`, then `_` prints `42`; UP recalls the last line, DOWN clears; `FOO` → `?ERR 04` then prompt again, UP still recalls; `HIST` prints the list; `EXIT()` → prompt again, variables kept; `BITMAP(TRUE)` → reboots into the shell; `T = SPAWN(LOAD("SHWIN"))` → second console, CTRL+C= cycles, `KILL(T)` ends it; a spawned task that panics (`SPAWN("FOO")`) prints the error on console 0 without opening a shell; swap to a disk without `sh`, `BITMAP(FALSE)` → `?SH`, swap back, press a key → shell.
- `ADMIRAL_FS_PROFILE=1` once: confirm the deepest example (`examples/neuron.admiral` or whichever recursion test is deepest) still fits task 0's FS with the shell frames underneath.

## Inventory of references (from the codebase sweep)

Kernel (`src/`): `repl.asm` (whole REPL half: `:99-277` `repl_main`/`repl_loop`/`repl_bind_print`/`repl_try_shell`/`STR_SHELL_*`; `:484-510` hist walk; `:637-750` hist save/load/addr; `:42-54, 79-82` constants/ring), `admiral.asm` (`:170` `jmp repl_main`; `:218-232, 352-363, 390-406` error_handler tails), `builtins.asm` (`:1613-1660` `builtin_exec`; `:2025-2083` `builtin_input`; `:1792` `load_w0`), `parser.asm:1161-1193` (`stmt_import`), `parser.asm:2960-2975` (`_llp_str_call` scope prologue), `task.asm` (`:52-88` tables; `:95-98` `T_LEDIT_*`; `:211-239` `task_init`; `:1091-1101` `builtin_exit`), `keyboard.asm:24-27` (`t_shell_retry` clear), `defs.asm:183-195, 386` (`EH_*`, `MAX_TASKS`, `TB_LEDIT`), `scope.asm:25-51` (`sys_dict` comments naming `repl_main`). `plugins/**`: no references. `tools/build_tst.py` stores no arity — nothing to change for `INPUT`.

Tests touching the symbols: `test_boot.py`, `test_repl.py`, `test_exec_shell.py`, `test_console.py`, `test_task.py` (`:205-240` line-editor-per-task — unchanged; `:365-377` `t_shell_retry` — unchanged), `test_parser.py`, `test_disk.py` (line numbers in the steps above). `conftest._boot` (`:886-904`) ends at `task_init`; no test runs `repl_main`/`repl_loop` through, so removing them only changes stop symbols. No test depends on anything at `$033C-$03FD` by address (`test_kroots.py:13` asserts `KROOTS` at `$02D0`, untouched).

Docs: listed in step 6. `PLANS/` is mostly Finnish (`multitasking.md`, `wm-review-fixes.md`, …); `fixed-32-integers.md` is English — this plan follows the latter unless asked otherwise.

## Found during implementation

- **A name bound to NONE reads as unbound** (`X = NONE` then `X` → `?ERR 04`): `scope_get` treats `dict_get`'s NONE as a miss and walks on to SYS. Pre-existing and independent of this plan (the old `EXEC` dodged it by never returning a value). `sh.admiral` keeps `EXEC`'s result in a dict (`T["R"]`) for that reason. Candidate follow-up: make `scope_get` use the dict search's hit/miss flag (`dict.asm`, the `lda #1 // hit` path `led_in` uses) instead of comparing the value with NONE — then `R = EXEC(L)` works and the shell loses the dict.
- `tests/test_exec_shell.py::_run_shell` used to seed the recovery snapshot *before* `parser_eval` pushed the root scope, so after a panic the root scope was not GC-rooted; it passed only because no GC ran. The shell tests now boot through `shell_main` (`_run_boot`), which roots the scope before the snapshot like real hardware.
