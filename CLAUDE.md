# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

Admiral64 is a self-hosted operating environment for the Commodore 64. It bundles an interactive shell (an Admiral program imported from disk at boot), a Python-inspired high-level interpreted language, a gap-buffer text editor, a 1541 floppy filesystem with object-graph serialization, and a mark-and-sweep GC — all written in pure 6510 assembly, fitting under the $8000 frame-stack base. Steady state runs with BASIC/KERNAL/I/O all banked out (`$01 = $34`), giving the heap nearly the full upper RAM ($A000-$FFF7).

This is a port of [orlof/dcpu-admiral](https://github.com/orlof/dcpu-admiral) (DCPU-16) — same language, same architecture, retargeted to the 6510.

The whole thing assembles into one `admiral.prg` (~26 KB). There is no library structure; `src/*.asm` files are pulled in via KickAssembler `#import` from `src/admiral.asm`.

## Build & tooling

Build system uses [KickAssembler](https://www.theweb.dk/KickAssembler/) and Python 3 for the test harness and content packers:

- Assembler: `java -jar $(HOME)/bin/KickAssembler/KickAss.jar`
- Test simulator: [py65](https://github.com/mnaberez/py65) (used by pytest harness)
- Disk image tool: VICE's `c1541` (default path `/Applications/vice-arm64-gtk3-3.9/bin/c1541` — override with `make C1541=...`)

Common targets:

- `make` — build `build/admiral.d64` (PRG + packed `examples/*.admiral` written to a fresh disk image).
- `make prg` — just `build/admiral.prg`.
- `make test` — `.venv/bin/pytest tests/` (~2050 tests, ~5 min in py65).
- `make clean` — remove `build/` and the generated builtin-name table.

The PRG loads at `$0801`. There is no fixed ceiling any more: the data heap starts at the first page above `kernel_end` (`HEAP_BASE_DEFAULT`, `admiral.asm`), so every byte added to the kernel is a byte less heap. Keep an eye on the size when adding code (target: top below `$8000`).

`tools/build_tst.py` generates `src/tst_builtins.asm` (flat, length-sorted name tables, `len, chars, impl` per entry: the builtins plus one method table per type — `str_methods`, `list_methods`, `dict_methods`; all scanned by `name_lookup`) and is invoked automatically by make. A new method is a line in the tool's `METHODS` dict.

`examples/*.admiral` are user-space Admiral programs; `tools/pack_str_record.py` serializes each one as a single TYPE_STR record for `LOAD("name")` to consume.

## Architecture

### Single-binary layout
`src/admiral.asm` is the entry point: `.import`s `defs.asm` (constants) then every other module. KickAssembler scopes labels by file, but cross-module calls use the public label names directly (`jsr label_name`). The build link is purely the import graph in `admiral.asm`.

### Memory map (see `src/defs.asm`)
The 64 KB address space is partitioned at assembly time, with the C64's ROM overlays kept banked out by default:
- `$0801 .. kernel_end` — assembled code (the PRG load region). `$0810-$08B8` is the fixed plugin jump table (`sys.inc`; data directory, then 51 slots; the BASIC stub's SYS target is `$08B9`).
- `$02D0-$02D7` — `KROOTS` (`sys.inc`): 4 GC root slots in fixed RAM (0 = SYS, 1-3 free for plugins), marked by `task_gc_mark_all`, zeroed by `task_init`.
- `$033C-$03DA` — the datasette buffer (tape is never used): `repl_line_buf` (64 B, the live line-edit buffer; its per-task image lives in the task block) then the per-task tables (`T_TABLES`, `task.asm`: `t_state` … `t_brk`, `tb_free`, `fs_floor`), zeroed by `task_init` so nothing relies on the PRG's zero fill. Then `$03C8-$03DA`: the lexer's non-ZP state (`indent_stack`, `indent_depth`, `lex_pdepth`, `lex_dict_lvl`; set by `lexer_init`). `$03DB-$03FD` is free.
- `kernel_end` (page-rounded) `.. $FFF8` — the heap. Data blocks grow UP from `HEAP_BASE`; handle table grows DOWN from `$FFF8` (just below the IRQ/NMI/RESET vectors at `$FFFA-$FFFF`).
- **Task blocks** are carved from the handle end (`NEXT_HANDLE -= size`, `task.asm`): task 0's block (`TASK0_BLOCK_SIZE` = $D9C: HW-stack image, then the context image — ZP file, lexer state, line editor, contiguous from `TB_ZPSAVE` —, then FS 2 KB + RS 1 KB) is carved once at boot by `task_boot0`; `SPAWN` carves a `TASK_BLOCK_SIZE` ($99C: FS 1.5 KB + RS 512) block or reuses one from the `tb_free` list that `task_exit` feeds (the block stays on the list until SPAWN can no longer fail, so an `ERR_OOM` half-way loses nothing). The compactor never touches anything above `NEXT_HANDLE`, so blocks need no handle and no GC special case. `fs_floor` (preamble guard, `ERR_STACK`) stops a frame-stack overflow from running into the images and the handle table below the block.

Heap allocation uses handle indirection (handles grow down from `HEAP_HANDLE_START = $FFF8`; data blocks grow up from `HEAP_BASE`, a static set by `_heap_apply` so tests can relocate it). Mark-and-sweep GC triggers every `HEAP_GC_TRIGGER` allocations. Allocation is in `alloc.asm`; GC lives in `gc.asm`. Growing an existing object (list append, the EDIT buffer) goes through `heap_realloc` (`SYS_HEAP_REALLOC` for plugins): in place when the object is the topmost data block, otherwise carve + copy + relink to the RESERVED tail; it returns A=0 instead of panicking when the heap is full.

### $01 banking — load-bearing
Steady state is `$01 = $34` (MEM_NORMAL): BASIC + KERNAL + I/O all banked OUT. Brief bracketed flips:
- `$35` (MEM_IO) — I/O on for VIC/color RAM/CIA1 (screen + keyboard matrix)
- `$36` (MEM_KERNAL) — KERNAL + I/O on (disk routines, `KERNAL_GETIN`/`SCNKEY`)
- `$37` (MEM_FP)  — BASIC + KERNAL + I/O all on (BASIC ROM FP routines)

If you JSR into a ROM routine without flipping `$01` first, you'll hit RAM garbage at that address. The `basic_op` macro (in `float.asm`) handles BASIC-ROM FP calls via a shared self-modifying envelope (`_fp_basic_envelope`); KERNAL disk calls use a similar pattern in `disk.asm`.

### Type system
Values are tagged via the `H_TYPE` byte in the 8-byte handle struct (see `defs.asm`: `H_PTR`, `H_SIZE`, `H_NEXT`, `H_TYPE`, `H_FLAGS`). Type constants `TYPE_INT`, `TYPE_FLOAT`, `TYPE_STR`, `TYPE_LIST`, `TYPE_DICT`, `TYPE_TUPLE`, `TYPE_BOOL`, `TYPE_NONE`, plus internal types like `TYPE_SUB` (subscript lvalue), `TYPE_NAME`, `TYPE_REF`. Integers are **fixed 32-bit signed two's-complement, stored inline in the handle** — the value occupies `H_PTR` (low 16 bits) + `H_SIZE` (high 16 bits), no heap payload. `alloc_inline_int` creates them; `gc_compact` skips `TYPE_INT` (nothing to move). Arithmetic wraps mod 2³² (only divide-by-zero traps). See `int_util.asm` for the shared value helpers (`int_load_a/b` type-check every operand: INT, or BOOL as 1/0, else `ERR_TYPE`; `int_enter2` / `int_post_b0` open and close a binary op) and `PLANS/fixed-32-integers.md`. Floats use MS-BASIC's native 5-byte FAC format (still boxed).

### Interpreter pipeline
- `admiral.asm` / `repl.asm` — entry, panic recovery (`error_handler`: one unwind path for every task — HW stack to `$FF`, FS to its end, RS to its end less `[root scope]` (task 0) or `[body, scope]` (spawned); the `panic_<code>` entries are a `$2C`-skip chain), the line editor (`_rpl_read_line`, what `INPUT(prompt, hist)` runs; UP/DOWN recall from the list whose handle INPUT leaves on FS, re-derefed per recall) and the shell runner: `shell_main` (root scope, SYS, `import_rs("SH")`) and `shell_run` (runs `SH` — the task's root scope first, SYS for task 0 only — as a body via `parser_exec` in a child scope (`scope_push_child`); the panic/`EXIT` re-entry point; task 0 without a runnable shell prints `?SH`, waits for a key and reboots). **There is no kernel REPL**: `examples/sh.admiral` is the shell (`INPUT` + `EXEC`, `HIST`, `_`), and the kernel holds no Admiral source — only the name constant `STR_SH_NAME`.
- `lexer.asm` — tokenizer (PETSCII uppercase keywords, `\n` `\r` `\t` `\\` `\"` `\'` `\0` `\xNN` string escapes). **Frameless**: `lexer_next`, `lexer_init`, `lexer_get_token_as_string`, the snapshot routines and `lexer_skip_block` build no V4' frame and never touch `W0..W3`/`B0..B7` (A/X/Y, the LEX_* cells, `LEX_TOKEN_END` as scan scratch; the token-to-string copy uses `ALLOC_SIZE`/`ALLOC_TYPE`/`GC_DEST`/`RV2`). Every scanner reads through `_lex_cur` / `_lex_next_char` (0 = end of source; a NUL byte ends it too). `lex_class` (128 B) is the only char table: flag bits `LXC_ID`/`LXC_HEX` + a code that is a handler index or the token kind itself; `_lh_op` derives `op=`, `<=`, `**=` … from the token numbering (`.errorif`s guard it — renumbering TK_* operators needs care). Snapshots are one 32-byte FS block: `lexer_save`, `lexer_reload` (return and keep: loops), `lexer_restore` (return and pop), `lexer_drop`. `skip_suite` skips a block as text via `lexer_skip_block`, so a skipped block is not lexed
- `scope.asm` — name lookup. A function call's scope links to the task's root scope under the key `^` (`STR_PARENT`; `_` is the shell's last result — sh.admiral binds `GLOBALS()["_"]` — and the object prototype link, never a scope link). At the end of the chain `scope_get` searches the system dict `SYS` (`KROOT_SYS`, created lazily by `sys_dict`; `SYS["SYS"] = SYS`) once. `IMPORT "NAME"` (`stmt_import`) loads a library into `SYS` unless present.
- `parser.asm` — Pratt expression parser + statement parser, one-pass
- `builtins.asm` — built-in functions (`PRINT`, `INPUT`, `LEN`, `RANGE`, `TYPE`, `ABS`, `INT`, `FLOAT`, `STR`, `REPR`, `HEX`, `SIN`, `COS`, `TAN`, `ATAN`, `EXP`, `LOG`, `SQRT`, `RND`, `CMP`, `MEM`, `GLOBALS`, `LOCALS`, `PEEK`, `POKE`, `LOAD`, `SAVE`, `DIR`, `RM`, `GETC`, ...)
- `tst_builtins.asm` (generated) — flat name tables (`builtin_names`, `str_methods`, `list_methods`, `dict_methods`) scanned by `name_lookup` (`try_builtin_lookup` wraps it; `led_dot` uses it for methods — tuples have none)
- Per-type implementations: `int_*.asm` (arithmetic split across files), `float.asm` (bridges to BASIC ROM), `str.asm` / `str_to_float.asm`, `list.asm`, `array.asm`, `dict.asm`, `val.asm`

Execution is direct one-pass interpretation — strings are callable, and a function call re-lexes and re-parses the body. Trades speed for memory.

### V4' calling convention
Most non-leaf routines use `preamble_args(H, N)` / `postamble`:
- `H` RS args (handle pointers, GC-rooted), `N` FS args (non-handle bytes/words).
- Preamble saves caller's `W0..W3` (`$10-$17`) and `B0..B7` (`$18-$1F`) into a 22-byte frame on FS, plus target_RSP, target_FSP, caller's FP. The body then owns the W/B file freely.
- Postamble restores W/B, RSP, FSP, FP, A. `RV` (`$0E`) and `RV2` (`$31`) are NOT in the saved region, so callees set them before returning.
- Tail-call helpers: `postamble_set_rv_ax`, `postamble_peek_rv`, `postamble_pop_rv`, `postamble_return_none`, etc.
- `preamble_call(MIN, MAX)` for user-level calls: handles arity check + tuple-unpack of args.

### Subsystems
- `plugins/*.asm` — disk-loaded TYPE_CODE plugins (`EDIT`, `SORT`): `IMPORT "EDIT"` (one shared copy in SYS) or `E = LOAD("EDIT")`. Built by `tools/build_plugin.py` (three-base assembly, fails on any load-address-dependent byte); they call the kernel only through the fixed jump table at $0810-$08DF (`src/sys.inc`, `src/systab.asm`, `src/plugin_rt.asm`). The table is append-only ABI. One ABI for every TYPE_CODE payload, CODE() blobs included: `jsr SYS_LENTER` header, **position-independent read-only payload, never pinned** — `LH` ($0C) holds the code *handle* and every trampoline re-derives the base from it, so GC may move an executing plugin. Own bytes reached only via the `lcall`/`ljmp`/`bra`/`lptr` macros in `src/pic.inc`; allocating kernel slots (`GATE` in sys.inc) only via `scall()` (relocation-safe return frame; the build tool rejects a bare `jsr`); mutable state in an FS-locals block via `SB` ($08) (`locals_alloc`, `lds`/`sts`/`ldws`/...); long-lived heap objects are parked in the `KROOTS` slots. Text output only through the `SYS_SCREEN_*` slots (the task's console may be hidden); a whole-screen plugin takes a console with `scall(SYS_CONSOLE)`. TYPE_CODE calls take up to 6 args (`W1 W2 W3 B0:B1 B2:B3 B4:B5`, count in `B6`). See `PLANS/pic-libraries.md` and EXTENSIONS.md. EDIT's unit tests inject a fixed-base image behind a fake handle (conftest `inject_edit_image`).
- **Consoles** (`src/console.asm`): one fullscreen text console per task (like Linux virtual consoles), no heap object naming them — console N is task N. Tables in `task.asm`: `t_scr_lo/hi` (the owner's 1000-byte TYPE_STR cell buffer, 0 = owns none; a GC root), `t_out` (the console task X prints on; owner ⇔ `t_out[x] == x`; inherited from the parent at SPAWN), `t_brk` (break request). ZP: `CON_VIS` ($4B) = the console the user wants shown and the only key-reading task; `CON_ON` ($4C) = the console whose cells are in $0400 (not $4E-$52: the BASIC ROM's FPWRT scratch). Task 0 owns console 0 from boot (its buffer is allocated by the first `CONSOLE()` anywhere). `CONSOLE()` / `SYS_CONSOLE` (`con_open`): allocate both buffers, then `t_out[cur] = cur`, `CON_VIS = cur`, switch, clear. The IRQ's CTRL+C= chord runs `con_next` (bytes only: `CON_VIS` := the next active owner); `con_service`, the first instruction of `task_switch` (every yield point) and called from `task_exit`, does the copies when `CON_VIS != CON_ON` ($0400 → old owner's buffer if it still has one, new buffer → $0400, colour fill). `screen.asm` derefs `t_scr[t_out[ts_cur]]` on every row access when that console is not `CON_ON` (row tables are payload-relative), so no raw pointer is cached anywhere: nothing to refresh after GC, a switch or an exit. `task_exit` calls `con_close_x`, which drops the buffer, sends `t_out` dependents to 0 and, if the dying task was `CON_VIS`, shows the next owner at once. Invariants: task 0 is always an active owner; for x ≠ 0 `t_scr[x] ≠ 0` ⇔ `t_out[x] == x`; `CON_VIS` names an active owner; hidden ⇒ buffered. Keyboard: `kbd_getchar` yields until `ts_cur == CON_VIS`, `KEY()` returns NONE otherwise. Breaks: the IRQ latches a RUN/STOP press (not a release) into `t_brk[CON_VIS]`; `KILL(T)` sets `t_brk` of the task whose result channel is `T` to `$80|EH_KILL` (the IRQ ORs its `$80` in, so the bit survives); `panic_break` copies the bit to `eh_mode` and `error_handler` then skips the SH restart (RUN/STOP alone restarts a bound SH); `task_brk_check` (parser_stmt, RECV and SLEEP loops; the only caller of `panic_break`) takes it as ERR_BREAK, and `_ts_runnable` treats a pending request as runnable so a blocked task wakes to die. EDIT takes a console with `scall(SYS_CONSOLE)`, waits through `SYS_KBD_GETCHAR` (other tasks run and may GC, so it rebases its buffer pointers after every key) and leaves a blank screen.
- `plugins/gfx/*.asm` — the graphics primitives (`HIRES_PLOT`, `MC_DRAW`, …), one TYPE_CODE plugin per routine, built by the same `tools/build_plugin.py`. Not disk files of their own: `tools/pack_object.py` seeds them onto the pack-time mock disk so `examples/{text,hires,mc}.admiral` can `LOAD()` them into the dict they `SAVE` (the `OBJECT_EXAMPLES` Makefile rule). Shared constants in `plugins/gfx/gfx.inc`.
- `screen.asm` — VIC-II text mode (40x25, screen at `$0400`, color at `$D800`) onto the running task's output console (`scr_row_offset_to_w2` picks $0400 or the console buffer per row)
- `disk.asm` — KERNAL-based 1541 driver + object-graph serialization. `SAVE`/`LOAD` walk reference graphs (cycles and shared references preserved). 16-bit scalar lengths so individual STR/INT/etc. payloads can exceed 256 bytes.
- `keyboard.asm` — KERNAL `GETIN` via bracketed bank flip; IRQ/NMI handlers for RUN/STOP, RESTORE (pause only: red border until pressed again), and timer
- `print.asm` / `int_to_str.asm` / `val.asm` — string conversion + display

### Hardware
Mandatory: stock C64 + 1541-compatible drive (any serial-bus device that speaks the standard DOS — VICE's true-1541 emulation works, KERNAL routines do the talking). No optional hardware extensions yet (no SID/audio, no sprite/hi-res, no REU/cartridge).

## Working with this code

- Kernel size is heap: run `make prg` and check `build/admiral.prg` size; the load address is in the first 2 bytes (LE) and `top = load + len - 2`. `HEAP_BASE` is the next page above it. Target: top below `$8000` (30 720 bytes).
- 6502 sign-bit gotcha: `bmi`/`bpl` on register/zp byte test BIT 7, not "value < 0". If a byte index can legitimately reach $80..$FF, use `cpx #0 / bne` or `txa / bne`, not `bpl`. See `int_divmod.asm` outer loop for an example fix.
- Macro vs subroutine for `fs_push_byte` / `fs_pop_byte`: macros expand to ~10-14 bytes inline. The `_call` subroutine forms (`fs_push_byte_call`, `fs_pop_byte_call`) are 3-byte JSRs — prefer them in any loop or any cold path where size matters more than 6 cycles.
- BASIC FP routines (FADDT, FMULTT, FDIVT, INT, SIN, COS, TAN, EXP, LOG, SQR, ATN) trash `$53..$70` (FAC1/FAC2 + scratch). Bracket every FP call with `_basic_zp_save` / `_basic_zp_restore` if you have anything live in zero page that overlaps.
- A BASIC ROM floating-point error (overflow, illegal quantity, division by zero) leaves through the ROM's error vector `$0300`, which boot points at `fp_rom_error` (float.asm): it restores `$01` and zero page and panics with `ERR_OVERFLOW` / `ERR_DIV_ZERO`. The test harness sets the same vector in `_boot`.
- BASIC ROM is read with `$01 = $37` (MEM_FP); without that, you'll JSR into garbage RAM where ROM thinks it is. The `basic_op` macro handles this for you.
- KERNAL disk routines similarly need `$01 = $36` (MEM_KERNAL). The disk.asm wrappers do the flip.
- Tests use py65 — `tests/conftest.py` has `h` (plain), `hfp` (BASIC + KERNAL ROM loaded for FP tests), `hd` (mocked 1541 via `KernalDiskMock`) and `hde` (`hd` + the EDIT plugin on the disk), plus shared helpers (`scr`, `con_rows`, `mem`/`poke` — `CON_VIS`/`CON_ON` are `.const`s, mapped by name —, `run_src`, `run_through_panics`, `free_list`, `Keys`/`Spin`/`CON` keyboard scripting). No IRQ runs: tests poke `CON_VIS`, `t_brk`, `TASK_SWITCH_PENDING` by hand or run `irq_handler` once (`test_task._irq`); a busy loop needs `run_preempted` (test_console) to get its slice. Every `parser_eval` call gets a fresh scope, but spawned tasks persist across calls. The harness has no memory map of its own: it boots like `admiral.asm` (`_boot`), reserves a scratch window above the kernel for hand-placed objects (`h.scratch + off`, `place_str` & co.) and pins `HEAP_BASE` above it; read `h.heap_base`, `h.handle_top`, `h.fs_end`, `h.rs_end` instead of constants. `ADMIRAL_FS_PROFILE=1` logs each call's FS/RS depth to `/tmp/admiral_fs_profile.txt`. py65 doesn't simulate banking — every address is RAM — so ROM loading is just `mpu.memory[$A000:$C000] = basic_rom`. Real-hardware behavior with `$01` flips is lost in tests; verify visually under VICE if banking semantics matter.
- `examples/*.admiral` are user-space Admiral programs. They get packed by `tools/pack_str_record.py` into single TYPE_STR records on the disk image, callable via `F=LOAD("NAME"); F()`. Source uses PETSCII uppercase — keywords (`IF`, `WHILE`, `RETURN`, ...), names, and string contents.
- `NONE` is an ordinary value: `dict_get` returns the `MISSING` sentinel (`statics.asm`, a `TYPE_MISSING` handle overlapping `NONE`'s tail, compared by address only) for an absent key, so `X = NONE` binds `X` and shadows outer scopes; `DEL X` unbinds. `scope_get` panics with `ERR_NAME` ($0B) on a miss. `MISSING` never reaches user code: `D[K]` / `O.A` and the plugin ABI (`SYS_DICT_GET` → `dict_get_none`) map it to `NONE` via `rv_missing_to_none`; never push it on RS or store it.
- Subscripts go through `array_index` (array.asm): INT index, negative counts from the end, `ERR_INDEX` ($0C) outside the length — shared by read, write, `DEL` and string indexing; slices through `array_slice` (16-bit, Python clipping). Don't hand-roll either.
- Before writing a load/peek/deref sequence inline, check the "Shared building blocks" table in ARCHITECTURE.md (`rs_dup`, `rs1_deref_w2`, `block_w0_to_w2`, `expr_value`, `_acc_cat`, `alloc_str`, …).
- The per-task context (what a task switch copies) is defined once by `_ts_ctx_tab` in `task.asm`: ZP `$02-$1F`, `$31-$47`, the lexer's non-ZP state, the line editor. A new per-task variable at a fixed address is a new table row (the image is contiguous in the block from `TB_ZPSAVE`; `.errorif`s check the `TB_*` offsets).
- Speed: `preamble`+`postamble` cost ~760 cycles per V4' call (~60 % of all cycles in typical programs; a token costs ~250). On a hot path prefer a frameless routine that leaves the W/B file alone, as the lexer and `nud_name`/`nud_str` do, over tightening a framed one.
- `tests/test_regressions.py` holds one test per bug fixed in the 2026-12 review round (bounds, 16-bit lengths, dict literals, SAVE/LOAD limits, scheduler, type checks).
- `README.md` is the user-facing README. Keep it in sync when adding builtins or changing visible behavior.
