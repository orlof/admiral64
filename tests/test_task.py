"""Cooperative multitasking core (src/task.asm): SPAWN + YIELD + context switch.

Two tasks share the heap and screen but have SEPARATE scopes (process-scope
isolation — a task can't see main's variables) and their own FS/RS, ZP
register file and hardware stack (copy-swapped). Preemption (timer IRQ) is a
later layer; these drive the switch cooperatively via YIELD.

Because scopes are isolated, the observable shared channel here is the screen:
each context has its own cursor, so tasks write to distinct cells via CURSOR.
"""
from __future__ import annotations

import pytest

from conftest import RV
from test_parser import _eval, _eval_str
from test_wm import run as wrun

SCREEN = 0x0400


def scr(h, col, row):
    return h.mpu.memory[SCREEN + row * 40 + col]


def run(h, src, max_steps=15_000_000):
    from test_str import place_str
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.call("parser_eval", max_steps=max_steps)


def test_spawn_runs_task_body(h):
    # Task writes 'T' at (0,2); it must actually execute after the yield.
    run(h, 'SPAWN("CURSOR(0, 2)\\nPRINT \\"T\\"")\nYIELD()')
    assert scr(h, 0, 2) == 0x14        # 'T'


def test_task_returns_control_to_main(h):
    # After the task runs and exits, main continues and prints 'M' at (0,4).
    run(h, 'SPAWN("CURSOR(0, 2)\\nPRINT \\"T\\"")\nYIELD()\nCURSOR(0, 4)\nPRINT "M"')
    assert scr(h, 0, 2) == 0x14        # 'T' (task)
    assert scr(h, 0, 4) == 0x0D        # 'M' (main, screencode $0D)


def test_interleave_ordering(h):
    # main:'A'@(0,0) yield task:'B'@(1,0) yield main:'C'@(2,0) yield task:'D'@(3,0)
    src = ('SPAWN("CURSOR(1,0)\\nPRINT \\"B\\"\\nYIELD()\\nCURSOR(3,0)\\nPRINT \\"D\\"")\n'
           'CURSOR(0,0)\nPRINT "A"\n'
           'YIELD()\n'
           'CURSOR(2,0)\nPRINT "C"\n'
           'YIELD()')
    run(h, src)
    assert scr(h, 0, 0) == 0x01        # 'A'
    assert scr(h, 1, 0) == 0x02        # 'B'
    assert scr(h, 2, 0) == 0x03        # 'C'
    assert scr(h, 3, 0) == 0x04        # 'D'


def test_task_scope_is_isolated(h):
    # G defined in main is invisible to the task; the task defining its own G
    # doesn't touch main's. Task writes G to screen; main writes its own.
    src = ('G = 5\n'
           'SPAWN("G = 9\\nCURSOR(0,6)\\nPRINT STR(G)")\n'
           'YIELD()\n'
           'CURSOR(0,7)\nPRINT STR(G)')
    run(h, src)
    assert scr(h, 0, 6) == 0x39        # '9' (task's G)
    assert scr(h, 0, 7) == 0x35        # '5' (main's G, unchanged)


def test_slot_reused_after_task_exits(h):
    run(h, ('SPAWN("CURSOR(0,2)\\nPRINT \\"X\\"")\nYIELD()\n'
            'SPAWN("CURSOR(0,3)\\nPRINT \\"Y\\"")\nYIELD()'))
    assert scr(h, 0, 2) == 0x18        # 'X' (first task)
    assert scr(h, 0, 3) == 0x19        # 'Y' (second task in the reused slot)


def test_yield_with_no_other_task_is_noop(h):
    assert _eval(h, 'X = 3\nYIELD()\nX') == 3


def test_task_survives_gc_in_main(h):
    # The task holds a list across a yield; main churns the heap (mark/sweep/
    # compact) between yields; the task's roots must survive.
    src = ('SPAWN("T = [7, 8, 9]\\nYIELD()\\nCURSOR(0,5)\\nPRINT STR(T[1])")\n'
           'YIELD()\n'                       # task builds T, yields back
           'i = 0\n'
           'WHILE i < 40:\n'
           '  junk = "z" * 40\n'
           '  i = i + 1\n'
           'YIELD()')                        # resume task; T[1] must be 8
    run(h, src, max_steps=30_000_000)
    assert scr(h, 0, 5) == 0x38            # '8'


def test_three_tasks_spawn_and_run(h):
    # Spawn three tasks (slots 1,2,3), each writes to a distinct screen row;
    # round-robin YIELDs let each run once.
    src = ('SPAWN("CURSOR(0,10)\\nPRINT \\"A\\"")\n'
           'SPAWN("CURSOR(0,11)\\nPRINT \\"B\\"")\n'
           'SPAWN("CURSOR(0,12)\\nPRINT \\"C\\"")\n'
           'YIELD()\nYIELD()\nYIELD()')
    run(h, src, max_steps=20_000_000)
    assert scr(h, 0, 10) == 0x01       # 'A'
    assert scr(h, 0, 11) == 0x02       # 'B'
    assert scr(h, 0, 12) == 0x03       # 'C'


def test_spawn_all_slots_then_full_errors(h):
    # 3 spawnable slots (1..3); a 4th SPAWN with all busy panics ERR_TASK ($09).
    import pytest as _pt
    from test_str import place_str
    from conftest import ERROR_CODE_ZP
    body = 'WHILE 1:\\n  YIELD()'          # never exits → keeps its slot
    src = (f'SPAWN("{body}")\nSPAWN("{body}")\nSPAWN("{body}")\nSPAWN("{body}")')
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    with _pt.raises(Exception):
        h.call("parser_eval", max_steps=8_000_000)
    assert h.mpu.memory[ERROR_CODE_ZP] == 0x09    # ERR_TASK


def test_preemption_switches_at_statement_boundary(h):
    # No explicit YIELD in main. Simulate a periodic timer IRQ (set the flag
    # every ~800 instructions); parser_stmt switches at statement boundaries.
    # Main runs a long loop so the task gets preempted-in and finishes.
    from test_str import place_str
    src = ('SPAWN("CURSOR(0,13)\\nPRINT \\"P\\"")\n'
           'i = 0\nWHILE i < 150:\n  i = i + 1')
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    pend = h.sym["TASK_SWITCH_PENDING"]
    sentinel = 0xFFFE
    h.mpu.memory[0x0100 + h.mpu.sp] = (sentinel >> 8) & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = sentinel & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["parser_eval"]
    n = 0
    for _ in range(15_000_000):
        if h.mpu.pc == sentinel + 1:
            break
        n += 1
        if n % 800 == 0:
            h.mpu.memory[pend] = 1        # periodic timer tick
        h.mpu.step()
    assert scr(h, 0, 13) == 0x10          # 'P' — task ran with no explicit YIELD


def test_getc_yields_to_task_while_waiting(hd):
    # GETC() spins on an empty keyboard; while waiting it must yield to a
    # spawned task (blocking-call yield). Queue is empty ($00) for a few
    # polls, then 'X'. The task prints during the empty polls.
    from test_parser import _stub_getin_queue
    from test_str import place_str
    _stub_getin_queue(hd, bytes([0, 0, 0, 0, 0, ord("X")]))
    src = ('SPAWN("CURSOR(0,14)\\nPRINT \\"Y\\"")\n'
           'GETC()')
    handle = place_str(hd, hd.scratch, list(src.encode("ascii")))
    hd.rs_push(handle)
    hd.call("parser_eval", max_steps=15_000_000)
    assert scr(hd, 0, 14) == 0x19       # 'Y' — task ran during the GETC wait


def test_each_task_writes_to_its_own_window(hw):
    # The crash fix: current-window is per-task. Task 1 opens window A and
    # prints into it; main opens window B and prints into it. Neither's output
    # lands in the other's window (shared global current-window used to cross
    # them and overflow a heap buffer -> GC JAM).
    # (The task stays alive on a YIELD: a task's window closes when it exits.
    # The WM library is handed to the task through its ENV.)
    h = hw
    src = ('SPAWN("A = WM.WINDOW(X=2, Y=2, W=8, H=4, T=\\"A\\")\\nPRINT \\"X\\"\\nYIELD()", <"WM": WM>)\n'
           'YIELD()\n'                                   # task: opens A, prints X, parks
           'B = WM.WINDOW(X=20, Y=2, W=8, H=4, T="B")\n'
           'PRINT "Y"')
    wrun(h, src, max_steps=40_000_000)
    # A interior origin (3,3); X there. B interior origin (21,3); Y there.
    assert scr(h, 3, 3) == 0x18       # 'X' in task's window A
    assert scr(h, 21, 3) == 0x19      # 'Y' in main's window B
    # A's cell must NOT hold main's 'Y' and vice versa (no cross-write).
    assert scr(h, 3, 3) != 0x19
    assert scr(h, 21, 3) != 0x18


def test_only_focused_task_reads_keyboard(hd):
    # Focus gates the keyboard: task 0 (REPL) is focused at boot; a spawned
    # task's GETC must NOT steal keys — it yields until focused. Here the
    # spawned task loops GETC-ing into a screen cell; with focus on task 0
    # it should read NOTHING even though keys are queued for task 0.
    from test_parser import _stub_getin_queue
    from test_str import place_str
    _stub_getin_queue(hd, bytes([ord("A"), ord("B"), ord("C"), 0, 0, 0]))
    # Task tries to GETC and mark row 15; main GETCs 3 keys (it is focused).
    src = ('SPAWN("K = GETC()\\nCURSOR(0,15)\\nPRINT K")\n'
           'A = GETC()\nB = GETC()\nC = GETC()\n'
           'CURSOR(0,16)\nPRINT A')
    handle = place_str(hd, hd.scratch, list(src.encode("ascii")))
    hd.rs_push(handle)
    hd.call("parser_eval", max_steps=20_000_000)
    # Main (focused) got 'A'; the task never read (row 15 still blank).
    assert scr(hd, 0, 16) == 0x01       # 'A' read by focused main
    assert scr(hd, 0, 15) == 0x00       # task read nothing (unfocused)


def test_key_returns_none_without_focus(hd):
    # KEY() is the non-blocking poll: an unfocused task used to read GETIN
    # anyway and steal the focused shell's keys. It gets NONE now.
    from test_parser import _stub_getin_queue
    from test_str import place_str
    _stub_getin_queue(hd, bytes([ord("A"), 0, 0]))
    # (PRINT KEY() straight: a NONE-valued name reads as unbound in a body.)
    src = ('SPAWN("CURSOR(0,15)\\nPRINT KEY()")\n'
           'YIELD()\n'                              # the task polls, exits
           'A = GETC()\nCURSOR(0,16)\nPRINT A')
    handle = place_str(hd, hd.scratch, list(src.encode("ascii")))
    hd.rs_push(handle)
    hd.call("parser_eval", max_steps=20_000_000)
    assert hd.mpu.memory[hd.sym["t_state"] + 1] == 0   # task ran to its end
    assert scr(hd, 0, 15) == 0x0E       # 'N' of NONE: it did not read 'A'
    assert scr(hd, 0, 16) == 0x01       # the focused main got it


def test_focus_cycle_hands_keyboard_to_task(h):
    # task_focus_next moves focus to the next active task; then that task's
    # GETC reads while the (now unfocused) main would yield.
    from test_parser import _stub_getin_queue
    from test_str import place_str
    _stub_getin_queue(h, bytes([ord("Z"), 0, 0]))
    src = 'SPAWN("K = GETC()\\nCURSOR(0,17)\\nPRINT K")\nYIELD()'
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    # Simulate a C= tap: hand focus to task 1 before running.
    h.mpu.memory[h.sym["TASK_FOCUS"]] = 1
    h.call("parser_eval", max_steps=20_000_000)
    assert scr(h, 0, 17) == 0x1A        # 'Z' read by the now-focused task


def test_line_editor_state_is_per_task(h):
    """The in-progress line edit (repl_line_buf + anchor/base_col/len) must
    round-trip per task. Two shells (main REPL + a spawned shell's INPUT) each
    sit parked mid-edit inside _rpl_read_line; a shared buffer let one clobber
    the other's anchor row, so the main line 'jumped' into the spawned
    window. Verify the task switch saves/restores each task's edit state."""
    LBUF = h.sym["repl_line_buf"]
    LEN = h.sym["repl_line_len"]
    ANCHOR = h.sym["repl_line_anchor_row"]
    BASE = h.sym["repl_base_col"]
    # Task 1 needs a task block (SPAWN carves it); park it on a YIELD. Both
    # tasks are fullscreen (wm_cur_h == 0) so ts_load_target_zp's
    # wm_reactivate takes the safe no-list path.
    run(h, 'SPAWN("YIELD()")\nYIELD()')

    # Task 0 is mid-edit on "MAIN" at anchor row 5, base col 1.
    h.mpu.memory[ts := h.sym["ts_cur"]] = 0
    for i, c in enumerate(b"MAIN"):
        h.mpu.memory[LBUF + i] = c
    h.mpu.memory[LEN] = 4
    h.mpu.memory[ANCHOR] = 5
    h.mpu.memory[BASE] = 1
    h.call("ts_save_cur_zp")            # -> t_ledit[0]

    # Switch in task 1 (fresh), then edit "SHELL" at anchor row 20, base col 2.
    h.mpu.memory[h.sym["ts_target"]] = 1
    h.call("ts_load_target_zp")
    for i, c in enumerate(b"SHELL"):
        h.mpu.memory[LBUF + i] = c
    h.mpu.memory[LEN] = 5
    h.mpu.memory[ANCHOR] = 20
    h.mpu.memory[BASE] = 2
    h.mpu.memory[ts] = 1
    h.call("ts_save_cur_zp")            # -> t_ledit[1]

    # Switch back to task 0: its edit must be exactly as left, not "SHELL".
    h.mpu.memory[h.sym["ts_target"]] = 0
    h.call("ts_load_target_zp")
    assert bytes(h.mpu.memory[LBUF:LBUF + 4]) == b"MAIN"
    assert h.mpu.memory[LEN] == 4
    assert h.mpu.memory[ANCHOR] == 5    # not 20 — the bug's smoking gun
    assert h.mpu.memory[BASE] == 1


# --- window lifecycle across tasks -------------------------------------------

def _windows_handle(h):
    return h.read_word(h.sym["KROOTS_BASE"] + 2 * 2)        # KROOT_WINDOWS


def _windows_len(h):
    ptr = h.read_word(_windows_handle(h))              # H_PTR
    return h.read_word(ptr)                            # O_LEN


def test_resume_after_window_closed_falls_back_to_root(hw):
    """A task suspended with window A current; A vanishes from WINDOWS while
    it sleeps (another task closed it). On resume the task must reattach to
    ROOT instead of panicking in wm_reactivate → error_handler."""
    h = hw
    src = ('SPAWN("W = WM.WINDOW(X=2, Y=2, W=10, H=5, T=\\"A\\")\\nYIELD()\\nCURSOR(0, 20)\\nPRINT \\"K\\"", <"WM": WM>)\n'
           'YIELD()')
    wrun(h, src, max_steps=40_000_000)
    assert _windows_len(h) == 2
    # Drop the task's window from WINDOWS (last element): O_LEN = 1.
    h.write_word(h.read_word(_windows_handle(h)), 1)
    # Resume the task from a fresh main program.
    run(h, 'YIELD()', max_steps=20_000_000)
    assert scr(h, 0, 20) == 0x0B        # 'K' printed via ROOT, no panic
    assert h.mpu.memory[h.sym["t_state"] + 1] == 0     # ...and the task ran to its end


def test_task_exit_closes_its_window(hw):
    """A task that opened a window and exits normally: the kernel drops the
    window from WINDOWS and requests a repaint (WM_REFRESH_PENDING); the
    WM library's REFRESH then erases its frame."""
    h = hw
    wrun(h, 'SPAWN("W = WM.WINDOW(X=2, Y=2, W=10, H=5, T=\\"A\\")", <"WM": WM>)\nYIELD()',
         max_steps=40_000_000)
    assert h.mpu.memory[h.sym["t_state"] + 1] == 0     # task exited
    assert _windows_len(h) == 1                        # only ROOT left
    assert h.mpu.memory[h.sym["WM_REFRESH_PENDING"]] == 1
    assert scr(h, 2, 2) == 0x70                        # stale frame until a repaint
    wrun(h, 'WM.REFRESH()')
    assert scr(h, 2, 2) != 0x70                        # frame corner repainted
    assert h.mpu.memory[h.sym["WM_REFRESH_PENDING"]] == 0


def test_task_exit_closes_all_its_windows(hw):
    """Every window the task opened goes, not only its current one: a task
    that opened A and B, USEd A and exited used to leave B in WINDOWS for
    good (its handle died with the task's scope, nobody could CLOSE it)."""
    h = hw
    wrun(h, 'SPAWN("A = WM.WINDOW(X=2, Y=2, W=10, H=5, T=\\"A\\")\\n'
            'B = WM.WINDOW(X=20, Y=2, W=10, H=5, T=\\"B\\")\\nWM.USE(P=A)", <"WM": WM>)\n'
            'YIELD()', max_steps=40_000_000)
    assert h.mpu.memory[h.sym["t_state"] + 1] == 0
    assert _windows_len(h) == 1                        # only ROOT left
    assert h.mpu.memory[h.sym["WM_REFRESH_PENDING"]] == 1


def test_task_exit_keeps_borrowed_window(hw):
    """A window belongs to the task that opened it ("O"): one that merely
    USEd another task's window leaves it in place when it exits."""
    h = hw
    wrun(h, 'C = WM.WINDOW(X=2, Y=2, W=10, H=5, T="C")\n'
            'WM.USE(P=ROOT)\n'
            'SPAWN("WM.USE(P=C)\\nPRINT \\"X\\"", <"WM": WM, "C": C>)\n'
            'YIELD()', max_steps=40_000_000)
    assert h.mpu.memory[h.sym["t_state"] + 1] == 0
    assert _windows_len(h) == 2                        # ROOT + C
    assert scr(h, 3, 3) == 0x18                        # 'X' landed in C
    assert h.mpu.memory[h.sym["WM_REFRESH_PENDING"]] == 0


# --- panics inside a spawned task --------------------------------------------

def _q(src: str) -> str:
    """Quote Admiral source for embedding inside a "..." string literal."""
    return src.replace('\\', '\\\\').replace('"', '\\"').replace('\n', '\\n')


def _run_through_panics(h, src, max_steps=20_000_000):
    """Like run(), but does not stop at error_handler: the kernel's own
    recovery path runs and the program continues until parser_eval returns.
    Needs the `hd` fixture — error_handler closes disk channels through the
    KERNAL mock."""
    from test_str import place_str
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    sentinel = 0xFFFE
    h.mpu.memory[0x0100 + h.mpu.sp] = (sentinel >> 8) & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = sentinel & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["parser_eval"]
    for _ in range(max_steps):
        if h.mpu.pc == sentinel + 1:
            return
        if h.kernal_mock is not None and h.kernal_mock.step_hook():
            continue
        h.mpu.step()
    raise TimeoutError(f"pc=${h.mpu.pc:04X}")


def test_panic_in_task_leaves_main_intact(hd):
    """A spawned task hits an unknown name. error_handler must unwind THAT
    task's stacks (not task 0's snapshot, which task 0 is suspended on),
    end the task, and hand control back: main's variables and stacks are
    untouched and the slot is free again."""
    src = ('X = 5\n'
           'SPAWN("FOO")\n'
           'YIELD()\n'
           'CURSOR(0, 18)\nPRINT STR(X)')
    _run_through_panics(hd, src)
    assert scr(hd, 0, 18) == 0x35            # '5' — main resumed correctly
    assert hd.mpu.memory[hd.sym["t_state"] + 1] == 0   # task slot freed
    assert hd.mpu.memory[hd.sym["ts_cur"]] == 0


def test_panic_in_task_restarts_task_shell(hd):
    """A task that bound SHELL in its own scope gets it restarted after a
    panic, in the task (ROOT_SCOPE is per task)."""
    body = ('SHELL = "CURSOR(0, 19)\\nPRINT \\"R\\"\\nYIELD()"\n'
            'FOO')
    src = ('SPAWN("' + _q(body) + '")\n'
           'YIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    _run_through_panics(hd, src)
    assert scr(hd, 0, 19) == 0x12            # 'R' — the task's SHELL ran after the panic
    assert scr(hd, 0, 18) == 0x0D            # 'M' — main resumed
    assert hd.mpu.memory[hd.sym["t_state"] + 1] == 1   # task parked in its shell


def test_panic_in_windowed_task_keeps_its_window(hw):
    """The task's output target after a panic is its own window, not ROOT."""
    hd = hw
    body = ('W = WM.WINDOW(X=2, Y=2, W=12, H=6, T="A")\n'
            'SHELL = "PRINT \\"Z\\"\\nYIELD()"\n'
            'FOO')
    src = ('WM = LOAD("WM")\n'
           'SPAWN("' + _q(body) + '", <"WM": WM>)\n'
           'YIELD()')
    _run_through_panics(hd, src)
    # The error text and the 'Z' both landed inside A's interior (cols 3..12,
    # rows 3..6): the '?' of "?ERR" is the first cell written.
    inside = [scr(hd, c, r) for r in range(3, 7) for c in range(3, 13)]
    assert 0x3F in inside                   # '?'
    assert 0x1A in inside                   # 'Z'
    assert scr(hd, 0, 0) in (0x00, 0x20)     # nothing spilled into ROOT's corner


# --- suspended task vs. another task's GC compaction ---------------------------

def test_suspended_task_lexer_survives_compaction(h):
    """Task 1 sleeps mid-program. Main drops garbage that sits BELOW the
    task's source string, forces a full GC (MEM() compacts), then allocates
    new data over the source's old location. The task must resume lexing
    from the moved payload: its saved LEX_* are offsets, rebased on switch-in."""
    src = ('J = "x" * 600\n'                       # garbage-to-be, below the body
           'SPAWN("A = 1\\nYIELD()\\nCURSOR(0, 21)\\nPRINT \\"Q\\"")\n'
           'J = 0\n'
           'YIELD()\n'                              # task runs to its YIELD
           'MEM()\n'                                # mark/sweep/COMPACT: body slides down
           'K = "z" * 700\n'                        # overwrite the old bytes
           'YIELD()')                               # resume the task
    run(h, src, max_steps=30_000_000)
    assert scr(h, 0, 21) == 0x11        # 'Q' — parsed from the moved source


def test_gc_keeps_suspended_task_window(h):
    """A suspended task's current window (block TB_WMCUR) is a GC root. A
    task that does not keep its window in a variable (SEND(Q, WM.WINDOW(..))
    and USE) would otherwise lose it once another task CLOSEs it: the dict
    is freed, the handle may be reused by a new window, wm_find_idx_c
    accepts that one and the task writes into the wrong window."""
    from test_wmcore import _free_list
    run(h, 'SPAWN("YIELD()")\nYIELD()')               # task 1 parked on YIELD
    TB_WMCUR = 0x19C                                   # defs.asm
    blk = h.mpu.memory[h.sym["t_blk_lo"] + 1] | (h.mpu.memory[h.sym["t_blk_hi"] + 1] << 8)
    win = h.alloc_str(16)                              # referenced from nowhere else
    h.write_word(blk + TB_WMCUR, win)
    h.call("gc_collect")
    assert win not in _free_list(h)
    h.write_word(blk + TB_WMCUR, 0)                    # fullscreen: no root
    h.call("gc_collect")
    assert win in _free_list(h)


# --- HW-stack image restore is NMI-safe --------------------------------------

def test_switch_sets_sp_before_restoring_stack_image(h):
    """During the load loop in task_switch / task_exit, S must already be the
    target's SP: an NMI pushes at S and must not land inside the bytes being
    written. Spawn a task, then single-step through the first switch and
    check S at every store into page 1."""
    from test_str import place_str
    handle = place_str(h, h.scratch, list(b'SPAWN("YIELD()")'))
    h.rs_push(handle)
    h.call("parser_eval", max_steps=5_000_000)
    def _sta_after(label):                        # the `sta $0100,y` after the lda
        pc = h.sym[label]
        while bytes(h.mpu.memory[pc:pc + 3]) != b"\x99\x00\x01":
            pc += 1
        return pc
    store_sw = _sta_after("_tsw_ld_ld")
    store_ex = _sta_after("_tex_ld")
    hwsp = h.sym["t_hwsp"]
    sentinel = 0xFFFE
    h.mpu.memory[0x0100 + h.mpu.sp] = (sentinel >> 8) & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = sentinel & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["task_switch"]
    stores = 0
    for _ in range(5_000_000):
        if h.mpu.pc == sentinel + 1:
            break
        if h.mpu.pc in (store_sw, store_ex):
            target = h.mpu.memory[h.sym["ts_target"]]
            assert h.mpu.sp == h.mpu.memory[hwsp + target], \
                f"S=${h.mpu.sp:02X} while writing target {target}'s image"
            stores += 1
        h.mpu.step()
    else:
        raise TimeoutError
    assert stores > 0                               # both loops were exercised


# --- shell-restart guard is per task ------------------------------------------

def test_shell_retry_guard_is_per_task(hd):
    """Task 0's pending shell-restart guard must survive another task
    reaching a key wait (which clears only that task's own guard)."""
    from test_parser import _stub_getin_queue
    from test_str import place_str
    _stub_getin_queue(hd, bytes([0, 0, 0]))
    guard = hd.sym["t_shell_retry"]
    hd.mpu.memory[guard + 0] = 1                       # task 0: restart pending
    src = 'SPAWN("K = GETC()")\nYIELD()'          # task 1 enters GETC (unfocused → yields)
    handle = place_str(hd, hd.scratch, list(src.encode("ascii")))
    hd.rs_push(handle)
    hd.call("parser_eval", max_steps=10_000_000)
    assert hd.mpu.memory[guard + 0] == 1               # untouched by task 1
    assert hd.mpu.memory[guard + 1] == 0


# --- IRQ: focus chord + time slice --------------------------------------------

def _irq(h):
    """Run irq_handler once as the hardware would (RTI frame), with KERNAL
    SCNKEY stubbed to RTS (py65 has no keyboard)."""
    h.mpu.memory[0xEA87] = 0x60                       # KERNAL_SCNKEY → rts
    sentinel = 0xFFFE
    for b in ((sentinel >> 8) & 0xFF, sentinel & 0xFF, 0x00):   # PC hi, PC lo, P
        h.mpu.memory[0x0100 + h.mpu.sp] = b
        h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["irq_handler"]
    for _ in range(5_000):
        if h.mpu.pc == sentinel:
            return
        h.mpu.step()
    raise TimeoutError


def _keys_row7(h, pressed_bits):
    # irq_handler selects row 7, reads PRB, inverts: a pressed key is a 0 bit.
    h.mpu.memory[0xDC01] = (~pressed_bits) & 0xFF


def test_focus_cycles_on_ctrl_cbm_chord_only(h):
    h.mpu.memory[h.sym["t_state"] + 1] = 1            # a second task to focus
    focus = h.sym["TASK_FOCUS"]
    _keys_row7(h, 0x20)                               # bare C=
    _irq(h)
    assert h.mpu.memory[focus] == 0                   # no longer a hotkey
    _keys_row7(h, 0x24)                               # CTRL + C=
    _irq(h)
    assert h.mpu.memory[focus] == 1
    assert h.mpu.memory[h.sym["WM_REFRESH_PENDING"]] == 2   # focus changed: raise
    _irq(h)                                           # still held: no repeat
    assert h.mpu.memory[focus] == 1
    _keys_row7(h, 0x00)                               # released
    _irq(h)
    _keys_row7(h, 0x24)
    _irq(h)                                           # pressed again → wraps
    assert h.mpu.memory[focus] == 0


def test_time_slice_requests_switch_every_n_ticks(h):
    _keys_row7(h, 0x00)
    pend = h.sym["TASK_SWITCH_PENDING"]
    for _ in range(5):
        _irq(h)
        assert h.mpu.memory[pend] == 0
    _irq(h)
    assert h.mpu.memory[pend] == 1                    # 6th tick
    h.mpu.memory[pend] = 0
    for _ in range(5):
        _irq(h)
    assert h.mpu.memory[pend] == 0
    _irq(h)
    assert h.mpu.memory[pend] == 1


def test_switch_in_starts_fresh_slice(h):
    """A task switched in through a yield (GETIN poll, RECV, SLEEP) gets a
    full slice of its own, not the outgoing task's leftovers: it used to
    lose the CPU on its first statement when the slice was about to end."""
    run(h, 'SPAWN("YIELD()")\nYIELD()')               # task 1 parked on YIELD
    h.mpu.memory[h.sym["TASK_TICKS"]] = 1
    h.mpu.memory[h.sym["TASK_SWITCH_PENDING"]] = 1
    h.mpu.memory[h.sym["ts_target"]] = 1
    h.call("ts_load_target_zp")                        # task_switch/task_exit path
    assert h.mpu.memory[h.sym["TASK_TICKS"]] == 6      # TASK_SLICE_TICKS
    assert h.mpu.memory[h.sym["TASK_SWITCH_PENDING"]] == 0


def test_big_heap_does_not_clobber_task_state(h):
    """The task save area (hwbuf/zpsave/FS/RS of tasks 1-3) used to sit at
    $C000, inside the bump-allocated heap: once ~10 KB of data were live, the
    spawned task's saved context was overwritten and the next switch ran on
    garbage (ERR_TYPE panic, task never finished). It now lives in a task
    block carved from the handle end, so the heap may fill all the way up."""
    from conftest import NEXT_DATA_ZP
    src = ('SPAWN("I = 0\\nWHILE I < 3:\\n  I = I + 1\\n  YIELD()\\n'
           'CURSOR(0,5)\\nPRINT \\"OK\\"")\n'
           'YIELD()\n'
           'S = "X" * 12000\n'
           'YIELD()\nYIELD()\nYIELD()\n0')
    run(h, src, max_steps=30_000_000)
    assert h.read_word(NEXT_DATA_ZP) > 0xC000          # data really crossed $C000
    assert (scr(h, 0, 5), scr(h, 1, 5)) == (0x0F, 0x0B)  # "OK" as screen codes
    assert h.mpu.memory[h.sym["t_state"] + 1] == 0     # task 1 ran to completion


# --- task blocks: carve, free list, GC retry, GC invisibility -----------------

TASK_BLOCK_SIZE = 0x9A0          # defs.asm (runtime block)
TASK0_BLOCK_SIZE = 0xDA0
TB_ZPSAVE = 0x100


def _blk(h, slot):
    return h.mpu.memory[h.sym["t_blk_lo"] + slot] | (h.mpu.memory[h.sym["t_blk_hi"] + slot] << 8)


def test_spawn_carves_block_from_handle_end(h):
    from conftest import NEXT_HANDLE_ZP
    run(h, 'SPAWN("CURSOR(0,2)\\nPRINT \\"T\\"\\nYIELD()")\nYIELD()')
    blk = _blk(h, 1)
    # Directly under task 0's block (the only thing carved before it)...
    assert blk + TASK_BLOCK_SIZE <= h.handle_top
    assert blk >= h.handle_top - TASK_BLOCK_SIZE - 8 * 4       # a few handles may precede it
    # ...and every handle allocated since sits below it.
    assert h.read_word(NEXT_HANDLE_ZP) <= blk
    assert scr(h, 0, 2) == 0x14                                 # the task ran on it


def test_exited_task_block_goes_to_free_list_and_is_reused(h):
    from conftest import NEXT_HANDLE_ZP
    run(h, 'SPAWN("CURSOR(0,2)\\nPRINT \\"X\\"")\nYIELD()')
    blk = _blk(h, 1)
    assert h.mpu.memory[h.sym["t_state"] + 1] == 0               # exited
    assert h.read_word(h.sym["tb_free"]) == blk                 # recycled
    nh = h.read_word(NEXT_HANDLE_ZP)
    run(h, 'SPAWN("CURSOR(0,3)\\nPRINT \\"Y\\"\\nYIELD()")\nYIELD()')
    assert _blk(h, 1) == blk                                    # same block again
    assert h.read_word(h.sym["tb_free"]) == 0
    assert h.read_word(NEXT_HANDLE_ZP) > nh - TASK_BLOCK_SIZE   # no second carve (just handles)
    assert scr(h, 0, 3) == 0x19


def test_spawn_gc_retry_frees_room_for_the_block(h):
    """Gap too small for a block while garbage is live: SPAWN collects once
    and carves."""
    from conftest import NEXT_HANDLE_ZP, NEXT_DATA_ZP
    gap = h.read_word(NEXT_HANDLE_ZP) - h.read_word(NEXT_DATA_ZP)
    n = gap - TASK_BLOCK_SIZE + 200                              # leaves < one block
    run(h, f'J = "x" * {n}\nJ = 0\nSPAWN("CURSOR(0,4)\\nPRINT \\"G\\"")\nYIELD()',
        max_steps=30_000_000)
    assert scr(h, 0, 4) == 0x07                                  # 'G'


def test_spawn_panics_oom_when_no_block_fits(h):
    """Same gap, but the filler stays rooted and no block is on the free
    list: SPAWN panics ERR_OOM (after its one GC retry)."""
    from conftest import NEXT_HANDLE_ZP, NEXT_DATA_ZP, ERROR_CODE_ZP
    from test_str import place_str
    gap = h.read_word(NEXT_HANDLE_ZP) - h.read_word(NEXT_DATA_ZP)
    src = f'K = "y" * {gap - TASK_BLOCK_SIZE + 200}\nSPAWN("YIELD()")'
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.call("parser_eval", max_steps=30_000_000, expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == 0x01                    # ERR_OOM


def test_suspended_task_rs_roots_are_marked_from_its_block(h):
    """A parked task's RS (saved RSP in its block) is a GC root set: a list
    only the task references must survive a full collection run by main."""
    from conftest import FREE_HEAD_ZP
    run(h, 'SPAWN("T = [1, 2, 3]\\nYIELD()\\nCURSOR(0,5)\\nPRINT STR(T[2])")\nYIELD()')
    # The task's scope dict is rooted at its RS bottom; find T through it.
    blk = _blk(h, 1)
    saved_rsp = h.read_word(blk + TB_ZPSAVE + 2)
    assert blk < saved_rsp <= blk + TASK_BLOCK_SIZE
    h.call("gc_collect", max_steps=2_000_000)
    # Nothing of the task's got swept: resume it and it prints T[2].
    run(h, 'YIELD()')
    assert scr(h, 0, 5) == 0x33                                  # '3'


def test_compaction_does_not_touch_task_blocks(h):
    from conftest import NEXT_DATA_ZP
    run(h, 'J = "x" * 500\nSPAWN("A = 1\\nYIELD()\\nCURSOR(0,6)\\nPRINT \\"C\\"")\nJ = 0\nYIELD()')
    blk = _blk(h, 1)
    image = bytes(h.mpu.memory[blk:blk + TASK_BLOCK_SIZE])
    h.call("gc_collect", max_steps=2_000_000)                    # compacts over J's bytes
    assert bytes(h.mpu.memory[blk:blk + TASK_BLOCK_SIZE]) == image
    assert h.read_word(NEXT_DATA_ZP) < blk
    run(h, 'YIELD()')
    assert scr(h, 0, 6) == 0x03


def test_task0_block_sits_under_the_gfx_ceiling(h):
    from conftest import NEXT_HANDLE_ZP
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 1
    h.call("_heap_apply")
    h.call("alloc_init")
    h.call("task_boot0")
    assert _blk(h, 0) == 0xDC00 - TASK0_BLOCK_SIZE
    assert h.read_word(NEXT_HANDLE_ZP) == 0xDC00 - TASK0_BLOCK_SIZE
    assert h.read_word(4) == 0xDC00                              # RSP = block end


# --- channels (PLANS/multitasking.md ch. 9): SPAWN ENV, SEND/RECV, SLEEP ----

def _tbl(h, name, slot):
    return h.mpu.memory[h.sym[name] + slot]


def _wake(h, slot):
    return _tbl(h, "t_wake_lo", slot) | (_tbl(h, "t_wake_hi", slot) << 8)


def _panic_code(h, src):
    from test_str import place_str
    from conftest import ERROR_CODE_ZP
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.call("parser_eval", expect_panic=True, max_steps=5_000_000)
    return h.mpu.memory[ERROR_CODE_ZP]


def test_spawn_env_dict_is_the_task_scope_and_stays_shared(h):
    # ENV becomes ROOT_SCOPE as is: the task reads N from it and writes back.
    src = ('E = <"N": 1>\n'
           'SPAWN("N = N + 41", E)\n'
           'YIELD()\n'
           'E["N"]')
    assert _eval(h, src) == 42


def test_spawn_env_must_be_a_dict(h):
    assert _panic_code(h, 'SPAWN("1", [1])') == 0x05        # ERR_TYPE


def test_producer_consumer_over_a_shared_list(h):
    src = ('Q = []\n'
           'SPAWN("SEND(Q, 1)\\nSEND(Q, 2)", <"Q": Q>)\n'
           'A = RECV(Q)\n'
           'B = RECV(Q)\n'
           'A * 10 + B')
    assert _eval(h, src, max_steps=10_000_000) == 12


def test_recv_blocks_until_another_task_sends(h):
    # The worker blocks in RECV(Q) first (two YIELDs go by with it waiting),
    # then main sends and joins on D.
    src = ('Q = []\n'
           'D = []\n'
           'SPAWN("SEND(D, RECV(Q) * 2)", <"Q": Q, "D": D>)\n'
           'YIELD()\n'
           'YIELD()\n'
           'SEND(Q, 21)\n'
           'RECV(D)')
    assert _eval(h, src, max_steps=10_000_000) == 42


def test_recv_on_empty_list_marks_waiter_and_scheduler_skips_it(h):
    # Worker waits on an empty Q; main's YIELDs must come straight back
    # (ts_pick_next returns ts_cur) and the worker stays alive & marked.
    src = ('Q = []\n'
           'SPAWN("RECV(Q)", <"Q": Q>)\n'
           'YIELD()\n'
           'YIELD()\n'
           '0')
    _eval(h, src, max_steps=5_000_000)
    assert _tbl(h, "t_state", 1) == 1
    wait = _tbl(h, "t_wait_lo", 1) | (_tbl(h, "t_wait_hi", 1) << 8)
    assert wait != 0
    assert h.mpu.memory[wait + 6] == 0x25                     # H_TYPE = TYPE_LIST
    h.call("ts_pick_next")
    assert h.mpu.x == 0                                       # nobody runnable but main
    # Now a non-empty list makes it runnable again.
    obj = h.read_word(wait)
    h.mpu.memory[obj] = 1                                     # O_LEN lo
    h.call("ts_pick_next")
    assert h.mpu.x == 1


def test_recv_type_checks_its_channel(h):
    assert _panic_code(h, 'RECV(5)') == 0x05
    assert _panic_code(h, 'SEND("X", 1)') == 0x05


def test_join_via_result_channel_return(h):
    assert _eval(h, 'T = SPAWN("RETURN 7")\nRECV(T)', max_steps=5_000_000) == 7


def test_join_via_result_channel_last_value(h):
    assert _eval(h, 'T = SPAWN("3 + 4")\nRECV(T)', max_steps=5_000_000) == 7


def test_result_channel_is_rooted_while_task_runs(h):
    # The parent drops its reference; the task keeps running across a GC in
    # main and must still append to a live list, not a freed handle.
    src = ('SPAWN("YIELD()\\nRETURN 9")\n'
           'YIELD()\n'
           'S = "X" * 3000\n'
           'MEM()\n'
           'YIELD()\n'
           'S = 0\n'
           '1')
    assert _eval(h, src, max_steps=10_000_000) == 1
    assert _tbl(h, "t_state", 1) == 0                         # ran to completion


def test_sleep_blocks_until_irq_counts_wake_to_zero(h):
    src = ('SPAWN("SLEEP(3)\\nCURSOR(0,7)\\nPRINT \\"Z\\"")\n'
           'YIELD()\n'
           'YIELD()\n'
           '0')
    _eval(h, src, max_steps=5_000_000)
    assert _wake(h, 1) == 3
    assert scr(h, 0, 7) != 0x1A                               # still asleep
    h.mpu.memory[h.sym["t_wake_lo"] + 1] = 0                  # as the IRQ would
    assert _eval(h, 'YIELD()\n0', max_steps=5_000_000) == 0
    assert scr(h, 0, 7) == 0x1A                               # 'Z'
    assert _tbl(h, "t_state", 1) == 0


def test_irq_counts_sleep_timers_down_16_bit(h):
    _keys_row7(h, 0x00)
    lo, hi = h.sym["t_wake_lo"], h.sym["t_wake_hi"]
    h.mpu.memory[lo + 1] = 0x00; h.mpu.memory[hi + 1] = 0x01   # $0100
    h.mpu.memory[lo + 2] = 0x01; h.mpu.memory[hi + 2] = 0x00   # 1
    _irq(h)
    assert (h.mpu.memory[lo + 1], h.mpu.memory[hi + 1]) == (0xFF, 0x00)
    assert (h.mpu.memory[lo + 2], h.mpu.memory[hi + 2]) == (0, 0)
    assert (h.mpu.memory[lo + 3], h.mpu.memory[hi + 3]) == (0, 0)   # 0 stays 0
    _irq(h)
    assert (h.mpu.memory[lo + 2], h.mpu.memory[hi + 2]) == (0, 0)


def test_sleep_zero_just_yields(h):
    src = ('SPAWN("CURSOR(0,8)\\nPRINT \\"S\\"")\n'
           'SLEEP(0)\n'
           '0')
    _eval(h, src, max_steps=5_000_000)
    assert scr(h, 0, 8) == 0x13


def test_waiting_task_channel_is_a_gc_root(h):
    # Task blocked in RECV on a list only it references (through its ENV);
    # a GC in main must keep that list alive (t_wait is marked) so the
    # later SEND through the same ENV still works.
    src = ('E = <"Q": [], "D": []>\n'
           'SPAWN("SEND(D, RECV(Q) + 1)", E)\n'
           'YIELD()\n'
           'S = "X" * 3000\n'
           'MEM()\n'
           'S = 0\n'
           'SEND(E["Q"], 1)\n'
           'RECV(E["D"])')
    assert _eval(h, src, max_steps=10_000_000) == 2


# --- RUN/STOP goes to the focused task -----------------------------------------
# STOP_REQUESTED ($4B) is what the IRQ latches on a RUN/STOP press; the tests
# set it by hand (no IRQ runs in py65). POKE(75, 128) does the same from
# inside a program, at a chosen point.

STOP_REQUESTED_ZP = 0x4B


def test_runstop_breaks_only_the_focused_task(hd):
    """Two tasks running, the spawned one focused (CTRL+C=): RUN/STOP must
    end THAT task. Before, the latch was global and the first task to reach
    a statement boundary died — main, here. The press is consumed by the
    break, so main (which inherits the focus) runs on."""
    src = ('SPAWN("WHILE 1:\\n  YIELD()")\n'
           'YIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    hd.mpu.memory[STOP_REQUESTED_ZP] = 0x80
    hd.mpu.memory[hd.sym["TASK_FOCUS"]] = 1
    _run_through_panics(hd, src)
    assert hd.mpu.memory[hd.sym["t_state"] + 1] == 0   # the focused task broke
    assert scr(hd, 0, 18) == 0x0D                      # 'M': main ran on
    assert hd.mpu.memory[STOP_REQUESTED_ZP] == 0       # one press, one break
    assert hd.mpu.memory[hd.sym["TASK_FOCUS"]] == 0    # focus passed to main


def test_runstop_spares_a_background_task(h):
    """Focus on main: a RUN/STOP that lands while the background task runs
    leaves it alone (it finishes its body) and breaks main at its next
    statement instead."""
    from test_str import place_str
    from conftest import ERROR_CODE_ZP
    src = ('SPAWN("POKE(75, 128)\\nCURSOR(0, 19)\\nPRINT \\"T\\"")\n'
           'YIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.call("parser_eval", max_steps=10_000_000, expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == 0x08         # ERR_BREAK, in main
    assert h.mpu.memory[h.sym["ts_cur"]] == 0
    assert scr(h, 0, 19) == 0x14                       # 'T': the task finished
    assert scr(h, 0, 18) == 0x00                       # main broke before 'M'
    assert h.mpu.memory[STOP_REQUESTED_ZP] == 0        # consumed


def test_runstop_does_not_wake_an_unfocused_sleeper(h):
    """SLEEP's wait loop checks RUN/STOP too: an unfocused sleeping task
    keeps sleeping; the focused main breaks."""
    from test_str import place_str
    from conftest import ERROR_CODE_ZP
    src = ('SPAWN("SLEEP(1000)\\nCURSOR(0, 19)\\nPRINT \\"T\\"")\n'
           'YIELD()\n'
           'POKE(75, 128)\n'
           'YIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.call("parser_eval", max_steps=10_000_000, expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == 0x08
    assert h.mpu.memory[h.sym["ts_cur"]] == 0
    assert h.mpu.memory[h.sym["t_state"] + 1] == 1     # still sleeping
    assert scr(h, 0, 19) == 0x00                       # never printed 'T'


def test_runstop_breaks_a_focused_sleeper(hd):
    """The focused task's SLEEP is cut short by RUN/STOP (the wait would
    otherwise run its full course); main is not broken afterwards."""
    src = ('SPAWN("SLEEP(1000)\\nCURSOR(0, 19)\\nPRINT \\"T\\"")\n'
           'YIELD()\n'
           'POKE(75, 128)\n'
           'YIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    hd.mpu.memory[hd.sym["TASK_FOCUS"]] = 1
    _run_through_panics(hd, src)
    assert hd.mpu.memory[hd.sym["t_state"] + 1] == 0   # the sleeper broke
    assert scr(hd, 0, 19) == 0x00
    assert scr(hd, 0, 18) == 0x0D                      # 'M': main ran on


# --- scheduler: a RECV-blocked task must not end the runnable scan -----------
# _ts_runnable used to clobber Y, ts_pick_next's loop counter (O_LEN = 0 →
# Y = 1), so the scan gave up right after the first RECV-blocked slot and
# returned the current task: a runnable task behind the blocked one in slot
# order never ran.

def test_fed_worker_wakes_behind_a_blocked_task(h):
    """Slot 1 waits on an empty channel, slot 2 on Q. After main feeds Q and
    yields, slot 2 must run (it never woke before the fix)."""
    src = ('Q = []\n'
           'SPAWN("RECV([])")\n'
           'SPAWN("RECV(Q)\\nCURSOR(0, 19)\\nPRINT \\"T\\"", <"Q": Q>)\n'
           'YIELD()\n'
           'SEND(Q, 1)\n'
           'YIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    run(h, src)
    assert scr(h, 0, 19) == 0x14                       # 'T': the fed worker ran
    assert scr(h, 0, 18) == 0x0D                       # 'M': main continued
    assert h.mpu.memory[h.sym["t_state"] + 2] == 0     # ...and the worker is gone


def test_task_exit_next_to_a_blocked_task_returns_to_main(h):
    """Slot 1 exits while slot 2 is RECV-blocked: task_exit's ts_pick_next
    must get past the blocked slot to task 0 (it used to return the dying
    task itself and hang the machine)."""
    src = ('Q = []\n'
           'SPAWN("RECV(Q)\\nCURSOR(0, 19)\\nPRINT \\"T\\"", <"Q": Q>)\n'
           'SPAWN("RECV([])")\n'
           'YIELD()\n'
           'SEND(Q, 1)\n'
           'YIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    run(h, src)
    assert scr(h, 0, 19) == 0x14
    assert scr(h, 0, 18) == 0x0D
    assert list(h.mpu.memory[h.sym["t_state"]:h.sym["t_state"] + 4]) == [1, 0, 1, 0]


# --- a dying task sends -ERROR_CODE to its result channel -------------------
# error_handler (admiral.asm) appends the negated error code to the channel
# SPAWN returned, so RECV(T) joins a crashed task too (it used to block
# forever: nothing was ever sent).

def _rv_int(h):
    from test_parser import _read_int
    return _read_int(h, h.read_word(RV))


def test_crashed_task_sends_negated_error_code(hd):
    src = ('T = SPAWN("X = 1 / 0")\n'
           'RECV(T)')
    _run_through_panics(hd, src)
    assert _rv_int(hd) == -0x02                        # -ERR_DIV_ZERO
    assert hd.mpu.memory[hd.sym["t_state"] + 1] == 0   # the task is gone


def test_crashed_task_error_code_is_the_panic_code(hd):
    src = ('T = SPAWN("X = LEN(5)")\n'
           'RECV(T)')
    _run_through_panics(hd, src)
    assert _rv_int(hd) == -0x05                        # -ERR_TYPE


def test_crashed_task_does_not_disturb_a_normal_result(hd):
    """Two tasks: one crashes, one returns 7. Each channel carries its own
    task's value only."""
    src = ('A = SPAWN("X = 1 / 0")\n'
           'B = SPAWN("RETURN 7")\n'
           'RECV(B) * 100 + RECV(A)')
    _run_through_panics(hd, src)
    assert _rv_int(hd) == 700 - 2


def test_crashed_task_with_shell_restarts_and_sends_nothing(hd):
    """A task that bound SHELL restarts it on a panic instead of dying, so
    its channel stays empty (the restart is the recovery, not the exit)."""
    body = 'SHELL = "' + _q('CURSOR(0, 19)\nPRINT "S"\nRECV([])') + '"\nX = 1 / 0'
    src = ('T = SPAWN("' + _q(body) + '")\n'
           'YIELD()\n'
           'LEN(T)')
    _run_through_panics(hd, src)
    assert _rv_int(hd) == 0
    assert scr(hd, 0, 19) == 0x13                      # 'S': the shell ran
    assert hd.mpu.memory[hd.sym["t_state"] + 1] == 1   # still alive in its shell
