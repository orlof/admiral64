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
                      Keys, CON, boot1, turn, irq, keys_row7, key_irq, key_buf, KEY_F5, KEY_F7,
                      run_preempted, run_src,
                      run_through_panics, mem, poke, scr, con_rows, task_blk,
                      rest_image, hidden_cells, root_scope)
from test_parser import _eval, _stub_getin_queue

IMG_SIZE = 0x147                 # defs.asm: HW stack 256 + context 71
CON_BUF_SIZE = 1000
TA_PARTS = IMG_SIZE + CON_BUF_SIZE + 2 * TASK_BLOCK_SIZE           # 6447
# One byte below the parts makes the area's size even: the handle table
# grows down from its base and every handle is at an even address (an odd
# value word is a small INT).
TASK_AREA_SIZE = (TA_PARTS + 1) & ~1                               # 6448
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
    assert h.handle_top == HEAP_HANDLE_START - TASK_AREA_SIZE   # handles start below it
    assert h.handle_top % 2 == 0                     # ... at even addresses
    base = HEAP_HANDLE_START - TA_PARTS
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
    (HEAP_BASE = kernel_end, the first byte above the kernel; the harness
    moves it)."""
    hardware_base = h.sym["HEAP_BASE_DEFAULT"]
    assert hardware_base == h.sym["kernel_end"]
    assert HEAP_HANDLE_START - TASK_AREA_SIZE - hardware_base >= 0x8000


def test_task_area_sits_under_the_gfx_ceiling(h):
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 1
    h.call("_heap_apply")
    h.call("alloc_init")
    h.call("task_boot0")
    assert h.read_word(NEXT_HANDLE_ZP) == 0xDC00 - TASK_AREA_SIZE
    assert h.read_word(NEXT_HANDLE_ZP) % 2 == 0
    assert task_blk(h, 0) + TASK_BLOCK_SIZE == 0xDC00
    assert h.read_word(RSP_ZP) == 0xDC00             # RSP = the end of task 0's block


def test_compaction_does_not_touch_the_task_area(h):
    boot1(h, 'T = [7, 8, 9]\nSLEEP(1)\nCURSOR(0, 5)\nPRINT T[1]\n')
    turn(h)                                          # task 1 sleeps, T on its RS/scope
    base = HEAP_HANDLE_START - TA_PARTS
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
    assert h.type_of(root) == 0x26                      # a TYPE_DICT
    assert h.read_word(ctx + 2) == blk + TASK_BLOCK_SIZE - 2   # RSP: [root scope]
    assert h.read_word(blk + TASK_BLOCK_SIZE - 2) == root      # ... its GC root
    assert h.read_word(ctx + 49) == root                       # ROOT_SCOPE
    assert h.read_word(img + 0xFE) == h.sym["task1_entry"] - 1
    assert mem(h, "ts_hwsp") == 0xFD
    # everything else in the context is zero — no source, a clean lexer: the
    # stacks and the current scope are task_ground's, at the first turn
    seeded = {2, 3, 49, 50}
    assert all(h.mpu.memory[ctx + i] == 0 for i in range(71) if i not in seeded)


def test_task1_gets_its_ground_state_at_its_first_turn(h):
    """task_boot1 seeds no FSP / FP / CURRENT_SCOPE: task1_entry reaches
    task_ground (shell_run) before anything uses a stack. Seen from the rest
    image once task 1 has run and sleeps: its stacks are in its own block,
    its scope a child of its root."""
    boot1(h, 'X = 5\nSLEEP(30000)\n')
    turn(h)
    blk, ctx = task_blk(h, 1), rest_image(h) + IMG_ZPSAVE
    fsp, rsp, fp = (h.read_word(ctx + o) for o in (0, 2, 4))
    assert blk + FS_MARGIN <= fsp <= fp <= blk + TB_FS_SIZE
    assert blk + TB_FS_SIZE < rsp < blk + TASK_BLOCK_SIZE
    root = root_scope(h, 1)
    assert h.read_word(ctx + 49) == root and h.read_word(ctx + 47) not in (0, root)
    assert lines(h, 1) == []                                   # its console was cleared


def test_task1_survives_a_collection_before_its_first_turn(h):
    """Between task_boot1 and its first turn the root scope lives on the one
    RS slot the image's RSP points at."""
    boot1(h, 'CURSOR(0, 4)\nPRINT "ALIVE"\n' + 'SLEEP(30000)\n')
    _eval(h, 'J = "X" * 300\nJ = 0\nMEM()\nK = "Z" * 200\n0', max_steps=20_000_000)
    turn(h)
    assert text(con_rows(h, 1)[4]) == "ALIVE"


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
    f = '"IF N < 2:\\N RETURN 1\\NRETURN N * F(N=N-1)"\n'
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

def test_line_editor_is_not_in_the_context(h):
    """A line being edited used to be 71 bytes of every context swap (the
    buffer and the editor's cells). It lies on its task's FS now, the state
    in the register file — which the swap carries anyway: the context is the
    zero-page file and the lexer's indent cells, nothing else. Found by what
    a swap changes below $0400, for two different images."""
    boot1(h)
    m = h.mpu.memory
    img = rest_image(h) + IMG_ZPSAVE
    ind = h.sym["indent_stack"]
    changed = set()
    for fill in (0x5A, 0xA5):
        for i in range(71):
            m[img + i] = fill
        before = bytes(m[0:0x400])
        h.call("_ts_ctx_swap")
        changed |= {a for a in range(0x400) if m[a] != before[a]}
        assert bytes(m[img:img + 30]) == before[0x02:0x20]         # the image, in order
        assert bytes(m[img + 30:img + 53]) == before[0x31:0x48]
        assert bytes(m[img + 53:img + 71]) == before[ind:ind + 18]
        h.call("_ts_ctx_swap")                                     # and back
    changed -= {0x4D, 0x4E} | set(range(0x100, 0x200))             # TB_PTR, the harness's stack
    assert changed == set(range(0x02, 0x20)) | set(range(0x31, 0x48)) | set(range(ind, ind + 18))
    assert len(changed) == IMG_SIZE - 0x100 == 71


def test_context_swap_cost(h):
    """Three plain loops, 27-29 cycles a byte (it was a patched table loop at
    39): about 2 000 cycles of every switch."""
    boot1(h)
    c0 = h.mpu.processorCycles
    h.call("_ts_ctx_swap")
    assert h.mpu.processorCycles - c0 < 2_100
    h.call("_ts_ctx_swap")


def test_two_inputs_at_once_keep_their_own_lines(hd):
    """Both shells in INPUT, each with half a line typed, the console
    switched back and forth: a line is its task's own (FS + register file),
    and nothing of it travels in the context swap."""
    h = hd
    RET = 0x0D
    Keys(h, [0x41, 0x42,                   # task 0: AB
             CON, 0x58, 0x59, 0x5A,        # task 1: XYZ
             CON, 0x9D, 0x43,              # task 0: LEFT, C -> ACB
             CON, 0x13, 0x57, RET,         # task 1: HOME, W -> WXYZ, done
             CON, RET])                    # task 0: done
    boot1(h, 'B = INPUT("2>")\nCURSOR(0, 9)\nPRINT B\nGETC()\n')   # (a key wait: F7's place)
    run_src(h, 'A = INPUT("1>")\nCURSOR(0, 7)\nPRINT A\n', max_steps=40_000_000)
    assert text(con_rows(h, 0)[0]) == "1>ACB"
    assert text(con_rows(h, 0)[7]) == "ACB"
    assert text(con_rows(h, 1)[0]) == "2>WXYZ"
    assert text(con_rows(h, 1)[9]) == "WXYZ"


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
        if h.mpu.pc == store and mem(h, "ts_cur") == 1:        # the way out (ts_cur
                                                               # is the new task by now)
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
    assert h.type_of(root) == 0x26                      # still a live dict
    assert root not in __import__("conftest").free_list(h)


def test_resting_tasks_lexer_survives_compaction(h):
    """Task 1 rests mid-program. Task 0 drops garbage that sits BELOW the
    task's source string, forces a full GC (MEM() compacts), then allocates
    new data over the source's old place. The task must go on lexing from
    the moved payload: its LEX_* rest as offsets and are rebased on the way in."""
    h.call("sys_dict")
    boot1(h)
    body = 'A = 1\\NSLEEP(1)\\NCURSOR(0, 21)\\NPRINT \\"Q\\"'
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


# --- IRQ: the time slice (F7 is in test_console.py, F5 in test_bitmap.py) ---------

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
    src = 'F = "IF N > 0:\\N RETURN F(N=N-1)\\NRETURN 0"\nX = (%s, F(N=40))\n' % items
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


# --- the ground state -----------------------------------------------------------

def test_task_ground(h):
    """What a panic or a shell that ended leaves behind is gone: both stacks
    empty but for RS = [root scope], the root scope current, no FLOW, no
    method receiver. One routine for the boot's stacks (_tb_stacks) and the
    way back to the shell."""
    m = h.mpu.memory
    sym = h.sym
    root = 0x9ABC                                           # a stand-in handle
    h.write_word(0x44, root)                                # ROOT_SCOPE
    h.write_word(0x42, 0x1234)                              # CURRENT_SCOPE: a call's
    h.write_word(0x46, 0x5678)                              # METHOD_RECEIVER
    FLOW = 0x03DB                                           # defs.asm
    m[FLOW] = 0x80
    h.write_word(FSP_ZP, h.fs_end - 300)
    h.write_word(0x06, h.fs_end - 280)                      # FP
    h.write_word(RSP_ZP, h.rs_end - 40)
    h.write_word(h.rs_end - 2, 0xDEAD)                      # the slot itself, too
    h.call("task_ground")
    assert h.mpu.x == m[sym["ts_cur"]] == 0
    assert h.read_word(FSP_ZP) == h.read_word(0x06) == h.fs_end
    assert h.read_word(RSP_ZP) == h.rs_end - 2
    assert h.read_word(h.rs_end - 2) == root
    assert h.read_word(0x42) == root and h.read_word(0x46) == 0
    assert m[FLOW] == 0


def test_error_handler_leaves_the_unwinding_to_shell_run(hd):
    """error_handler touches neither FS nor RS (after ERR_STACK they may be
    anywhere): the message is printed first, then shell_run puts the task in
    its ground state."""
    h = hd
    m = h.mpu.memory
    seen = {}
    fsp = h.fs_end - 123
    h.write_word(FSP_ZP, fsp)
    m[0x27] = 0x0A                                          # ERROR_CODE: ERR_STACK
    m[0x33], m[0x34] = 5, 7                                 # SCREEN_ROW / SCREEN_COL
    h.mpu.pc = h.sym["error_handler"]
    for _ in range(200_000):
        if h.mpu.pc == h.sym["shell_run"]:
            seen["fsp"] = h.read_word(FSP_ZP)
            break
        if h.kernal_mock.step_hook():
            continue
        h.mpu.step()
    assert seen["fsp"] == fsp and h.mpu.sp == 0xFF
    assert text(con_rows(h, 0)[6]) == "?ERR 0A"             # on a fresh row
    for _ in range(200_000):
        if h.mpu.pc == h.sym["kbd_getchar"]:                # no SH here: "?SH", a key
            break
        h.mpu.step()
    assert h.read_word(FSP_ZP) == h.fs_end and h.read_word(RSP_ZP) == h.rs_end - 2
    assert text(con_rows(h, 0)[7]) == "?SH"


# --- the IRQ's entries ------------------------------------------------------------

def _enter_irq(h, entry, p=0x00, kernal_pushed=False, stop=None, max_steps=5_000):
    """An interrupt frame (PC = a sentinel, P) and a jump to `entry`; with
    kernal_pushed, A / X / Y on the stack as the KERNAL's $FF48 leaves them
    before its JMP ($0314). Runs to the RTI — or to `stop`."""
    m = h.mpu
    m.memory[0xEA87] = 0x60                                 # KERNAL_SCNKEY -> rts
    sentinel = 0xFFF0
    frame = [(sentinel >> 8) & 0xFF, sentinel & 0xFF, p]
    if kernal_pushed:
        frame += [m.a, m.x, m.y]
        m.a, m.x, m.y = 0xEE, 0xEE, 0xEE                    # $FF48 clobbers A and X
    for b in frame:
        m.memory[0x0100 + m.sp] = b
        m.sp = (m.sp - 1) & 0xFF
    m.pc = h.sym[entry]
    for _ in range(max_steps):
        if m.pc == sentinel or (stop is not None and m.pc == stop):
            return
        m.step()
    raise TimeoutError


@pytest.mark.parametrize("bank", [0x34, 0x35, 0x36, 0x37])
def test_irq_entries_are_one_handler(h, bank):
    """irq_handler ($FFFE, KERNAL banked out) saves A / X / Y itself;
    irq_kernal ($0314) is the same handler entered after the pushes the
    KERNAL's own entry made. Either way the registers, the bank and the
    stack come back as they were, and the tick is counted once."""
    m = h.mpu
    for entry, pushed in (("irq_handler", False), ("irq_kernal", True)):
        m.memory[0x01] = bank
        m.a, m.x, m.y = 0x11, 0x22, 0x33
        sp = m.sp
        ticks = mem(h, "TASK_TICKS")
        poke(h, "t_wake_lo", 5, 0)
        _enter_irq(h, entry, kernal_pushed=pushed)
        assert (m.a, m.x, m.y) == (0x11, 0x22, 0x33), entry
        assert m.sp == sp and m.memory[0x01] == bank, entry
        assert mem(h, "TASK_TICKS") == ticks - 1 and mem(h, "t_wake_lo", 0) == 4, entry


def test_f7_is_one_switch_a_press(h):
    """The key is taken out of the buffer by the IRQ that sees it, so the
    ticks that follow find nothing (the KERNAL does not repeat a function
    key that is held)."""
    boot1(h, 'SLEEP(30000)\n')
    key_irq(h, KEY_F7)
    for _ in range(5):
        irq(h)
        assert mem(h, "CON_VIS") == 1
    key_irq(h, KEY_F7)
    irq(h)
    assert mem(h, "CON_VIS") == 0


# --- the key buffer's eleventh place ------------------------------------------------
# The KERNAL drops a key when ten are waiting. A busy program that reads no
# keys would so lock the user out of the other console, which the old
# CTRL+C= chord — read from the matrix — could not: SCNKEY gets one place
# more (KBD_XMAX = 11, task_init) and the IRQ empties it after every scan.

TEN = bytes(range(0x41, 0x4B))


def _fill(h, keys):
    m = h.mpu.memory
    for i, k in enumerate(keys):
        m[0x0277 + i] = k
    m[0xC6] = len(keys)


def test_task_init_gives_scnkey_an_eleventh_place(h):
    h.mpu.memory[0x0289] = 10                                  # the KERNAL's
    h.call("task_init")
    assert h.mpu.memory[0x0289] == 11


def test_f7_gets_through_a_full_key_buffer(h):
    boot1(h, 'SLEEP(30000)\n')
    _fill(h, TEN)
    key_irq(h, KEY_F7)                                         # lands in the eleventh place
    assert mem(h, "CON_VIS") == 1 and mem(h, "TASK_SWITCH_PENDING") != 0
    assert key_buf(h) == TEN                                   # what was typed ahead stays
    h.mpu.memory[0xC6] = 0
    poke(h, "CON_VIS", 0)
    poke(h, "TASK_SWITCH_PENDING", 0)


def test_f5_gets_through_a_full_key_buffer(h):
    m = h.mpu.memory
    m[h.sym["GFX_CONFIG"]] = 1
    _fill(h, TEN)
    key_irq(h, KEY_F5)
    assert mem(h, "GFX_VIS") == 1 and key_buf(h) == TEN
    m[0xC6] = m[h.sym["GFX_CONFIG"]] = m[h.sym["GFX_VIS"]] = 0
    poke(h, "TASK_SWITCH_PENDING", 0)


@pytest.mark.parametrize("key", [0x4B, 0x0D, 0x85, 0x86, 0x89, 0x8C, 0x00, 0xFF])
def test_an_eleventh_ordinary_key_is_dropped_as_the_kernal_drops_it(h, key):
    """GETIN never finds more than ten keys, and the ten are the oldest."""
    boot1(h, 'SLEEP(30000)\n')
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 1
    _fill(h, TEN)
    key_irq(h, key)
    assert key_buf(h) == TEN
    assert mem(h, "CON_VIS") == 0 and mem(h, "GFX_VIS") == 0
    assert mem(h, "TASK_SWITCH_PENDING") == 0
    irq(h)                                                     # ten is no overflow
    assert key_buf(h) == TEN
    h.mpu.memory[0xC6] = h.mpu.memory[h.sym["GFX_CONFIG"]] = 0


@pytest.mark.parametrize("n", range(0, 10))
def test_keys_with_room_are_left_alone(h, n):
    _fill(h, TEN[:n])
    key_irq(h, 0x5A)
    assert key_buf(h) == TEN[:n] + b"\x5a"
    h.mpu.memory[0xC6] = 0


# --- BRK ---------------------------------------------------------------------------

@pytest.mark.parametrize("bank", [0x34, 0x35])
def test_brk_is_a_panic_not_an_interrupt(h, bank):
    """The CPU ran into a $00: with the KERNAL out that comes through $FFFE
    like an IRQ, but with B set in the pushed P. It must not be served as a
    timer tick and returned from — ERR_BRK, in the normal bank, interrupts on."""
    m = h.mpu
    m.memory[0x01] = bank
    ticks = mem(h, "TASK_TICKS")
    _enter_irq(h, "irq_handler", p=0x30, stop=h.sym["error_handler"])
    assert m.pc == h.sym["error_handler"]
    assert m.memory[ERROR_CODE_ZP] == 0x09                  # ERR_BRK
    assert m.memory[0x01] == 0x34 and not m.p & 0x04
    assert mem(h, "TASK_TICKS") == ticks                    # no tick was counted


def test_brk_under_the_kernal_takes_its_own_vector(h):
    """With the KERNAL mapped its $FF48 sorts a BRK out itself and leaves
    through $0316, which the boot points at irq_brk."""
    m = h.mpu
    m.memory[0x01] = 0x36
    m.p |= 0x04
    _enter_irq(h, "irq_brk", p=0x30, kernal_pushed=True, stop=h.sym["error_handler"])
    assert m.memory[ERROR_CODE_ZP] == 0x09
    assert m.memory[0x01] == 0x34 and not m.p & 0x04


def test_runaway_code_ends_in_err_brk_and_the_shell_goes_on(hd):
    """End to end: the CPU really executes a BRK (a jump into zeroes) in the
    middle of a program. The task gets ?ERR 09 and its shell runs again."""
    h = hd
    m = h.mpu
    h.write_word(0xFFFE, h.sym["irq_handler"])              # as the boot leaves it
    zeroes = h.scratch + 0xE00
    for i in range(8):
        m.memory[zeroes + i] = 0x00
    m.memory[0x27] = 0
    fsp = h.fs_end - 200
    h.write_word(FSP_ZP, fsp)                               # somewhere inside a program
    m.pc = zeroes
    for _ in range(200_000):
        if m.pc == h.sym["kbd_getchar"]:                    # the harness has no SH: "?SH"
            break
        if h.kernal_mock.step_hook():
            continue
        m.step()
    else:
        raise TimeoutError(f"pc=${m.pc:04X}")
    rows = [text(r) for r in con_rows(h, 0)]
    assert "?ERR 09" in rows and rows[rows.index("?ERR 09") + 1] == "?SH"
    assert h.read_word(FSP_ZP) == h.fs_end and m.sp >= 0xFD


# --- the review round (2026-12-25) -------------------------------------------------
# Nothing of the scheduler in the PRG image, one place for the ground state,
# no frame where the context swap already keeps the register file, SLEEP's
# argument, the request flag.

ERR_OVERFLOW = 0x03
ERR_TYPE = 0x05
T_TABLES, T_TABLES_END = 0x0377, 0x0396          # task.asm (the datasette buffer)
_BYTES = ["ts_cur", "ts_sp_tmp", "TASK_SWITCH_PENDING", "TASK_TICKS",
          "STOP_LAST", "ts_hwsp", "ts_two"]
_PER_TASK = ["t_shell_retry", "t_wake_lo", "t_wake_hi", "t_brk", "t_kwait"]


def test_scheduler_variables_are_outside_the_prg_image(h):
    for name in _BYTES + _PER_TASK + ["t_blk_lo", "t_blk_hi", "fs_floor", "rs_floor"]:
        assert T_TABLES <= h.sym[name] < T_TABLES_END, name
    assert h.sym["GFX_VIS"] == T_TABLES_END - 2 and h.sym["GFX_CONFIG"] == T_TABLES_END


def test_task_init_clears_the_scheduler_whatever_was_there(h):
    """A warm boot (BITMAP) comes through task_init with the cells of the
    session before: every one of them is set here, none by the PRG's fill."""
    m = h.mpu.memory
    set_at_boot = bytes(m[T_TABLES:h.sym["T_CLEAR"]])          # t_blk, the floors: task_boot0's
    for a in range(h.sym["T_CLEAR"], T_TABLES_END):
        m[a] = 0xEE
    m[h.sym["GFX_CONFIG"]] = 0x77
    h.call("task_init")
    assert bytes(m[h.sym["T_CLEAR"]:T_TABLES_END]).replace(b"\x06", b"\x00", 1) == bytes(
        T_TABLES_END - h.sym["T_CLEAR"])
    assert mem(h, "TASK_TICKS") == 6                           # TASK_SLICE_TICKS
    assert bytes(m[T_TABLES:h.sym["T_CLEAR"]]) == set_at_boot
    assert m[h.sym["GFX_CONFIG"]] == 0x77                      # not task_init's
    m[h.sym["GFX_CONFIG"]] = 0


@pytest.mark.parametrize("task", [0, 1])
def test_tb_stacks_sets_three_pointers_and_nothing_else(h, task):
    m = h.mpu.memory
    for a in range(0x02, 0x20):
        m[a] = 0xC0 + a
    h.call("_tb_stacks", x=task, y=0x77)
    blk = task_blk(h, task)
    assert h.read_word(FSP_ZP) == h.read_word(0x06) == blk + TB_FS_SIZE
    assert h.read_word(RSP_ZP) == blk + TASK_BLOCK_SIZE
    assert bytes(m[0x08:0x20]) == bytes(0xC0 + a for a in range(0x08, 0x20))   # W0 too
    assert (h.mpu.x, h.mpu.y) == (task, 0x77)
    h.call("_tb_stacks", x=0)                                  # (back on task 0's)


def test_task_switch_consumes_the_request_when_it_stays(h):
    """parser_stmt only polls the flag; task_switch clears it — also when the
    other task cannot run, or does not exist."""
    poke(h, "TASK_SWITCH_PENDING", 1)
    turn(h)
    assert mem(h, "TASK_SWITCH_PENDING") == 0
    boot1(h, 'SLEEP(30000)\n')
    turn(h)                                                    # task 1 sleeps
    poke(h, "TASK_SWITCH_PENDING", 1)
    _eval(h, 'X = 1\nX = 2\n0')                               # a statement boundary
    assert mem(h, "TASK_SWITCH_PENDING") == 0 and mem(h, "ts_cur") == 0


def _frames(h, src):
    """Entries of the preamble family while src runs."""
    entries = {a for n, a in h.sym.items() if n.startswith("preamble") or n == "_preamble_call"}
    h.rs_push(__import__("test_str").place_str(h, h.scratch, list(src.encode("ascii"))))
    for b in (0xFF, 0xFE):
        h.mpu.memory[0x0100 + h.mpu.sp] = b
        h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["parser_eval"]
    n = 0
    for _ in range(2_000_000):
        if h.mpu.pc == 0xFFFF:
            return n
        n += h.mpu.pc in entries
        h.mpu.step()
    raise TimeoutError


def test_sleep_builds_no_frame(h):
    assert _frames(h, 'X = 1\nSLEEP(0)\nSLEEP(0)\n') == _frames(h, 'X = 1\n')


@pytest.mark.parametrize("arg", ["-1", "65536", "70000", "-65536", "2147483647"])
def test_sleep_takes_a_word_of_jiffies(h, arg):
    """The count is 0..65535. The low word of anything else used to be
    slept: SLEEP(-1) was 18 minutes."""
    assert _panic(h, f"SLEEP({arg})\n") == ERR_OVERFLOW
    assert mem(h, "t_wake_lo", 0) == 0 and mem(h, "t_wake_hi", 0) == 0   # nothing was started


@pytest.mark.parametrize("arg", ['"1"', "NONE", "[1]", "(1,)"])
def test_sleep_of_a_non_integer_is_a_type_error(h, arg):
    assert _panic(h, f"SLEEP({arg})\n") == ERR_TYPE


def test_sleep_of_a_float_is_a_type_error(hfp):
    assert _panic(hfp, "SLEEP(1.5)\n") == ERR_TYPE


def test_sleep_counts_both_bytes_down(h):
    """300 jiffies = $012C: the high byte is part of the count (and TRUE is
    one jiffy, as a BOOL is 1 wherever an integer is read)."""
    run_preempted(h, 'SLEEP(300)\nSLEEP(TRUE)\nCURSOR(0, 3)\nPRINT "W"\n', every=200, ticks=True)
    assert text(con_rows(h, 0)[3]) == "W"
    seen = []
    orig = h.mpu.memory[h.sym["t_wake_hi"]]
    h.rs_push(__import__("test_str").place_str(h, h.scratch, list(b"SLEEP(65535)\n")))
    for b in (0xFF, 0xFE):
        h.mpu.memory[0x0100 + h.mpu.sp] = b
        h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["parser_eval"]
    for _ in range(200_000):
        if h.mpu.pc == h.sym["_bsl_loop"]:
            break
        h.mpu.step()
    assert (mem(h, "t_wake_lo", 0), mem(h, "t_wake_hi", 0)) == (0xFF, 0xFF) and orig == 0


def test_key_wait_builds_no_frame_and_keeps_the_register_file(h):
    """kbd_getchar used to open a frame to keep its caller's W/B across the
    wait. Nothing in it writes them, and across a task switch they travel in
    the context: the frame (20 bytes of FS, ~680 cycles a key) kept nothing."""
    _stub_getin_queue(h, bytes([0, 0, ord("A")]))
    m = h.mpu.memory
    for a in range(0x10, 0x20):
        m[a] = 0xC0 + a
    fsp, rsp = h.read_word(FSP_ZP), h.read_word(RSP_ZP)
    for a in range(fsp - 64, fsp):
        m[a] = 0xEE
    h.call("kbd_getchar")
    assert h.mpu.a == ord("A")
    assert bytes(m[0x10:0x20]) == bytes(0xC0 + a for a in range(0x10, 0x20))
    assert (h.read_word(FSP_ZP), h.read_word(RSP_ZP)) == (fsp, rsp)
    assert bytes(m[fsp - 64:fsp]) == bytes([0xEE]) * 64        # FS was not written
    assert mem(h, "t_kwait", 0) == 0


def test_key_wait_keeps_the_register_file_across_task_switches(h):
    """The same with task 1 running between the polls (a real swap of the
    context each way)."""
    _stub_getin_queue(h, bytes([0, 0, 0, 0, ord("B")]))
    boot1(h, 'I = 0\nWHILE I < 3:\n  SLEEP(0)\n  I += 1\nCURSOR(0, 2)\nPRINT I\nSLEEP(30000)\n')
    m = h.mpu.memory
    for a in range(0x10, 0x20):
        m[a] = 0xA0 + a
    h.call("kbd_getchar", max_steps=5_000_000)
    assert h.mpu.a == ord("B") and mem(h, "ts_cur") == 0
    assert bytes(m[0x10:0x20]) == bytes(0xA0 + a for a in range(0x10, 0x20))
    assert text(con_rows(h, 1)[2]) == "3"                      # task 1 did run meanwhile
