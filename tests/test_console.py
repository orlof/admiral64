"""Consoles (src/console.asm): one fullscreen text console per task.

CONSOLE() gives the running task its own console and shows it; the IRQ's
CTRL+C= chord (con_next) moves CON_VIS to the next owner and the next
task_switch (con_service) swaps the screen images; only the shown
console's owner reads keys; RUN/STOP breaks that owner only; KILL(T) breaks
any task. py65 runs no IRQ: the tests poke CON_VIS / t_brk directly, or
run irq_handler once (test_task._irq), and script the keyboard (Keys).
"""
from __future__ import annotations

import pathlib
import subprocess
import sys

import pytest

from conftest import (RV, ERROR_CODE_ZP, CON_VIS_ZP, Keys, Spin, CON, scr, screen_rows,
                      mem, poke, con_buf, con_rows, run_src,
                      run_through_panics, free_list, q, sym)
from test_parser import _stub_getin_queue, _read_int
from test_task import _irq, _keys_row7

STEPS = 40_000_000
F1 = 0x85
ERR_BREAK = 0x08
COLOR_FG = 0x0D
COLOR_BASE = 0xD800


def run(h, src):
    return run_src(h, src, max_steps=STEPS)


def rv_int(h):
    return _read_int(h, h.read_word(RV))


def blank(rows):
    return all(b in (0x00, 0x20) for r in rows for b in r)


def addr(h, name, i=0):
    return sym(h, name) + i


# Park a task after CONSOLE(): it owns console 1 and the screen shows it.
OWN1 = 'SPAWN("CONSOLE()\\nYIELD()")\nYIELD()\n'


# --- creation ----------------------------------------------------------------

def test_console_allocates_a_buffer_and_shows_it(h):
    h.mpu.memory[0x0400 + 7] = 0x41                     # something on console 0
    run(h, OWN1)
    assert mem(h, "t_out", 1) == 1                      # owner
    assert con_buf(h, 1) is not None
    hnd = mem(h, "t_scr_lo", 1) | (mem(h, "t_scr_hi", 1) << 8)
    assert h.read_word(hnd + 2) == 1000 + 2             # H_SIZE (payload + O_HEADER)
    assert mem(h, "CON_VIS") == 1 and mem(h, "CON_ON") == 1
    assert blank(screen_rows(h))                        # shown blank
    assert scr(h, 7, 0) == 0x20


def test_console_returns_none_and_a_second_call_is_a_noop(h):
    run(h, 'SPAWN("CONSOLE()\\nYIELD()\\nCONSOLE()\\nYIELD()")\nYIELD()')
    a = mem(h, "t_scr_lo", 1) | (mem(h, "t_scr_hi", 1) << 8)
    run(h, 'YIELD()')                                   # the second CONSOLE()
    assert (mem(h, "t_scr_lo", 1) | (mem(h, "t_scr_hi", 1) << 8)) == a
    assert mem(h, "CON_VIS") == 1 and mem(h, "CON_ON") == 1
    assert run(h, 'CONSOLE()') == h.sym["NONE"]


def test_task0_owns_console0_without_a_buffer(h):
    assert mem(h, "t_out", 0) == 0 and con_buf(h, 0) is None
    run(h, 'CONSOLE()')                                 # no-op in task 0
    assert con_buf(h, 0) is None
    assert mem(h, "CON_VIS") == 0 and mem(h, "CON_ON") == 0


def test_first_console_saves_the_old_screen_into_console0s_buffer(h):
    h.mpu.memory[0x0400 + 3 * 40 + 5] = 0x42            # 'B' on console 0
    run(h, OWN1)
    assert con_buf(h, 0) is not None                   # allocated by that CONSOLE()
    assert con_rows(h, 0)[3][5] == 0x42


def test_three_owners(h):
    src = ('SPAWN("CONSOLE()\\nYIELD()")\nSPAWN("CONSOLE()\\nYIELD()")\n'
           'SPAWN("CONSOLE()\\nYIELD()")\nYIELD()')
    run(h, src)
    assert [mem(h, "t_out", i) for i in range(4)] == [0, 1, 2, 3]
    assert all(con_buf(h, i) is not None for i in range(4))
    assert mem(h, "CON_VIS") == 3 and mem(h, "CON_ON") == 3


# --- output routing ----------------------------------------------------------

def test_shown_owner_prints_on_the_screen(h):
    run(h, 'SPAWN("CONSOLE()\\nCURSOR(0, 3)\\nPRINT \\"V\\"\\nYIELD()")\nYIELD()')
    assert mem(h, "CON_ON") == 1
    assert scr(h, 0, 3) == 0x16                         # 'V'


def test_hidden_owner_prints_into_its_buffer(h):
    run(h, 'SPAWN("CONSOLE()\\nYIELD()\\nCURSOR(0, 3)\\nPRINT \\"H\\"\\nYIELD()")\nYIELD()')
    poke(h, "CON_VIS", 0)                              # chord: back to console 0
    run(h, 'YIELD()')                                   # served; task 1 prints hidden
    assert mem(h, "CON_ON") == 0
    assert scr(h, 0, 3) != 0x08
    assert con_rows(h, 1)[3][0] == 0x08                # 'H' in the buffer


def test_spawn_inherits_the_parents_output_console(h):
    src = ('SPAWN("CONSOLE()\\nSPAWN(\\"CURSOR(0, 4)\\\\nPRINT \\\\\\"C\\\\\\"\\")\\nYIELD()\\nYIELD()")\n'
           'YIELD()\nYIELD()')
    run(h, src)
    assert mem(h, "t_out", 2) == 1                      # the child prints on console 1
    assert mem(h, "CON_ON") == 1
    assert scr(h, 0, 4) == 0x03                         # 'C' on console 1 (= the screen)


def test_owner_exit_sends_its_dependents_to_console0(h):
    src = ('SPAWN("CONSOLE()\\nSPAWN(\\"RECV([])\\")\\nYIELD()")\n'
           'YIELD()\nYIELD()')
    run(h, src)                                         # task 1 exits on the 2nd YIELD
    assert mem(h, "t_state", 1) == 0 and mem(h, "t_state", 2) == 1
    assert mem(h, "t_out", 2) == 0


def test_hidden_scroll_stays_in_the_buffer(h):
    body = 'CONSOLE()\nYIELD()\nI = 0\nWHILE I < 26:\n  PRINT I\n  I += 1\nYIELD()'
    run(h, 'SPAWN("' + q(body) + '")\nYIELD()')
    before = screen_rows(h)
    poke(h, "CON_VIS", 0)
    run(h, 'YIELD()')
    assert mem(h, "CON_ON") == 0
    rows = con_rows(h, 1)
    assert rows[23][0:2] == b"\x32\x35"                 # "25" on row 23 after one scroll
    assert blank([screen_rows(h)[r] for r in range(5, 25)])  # console 0 untouched


# --- switching ---------------------------------------------------------------

def test_round_trip_restores_both_screens(h):
    run(h, 'CURSOR(0, 0)\nPRINT "M"\nSPAWN("CONSOLE()\\nPRINT \\"T\\"\\nWHILE 1:\\n  YIELD()")\nYIELD()')
    assert scr(h, 0, 0) == 0x14                         # 'T': console 1 shows
    poke(h, "CON_VIS", 0)
    run(h, 'YIELD()')
    assert scr(h, 0, 0) == 0x0D                         # 'M': console 0 is back
    poke(h, "CON_VIS", 1)
    run(h, 'YIELD()')
    assert scr(h, 0, 0) == 0x14                         # and console 1 again


def test_switch_refills_colour_ram(h):
    run(h, OWN1)
    h.mpu.memory[COLOR_BASE + 123] = 0
    poke(h, "CON_VIS", 0)
    run(h, 'YIELD()')
    assert h.mpu.memory[COLOR_BASE + 123] == COLOR_FG


def test_con_next_cycles_the_owners_in_task_order(h):
    for i in range(1, 4):
        poke(h, "t_state", 1, i)
    for i, o in enumerate([0, 1, 0, 3]):
        poke(h, "t_out", o, i)
    h.call("con_next")
    assert mem(h, "CON_VIS") == 1
    h.call("con_next")
    assert mem(h, "CON_VIS") == 3                      # task 2 is no owner
    h.call("con_next")
    assert mem(h, "CON_VIS") == 0                      # wraps


def test_con_next_alone_is_a_noop(h):
    h.call("con_next")
    assert mem(h, "CON_VIS") == 0


def test_con_next_does_not_copy_until_a_task_switch(h):
    run(h, OWN1)                                        # console 1 shows, blank
    poke(h, "CON_VIS", 0)
    h.mpu.memory[0x33] = h.mpu.memory[0x34] = 0         # main's cursor (SCREEN_ROW/COL)
    h.call("screen_put_char", a=0x41)                   # main prints: no switch here
    assert mem(h, "CON_ON") == 1 and scr(h, 0, 0) == 0x20
    assert con_rows(h, 0)[0][0] == 0x01                # 'A' went into console 0's buffer
    h.call("task_switch")
    assert mem(h, "CON_ON") == 0 and scr(h, 0, 0) == 0x01   # ...and shows now


def test_pending_switch_is_served_at_a_statement_boundary(h):
    run(h, 'CURSOR(0, 0)\nPRINT "M"\n' + OWN1)
    src = (f'POKE({CON_VIS_ZP}, 0)\n'
           f'POKE({addr(h, "TASK_SWITCH_PENDING")}, 1)\n'
           'X = 1\n')                                   # preemption point
    run(h, src)
    assert mem(h, "CON_ON") == 0 and scr(h, 0, 0) == 0x0D


def test_irq_chord_moves_con_vis_only(h):
    run(h, OWN1)                                        # CON_VIS = CON_ON = 1
    _keys_row7(h, 0x20)                                 # bare C=
    _irq(h)
    assert mem(h, "CON_VIS") == 1
    _keys_row7(h, 0x24)                                 # CTRL + C=
    _irq(h)
    assert mem(h, "CON_VIS") == 0 and mem(h, "CON_ON") == 1   # no copy in the IRQ
    _irq(h)                                             # still held: no repeat
    assert mem(h, "CON_VIS") == 0
    _keys_row7(h, 0x00)
    _irq(h)
    _keys_row7(h, 0x24)
    _irq(h)
    assert mem(h, "CON_VIS") == 1


def test_switch_during_a_key_wait(hd):
    # Task 1 waits for a key on its console; the chord fires (CON entry):
    # it yields, the screen switches to console 0, main reads the key.
    h = hd
    Keys(h, [CON, 0x41])
    src = ('CURSOR(0, 0)\nPRINT "M"\n'
           'SPAWN("CONSOLE()\\nK = GETC()")\nYIELD()\n'
           'A = GETC()\nCURSOR(0, 1)\nPRINT A')
    run(h, src)
    assert mem(h, "CON_ON") == 0
    assert scr(h, 0, 0) == 0x0D and scr(h, 0, 1) == 0x01    # main got 'A'
    assert mem(h, "t_state", 1) == 1                    # task 1 still waits


# --- keyboard ----------------------------------------------------------------

def test_shown_owner_task_reads_keys(h):
    _stub_getin_queue(h, bytes([ord("Z"), 0, 0]))
    run(h, 'SPAWN("CONSOLE()\\nK = GETC()\\nCURSOR(0, 17)\\nPRINT K\\nYIELD()")\nYIELD()')
    assert mem(h, "CON_ON") == 1
    assert scr(h, 0, 17) == 0x1A                        # 'Z' on console 1


def test_hidden_owner_input_waits(h):
    _stub_getin_queue(h, bytes([ord("A"), 0, 0]))
    src = ('SPAWN("CONSOLE()\\nYIELD()\\nK = GETC()\\nCURSOR(0, 17)\\nPRINT K")\n'
           'YIELD()\n'
           f'POKE({CON_VIS_ZP}, 0)\nYIELD()\n'
           'A = GETC()\nCURSOR(0, 16)\nPRINT A')
    run(h, src)
    assert scr(h, 0, 16) == 0x01                        # main (console 0 shown) read it
    assert mem(h, "t_state", 1) == 1                    # task 1 still in GETC
    assert con_rows(h, 1)[17][0] in (0x00, 0x20)


def test_key_is_none_for_a_hidden_owner(h):
    _stub_getin_queue(h, bytes([ord("A"), 0, 0]))
    src = ('SPAWN("CONSOLE()\\nYIELD()\\nCURSOR(0, 15)\\nPRINT KEY()\\nYIELD()")\n'
           'YIELD()\n'
           f'POKE({CON_VIS_ZP}, 0)\nYIELD()\n'
           'A = GETC()\nCURSOR(0, 16)\nPRINT A')
    run(h, src)
    assert con_rows(h, 1)[15][0] == 0x0E               # 'N' of NONE, in its buffer
    assert scr(h, 0, 16) == 0x01


# --- RUN/STOP and KILL -------------------------------------------------------

def test_irq_runstop_requests_a_break_for_the_shown_owner_on_press_only(h):
    poke(h, "CON_VIS", 1)
    _keys_row7(h, 0x80)                                 # press
    _irq(h)
    assert mem(h, "t_brk", 1) == 0x80 and mem(h, "t_brk", 0) == 0
    poke(h, "t_brk", 0, 1)
    _irq(h)                                             # held: nothing more
    assert mem(h, "t_brk", 1) == 0
    poke(h, "t_brk", 0x80, 1)
    _keys_row7(h, 0x00)                                 # release withdraws nothing
    _irq(h)
    assert mem(h, "t_brk", 1) == 0x80


def test_break_ends_the_shown_owner_and_shows_the_next_console(hd):
    src = ('CURSOR(0, 0)\nPRINT "M"\n'
           'SPAWN("CONSOLE()\\nWHILE 1:\\n  YIELD()")\nYIELD()\n'
           f'POKE({addr(hd, "t_brk", 1)}, 128)\nYIELD()\n'
           'CURSOR(0, 18)\nPRINT "X"')
    run_through_panics(hd, src)
    assert mem(hd, "t_state", 1) == 0                   # the owner broke
    assert mem(hd, "t_brk", 1) == 0                     # consumed
    assert mem(hd, "CON_VIS") == 0 and mem(hd, "CON_ON") == 0
    assert scr(hd, 0, 0) == 0x0D and scr(hd, 0, 18) == 0x18    # console 0 shows, main ran on


def test_break_request_spares_the_other_tasks(h):
    src = (f'SPAWN("POKE({addr(h, "t_brk", 0)}, 128)\\nCURSOR(0, 19)\\nPRINT \\"T\\"")\n'
           'YIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    from test_str import place_str
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.call("parser_eval", max_steps=10_000_000, expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == ERR_BREAK     # in main
    assert mem(h, "ts_cur") == 0
    assert scr(h, 0, 19) == 0x14                        # the task finished
    assert scr(h, 0, 18) == 0x00
    assert mem(h, "t_brk", 0) == 0


def test_break_request_does_not_wake_another_sleeper(h):
    from test_str import place_str
    src = ('SPAWN("SLEEP(1000)\\nCURSOR(0, 19)\\nPRINT \\"T\\"")\n'
           'YIELD()\n'
           f'POKE({addr(h, "t_brk", 0)}, 128)\nYIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.call("parser_eval", max_steps=10_000_000, expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == ERR_BREAK
    assert mem(h, "ts_cur") == 0
    assert mem(h, "t_state", 1) == 1                    # still sleeping
    assert scr(h, 0, 19) == 0x00


def test_break_request_cuts_a_sleep_short(hd):
    src = ('SPAWN("SLEEP(1000)\\nCURSOR(0, 19)\\nPRINT \\"T\\"")\n'
           'YIELD()\n'
           f'POKE({addr(hd, "t_brk", 1)}, 128)\nYIELD()\n'
           'CURSOR(0, 18)\nPRINT "M"')
    run_through_panics(hd, src)
    assert mem(hd, "t_state", 1) == 0                   # the sleeper broke
    assert mem(hd, "t_wake_lo", 1) == 0 and mem(hd, "t_wake_hi", 1) == 0
    assert scr(hd, 0, 19) == 0x00
    assert scr(hd, 0, 18) == 0x0D                       # 'M': main ran on


def test_break_request_consumed_once_shell_restart_runs_on(hd):
    body = 'SH = "CURSOR(0, 19)\\nPRINT \\"R\\"\\nYIELD()"\nWHILE 1:\n  YIELD()'
    src = ('SPAWN("' + q(body) + '")\nYIELD()\n'
           f'POKE({addr(hd, "t_brk", 1)}, 128)\nYIELD()')
    run_through_panics(hd, src)
    assert scr(hd, 0, 19) == 0x12                       # the task's SH ran after the break
    assert mem(hd, "t_state", 1) == 1                   # ...and was not broken again
    assert mem(hd, "t_brk", 1) == 0


def test_kill_sends_minus_err_break_to_the_channel(hd):
    run_through_panics(hd, 'T = SPAWN("WHILE 1:\\n  YIELD()")\nYIELD()\nKILL(T)\nRECV(T)')
    assert rv_int(hd) == -ERR_BREAK
    assert mem(hd, "t_state", 1) == 0


def test_kill_wakes_a_recv_blocked_task(hd):
    run_through_panics(hd, 'T = SPAWN("RECV([])")\nYIELD()\nKILL(T)\nRECV(T)')
    assert rv_int(hd) == -ERR_BREAK


def test_kill_wakes_a_sleeper(hd):
    run_through_panics(hd, 'T = SPAWN("SLEEP(9000)")\nYIELD()\nKILL(T)\nRECV(T)')
    assert rv_int(hd) == -ERR_BREAK


def test_kill_unknown_channel_is_a_noop(h):
    assert run(h, 'KILL([])') == h.sym["NONE"]
    assert run(h, 'KILL(5)') == h.sym["NONE"]
    assert mem(h, "t_brk", 0) == 0


def test_kill_of_the_shown_owner_shows_the_next_console(hd):
    src = ('CURSOR(0, 0)\nPRINT "M"\n'
           'T = SPAWN("CONSOLE()\\nWHILE 1:\\n  YIELD()")\nYIELD()\n'
           'KILL(T)\nYIELD()')
    run_through_panics(hd, src)
    assert mem(hd, "t_state", 1) == 0 and con_buf(hd, 1) is None
    assert mem(hd, "CON_VIS") == 0 and mem(hd, "CON_ON") == 0
    assert scr(hd, 0, 0) == 0x0D


def test_kill_ends_a_task_that_bound_shell(hd):
    """RUN/STOP restarts a task's SH; KILL ends the task regardless."""
    body = 'SH = "' + q('CURSOR(0, 19)\nPRINT "R"\nYIELD()') + '"\nWHILE 1:\n  YIELD()'
    run_through_panics(hd, 'T = SPAWN("' + q(body) + '")\nYIELD()\nKILL(T)\nRECV(T)')
    assert rv_int(hd) == -ERR_BREAK
    assert mem(hd, "t_state", 1) == 0
    assert scr(hd, 0, 19) == 0x00                       # SH never restarted
    assert mem(hd, "eh_mode") == 0


def test_irq_runstop_keeps_a_pending_kill(h):
    poke(h, "CON_VIS", 1)
    poke(h, "t_brk", 0xC0, 1)                           # KILL pending
    _keys_row7(h, 0x80)                                 # RUN/STOP press
    _irq(h)
    assert mem(h, "t_brk", 1) == 0xC0


# --- EXIT ---------------------------------------------------------------------

def test_exit_delivers_its_value_to_the_channel(hd):
    run_through_panics(hd, 'T = SPAWN("EXIT(5)\\nRETURN 7")\nRECV(T)')
    assert rv_int(hd) == 5
    assert mem(hd, "t_state", 1) == 0


def test_exit_without_value_delivers_none(hd):
    run_through_panics(hd, 'T = SPAWN("EXIT()")\nRECV(T)')
    assert hd.read_word(RV) == hd.sym["NONE"]


def test_exit_from_a_shell_ends_the_task_and_its_console(hd):
    """EXIT deep inside a SH() (function, EXEC) leaves the task: no
    restart, no error report, the console goes with it."""
    shell = 'F = "' + q('EXEC("EXIT(3)")') + '"\nF()'
    body = 'CONSOLE()\nSH = "' + q(shell) + '"\nSH()'
    src = ('CURSOR(0, 0)\nPRINT "M"\n'
           'T = SPAWN("' + q(body) + '")\nYIELD()\nRECV(T)')
    run_through_panics(hd, src)
    assert rv_int(hd) == 3
    assert mem(hd, "t_state", 1) == 0 and con_buf(hd, 1) is None
    assert mem(hd, "CON_VIS") == 0 and mem(hd, "CON_ON") == 0
    assert scr(hd, 0, 0) == 0x0D
    assert mem(hd, "eh_mode") == 0


def test_exit_in_task0_reruns_the_shell_silently(hd):
    from test_str import place_str
    src = 'CURSOR(0, 5)\nF = "EXIT(1)"\nF()\nPRINT "X"'
    handle = place_str(hd, hd.scratch, list(src.encode("ascii")))
    hd.rs_push(handle)
    hd.mpu.pc = hd.sym["parser_eval"]
    stop = hd.sym["shell_run"]
    for _ in range(STEPS):
        if hd.mpu.pc == stop:
            break
        if hd.kernal_mock.step_hook():
            continue
        hd.mpu.step()
    else:
        raise TimeoutError
    assert hd.mpu.pc == stop
    assert all(0x3F not in r and 0x18 not in r for r in screen_rows(hd))   # no "?ERROR", no "X"
    assert mem(hd, "eh_mode") == 0


# --- exit --------------------------------------------------------------------

def test_shown_owner_exit_shows_the_next_console_at_once(h):
    src = ('CURSOR(0, 1)\nPRINT "M"\n'
           'SPAWN("CONSOLE()\\nCURSOR(0, 2)\\nPRINT \\"T\\"")\nYIELD()')
    h.mpu.memory[COLOR_BASE + 50] = 0
    run(h, src)
    assert mem(h, "t_state", 1) == 0
    assert mem(h, "CON_VIS") == 0 and mem(h, "CON_ON") == 0
    assert scr(h, 0, 1) == 0x0D and scr(h, 0, 2) != 0x14
    assert h.mpu.memory[COLOR_BASE + 50] == COLOR_FG


def test_exited_owners_buffer_is_freed(h):
    run(h, OWN1)
    hnd = mem(h, "t_scr_lo", 1) | (mem(h, "t_scr_hi", 1) << 8)
    run(h, 'YIELD()')                                   # task 1 ends
    assert con_buf(h, 1) is None
    h.call("gc_collect")
    assert hnd in free_list(h)


def test_hidden_owner_exit_leaves_the_screen_alone(h):
    run(h, 'CURSOR(0, 0)\nPRINT "M"\n' + OWN1)
    poke(h, "CON_VIS", 0)
    run(h, 'YIELD()')                                   # console 0 shows
    assert mem(h, "CON_ON") == 0
    run(h, 'YIELD()')                                   # task 1 ends hidden
    assert mem(h, "t_state", 1) == 0 and con_buf(h, 1) is None
    assert mem(h, "CON_ON") == 0 and scr(h, 0, 0) == 0x0D


def test_panic_in_an_owner_task_frees_its_console(hd):
    run_through_panics(hd, 'SPAWN("CONSOLE()\\nFOO")\nYIELD()')
    assert mem(hd, "t_state", 1) == 0 and con_buf(hd, 1) is None
    assert mem(hd, "CON_VIS") == 0 and mem(hd, "CON_ON") == 0


def test_kill_ends_a_task_waiting_for_a_key_on_a_hidden_console(hd):
    """A task parked in kbd_getchar (INPUT/GETC) while not CON_VIS never
    reaches a statement boundary: the wait loop itself must poll t_brk."""
    run_through_panics(hd, 'T = SPAWN("GETC()")\nYIELD()\nKILL(T)\nRECV(T)')
    assert rv_int(hd) == -ERR_BREAK
    assert mem(hd, "t_state", 1) == 0


def test_crashed_task_without_a_shell_does_not_open_one(hd):
    """Only task 0 falls back to SYS's shell: a spawned task restarts a shell
    bound in its OWN scope or dies (-code on its channel), it never opens a
    shell on its parent's console."""
    run_through_panics(hd, 'T = SPAWN("FOO")\nYIELD()\nRECV(T)')
    assert rv_int(hd) == -0x0B                          # -ERR_NAME (name not found)
    assert mem(hd, "t_state", 1) == 0 and con_buf(hd, 1) is None
    assert mem(hd, "CON_VIS") == 0


def test_panic_with_a_shell_keeps_the_console(hd):
    body = 'CONSOLE()\nSH = "CURSOR(0, 5)\\nPRINT \\"R\\"\\nYIELD()"\nFOO'
    run_through_panics(hd, 'SPAWN("' + q(body) + '")\nYIELD()')
    assert mem(hd, "t_state", 1) == 1 and con_buf(hd, 1) is not None
    assert mem(hd, "CON_VIS") == 1 and mem(hd, "CON_ON") == 1
    assert scr(hd, 0, 5) == 0x12                        # the shell runs on console 1


# --- GC ----------------------------------------------------------------------

def test_console_buffer_is_a_gc_root(h):
    run(h, OWN1)
    hnd = mem(h, "t_scr_lo", 1) | (mem(h, "t_scr_hi", 1) << 8)
    h.call("gc_collect")
    assert hnd not in free_list(h)


def test_hidden_output_survives_compaction(h):
    run(h, 'J = "x" * 600\nSPAWN("CONSOLE()\\nYIELD()\\nCURSOR(0, 3)\\nPRINT \\"H\\"\\nWHILE 1:\\n  YIELD()")\nYIELD()')
    poke(h, "CON_VIS", 0)
    run(h, 'YIELD()')                                   # task 1 prints hidden
    assert con_rows(h, 1)[3][0] == 0x08
    run(h, 'MEM()\nK = "z" * 700')                      # compaction + overwrite
    assert con_rows(h, 1)[3][0] == 0x08
    poke(h, "CON_VIS", 1)
    run(h, 'YIELD()')
    assert scr(h, 0, 3) == 0x08


# --- EDIT on a console -------------------------------------------------------

def test_edit_in_a_task_takes_a_console(hde):
    h = hde
    Keys(h, [0x41, F1])
    src = ('IMPORT "EDIT"\nSPAWN("S = EDIT()\\nCURSOR(0, 20)\\nPRINT S\\nYIELD()")\nYIELD()')
    run(h, src)
    assert mem(h, "t_out", 1) == 1 and mem(h, "CON_ON") == 1
    assert scr(h, 0, 20) == 0x01                        # 'A' typed, saved, printed


def test_edit_screen_comes_back_from_its_buffer(hde):
    h = hde
    # Task 1 edits HELLO (its console shows); the first poll finds no key
    # and yields; main switches to console 0 (A: what the screen shows
    # then), switches back and yields: the key poll now sees HELLO again.
    seen = {}
    Keys(h, [0, lambda: seen.update(back=(scr(h, 0, 0), scr(h, 1, 0))), F1])
    src = ('IMPORT "EDIT"\nL = []\n'
           'SPAWN("S = EDIT(\\"HELLO\\")\\nL.APPEND(S)", <"L": L>)\nYIELD()\n'
           f'POKE({CON_VIS_ZP}, 0)\nYIELD()\n'
           f'A = PEEK(1024)\nPOKE({CON_VIS_ZP}, 1)\nYIELD()\nL.APPEND(A)\nL[1]')
    run(h, src)
    assert rv_int(h) != 0x08                            # console 0 showed meanwhile
    assert seen["back"] == (0x08, 0x05)                 # "HE" on screen when the key came
    assert mem(h, "CON_ON") == 0                       # task 1 ended: console 0 again


def test_other_tasks_run_during_edit(hde):
    h = hde
    Keys(h, [0, 0, F1])
    run(h, 'IMPORT "EDIT"\nL = [0]\nT = SPAWN("L[0] = 1", <"L": L>)\nS = EDIT()\nL[0]')
    assert rv_int(h) == 1


def test_edit_exit_clears_the_screen_and_keeps_the_console(hde):
    h = hde
    Keys(h, [F1])
    run(h, 'IMPORT "EDIT"\nSPAWN("S = EDIT(\\"HI\\")\\nYIELD()")\nYIELD()')
    assert blank(screen_rows(h))
    assert mem(h, "t_out", 1) == 1 and mem(h, "CON_VIS") == 1


def test_gc_during_an_edit_key_wait(hde):
    h = hde
    Keys(h, [0, 0x41, F1])
    src = ('IMPORT "EDIT"\nL = []\nJ = "x" * 600\n'
           'SPAWN("L.APPEND(EDIT(\\"HELLO\\"))", <"L": L>)\nYIELD()\n'
           'J = 0\nMEM()\nK = "z" * 700\nYIELD()\nL[0]')
    run(h, src)
    obj = h.read_word(h.read_word(RV))
    assert bytes(h.mpu.memory[obj + 2:obj + 2 + h.read_word(obj)]) == b"HELLOA"


# --- examples ----------------------------------------------------------------

ROOT = pathlib.Path(__file__).resolve().parent.parent


@pytest.fixture
def hx(hd):
    for name in ("sh", "shwin", "wtest"):
        out = ROOT / "build" / f"{name}_test.bin"
        r = subprocess.run(
            [sys.executable, str(ROOT / "tools" / "pack_str_record.py"),
             str(ROOT / "examples" / f"{name}.admiral"), str(out)],
            cwd=ROOT, capture_output=True, text=True)
        assert r.returncode == 0, r.stdout + r.stderr
        hd.kernal_mock.files[name.upper().encode()] = out.read_bytes()
    return hd


def test_shwin_runs_a_shell_on_its_own_console(hx):
    h = hx
    Keys(h, [0, 0, 0, 0])
    run(h, 'CURSOR(0, 0)\nPRINT "M"\nT = SPAWN(LOAD("SHWIN"))\nYIELD()')
    assert mem(h, "t_out", 1) == 1 and mem(h, "CON_ON") == 1
    assert scr(h, 0, 0) == 0x1D and scr(h, 1, 0) == 0x20    # "] " prompt on console 1
    assert con_rows(h, 0)[0][0] == 0x0D                # main's screen in its buffer


def test_shwin_exit_ends_the_shell_and_its_console(hx):
    h = hx
    Keys(h, list(b"EXIT()\r"))
    run_through_panics(h, 'CURSOR(0, 0)\nPRINT "M"\nT = SPAWN(LOAD("SHWIN"))\nRECV(T)',
                       max_steps=STEPS)
    assert h.read_word(RV) == h.sym["NONE"]
    assert mem(h, "t_state", 1) == 0 and con_buf(h, 1) is None
    assert mem(h, "CON_VIS") == 0 and mem(h, "CON_ON") == 0
    assert scr(h, 0, 0) == 0x0D


def run_preempted(h, src, every=5_000, max_steps=60_000_000):
    """run_through_panics with a stand-in for the time-slice IRQ: every
    `every` steps TASK_SWITCH_PENDING is set, so a busy loop (WTEST) gets
    preempted at its next statement boundary as it would on the C64."""
    from test_str import place_str
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    sentinel = 0xFFFE
    h.mpu.memory[0x0100 + h.mpu.sp] = (sentinel >> 8) & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = sentinel & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["parser_eval"]
    pend = h.sym["TASK_SWITCH_PENDING"]
    for i in range(max_steps):
        if h.mpu.pc == sentinel + 1:
            return
        if i % every == 0:
            h.mpu.memory[pend] = 1
        if h.kernal_mock is not None and h.kernal_mock.step_hook():
            continue
        h.mpu.step()
    raise TimeoutError(f"pc=${h.mpu.pc:04X}")


def test_wtest_counts_on_its_own_console_and_kill_ends_it(hx):
    h = hx
    src = ('T = SPAWN(LOAD("WTEST"))\nYIELD()\n'
           f'POKE({CON_VIS_ZP}, 0)\nYIELD()\n'
           'A = 0\nWHILE A < 40:\n  A += 1\n'
           'KILL(T)\nRECV(T)')
    run_preempted(h, src)
    assert rv_int(h) == -ERR_BREAK
    assert mem(h, "t_state", 1) == 0 and con_buf(h, 1) is None
    assert mem(h, "CON_ON") == 0


# --- TASKS() -----------------------------------------------------------------

def _tasks_list(h):
    from test_list import read_list
    return read_list(h, h.read_word(RV))


def test_tasks_lists_none_per_free_slot_and_for_task_0(hd):
    run(hd, 'TASKS()')
    assert _tasks_list(hd) == [hd.sym["NONE"]] * 4


def test_tasks_lists_the_result_channel_of_a_spawned_task(hd):
    run(hd, 'T = SPAWN("RECV([])")\nYIELD()\nTASKS()')
    chan = mem(hd, "t_res_lo", 1) | (mem(hd, "t_res_hi", 1) << 8)
    none = hd.sym["NONE"]
    assert _tasks_list(hd) == [none, chan, none, none]


def test_tasks_drops_a_task_that_ended(hd):
    # t_res goes stale on exit (task_exit clears t_state only): the slot reads NONE.
    run(hd, 'T = SPAWN("1")\nYIELD()\nTASKS()')
    assert mem(hd, "t_state", 1) == 0
    assert _tasks_list(hd) == [hd.sym["NONE"]] * 4


def test_kill_via_tasks_entry(hd):
    run_through_panics(hd, 'T = SPAWN("RECV([])")\nYIELD()\nKILL(TASKS()[1])\nRECV(T)')
    assert rv_int(hd) == -ERR_BREAK
