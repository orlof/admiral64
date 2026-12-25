"""The two consoles (src/console.asm): one fullscreen text console per task.

Console N is task N's, for good. One of the two is on the VIC screen
(CON_ON); the cells of the other are in the task area (the hidden cells).
CON_VIS is the console the user asked for — F7, taken by the IRQ, flips it
— and the swap of the two images happens at the next task_switch. Only the
task of the shown console reads keys, and RUN/STOP breaks that task.

Task 1 is created by conftest.boot1(), which can hand it a source to run as
its shell; turn() gives it the CPU. A body that ends prints "?SH" (the
shell-retry guard) and then waits for a key — so bodies that should just
stay put end in a long SLEEP.
"""
from __future__ import annotations

import pytest

from conftest import (ERROR_CODE_ZP, CON, CON_VIS_ZP, TASK_BLOCK_SIZE,
                      Keys, boot1, turn, irq, keys_row7, key_irq, key_buf, KEY_F7, run_src,
                      run_through_panics, mem, poke, sym, scr, screen_rows,
                      con_rows, hidden_cells, task_blk)
from test_parser import _stub_getin_queue
from test_str import place_str
from test_task import text, lines

STEPS = 40_000_000
F1 = 0x85
ERR_BREAK = 0x08
COLOR_FG = 0x0D                    # console 0: light green on dark green
COLOR_BG = 0x05
COLOR1_FG = 0x0E                   # console 1: the C64's light blue on blue
COLOR1_BG = 0x06
COLOR_BASE = 0xD800
VIC_BORDER = 0xD020
SYS_CONSOLE = 0x0820 + 3 * 50      # sys.inc
STAY = 'SLEEP(9999)\n'             # keeps a body from ending


def run(h, src):
    return run_src(h, src, max_steps=STEPS)


def addr(h, name, i=0):
    return sym(h, name) + i


def show(h, console):
    """What F7 does, then a task_switch to serve it."""
    poke(h, "CON_VIS", console)
    turn(h)
    assert mem(h, "CON_ON") == console


# --- one console until task 1 exists ---------------------------------------------

def test_con_next_alone_is_a_noop(h):
    h.call("con_next")
    assert mem(h, "CON_VIS") == 0


def test_f7_does_nothing_while_task0_is_alone(h):
    """... but it is the system's key all the same: no program gets it."""
    key_irq(h, KEY_F7)
    assert mem(h, "CON_VIS") == 0 and mem(h, "CON_ON") == 0
    assert mem(h, "TASK_SWITCH_PENDING") == 0
    assert key_buf(h) == b""


def test_f7_is_served_at_the_next_statement_not_at_the_end_of_the_slice(h):
    """A busy task calls task_switch only when TASK_SWITCH_PENDING is set —
    once a slice. F7 sets it, so the screen follows at the running task's
    next statement boundary."""
    boot1(h, 'PRINT "T"\n' + STAY)
    turn(h)
    keys_row7(h, 0x00)                                  # RUN/STOP is up
    key_irq(h, KEY_F7)                                  # the first tick of a slice of 6
    assert mem(h, "TASK_TICKS") == 5 and mem(h, "CON_ON") == 0
    run(h, 'X = 1\nX = 2\n')
    assert mem(h, "CON_ON") == 1 and scr(h, 0, 0) == 0x14
    assert h.mpu.memory[VIC_BORDER] == COLOR1_FG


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
    h.call("con_next")                                  # F7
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
    assert h.mpu.memory[COLOR_BASE + 123] == COLOR1_FG
    h.mpu.memory[COLOR_BASE + 123] = 0
    show(h, 0)
    assert h.mpu.memory[COLOR_BASE + 123] == COLOR_FG


def test_each_console_has_its_own_colours(h):
    """Console 0 is light green on dark green, console 1 the C64's own light
    blue on blue; the border is the text colour. The colours follow the
    cells: they change when con_service has swapped them, not in the IRQ."""
    m = h.mpu.memory
    look = lambda: (m[VIC_BORDER], m[0xD021], bytes(m[COLOR_BASE:COLOR_BASE + 1000]))
    green = (COLOR_FG, COLOR_BG, bytes([COLOR_FG]) * 1000)
    blue = (COLOR1_FG, COLOR1_BG, bytes([COLOR1_FG]) * 1000)
    h.call("view_apply", a=0)                           # screen_init's (the harness boots without it)
    assert look() == green
    boot1(h, STAY)
    key_irq(h, KEY_F7)
    assert mem(h, "CON_VIS") == 1 and look() == green   # nothing happens in the IRQ
    turn(h)
    assert mem(h, "CON_ON") == 1 and look() == blue
    show(h, 0)
    assert look() == green


def test_text_view_takes_the_colours_of_the_console_in_0400(h):
    """view_apply goes by CON_ON — where the cells are — not by CON_VIS,
    which the IRQ may have flipped since."""
    m = h.mpu.memory
    poke(h, "CON_ON", 1)
    poke(h, "CON_VIS", 0)
    h.call("view_apply", a=0)
    assert (m[VIC_BORDER], m[0xD021], m[COLOR_BASE + 999]) == (COLOR1_FG, COLOR1_BG, COLOR1_FG)
    poke(h, "CON_ON", 0)
    poke(h, "CON_VIS", 1)
    h.call("view_apply", a=0)
    assert (m[VIC_BORDER], m[0xD021], m[COLOR_BASE + 999]) == (COLOR_FG, COLOR_BG, COLOR_FG)
    poke(h, "CON_VIS", 0)


def test_pending_switch_is_served_at_a_statement_boundary(h):
    boot1(h, 'PRINT "T"\n' + STAY)
    turn(h)
    src = (f'POKE({CON_VIS_ZP}, 1)\n'
           f'POKE({addr(h, "TASK_SWITCH_PENDING")}, 1)\n'
           'X = 1\n')                                   # preemption point
    run(h, src)
    assert mem(h, "CON_ON") == 1 and scr(h, 0, 0) == 0x14


def test_irq_f7_flips_con_vis_only(h):
    boot1(h)
    key_irq(h, KEY_F7)
    assert mem(h, "CON_VIS") == 1 and mem(h, "CON_ON") == 0   # no swap in the IRQ
    assert mem(h, "TASK_SWITCH_PENDING") != 0           # ... but the slice is over
    assert key_buf(h) == b""                            # and the key is nobody's
    poke(h, "TASK_SWITCH_PENDING", 0)
    irq(h)                                              # no new key: nothing more
    assert mem(h, "TASK_SWITCH_PENDING") == 0
    assert mem(h, "CON_VIS") == 1
    key_irq(h, KEY_F7)
    assert mem(h, "CON_VIS") == 0


def test_f7_leaves_what_was_typed_before_it(h):
    """SCNKEY appends one key a scan and the IRQ looks after every scan, so
    a new F7 is the buffer's last byte: it alone is taken out. An F7 deeper
    in the buffer cannot be a new one."""
    boot1(h)
    m = h.mpu.memory
    for k in (0x41, KEY_F7, 0x42):
        m[0x0277 + m[0xC6]] = k
        m[0xC6] += 1
    key_irq(h, KEY_F7)
    assert mem(h, "CON_VIS") == 1 and key_buf(h) == bytes([0x41, KEY_F7, 0x42])
    irq(h)
    assert mem(h, "CON_VIS") == 1 and key_buf(h) == bytes([0x41, KEY_F7, 0x42])
    m[0xC6] = 0
    poke(h, "CON_VIS", 0)


@pytest.mark.parametrize("key", [0x85, 0x86, 0x89, 0x8A, 0x8B, 0x8C, 0x41, 0x0D])
def test_every_other_key_is_the_programs(h, key):
    """F1..F4, F6 and F8 are ordinary keys: the IRQ leaves them in the buffer
    and nothing changes — the old CTRL+C= chord and F8 included."""
    boot1(h)
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 1
    keys_row7(h, 0x24)                                  # CTRL + C= held
    key_irq(h, key)
    assert key_buf(h) == bytes([key])
    assert mem(h, "CON_VIS") == 0 and mem(h, "GFX_VIS") == 0
    assert mem(h, "TASK_SWITCH_PENDING") == 0
    h.mpu.memory[0xC6] = 0
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 0
    keys_row7(h, 0x00)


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


def test_key_wait_serves_a_pending_switch_before_it_takes_a_key(h):
    """Task 0 runs on, hidden; F7 gives it the keyboard and a key is
    in the buffer before any task_switch has swapped the cells. A task that
    gets a key from kbd_getchar must have its console in $0400 — EDIT
    scrolls the screen in place on the strength of that."""
    _stub_getin_queue(h, bytes([ord("A"), 0, 0]))
    boot1(h, 'PRINT "T"\n' + STAY)
    show(h, 1)                                          # console 1 shown, task 0 hidden
    poke(h, "CON_VIS", 0)                               # F7; nothing served yet
    assert mem(h, "CON_ON") == 1
    getin = h.sym["kbd_getin"]
    seen = []
    h.rs_push(place_str(h, h.scratch, list(b"A = GETC()\n")))
    h.mpu.memory[0x0100 + h.mpu.sp] = 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp - 1] = 0xFE
    h.mpu.sp = (h.mpu.sp - 2) & 0xFF
    h.mpu.pc = h.sym["parser_eval"]
    for _ in range(STEPS):
        if h.mpu.pc == 0xFFFF:
            break
        if h.mpu.pc == getin:
            seen.append(mem(h, "CON_ON"))               # where the cells are at every key read
        h.mpu.step()
    else:
        raise TimeoutError
    assert seen and set(seen) == {0}
    assert scr(h, 0, 0) != 0x14                         # console 1 went to the hidden cells
    assert con_rows(h, 1)[0][0] == 0x14


def test_switch_during_a_key_wait(hd):
    """Task 0 waits for a key; F7 is pressed: it gives way, the screen
    switches, task 1 — whose console now shows — reads the next key. A second
    F7, in task 1's next key wait, brings console 0 back and task 0 gets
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


# --- the view: the bitmap over the consoles -----------------------------------------------

TEXT_VIEW = (0x15, 0x1B, 0xC8, 0x03, COLOR_BG)      # $D018, $D011, $D016, bank, $D021
TEXT_VIEW1 = TEXT_VIEW[:4] + (COLOR1_BG,)           # the same with console 1 in $0400
VIEW_STALE = 0xFF


def vic(h):
    m = h.mpu.memory
    return m[0xD018], m[0xD011], m[0xD016], m[0xDD00] & 0x03, m[0xD021]


def colour_ram(h):
    return bytes(h.mpu.memory[COLOR_BASE:COLOR_BASE + 1000])


def describe(h, mode=0xD8, bg=0x06, ink3=0x07):
    """What a graphics boot and the libraries leave in the view cells."""
    poke(h, "GFX_CONFIG", 1)
    poke(h, "GFX_MODE", mode)
    poke(h, "GFX_BG", bg)
    poke(h, "GFX_INK3", ink3)


def test_view_apply_text(h):
    h.mpu.memory[0xDD00] = 0x94
    h.call("view_apply", a=0)
    assert vic(h) == TEXT_VIEW and h.mpu.memory[0xDD00] == 0x97   # bank bits only
    assert colour_ram(h) == bytes([COLOR_FG]) * 1000
    assert mem(h, "VIC_ON") == 0


def test_view_apply_bitmap(h):
    describe(h)
    h.mpu.memory[0xDD00] = 0x97
    h.call("view_apply", a=1)
    assert vic(h) == (0x78, 0x3B, 0xD8, 0x00, 0x06) and h.mpu.memory[0xDD00] == 0x94
    assert colour_ram(h) == bytes([0x07]) * 1000
    assert mem(h, "VIC_ON") == 1


def test_nothing_to_serve_writes_nothing(h):
    h.mpu.memory[0xD011] = 0x77
    h.mpu.memory[COLOR_BASE] = 0x0E                     # a program's own colour
    h.call("task_switch")
    assert h.mpu.memory[0xD011] == 0x77 and h.mpu.memory[COLOR_BASE] == 0x0E


def test_bitmap_view_is_served_at_a_task_switch_and_leaves_the_cells(h):
    boot1(h, 'PRINT "T"\n' + STAY)
    turn(h)
    describe(h)
    h.call("view_apply", a=0)
    before = bytes(h.mpu.memory[0x0400:0x07E8])
    poke(h, "GFX_VIS", 1)                               # F5
    assert vic(h) == TEXT_VIEW
    turn(h)
    assert vic(h) == (0x78, 0x3B, 0xD8, 0x00, 0x06)
    assert colour_ram(h) == bytes([0x07]) * 1000
    assert bytes(h.mpu.memory[0x0400:0x07E8]) == before
    assert mem(h, "CON_ON") == 0 and mem(h, "VIC_ON") == 1
    poke(h, "GFX_VIS", 0)                               # F5 again: the same console
    turn(h)
    assert vic(h) == TEXT_VIEW and colour_ram(h) == bytes([COLOR_FG]) * 1000
    assert bytes(h.mpu.memory[0x0400:0x07E8]) == before and mem(h, "CON_ON") == 0


def test_tasks_print_on_their_consoles_under_the_bitmap(h):
    boot1(h, 'SLEEP(1)\nCURSOR(0, 9)\nPRINT "T"\n' + STAY)
    turn(h)
    describe(h)
    poke(h, "GFX_VIS", 1)
    poke(h, "t_wake_lo", 0, 1)
    turn(h)                                             # task 1 prints, hidden
    run(h, 'CURSOR(0, 3)\nPRINT "V"\n')
    assert scr(h, 0, 3) == 0x16 and con_rows(h, 1)[9][0] == 0x14
    assert mem(h, "VIC_ON") == 1


def test_cells_follow_the_keyboard_under_the_bitmap_too(h):
    """F5 right after F7, before the swap was served: the task that
    gets the keys must still find its console in $0400 (EDIT writes there)."""
    boot1(h, 'PRINT "T"\n' + STAY)
    turn(h)
    run(h, 'CURSOR(0, 0)\nPRINT "A"\n')
    describe(h)
    poke(h, "CON_VIS", 1)                               # F7 ...
    poke(h, "GFX_VIS", 1)                               # ... and F5
    h.mpu.memory[VIC_BORDER] = 0x0B
    turn(h)
    assert mem(h, "CON_ON") == 1 and scr(h, 0, 0) == 0x14
    assert con_rows(h, 0)[0][0] == 0x01
    assert vic(h)[:4] == (0x78, 0x3B, 0xD8, 0x00) and mem(h, "VIC_ON") == 1
    assert colour_ram(h) == bytes([0x07]) * 1000
    assert h.mpu.memory[VIC_BORDER] == 0x0B             # the bitmap view leaves the border
    poke(h, "GFX_VIS", 0)
    turn(h)
    assert mem(h, "CON_ON") == 1 and scr(h, 0, 0) == 0x14
    assert vic(h) == TEXT_VIEW1 and colour_ram(h) == bytes([COLOR1_FG]) * 1000
    assert h.mpu.memory[VIC_BORDER] == COLOR1_FG


def test_f7_leaves_the_bitmap_for_the_other_console(h):
    boot1(h, 'PRINT "T"\n' + STAY)
    turn(h)
    describe(h)
    poke(h, "GFX_VIS", 1)
    turn(h)
    assert mem(h, "VIC_ON") == 1
    key_irq(h, KEY_F7)
    assert mem(h, "GFX_VIS") == 0 and mem(h, "CON_VIS") == 1
    assert mem(h, "VIC_ON") == 1 and mem(h, "CON_ON") == 0    # nothing happens in the IRQ
    turn(h)
    assert mem(h, "CON_ON") == 1 and scr(h, 0, 0) == 0x14
    assert vic(h) == TEXT_VIEW1 and mem(h, "VIC_ON") == 0


def test_f7_alone_keeps_the_bitmap(h):
    """Task 0 alone: F7 does nothing, the view included."""
    describe(h)
    poke(h, "GFX_VIS", 1)
    key_irq(h, KEY_F7)
    assert mem(h, "GFX_VIS") == 1 and mem(h, "CON_VIS") == 0


def test_stale_view_is_applied_again(h):
    describe(h, ink3=0x07)
    poke(h, "GFX_VIS", 1)
    h.call("task_switch")
    poke(h, "GFX_INK3", 0x02)                           # MC.COLOR
    poke(h, "GFX_MODE", 0xC8)                           # H.SHOW
    h.call("task_switch")
    assert colour_ram(h) == bytes([0x07]) * 1000        # nobody said so
    poke(h, "VIC_ON", VIEW_STALE)
    h.call("task_switch")
    assert colour_ram(h) == bytes([0x02]) * 1000 and h.mpu.memory[0xD016] == 0xC8
    assert mem(h, "VIC_ON") == 1


def test_stale_text_view_is_applied_again(h):
    h.mpu.memory[COLOR_BASE] = 0x0E
    poke(h, "VIC_ON", VIEW_STALE)                       # MC.COLOR from behind the text view
    h.call("task_switch")
    assert vic(h) == TEXT_VIEW and h.mpu.memory[COLOR_BASE] == COLOR_FG


def test_keys_go_to_the_console_under_the_bitmap(h):
    _stub_getin_queue(h, bytes([ord("A"), 0, 0]))
    boot1(h, 'CURSOR(0, 15)\nPRINT KEY()\n' + STAY)
    describe(h)
    poke(h, "GFX_VIS", 1)
    turn(h)
    run(h, 'A = GETC()\nCURSOR(0, 16)\nPRINT A\n')
    assert scr(h, 0, 16) == 0x01                        # task 0: the bitmap was opened from its console
    assert text(con_rows(h, 1)[15]) == "NONE"
    assert mem(h, "VIC_ON") == 1


def test_runstop_under_the_bitmap_breaks_the_task_with_the_keyboard(h):
    boot1(h)
    describe(h)
    poke(h, "GFX_VIS", 1)
    keys_row7(h, 0x80)
    irq(h)
    assert mem(h, "t_brk", 0) != 0 and mem(h, "t_brk", 1) == 0


def panic_to_shell(h, src):
    """Run src in task 0 through a panic and error_handler, up to the point
    where the task's shell would start again."""
    from test_str import place_str
    h.rs_push(place_str(h, h.scratch, list(src.encode("ascii"))))
    h.mpu.pc = h.sym["parser_eval"]
    for _ in range(STEPS):
        if h.mpu.pc == h.sym["shell_run"]:
            return
        if h.kernal_mock.step_hook():
            continue
        h.mpu.step()
    raise TimeoutError(f"pc=${h.mpu.pc:04X}")


def test_error_leaves_the_bitmap_view(hd):
    describe(hd)
    poke(hd, "GFX_VIS", 1)
    hd.call("task_switch")
    assert mem(hd, "VIC_ON") == 1
    panic_to_shell(hd, 'A = 1 / 0\n')
    assert mem(hd, "GFX_VIS") == 0                       # the message is on its console
    assert any("?ERR" in l for l in lines(hd, 0))
    hd.call("con_service")
    assert vic(hd) == TEXT_VIEW


def test_error_in_the_other_shell_keeps_the_bitmap_view(hd):
    describe(hd)
    poke(hd, "GFX_VIS", 1)
    poke(hd, "CON_VIS", 1)                               # the user is with console 1
    panic_to_shell(hd, 'A = 1 / 0\n')
    assert mem(hd, "GFX_VIS") == 1
    assert any("?ERR" in l for l in lines(hd, 0))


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
