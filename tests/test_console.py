"""The two consoles (src/console.asm): one fullscreen text console per task.

Console N is task N's, for good. One of the two is on the VIC screen
(CON_ON); the cells of the other are in the task area (the hidden cells).
CON_VIS is the console the user asked for — the IRQ's CTRL+C= chord flips it
— and the swap of the two images happens at the next task_switch. Only the
task of the shown console reads keys, and RUN/STOP breaks that task.

Task 1 is created by conftest.boot1(), which can hand it a source to run as
its shell; turn() gives it the CPU. A body that ends prints "?SH" (the
shell-retry guard) and then waits for a key — so bodies that should just
stay put end in a long SLEEP.
"""
from __future__ import annotations

from conftest import (ERROR_CODE_ZP, CON, CON_VIS_ZP, TASK_BLOCK_SIZE,
                      Keys, boot1, turn, irq, keys_row7, run_src,
                      run_through_panics, mem, poke, sym, scr, screen_rows,
                      con_rows, hidden_cells, task_blk)
from test_parser import _stub_getin_queue
from test_task import text, lines

STEPS = 40_000_000
F1 = 0x85
ERR_BREAK = 0x08
COLOR_FG = 0x0D
COLOR_BASE = 0xD800
SYS_CONSOLE = 0x0820 + 3 * 50      # sys.inc
STAY = 'SLEEP(9999)\n'             # keeps a body from ending


def run(h, src):
    return run_src(h, src, max_steps=STEPS)


def addr(h, name, i=0):
    return sym(h, name) + i


def show(h, console):
    """What the chord does, then a task_switch to serve it."""
    poke(h, "CON_VIS", console)
    turn(h)
    assert mem(h, "CON_ON") == console


# --- one console until task 1 exists ---------------------------------------------

def test_con_next_alone_is_a_noop(h):
    h.call("con_next")
    assert mem(h, "CON_VIS") == 0


def test_irq_chord_does_nothing_while_task0_is_alone(h):
    keys_row7(h, 0x24)                                  # CTRL + C=
    irq(h)
    assert mem(h, "CON_VIS") == 0 and mem(h, "CON_ON") == 0


# --- output ------------------------------------------------------------------------

def test_each_task_prints_on_its_own_console(h):
    boot1(h, 'CURSOR(0, 3)\nPRINT "T"\n' + STAY)
    run(h, 'CURSOR(0, 3)\nPRINT "M"\nSLEEP(0)\n')
    assert scr(h, 0, 3) == 0x0D                         # 'M' on the screen
    assert con_rows(h, 1)[3][0] == 0x14                 # 'T' in the hidden cells
    assert lines(h, 0) == ["M"] and lines(h, 1) == ["T"]


def test_hidden_scroll_stays_hidden(h):
    boot1(h, 'I = 0\nWHILE I < 26:\n  PRINT I\n  I += 1\n' + STAY)
    run(h, 'CURSOR(0, 0)\nPRINT "M"\n')
    turn(h)
    rows = con_rows(h, 1)
    assert rows[23][0:2] == b"\x32\x35"                 # "25" on row 23 after two scrolls
    assert rows[0][0:1] == b"\x32"                      # "2": rows 0 and 1 scrolled away
    assert lines(h, 0) == ["M"]                         # the screen is untouched


def test_task1_prints_on_the_screen_while_its_console_is_shown(h):
    boot1(h, 'CURSOR(0, 3)\nPRINT "V"\n' + STAY)
    run(h, 'CURSOR(0, 3)\nPRINT "M"\n')
    show(h, 1)                                          # swap, then task 1's first turn
    assert scr(h, 0, 3) == 0x16                         # 'V'
    assert con_rows(h, 0)[3][0] == 0x0D                 # console 0 went to the hidden cells


# --- switching ------------------------------------------------------------------------

def test_con_next_flips_con_vis_only(h):
    boot1(h)
    h.call("con_next")
    assert mem(h, "CON_VIS") == 1 and mem(h, "CON_ON") == 0
    h.call("con_next")
    assert mem(h, "CON_VIS") == 0


def test_con_next_does_not_swap_until_a_task_switch(h):
    boot1(h, 'PRINT "T"\n' + STAY)
    turn(h)                                             # task 1 printed, sleeps
    h.call("con_next")                                  # the chord
    h.mpu.memory[0x33] = h.mpu.memory[0x34] = 0         # task 0's cursor (SCREEN_ROW/COL)
    h.call("screen_put_char", a=0x41)                   # task 0 prints: no switch here
    assert mem(h, "CON_ON") == 0 and scr(h, 0, 0) == 0x01     # still on the screen
    assert con_rows(h, 1)[0][0] == 0x14
    h.call("task_switch")
    assert mem(h, "CON_ON") == 1 and scr(h, 0, 0) == 0x14     # console 1 shows now
    assert con_rows(h, 0)[0][0] == 0x01                 # 'A' went with console 0


def test_round_trip_restores_both_screens(h):
    boot1(h, 'PRINT "T"\n' + STAY)
    run(h, 'CURSOR(0, 0)\nPRINT "M"\n')
    turn(h)
    assert scr(h, 0, 0) == 0x0D                         # 'M'
    show(h, 1)
    assert scr(h, 0, 0) == 0x14                         # 'T'
    show(h, 0)
    assert scr(h, 0, 0) == 0x0D
    show(h, 1)
    assert scr(h, 0, 0) == 0x14
    assert con_rows(h, 0)[0][0] == 0x0D


def test_switch_swaps_exactly_the_1000_cells(h):
    """Not a byte more on either side: what follows the screen ($07E8-) and
    what follows the hidden cells — the floor of task 1's FS."""
    boot1(h, STAY)
    turn(h)
    m = h.mpu.memory
    blk1 = task_blk(h, 1)
    assert hidden_cells(h) + 1000 == blk1
    for i in range(24):
        m[0x07E8 + i] = 0xA0 + i
        m[blk1 + i] = 0x50 + i
    m[0x07E7] = 0x11                                     # the last cell of the screen
    show(h, 1)
    assert bytes(m[0x07E8:0x0800]) == bytes(0xA0 + i for i in range(24))
    assert bytes(m[blk1:blk1 + 24]) == bytes(0x50 + i for i in range(24))
    assert m[blk1 - 1] == 0x11                           # ...and that one did move


def test_switch_refills_colour_ram(h):
    boot1(h, STAY)
    h.mpu.memory[COLOR_BASE + 123] = 0
    show(h, 1)
    assert h.mpu.memory[COLOR_BASE + 123] == COLOR_FG


def test_pending_switch_is_served_at_a_statement_boundary(h):
    boot1(h, 'PRINT "T"\n' + STAY)
    turn(h)
    src = (f'POKE({CON_VIS_ZP}, 1)\n'
           f'POKE({addr(h, "TASK_SWITCH_PENDING")}, 1)\n'
           'X = 1\n')                                   # preemption point
    run(h, src)
    assert mem(h, "CON_ON") == 1 and scr(h, 0, 0) == 0x14


def test_irq_chord_flips_con_vis_only(h):
    boot1(h)
    keys_row7(h, 0x20)                                  # bare C=
    irq(h)
    assert mem(h, "CON_VIS") == 0
    keys_row7(h, 0x24)                                  # CTRL + C=
    irq(h)
    assert mem(h, "CON_VIS") == 1 and mem(h, "CON_ON") == 0   # no swap in the IRQ
    irq(h)                                              # still held: no repeat
    assert mem(h, "CON_VIS") == 1
    keys_row7(h, 0x00)
    irq(h)
    keys_row7(h, 0x24)
    irq(h)
    assert mem(h, "CON_VIS") == 0


# --- keyboard --------------------------------------------------------------------------

def test_task_of_the_shown_console_reads_keys(h):
    _stub_getin_queue(h, bytes([ord("Z"), 0, 0]))
    boot1(h, 'K = GETC()\nCURSOR(0, 17)\nPRINT K\n' + STAY)
    show(h, 1)
    assert scr(h, 0, 17) == 0x1A                        # 'Z' on console 1


def test_hidden_task_waits_for_its_console(h):
    _stub_getin_queue(h, bytes([ord("A"), 0, 0]))
    boot1(h, 'K = GETC()\nCURSOR(0, 17)\nPRINT K\n' + STAY)
    turn(h)                                             # task 1 is in its GETC
    assert mem(h, "t_kwait", 1) == 1
    run(h, 'A = GETC()\nCURSOR(0, 16)\nPRINT A\n')
    assert scr(h, 0, 16) == 0x01                        # task 0 (console 0 shown) read it
    assert lines(h, 1) == []                            # task 1 still waits


def test_key_is_none_on_the_hidden_console(h):
    _stub_getin_queue(h, bytes([ord("A"), 0, 0]))
    boot1(h, 'CURSOR(0, 15)\nPRINT KEY()\n' + STAY)
    turn(h)
    run(h, 'A = GETC()\nCURSOR(0, 16)\nPRINT A\n')
    assert text(con_rows(h, 1)[15]) == "NONE"           # it did not read the 'A'
    assert scr(h, 0, 16) == 0x01


def test_kwait_is_cleared_when_the_key_arrives(h):
    _stub_getin_queue(h, bytes([0, 0, ord("A")]))
    run(h, 'A = GETC()\n')
    assert mem(h, "t_kwait", 0) == 0


def test_switch_during_a_key_wait(hd):
    """Task 0 waits for a key; the chord fires: it gives way, the screen
    switches, task 1 — whose console now shows — reads the next key. A second
    chord, in task 1's next key wait, brings console 0 back and task 0 gets
    the key after that."""
    h = hd
    Keys(h, [CON, 0x41, CON, 0x42])
    boot1(h, 'K = GETC()\nCURSOR(0, 1)\nPRINT K\nK = GETC()\nPRINT "NEVER"\n')
    run(h, 'CURSOR(0, 0)\nPRINT "M"\nA = GETC()\nCURSOR(0, 2)\nPRINT A\n')
    assert mem(h, "CON_ON") == 0
    assert lines(h, 1) == ["A"]                         # task 1 read the first key
    assert [text(r) for r in screen_rows(h)[:3]] == ["M", "", "B"]
    assert mem(h, "t_kwait", 1) == 1                    # and waits for its console again


# --- RUN/STOP ---------------------------------------------------------------------------

def test_irq_runstop_requests_a_break_for_the_shown_task_on_press_only(h):
    boot1(h)
    poke(h, "CON_VIS", 1)
    keys_row7(h, 0x80)                                  # press
    irq(h)
    assert mem(h, "t_brk", 1) == 0x80 and mem(h, "t_brk", 0) == 0
    poke(h, "t_brk", 0, 1)
    irq(h)                                              # held: nothing more
    assert mem(h, "t_brk", 1) == 0
    poke(h, "t_brk", 0x80, 1)
    keys_row7(h, 0x00)                                  # release withdraws nothing
    irq(h)
    assert mem(h, "t_brk", 1) == 0x80
    poke(h, "t_brk", 0, 1)
    poke(h, "CON_VIS", 0)


def test_break_request_breaks_its_task_only(h):
    from test_str import place_str
    boot1(h, 'SLEEP(1000)\nCURSOR(0, 19)\nPRINT "T"\n')
    turn(h)
    src = f'POKE({addr(h, "t_brk", 0)}, 128)\nCURSOR(0, 18)\nPRINT "M"\n'
    h.rs_push(place_str(h, h.scratch, list(src.encode("ascii"))))
    h.call("parser_eval", max_steps=10_000_000, expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == ERR_BREAK
    assert mem(h, "ts_cur") == 0 and mem(h, "t_brk", 0) == 0   # consumed
    assert scr(h, 0, 18) != 0x0D                        # the statement after never ran
    assert mem(h, "t_wake_lo", 1) != 0                  # task 1 sleeps on
    assert lines(h, 1) == []


def test_break_request_cuts_a_sleep_short(hd):
    boot1(hd, 'SLEEP(1000)\nCURSOR(0, 19)\nPRINT "T"\n')
    turn(hd)
    poke(hd, "t_brk", 0x80, 1)                          # as the IRQ would, were it shown
    run_through_panics(hd, 'SLEEP(0)\nCURSOR(0, 18)\nPRINT "M"\n')
    assert mem(hd, "t_brk", 1) == 0
    assert mem(hd, "t_wake_lo", 1) == 0 and mem(hd, "t_wake_hi", 1) == 0
    assert lines(hd, 1) == ["?ERR 08", "?SH"]           # broke; "T" never printed
    assert scr(hd, 0, 18) == 0x0D                       # 'M': task 0 ran on


def test_break_ends_a_key_wait_and_the_shell_runs_again(hd):
    """RUN/STOP at an idle prompt: the wait ends in ERR_BREAK and the shell —
    which had reached a key wait, so the guard is clear — starts afresh."""
    h = hd
    Keys(h, [])
    boot1(h, 'PRINT "HI"\nK = GETC()\n')
    show(h, 1)                                          # task 1 waits for a key, shown
    assert lines(h, 1) == ["HI"]
    poke(h, "t_brk", 0x80, 1)
    turn(h, max_steps=STEPS, panics=True)
    assert mem(h, "t_brk", 1) == 0
    assert lines(h, 1) == ["HI", "?ERR 08 IN 2", "HI"]


# --- EDIT on a console -------------------------------------------------------------------

def test_edit_in_task1_works_on_its_own_console(hde):
    h = hde
    Keys(h, [0x41, F1])
    boot1(h, 'IMPORT "EDIT"\nS = EDIT()\nCURSOR(0, 20)\nPRINT S\n' + STAY)
    run(h, 'CURSOR(0, 0)\nPRINT "M"\n')
    show(h, 1)
    assert scr(h, 0, 20) == 0x01                        # 'A' typed, saved, printed
    assert con_rows(h, 0)[0][0] == 0x0D                 # console 0 was not drawn on


def test_hidden_edit_draws_into_the_hidden_cells(hde):
    h = hde
    Keys(h, [])
    boot1(h, 'IMPORT "EDIT"\nS = EDIT("HELLO")\n' + STAY)
    run(h, 'CURSOR(0, 5)\nPRINT "M"\n')
    turn(h, max_steps=STEPS)                            # EDIT draws, then waits: hidden
    assert con_rows(h, 1)[0][0:5] == b"\x08\x05\x0c\x0c\x0f"   # "HELLO"
    assert mem(h, "t_kwait", 1) == 1
    assert lines(h, 0) == ["M"]


def test_edit_screen_comes_back_after_a_switch(hde):
    h = hde
    seen = {}
    Keys(h, [0, lambda: seen.update(back=(scr(h, 0, 0), scr(h, 1, 0))), F1])
    boot1(h, 'IMPORT "EDIT"\nS = EDIT("HELLO")\nCURSOR(0, 20)\nPRINT S\n' + STAY)
    run(h, 'CURSOR(0, 0)\nPRINT "M"\n')
    show(h, 1)                                          # EDIT shows HELLO, polls: no key
    assert (scr(h, 0, 0), scr(h, 1, 0)) == (0x08, 0x05)
    show(h, 0)
    assert scr(h, 0, 0) == 0x0D                         # console 0 meanwhile
    show(h, 1)                                          # the key poll sees HELLO again
    assert seen["back"] == (0x08, 0x05)
    assert text(screen_rows(h)[20]) == "HELLO"


def test_gc_during_an_edit_key_wait(hde):
    """EDIT rebases its buffer pointers after every key wait: the other task
    may have run the collector meanwhile."""
    h = hde
    Keys(h, [0, 0x41, F1])
    boot1(h, 'IMPORT "EDIT"\nS = EDIT("HELLO")\nCURSOR(0, 20)\nPRINT S\n' + STAY)
    run(h, 'J = "X" * 600\n')                           # garbage-to-be, below EDIT's buffer
    show(h, 1)                                          # EDIT waits (no key yet)
    run(h, 'MEM()\nK = "Z" * 700\n')                    # compact: the buffer slides down
    turn(h, max_steps=STEPS)                            # 'A' at the end, then F1
    assert text(screen_rows(h)[20]) == "HELLOA"


# --- the plugin ABI's console slot -------------------------------------------------------

def test_sys_console_slot_does_nothing(h):
    """SYS_CONSOLE dates from the time a task had to ask for a console. The
    slot stays in the jump table (append-only ABI) and returns at once."""
    boot1(h)
    before = bytes(h.mpu.memory[0x0400:0x07E8])
    h.mpu.pc = SYS_CONSOLE
    h.mpu.memory[0x0100 + h.mpu.sp] = 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = 0xFE
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    for _ in range(20):
        if h.mpu.pc == 0xFFFF:
            break
        h.mpu.step()
    assert h.mpu.pc == 0xFFFF
    assert mem(h, "CON_VIS") == 0 and mem(h, "CON_ON") == 0
    assert bytes(h.mpu.memory[0x0400:0x07E8]) == before
