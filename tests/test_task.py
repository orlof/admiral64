"""The two tasks (src/task.asm): the task area, the context switch, scheduling.

There are exactly two tasks and both are shells: task 0 and task 1, each
with its own root scope, FS/RS, ZP register file and hardware stack, on one
heap. Nothing creates or ends a task at run time. The test harness boots
task 0 alone (as the kernel is until shell_main runs); conftest.boot1()
creates task 1 and can hand it a source to run as its shell, turn() gives it
the CPU from the Python side. Consoles, the keyboard and RUN/STOP are in
test_console.py.

Each task prints on its own console, so what task 1 does is read from the
hidden cells (con_rows(h, 1)) while console 0 is the one on screen.
"""
from __future__ import annotations

import pytest

from conftest import (RV, ERROR_CODE_ZP, FSP_ZP, RSP_ZP, NEXT_HANDLE_ZP,
                      HEAP_HANDLE_START, TASK_BLOCK_SIZE, TB_FS_SIZE, IMG_ZPSAVE,
                      Keys, boot1, turn, irq, keys_row7, run_preempted, run_src,
                      run_through_panics, mem, poke, scr, con_rows, task_blk,
                      rest_image, hidden_cells, root_scope)
from test_parser import _eval, _stub_getin_queue

IMG_SIZE = 0x18E                 # defs.asm: HW stack 256 + context 142
CON_BUF_SIZE = 1000
TASK_AREA_SIZE = IMG_SIZE + CON_BUF_SIZE + 2 * TASK_BLOCK_SIZE     # 6518
RS_MARGIN = 0x40
FS_MARGIN = 0x40
ERR_BREAK = 0x08
ERR_STACK = 0x0A
ERR_NAME = 0x0B


def text(row: bytes) -> str:
    """A screen row as text (screen codes -> ASCII), right-stripped."""
    return "".join(chr(c + 64) if c < 32 else chr(c) for c in row).rstrip(" @")


def lines(h, task):
    return [t for t in map(text, con_rows(h, task)) if t]


# --- the task area ------------------------------------------------------------

def test_boot_carves_the_task_area_below_the_handle_ceiling(h):
    base = HEAP_HANDLE_START - TASK_AREA_SIZE
    assert h.handle_top == base                      # handles start below it
    assert rest_image(h) == base
    assert hidden_cells(h) == base + IMG_SIZE
    assert task_blk(h, 1) == base + IMG_SIZE + CON_BUF_SIZE
    assert task_blk(h, 0) == task_blk(h, 1) + TASK_BLOCK_SIZE
    assert task_blk(h, 0) + TASK_BLOCK_SIZE == HEAP_HANDLE_START


def test_task0_runs_on_its_own_block(h):
    assert h.fs_end == task_blk(h, 0) + TB_FS_SIZE
    assert h.rs_end == task_blk(h, 0) + TASK_BLOCK_SIZE
    assert h.read_word(h.sym["fs_floor"]) == task_blk(h, 0) + FS_MARGIN
    assert h.read_word(h.sym["rs_floor"]) == h.fs_end + RS_MARGIN


def test_text_config_heap_is_32k(h):
    """The rule: handle table and data together have 32 KB on the machine
    (HEAP_BASE = the first page above the kernel; the harness moves it)."""
    hardware_base = (h.sym["kernel_end"] + 0xFF) & 0xFF00
    assert HEAP_HANDLE_START - TASK_AREA_SIZE - hardware_base >= 0x8000


def test_task_area_sits_under_the_gfx_ceiling(h):
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 1
    h.call("_heap_apply")
    h.call("alloc_init")
    h.call("task_boot0")
    assert h.read_word(NEXT_HANDLE_ZP) == 0xDC00 - TASK_AREA_SIZE
    assert task_blk(h, 0) + TASK_BLOCK_SIZE == 0xDC00
    assert h.read_word(RSP_ZP) == 0xDC00             # RSP = the end of task 0's block


def test_compaction_does_not_touch_the_task_area(h):
    boot1(h, 'T = [7, 8, 9]\nSLEEP(1)\nCURSOR(0, 5)\nPRINT T[1]\n')
    turn(h)                                          # task 1 sleeps, T on its RS/scope
    base = HEAP_HANDLE_START - TASK_AREA_SIZE
    before = bytes(h.mpu.memory[base:task_blk(h, 0)])   # image, cells, task 1's block
    _eval(h, 'J = "X" * 300\nJ = 0\nMEM()\nK = "Z" * 200\n0', max_steps=20_000_000)
    assert bytes(h.mpu.memory[base:task_blk(h, 0)]) == before
    poke(h, "t_wake_lo", 0, 1)
    turn(h)
    assert lines(h, 1)[0] == "8"


# --- task 1 --------------------------------------------------------------------

def test_task0_is_alone_until_task_boot1(h):
    assert mem(h, "ts_two") == 0
    assert _eval(h, 'X = 3\nSLEEP(0)\nX') == 3      # nobody to give way to
    turn(h)
    assert mem(h, "ts_cur") == 0


def test_boot1_builds_task1_in_the_rest_image(h):
    boot1(h)
    img, blk = rest_image(h), task_blk(h, 1)
    ctx = img + IMG_ZPSAVE
    root = root_scope(h, 1)
    assert h.mpu.memory[root + 6] == 0x26                      # a TYPE_DICT
    assert h.read_word(ctx + 0) == blk + TB_FS_SIZE            # FSP: empty FS
    assert h.read_word(ctx + 4) == blk + TB_FS_SIZE            # FP
    assert h.read_word(ctx + 2) == blk + TASK_BLOCK_SIZE - 2   # RSP: [root scope]
    assert h.read_word(ctx + 47) == root and h.read_word(ctx + 49) == root
    assert h.read_word(ctx + 12) == h.sym["NONE"]              # RV
    assert h.read_word(img + 0xFE) == h.sym["task1_entry"] - 1
    assert mem(h, "ts_hwsp") == 0xFD
    # everything else in the context is zero: a clean lexer, an empty editor
    seeded = {0, 1, 2, 3, 4, 5, 12, 13, 47, 48, 49, 50}
    assert all(h.mpu.memory[ctx + i] == 0 for i in range(142) if i not in seeded)


def test_task1_runs_its_shell_on_a_blank_console_of_its_own(h):
    boot1(h, 'CURSOR(0, 2)\nPRINT "T"\n')
    cells = hidden_cells(h)
    for i in range(CON_BUF_SIZE):
        h.mpu.memory[cells + i] = 0x55                         # never written before
    turn(h)
    rows = con_rows(h, 1)
    assert rows[2][0] == 0x14                                  # 'T'
    assert all(b == 0x20 for b in rows[1])                     # cleared at its first turn
    assert scr(h, 0, 2) != 0x14                                # not on the screen


def test_task_scopes_are_separate(h):
    boot1(h, 'G = 9\nCURSOR(0, 6)\nPRINT G\n')
    src = 'G = 5\nSLEEP(0)\nCURSOR(0, 7)\nPRINT G\n'
    run_src(h, src)
    assert text(con_rows(h, 1)[6]) == "9"                      # task 1's G
    assert text(con_rows(h, 0)[7]) == "5"                      # task 0's, untouched


def test_tasks_share_sys(h):
    h.call("sys_dict")                                         # as shell_main does
    boot1(h, 'CURSOR(0, 6)\nPRINT SYS["Q"]\nSYS["Q"] = 2\n')
    assert _eval(h, 'SYS["Q"] = 1\nSLEEP(0)\nSYS["Q"]') == 2
    assert text(con_rows(h, 1)[6]) == "1"


def test_a_shell_that_ends_without_reading_a_key_is_not_run_again(h):
    """shell_run's retry guard: the body ran once, then "?SH" and a key
    wait — which on the hidden console is not runnable."""
    boot1(h, 'PRINT "ONCE"\n')
    turn(h)
    assert lines(h, 1) == ["ONCE", "?SH"]
    assert mem(h, "t_kwait", 1) == 1
    turn(h)
    turn(h)
    assert lines(h, 1) == ["ONCE", "?SH"]


# --- scheduling ------------------------------------------------------------------

def _pick(h):
    h.call("ts_pick_next")
    return h.mpu.x


def test_pick_next_alone_stays(h):
    assert _pick(h) == 0


def test_pick_next_gives_the_other_task_the_turn(h):
    boot1(h)
    assert _pick(h) == 1
    poke(h, "ts_cur", 1)
    assert _pick(h) == 0
    poke(h, "ts_cur", 0)


def test_pick_next_skips_a_sleeper(h):
    boot1(h)
    poke(h, "t_wake_hi", 1, 1)                                 # $0100 jiffies left
    assert _pick(h) == 0
    poke(h, "t_wake_hi", 0, 1)
    poke(h, "t_wake_lo", 1, 1)
    assert _pick(h) == 0


def test_pick_next_skips_a_key_wait_on_the_hidden_console(h):
    boot1(h)
    poke(h, "t_kwait", 1, 1)
    assert _pick(h) == 0                                       # console 0 is shown
    poke(h, "CON_VIS", 1)
    assert _pick(h) == 1                                       # shown: it may read keys
    poke(h, "CON_VIS", 0)


def test_pick_next_wakes_a_task_with_a_break_request(h):
    boot1(h)
    poke(h, "t_kwait", 1, 1)
    poke(h, "t_wake_lo", 9, 1)
    poke(h, "t_brk", 0x80, 1)
    assert _pick(h) == 1


def test_idle_hidden_shell_costs_no_switch(h):
    """The point of t_kwait: task 1 waits for a key on the hidden console,
    task 0 is preempted over and over and never switches."""
    boot1(h, 'PRINT "ONCE"\n')
    turn(h)                                                    # task 1 parks in its key wait
    swap = h.sym["_ts_ctx_swap"]
    h.rs_push(__import__("test_str").place_str(
        h, h.scratch, list(b'I = 0\nWHILE I < 40:\n  I += 1\n')))
    sentinel = 0xFFFE
    for b in (sentinel >> 8, sentinel & 0xFF):
        h.mpu.memory[0x0100 + h.mpu.sp] = b
        h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["parser_eval"]
    pend, polls = h.sym["TASK_SWITCH_PENDING"], 0
    for i in range(5_000_000):
        if h.mpu.pc == sentinel + 1:
            break
        assert h.mpu.pc != swap, "switched to an idle task"
        if i % 500 == 0:
            h.mpu.memory[pend] = 1
            polls += 1
        h.mpu.step()
    else:
        raise TimeoutError
    assert polls > 20


def test_preemption_runs_both_busy_tasks_to_the_end(hd):
    """No task gives way on its own: the (stand-in) time slice switches at
    statement boundaries and both loops finish."""
    boot1(hd, 'I = 0\nWHILE I < 30:\n  I += 1\nCURSOR(0, 5)\nPRINT I\n')
    run_preempted(hd, 'J = 0\nWHILE J < 60:\n  J += 1\nCURSOR(0, 7)\nPRINT J\n', every=3000)
    assert text(con_rows(hd, 0)[7]) == "60"
    assert text(con_rows(hd, 1)[5]) == "30"


def test_interleaving_keeps_each_tasks_state(hd):
    """Loops, function calls and lists on both sides, switched every few
    statements: every register, stack and lexer cell has to come back."""
    f = '"IF N < 2:\\n RETURN 1\\nRETURN N * F(N=N-1)"\n'
    # (a shell runs in a child of the root scope and a call sees the root:
    # the task's function goes into GLOBALS())
    boot1(hd, 'G = GLOBALS()\nG["F"] = ' + f +
              'L = []\nFOR I=0 TO 5:\n  L.APPEND(F(N=I))\nCURSOR(0, 5)\nPRINT L\n')
    run_preempted(hd, 'F = ' + f + 'S = 0\nFOR I=0 TO 7:\n  S += F(N=I)\nCURSOR(0, 7)\nPRINT S\n',
                  every=700)
    turn(hd)                                                   # whatever task 1 has left
    assert text(con_rows(hd, 0)[7]) == "5914"                  # 0!..7! summed
    assert text(con_rows(hd, 1)[5]) == "[1,1,2,6,24,120]"


# --- the context swap --------------------------------------------------------------

def test_line_editor_state_is_per_task(h):
    """The in-progress line edit (repl_line_buf + anchor/base_col/len) is
    part of the context: two shells are each parked mid-edit inside
    _rpl_read_line, and a shared buffer let one clobber the other's."""
    LBUF = h.sym["repl_line_buf"]
    LEN = h.sym["repl_line_len"]
    ANCHOR = h.sym["repl_line_anchor_row"]
    BASE = h.sym["repl_base_col"]
    m = h.mpu.memory
    boot1(h)

    def edit(txt, anchor, base):
        for i, c in enumerate(txt):
            m[LBUF + i] = c
        m[LEN], m[ANCHOR], m[BASE] = len(txt), anchor, base

    edit(b"MAIN", 5, 1)                    # task 0 mid-edit
    h.call("_ts_ctx_swap")                 # task 1's context is live now
    assert m[LEN] == 0 and m[ANCHOR] == 0  # ...fresh
    edit(b"SHELL", 20, 2)
    h.call("_ts_ctx_swap")                 # back to task 0's
    assert bytes(m[LBUF:LBUF + 4]) == b"MAIN"
    assert (m[LEN], m[ANCHOR], m[BASE]) == (4, 5, 1)
    ledit = rest_image(h) + 0x147          # IMG_LEDIT
    assert bytes(m[ledit:ledit + 5]) == b"SHELL"


def test_context_swap_is_its_own_inverse(h):
    boot1(h)
    m = h.mpu.memory
    img = rest_image(h) + IMG_ZPSAVE
    live = lambda: bytes(m[0x02:0x20]) + bytes(m[0x31:0x48])
    a, b = live(), bytes(m[img:img + 53])
    h.call("_ts_ctx_swap")
    assert live() == b and bytes(m[img:img + 53]) == a
    h.call("_ts_ctx_swap")
    assert live() == a and bytes(m[img:img + 53]) == b


@pytest.mark.parametrize("deeper", ["incoming", "outgoing"])
def test_hw_stack_swap_is_nmi_safe(h, deeper):
    """While the two stacks are exchanged S must sit at the deeper of the
    two tops: an NMI pushes at S and must not land in a live byte of either.
    Checked at every store into page 1, for both ways round."""
    boot1(h, 'SLEEP(1)\n')
    turn(h)                                # task 1 rests deep inside SLEEP
    poke(h, "t_wake_lo", 0, 1)
    rest = mem(h, "ts_hwsp")
    if deeper == "outgoing":               # task 0 enters far below task 1's top
        h.mpu.sp = rest - 0x30
    live = h.mpu.sp - 2                    # S inside task_switch (its return address)
    lowest = min(live, rest)
    store = h.sym["_tsw_swap"]
    while bytes(h.mpu.memory[store:store + 3]) != b"\x99\x00\x01":   # sta $0100,y
        store += 1
    sentinel = 0xFFFE
    for b in (sentinel >> 8, sentinel & 0xFF):
        h.mpu.memory[0x0100 + h.mpu.sp] = b
        h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["task_switch"]
    stores = 0
    for _ in range(5_000_000):
        if h.mpu.pc == sentinel + 1:
            break
        if h.mpu.pc == store and mem(h, "ts_cur") == 0:        # the way out
            assert h.mpu.sp == lowest, f"S=${h.mpu.sp:02X}, deeper top ${lowest:02X}"
            assert h.mpu.y > h.mpu.sp
            stores += 1
        h.mpu.step()
    else:
        raise TimeoutError
    assert stores == 0xFF - lowest         # every byte above the deeper top, once


def test_switch_in_starts_a_fresh_slice(h):
    """A task switched in through a yield (a key poll, SLEEP) gets a full
    slice of its own, not the outgoing task's leftovers."""
    boot1(h, 'SLEEP(1)\nCURSOR(0, 3)\nPRINT "S"\nSLEEP(1)\n')
    turn(h)
    poke(h, "t_wake_lo", 0, 1)
    poke(h, "TASK_TICKS", 1)
    poke(h, "TASK_SWITCH_PENDING", 1)
    seen = {}
    store = h.sym["_tsw_swap"]
    h.mpu.memory[0x0100 + h.mpu.sp] = 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = 0xFE
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["task_switch"]
    for _ in range(5_000_000):
        if h.mpu.pc == 0xFFFF:
            break
        if h.mpu.pc == store and "t" not in seen:
            seen["t"] = (mem(h, "TASK_TICKS"), mem(h, "TASK_SWITCH_PENDING"))
        h.mpu.step()
    assert seen["t"] == (6, 0)             # TASK_SLICE_TICKS, nothing pending
    assert text(con_rows(h, 1)[3]) == "S"


def test_stack_floors_follow_the_running_task(h):
    boot1(h, 'SLEEP(1)\n')
    seen = {}
    floor = h.sym["fs_floor"]
    done = h.sym["_tsw_done"]
    h.mpu.memory[0x0100 + h.mpu.sp] = 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = 0xFE
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["task_switch"]
    for _ in range(5_000_000):
        if h.mpu.pc == 0xFFFF:
            break
        if h.mpu.pc == done and "f" not in seen:
            seen["f"] = (h.read_word(floor), h.read_word(floor + 2))
        h.mpu.step()
    blk1 = task_blk(h, 1)
    assert seen["f"] == (blk1 + FS_MARGIN, blk1 + TB_FS_SIZE + RS_MARGIN)  # while task 1 ran
    assert h.read_word(floor) == task_blk(h, 0) + FS_MARGIN     # and back


# --- the resting task and the collector ----------------------------------------------

def test_resting_tasks_rs_roots_are_marked(h):
    """Task 1 holds a list across a sleep; task 0 churns the heap (mark,
    sweep, compact). The list is reachable only from task 1's scope, which
    is rooted by the RSP saved in the rest image."""
    boot1(h, 'T = [7, 8, 9]\nSLEEP(1)\nCURSOR(0, 5)\nPRINT T[1]\n')
    turn(h)
    src = ('I = 0\nWHILE I < 40:\n  JUNK = "Z" * 40\n  I += 1\nMEM()\n0')
    _eval(h, src, max_steps=30_000_000)
    poke(h, "t_wake_lo", 0, 1)
    turn(h)
    assert text(con_rows(h, 1)[5]) == "8"


def test_task1_root_scope_is_a_gc_root_before_its_first_turn(h):
    boot1(h)
    root = root_scope(h, 1)
    _eval(h, 'J = "X" * 300\nJ = 0\nMEM()\n0', max_steps=20_000_000)
    assert h.mpu.memory[root + 6] == 0x26                      # still a live dict
    assert root not in __import__("conftest").free_list(h)


def test_resting_tasks_lexer_survives_compaction(h):
    """Task 1 rests mid-program. Task 0 drops garbage that sits BELOW the
    task's source string, forces a full GC (MEM() compacts), then allocates
    new data over the source's old place. The task must go on lexing from
    the moved payload: its LEX_* rest as offsets and are rebased on the way in."""
    h.call("sys_dict")
    boot1(h)
    body = 'A = 1\\nSLEEP(1)\\nCURSOR(0, 21)\\nPRINT \\"Q\\"'
    run_src(h, 'J = "X" * 600\nSYS["SH"] = "' + body + '"\nJ = 0\nSLEEP(0)\n')
    assert mem(h, "t_wake_lo", 1) == 1                         # task 1 is inside its SLEEP
    run_src(h, 'MEM()\nK = "Z" * 700\n', max_steps=30_000_000)
    poke(h, "t_wake_lo", 0, 1)
    turn(h)
    assert text(con_rows(h, 1)[21]) == "Q"


# --- SLEEP ------------------------------------------------------------------------

def test_sleep_blocks_until_the_irq_has_counted_down(h):
    boot1(h, 'SLEEP(3)\nCURSOR(0, 7)\nPRINT "Z"\n')
    keys_row7(h, 0x00)
    turn(h)
    assert (mem(h, "t_wake_lo", 1), mem(h, "t_wake_hi", 1)) == (3, 0)
    for left in (2, 1):
        irq(h)
        turn(h)
        assert mem(h, "t_wake_lo", 1) == left
        assert text(con_rows(h, 1)[7]) == ""                   # still asleep
    irq(h)
    turn(h)
    assert text(con_rows(h, 1)[7]) == "Z"


def test_irq_counts_sleep_timers_down_16_bit(h):
    keys_row7(h, 0x00)
    lo, hi = h.sym["t_wake_lo"], h.sym["t_wake_hi"]
    m = h.mpu.memory
    m[lo + 0], m[hi + 0] = 0x00, 0x01                          # $0100
    m[lo + 1], m[hi + 1] = 0x01, 0x00                          # 1
    irq(h)
    assert (m[lo + 0], m[hi + 0]) == (0xFF, 0x00)
    assert (m[lo + 1], m[hi + 1]) == (0, 0)
    irq(h)
    assert (m[lo + 0], m[hi + 0]) == (0xFE, 0x00)
    assert (m[lo + 1], m[hi + 1]) == (0, 0)                    # 0 stays 0
    m[lo + 0] = 0


def test_sleep_zero_gives_way_once(h):
    boot1(h, 'CURSOR(0, 8)\nPRINT "S"\n')
    assert _eval(h, 'SLEEP(0)\n7') == 7
    assert text(con_rows(h, 1)[8]) == "S"


def test_sleep_needs_an_int(h):
    h.rs_push(__import__("test_str").place_str(h, h.scratch, list(b'SLEEP("1")')))
    h.call("parser_eval", max_steps=1_000_000, expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == 0x05                 # ERR_TYPE


def test_both_tasks_asleep_wait_for_the_clock(hd):
    boot1(hd, 'SLEEP(4)\nCURSOR(0, 5)\nPRINT "ONE"\n')
    run_preempted(hd, 'SLEEP(9)\nCURSOR(0, 7)\nPRINT "ZERO"\n', every=2000, ticks=True)
    assert text(con_rows(hd, 0)[7]) == "ZERO"
    assert text(con_rows(hd, 1)[5]) == "ONE"


# --- IRQ: the time slice (the console chord is in test_console.py) ----------------

def test_time_slice_requests_a_switch_every_n_ticks(h):
    keys_row7(h, 0x00)
    pend = h.sym["TASK_SWITCH_PENDING"]
    for _ in range(5):
        irq(h)
        assert h.mpu.memory[pend] == 0
    irq(h)
    assert h.mpu.memory[pend] == 1                             # 6th tick
    h.mpu.memory[pend] = 0
    for _ in range(5):
        irq(h)
    assert h.mpu.memory[pend] == 0
    irq(h)
    assert h.mpu.memory[pend] == 1


# --- panics ----------------------------------------------------------------------

def test_panic_in_task1_leaves_task0_intact(hd):
    """Task 1 hits an unknown name. error_handler unwinds THAT task's
    stacks, reports on its console and goes back to its shell; task 0's
    variables and stacks are untouched."""
    boot1(hd, 'PRINT "A"\nFOO\nPRINT "B"\n')
    run_through_panics(hd, 'X = 5\nSLEEP(0)\nCURSOR(0, 18)\nPRINT X\n')
    assert text(con_rows(hd, 0)[18]) == "5"
    assert lines(hd, 1) == ["A", "?ERR 0B IN 2", "?SH"]        # no "B": the body ended
    assert mem(hd, "ts_cur") == 0
    assert lines(hd, 0) == ["5"]                               # nothing of it on console 0


def test_panic_unwinds_task1_to_its_own_stack_bases(hd):
    boot1(hd, 'G = GLOBALS()\nG["F"] = "RETURN [1, 2, H(N=1)]"\nG["H"] = "RETURN FOO"\nF()\n')
    run_through_panics(hd, 'SLEEP(0)\n')
    ctx = rest_image(hd) + IMG_ZPSAVE
    blk = task_blk(hd, 1)
    # Task 1 rests inside the "?SH" key wait: one frame on FS, RS = [root scope].
    assert hd.read_word(ctx + 2) == blk + TASK_BLOCK_SIZE - 2
    assert blk + TB_FS_SIZE - 64 < hd.read_word(ctx + 0) <= blk + TB_FS_SIZE
    assert hd.read_word(ctx + 47) == root_scope(hd, 1)         # CURRENT_SCOPE = root again


def test_a_shell_that_read_a_key_is_restarted_after_a_panic(hd):
    """The retry guard is cleared by the key wait, so a shell that panics
    later — the ordinary case: a command failed — runs again."""
    h = hd
    Keys(h, [0x41, 0x42])
    body = 'K = GETC()\nG = GLOBALS()\nIF "N" IN G:\n  PRINT "AGAIN", K\n  SLEEP(9999)\nG["N"] = 1\nPRINT "FIRST", K\nFOO\n'
    boot1(h, body)
    poke(h, "CON_VIS", 1)                                      # task 1 reads the keys
    run_through_panics(h, 'SLEEP(0)\nSLEEP(0)\n')
    assert lines(h, 1) == ["FIRST A", "?ERR 0B IN 8", "AGAIN B"]


def test_shell_retry_guard_is_per_task(h):
    """Task 0's pending restart guard survives task 1 reaching a key wait
    (which clears only that task's own)."""
    _stub_getin_queue(h, bytes([0, 0, 0]))
    boot1(h, 'K = GETC()\n')
    guard = h.sym["t_shell_retry"]
    h.mpu.memory[guard + 0] = 1
    turn(h)
    assert h.mpu.memory[guard + 0] == 1
    assert h.mpu.memory[guard + 1] == 0
    assert mem(h, "t_kwait", 1) == 1                           # parked in GETC, hidden


# --- the stack guards ---------------------------------------------------------------

def _panic(h, src, max_steps=40_000_000):
    h.rs_push(__import__("test_str").place_str(h, h.scratch, list(src.encode("ascii"))))
    h.call("parser_eval", max_steps=max_steps, expect_panic=True)
    return h.mpu.memory[ERROR_CODE_ZP]


def test_rs_guard_stops_a_sequence_that_fills_rs(h):
    """A comma tuple collects its items on RS, two bytes each. RS used to
    have no guard at all: it ran down into the top of FS — the outermost
    frames — without a word."""
    items = ",".join(str(i % 10) for i in range(250))
    assert _panic(h, "X = (%s)\n" % items) == ERR_STACK
    rsp = h.read_word(RSP_ZP)                                  # as the panic found it
    assert h.fs_end <= rsp < h.fs_end + RS_MARGIN              # stopped inside the margin


def test_rs_has_room_for_an_ordinary_sequence(h):
    items = ",".join(str(i % 10) for i in range(150))
    assert _eval(h, "X = (%s)\nLEN(X)" % items, max_steps=40_000_000) == 150


def test_rs_guard_is_polled_at_a_call(h):
    """A recursion inside a half-collected sequence: the items already on RS
    leave the calls less room, and the guard at the call sees it."""
    items = ",".join("1" for _ in range(200))
    src = 'F = "IF N > 0:\\n RETURN F(N=N-1)\\nRETURN 0"\nX = (%s, F(N=40))\n' % items
    assert _panic(h, src) == ERR_STACK
    assert h.read_word(RSP_ZP) >= h.fs_end


def test_task1_has_its_own_stack_guards(hd):
    """Runaway recursion in task 1 ends in ERR_STACK at ITS floors."""
    boot1(hd, 'G = GLOBALS()\nG["F"] = "RETURN F() + 1"\nF()\n')
    blk0 = bytes(hd.mpu.memory[task_blk(hd, 0):task_blk(hd, 0) + 64])
    run_through_panics(hd, 'X = 5\nSLEEP(0)\nCURSOR(0, 18)\nPRINT X\n')
    assert any(t.startswith("?ERR 0A") for t in lines(hd, 1))
    assert text(con_rows(hd, 0)[18]) == "5"
    assert bytes(hd.mpu.memory[task_blk(hd, 0):task_blk(hd, 0) + 64]) == blk0
