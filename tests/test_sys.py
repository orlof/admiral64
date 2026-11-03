"""SYS + IMPORT: the system dict is the implicit last scope of every name
lookup (scope_get), and `IMPORT "NAME"` loads a library into it once.

Uses the `hw` disk (WM on the mock 1541) but NOT test_wm.run, which binds a
task-local WM first: here WM must come from SYS.
"""
from __future__ import annotations

import pytest

from conftest import ERROR_CODE_ZP
from test_str import place_str
from test_parser import _eval

ERR_NAME = 0x04            # ERR_LEX doubles as "name not found"
STEPS = 40_000_000


def ev(h, src):
    return _eval(h, src, max_steps=STEPS)


def panics(h, src):
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    with pytest.raises(Exception):
        h.call("parser_eval", max_steps=STEPS)
    return h.mpu.memory[ERROR_CODE_ZP]


def test_import_makes_name_visible(hw):
    assert ev(hw, 'IMPORT "WM"\nTYPE(WM) == TYPE(<>)') == 1


def test_import_loads_once(hw):
    # A second IMPORT is a no-op: the same object, not a fresh load.
    assert ev(hw, 'IMPORT "WM"\nA = WM\nIMPORT "WM"\nID(A) == ID(WM)') == 1


def test_import_survives_into_next_program(hw):
    # SYS outlives a parser_eval's root scope (it lives in a kernel slot).
    ev(hw, 'IMPORT "WM"')
    assert ev(hw, 'TYPE(WM) == TYPE(<>)') == 1


def test_sys_names_itself(hw):
    assert ev(hw, 'IMPORT "WM"\nID(SYS["WM"]) == ID(WM)') == 1


def test_sys_visible_in_function(hw):
    assert ev(hw, 'IMPORT "WM"\nF = "RETURN ID(WM)"\nF() == ID(WM)') == 1


def test_sys_visible_in_spawned_task(hw):
    assert ev(hw, 'IMPORT "WM"\nT = SPAWN("RETURN ID(WM)")\nRECV(T) == ID(WM)') == 1


def test_local_binding_shadows_sys(hw):
    assert ev(hw, 'IMPORT "WM"\nWM = 5\nWM + TYPE(SYS["WM"]) - TYPE(<>)') == 5


def test_unknown_name_still_panics(hw):
    assert panics(hw, 'IMPORT "WM"\nNOPE') == ERR_NAME


def test_del_from_sys_unbinds(hw):
    assert panics(hw, 'IMPORT "WM"\nDEL SYS["WM"]\nWM') == ERR_NAME


def test_link_stored_in_sys_cannot_loop(hw):
    # SYS is searched once per lookup (a flag, not an address check), so a
    # "^" put into SYS extends the chain but cannot cycle back into it.
    assert ev(hw, 'IMPORT "WM"\nSYS["^"] = <"Q": 7>\nQ') == 7
    assert panics(hw, 'NOPE') == ERR_NAME


def test_no_sys_before_first_use(h):
    # A bare boot allocates nothing: SYS appears with the first IMPORT / WM.
    assert panics(h, 'SYS') == ERR_NAME


def test_root_window_visible_in_other_task(hw):
    src = ('IMPORT "WM"\nP = WM.WINDOW(X=5, Y=3, W=10, H=5)\n'
           'T = SPAWN("RETURN ID(ROOT)")\nRECV(T) == ID(ROOT)')
    assert ev(hw, src) == 1
