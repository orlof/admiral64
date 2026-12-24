"""SYS + IMPORT: the system dict is the implicit last scope of every name
lookup (scope_find), and `IMPORT "NAME"` loads a library into it once.

Uses the `hde` disk (EDIT on the mock 1541): EDIT must come from SYS.
"""
from __future__ import annotations

import pytest

from conftest import ERROR_CODE_ZP
from test_str import place_str
from test_parser import _eval

ERR_NAME = 0x0B            # name not found (defs.asm)
STEPS = 40_000_000


def ev(h, src):
    return _eval(h, src, max_steps=STEPS)


def panics(h, src):
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    with pytest.raises(Exception):
        h.call("parser_eval", max_steps=STEPS)
    return h.mpu.memory[ERROR_CODE_ZP]


def test_import_makes_name_visible(hde):
    assert ev(hde, 'IMPORT "EDIT"\nTYPE(EDIT) == TYPE(CODE(""))') == 1


def test_import_loads_once(hde):
    # A second IMPORT is a no-op: the same object, not a fresh load.
    assert ev(hde, 'IMPORT "EDIT"\nA = EDIT\nIMPORT "EDIT"\nID(A) == ID(EDIT)') == 1


def test_import_survives_into_next_program(hde):
    # SYS outlives a parser_eval's root scope (it lives in a kernel slot).
    ev(hde, 'IMPORT "EDIT"')
    assert ev(hde, 'TYPE(EDIT) == TYPE(CODE(""))') == 1


def test_sys_names_itself(hde):
    assert ev(hde, 'IMPORT "EDIT"\nID(SYS["EDIT"]) == ID(EDIT)') == 1


def test_sys_visible_in_function(hde):
    assert ev(hde, 'IMPORT "EDIT"\nF = "RETURN ID(EDIT)"\nF() == ID(EDIT)') == 1


def test_sys_is_shared_by_the_two_tasks(hde):
    """What one task imports the other sees: one SYS, one copy."""
    from conftest import boot1, con_rows
    boot1(hde, 'CURSOR(0, 5)\nPRINT ID(EDIT)\n')
    mine = ev(hde, 'IMPORT "EDIT"\nSLEEP(0)\nID(EDIT)')      # task 1 runs in the SLEEP
    row = bytes(con_rows(hde, 1)[5]).rstrip(b" ").decode("ascii")
    assert row == str(mine)


def test_local_binding_shadows_sys(hde):
    assert ev(hde, 'IMPORT "EDIT"\nEDIT = 5\nEDIT + TYPE(SYS["EDIT"]) - TYPE(CODE(""))') == 5


def test_unknown_name_still_panics(hde):
    assert panics(hde, 'IMPORT "EDIT"\nNOPE') == ERR_NAME


def test_del_from_sys_unbinds(hde):
    assert panics(hde, 'IMPORT "EDIT"\nDEL SYS["EDIT"]\nEDIT') == ERR_NAME


def test_link_stored_in_sys_cannot_loop(hde):
    # SYS is searched once per lookup (a flag, not an address check), so a
    # "^" put into SYS extends the chain but cannot cycle back into it.
    assert ev(hde, 'IMPORT "EDIT"\nSYS["^"] = ["Q": 7]\nQ') == 7
    assert panics(hde, 'NOPE') == ERR_NAME


def test_no_sys_before_first_use(h):
    # A bare boot allocates nothing: SYS appears with the first IMPORT.
    assert panics(h, 'SYS') == ERR_NAME
