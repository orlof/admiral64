"""EXEC() builtin + the user-space shell SH (examples/sh.admiral).

EXEC runs source in the ROOT scope and returns the last statement's value
(NONE for statements); printing and `_` binding are the shell's job. SH is
a plain string record driven via the GETIN stub; the kernel error handler
restarts it after a panic.
"""
from __future__ import annotations

import pathlib
import subprocess
import sys

import pytest

from conftest import RV, ERROR_CODE_ZP
from test_str import place_str, read_str
from test_parser import _eval, _eval_str, _stub_getin_queue

ROOT = pathlib.Path(__file__).resolve().parent.parent
SCREEN = 0x0400


# --- EXEC --------------------------------------------------------------------

def test_exec_runs_in_root_scope(h):
    assert _eval(h, 'X = 1\nEXEC("X = X + 1")\nX') == 2


def test_exec_returns_value(h):
    assert _eval(h, 'EXEC("1 + 2")') == 3


def test_exec_statement_returns_none(h):
    from conftest import TYPE_NONE
    payload = list('EXEC("A = 5")'.encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    h.call("parser_eval", max_steps=2_000_000)
    rv = h.read_word(RV)
    assert h.type_of(rv) == TYPE_NONE     # H_TYPE


def test_exec_does_not_print(h):
    _eval(h, 'EXEC("1 + 2")\n0')
    # Nothing at top-left (fresh screen in py65): printing is the shell's job.
    assert h.mpu.memory[SCREEN] == 0


def test_exec_value_usable_inside_function(h):
    # The bug case of the old auto-bind: EXEC called from a function's local
    # scope. The value now comes back as a plain return value.
    assert _eval(h, 'F = "RETURN EXEC(\\"6 * 7\\")"\nF()') == 42


def test_shell_binds_underscore_via_globals(h):
    # What sh.admiral does with EXEC's value: GLOBALS()["_"] = R. Bound in
    # the root scope, so the next EXEC'd line (root scope) sees it.
    src = ('R = EXEC("6 * 7")\n'
           'GLOBALS()["_"] = R\n'
           'EXEC("_ + 0")')
    assert _eval(h, src) == 42


def test_last_result_dict_is_not_a_scope(h):
    # `_` (the last result) is not the scope parent link ("^" is): a dict
    # result must not make its keys readable as variables.
    ERR_NAME = 0x0B                    # name not found (defs.asm)
    payload = list('GLOBALS()["_"] = EXEC("[\\"QQ\\": 42]")\nQQ'.encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    with pytest.raises(Exception):
        h.call("parser_eval", max_steps=2_000_000)
    assert h.mpu.memory[ERROR_CODE_ZP] == ERR_NAME


def test_underscore_in_function_is_last_result(h):
    # Inside a function `_` reaches the root scope's last result through the
    # parent link, instead of being the link itself (the globals dict).
    assert _eval(h, 'GLOBALS()["_"] = EXEC("7")\nF = "RETURN _"\nF()') == 7


def test_exec_outer_parse_resumes(h):
    # The outer program continues correctly after EXEC (lexer save/restore).
    assert _eval(h, 'X = 5\nEXEC("Y = 1")\nX + Y') == 6


def test_exec_from_function_writes_root_scope(h):
    # Python-exec-style: EXEC targets the ROOT scope even from inside a
    # function call's local scope.
    src = ('F = "EXEC(\\"Z = 7\\")\\NRETURN 1"\n'
           'F()\n'
           'Z')
    assert _eval(h, src) == 7


def test_exec_type_panics(h):
    from conftest import ERR_TYPE
    payload = list('EXEC(123)'.encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    with pytest.raises(Exception):
        h.call("parser_eval", max_steps=2_000_000)
    assert h.mpu.memory[ERROR_CODE_ZP] == ERR_TYPE


def test_exec_nested(h):
    assert _eval(h, 'EXEC("EXEC(\\"N = 3\\")\\NN = N + 1")\nN') == 4


# --- INPUT(prompt, hist) -----------------------------------------------------

PET_UP = 0x91


def test_input_recalls_from_history_list(h):
    # UP recalls the list's last element; the shell appends lines itself.
    _stub_getin_queue(h, bytes([PET_UP, 0x0D]))
    assert _eval_str(h, 'H = ["AB", "CD"]\nINPUT("", H)') == b"CD"


def test_input_up_twice_reaches_older_entry(h):
    _stub_getin_queue(h, bytes([PET_UP, PET_UP, 0x0D]))
    assert _eval_str(h, 'H = ["AB", "CD"]\nINPUT("", H)') == b"AB"


def test_input_history_list_grows_by_shell_append(h):
    # What sh.admiral does: append each line, next INPUT recalls it.
    _stub_getin_queue(h, b"XY\r" + bytes([PET_UP, 0x0D]))
    src = ('H = []\n'
           'H.APPEND(INPUT("", H))\n'
           'INPUT("", H)')
    assert _eval_str(h, src) == b"XY"


def test_input_non_list_history_panics(h):
    from conftest import ERR_TYPE
    _stub_getin_queue(h, b"\r")
    payload = list('INPUT("", 5)'.encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    with pytest.raises(Exception):
        h.call("parser_eval", max_steps=2_000_000)
    assert h.mpu.memory[ERROR_CODE_ZP] == ERR_TYPE


# --- SH (driven at the repl level with the GETIN stub) -----------------------

@pytest.fixture(scope="session")
def shell_record() -> bytes:
    out = ROOT / "build" / "sh_test.bin"
    r = subprocess.run(
        [sys.executable, str(ROOT / "tools" / "pack_str_record.py"),
         str(ROOT / "examples" / "sh.admiral"), str(out)],
        cwd=ROOT, capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    return out.read_bytes()


def _run_shell(h, shell_record, keys: bytes, steps=40_000_000):
    """Put the record on the mock disk as "sh" and boot into it (shell_main:
    root scope, recovery snapshot, IMPORT "SH", run), feeding `keys` through
    the GETIN stub for `steps` steps.

    The shell loops forever (WHILE 1 + INPUT), so this never 'returns' —
    the caller inspects screen / scope afterwards.
    """
    h.kernal_mock.files[b"SH"] = shell_record
    _run_boot(h, keys, steps=steps)


def _screen_text(h, row):
    return bytes(h.mpu.memory[SCREEN + row * 40:SCREEN + row * 40 + 20])


def test_shell_executes_lines(hd, shell_record):
    _run_shell(hd, shell_record, b"PRINT 5\r\x00")
    # Prompt "] " echoed, then 5 printed on the next row.
    flat = bytes(h for r in range(6) for h in _screen_text(hd, r))
    assert 0x35 in flat                       # '5' rendered somewhere early


def test_shell_variables_persist_across_lines(hd, shell_record):
    # (the queue wraps: a longer run fills the heap with HIST)
    _run_shell(hd, shell_record, b"V = 8\rPRINT V\r\x00", steps=10_000_000)
    flat = bytes(h for r in range(8) for h in _screen_text(hd, r))
    assert 0x38 in flat                       # '8'


def test_shell_restarts_after_panic(hd, shell_record):
    # Line 1 panics (unknown name); the error handler restarts SH, and
    # line 2 must still execute — with V surviving in the root scope? V is
    # set after the crash here; the point is the second line runs at all.
    _run_shell(hd, shell_record, b"FOO\rPRINT 7\r\x00", steps=60_000_000)
    flat = bytes(h for r in range(12) for h in _screen_text(hd, r))
    assert 0x3F in flat                       # '?' of ?ERR
    assert 0x37 in flat                       # '7' printed post-restart


def test_shell_history_survives_a_panic_restart(hd, shell_record):
    # HIST is a global: the restarted shell appends to the same list, so the
    # third line sees all three. (The GETIN stub wraps its queue, so the
    # count keeps growing; a shell that rebuilt HIST on restart would see 1.)
    # The queue wraps for ever and HIST grows with it, so the run stops as
    # soon as the 9 is on the screen: left running, the history fills the
    # heap (after ~340 rounds) and every line ends in ERR_OOM.
    hd.kernal_mock.files[b"SH"] = shell_record
    _stub_getin_queue(hd, b"V = 8\rFOO\rIF LEN(HIST) > 2: PRINT 9\r")
    hd.mpu.pc = hd.sym["shell_main"]
    flat = b""
    for _ in range(60):
        for _ in range(1_000_000):
            if hd.kernal_mock.step_hook():
                continue
            hd.mpu.step()
        flat = bytes(h for r in range(25) for h in _screen_text(hd, r))
        if 0x39 in flat:
            break
    assert 0x3F in flat                       # '?' of ?ERR
    assert 0x39 in flat                       # '9'


# --- boot: shell_main imports SH from disk and runs it -----------------------

def _run_boot(h, keys: bytes, steps=40_000_000, stop_at=None) -> bool:
    """Enter shell_main (where boot jumps) with the GETIN stub fed `keys`.
    Runs until the symbol `stop_at` is reached (returns True) or `steps`
    run out (False)."""
    _stub_getin_queue(h, keys)
    h.mpu.pc = h.sym["shell_main"]
    stop = h.sym[stop_at] if stop_at else None
    for _ in range(steps):
        if h.kernal_mock.step_hook():
            continue
        if stop is not None and h.mpu.pc == stop:
            return True
        h.mpu.step()
    return False


def test_boot_imports_sh_from_disk_and_runs_it(hd, shell_record):
    hd.kernal_mock.files[b"SH"] = shell_record
    _run_boot(hd, b"PRINT 5\r\x00")
    flat = bytes(h for r in range(6) for h in _screen_text(hd, r))
    assert b"\x1d\x20" in flat                # "] " prompt (screen codes)
    assert 0x35 in flat                       # '5': the line ran


def _requeue(h, keys: bytes):
    """New keys for a GETIN stub that is already installed (the stub cannot
    be installed twice: it re-carves the task area)."""
    from conftest import GETIN_QUEUE_OFF
    queue = h.scratch + GETIN_QUEUE_OFF
    m = h.mpu.memory
    assert m[0xFFE4 + 8] == 0xE0                # the stub's cpx #queue_len
    for i, b in enumerate(keys):
        m[queue + i] = b
    m[0xFFE4 + 9] = len(keys)
    m[queue - 1] = 0                            # cursor


def _one_key(h, key: int):
    """Exactly one key press: `key` for the next GETIN, nothing after it
    (the stub's queue wraps, so a key left in it comes round again)."""
    _requeue(h, bytes([key]))
    for _ in range(2_000_000):
        if h.mpu.pc == 0xFFE4:
            break
        if not h.kernal_mock.step_hook():
            h.mpu.step()
    else:
        raise TimeoutError("nobody asked for a key")
    while h.mpu.pc >= 0xFFE4:                   # through the stub's rts
        h.mpu.step()
    _requeue(h, b"\x00")


def _go(h, steps, until=None):
    """Step on from wherever the machine is; never through `boot`. Stops
    early (True) once the screen holds the screen-code bytes `until`."""
    boot = h.sym["boot"]
    for i in range(steps):
        if h.kernal_mock.step_hook():
            continue
        assert h.mpu.pc != boot, "rebooted"
        if until is not None and i % 20_000 == 0 and until in _all_text(h):
            return True
        h.mpu.step()
    return False


def _all_text(h):
    return bytes(h.mpu.memory[SCREEN:SCREEN + 1000])


SH_MARK = b"\x3f\x13\x08"                       # "?SH" in screen codes


def test_boot_without_sh_asks_for_a_key_and_tries_the_disk_again(hd, shell_record):
    # No "sh" on the disk: IMPORT panics (?ERR), shell_run prints ?SH and
    # waits for a key. The key makes it load SH again — the user may have
    # swapped disks — and run it. Nothing reboots: the other shell's session
    # must survive this one's trouble.
    _stub_getin_queue(hd, b"\x00")
    hd.mpu.pc = hd.sym["shell_main"]
    _go(hd, 3_000_000)
    assert SH_MARK in _all_text(hd)
    assert b"\x1d\x20" not in _all_text(hd)     # no prompt yet
    hd.kernal_mock.files[b"SH"] = shell_record   # the right disk goes in
    _requeue(hd, b"\rPRINT 5\r\x00")            # any key, then a command
    _go(hd, 40_000_000)
    flat = _all_text(hd)
    assert b"\x1d\x20" in flat                 # "] ": the shell runs
    assert 0x35 in flat                         # '5'


def test_without_sh_a_key_on_the_wrong_disk_asks_again(hd):
    # Still no "sh" after the key: the load panics, and the panic comes back
    # to "?SH" and the key wait — not to a reboot, not to a tight loop.
    _stub_getin_queue(hd, b"\x00")
    hd.mpu.pc = hd.sym["shell_main"]
    _go(hd, 3_000_000)
    assert _all_text(hd).count(SH_MARK) == 1
    _one_key(hd, 0x0D)
    _go(hd, 6_000_000)
    assert _all_text(hd).count(SH_MARK) == 2     # asked again, once


def test_a_broken_shell_of_the_tasks_own_is_dropped_for_the_system_one(hd, shell_record):
    # SH bound in the task's root scope to something that panics before it
    # reads a key: after the next panic the restart runs that — once — then
    # "?SH". The key unbinds it and the disk's shell is loaded and run.
    hd.kernal_mock.files[b"SH"] = shell_record
    _stub_getin_queue(hd, b'GLOBALS()["SH"]="FOO"\rBAR\r' + b"\x00" * 40)
    hd.mpu.pc = hd.sym["shell_main"]
    assert _go(hd, 60_000_000, until=SH_MARK)
    _requeue(hd, b"\rPRINT 3+4\rBAR\rPRINT 4+5\r" + b"\x00" * 40)
    assert _go(hd, 40_000_000, until=b"\x37")   # '7': a shell is running again
    # ...and the broken one is gone for good: the next panic restarts the
    # system shell, which gets to the 9 without another "?SH".
    assert _go(hd, 40_000_000, until=b"\x39")
    assert _all_text(hd).count(SH_MARK) == 1


def test_boot_starts_a_shell_on_each_console(hd, shell_record):
    from conftest import con_rows, mem
    _run_shell(hd, shell_record, b"PRINT 5\r\x00")
    assert mem(hd, "ts_two") == 1
    assert bytes(con_rows(hd, 1)[0][:2]) == b"\x1d\x20"      # "] " on the hidden console
    assert all(b == 0x20 for r in con_rows(hd, 1)[1:] for b in r)
    assert mem(hd, "t_kwait", 1) == 1           # ...waiting there, not runnable


def test_the_second_shell_takes_the_keys_when_its_console_is_shown(hd, shell_record):
    from conftest import con_rows, mem, poke
    poke(hd, "CON_VIS", 1)                      # as after F7
    _run_shell(hd, shell_record, b"V = 7\rPRINT V\r\x00", steps=10_000_000)
    assert mem(hd, "CON_ON") == 1
    flat = bytes(h for r in range(8) for h in _screen_text(hd, r))
    assert 0x37 in flat                         # '7', printed by task 1 on the screen
    rows0 = con_rows(hd, 0)
    assert not any(0x37 in r for r in rows0)    # console 0 saw none of it
    assert any(bytes(r[:2]) == b"\x1d\x20" for r in rows0)   # its shell sits at a prompt
