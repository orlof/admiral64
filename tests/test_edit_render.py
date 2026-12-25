"""EDIT's incremental screen updates (one-line scroll, RETURN, line joins)
must leave exactly the screen a full redraw would. Drives the real EDIT()
loop with a GETIN key queue and, every time it waits for the next key,
compares the screen with a model rendered from the gap buffer.
"""
from __future__ import annotations

import pytest

from test_parser import _stub_getin_queue, place_str, KERNAL_GETIN
from conftest import RV

SCREEN = 0x0400
SB_ZP = 0x08
SCREEN_ROW, SCREEN_COL = 0x33, 0x34
ROWS, COLS = 25, 40

DOWN, UP, RIGHT, LEFT = 0x11, 0x91, 0x1D, 0x9D
RET, BS, F1, F3, F4 = 0x0D, 0x14, 0x85, 0x86, 0x8A

_PTSC = [0x80, 0x00, 0xC0, 0xE0, 0x40, 0xC0, 0x80, 0x80]


def _scr(c: int) -> int:
    return 0x5E if c == 0xFF else (c + _PTSC[c >> 5]) & 0xFF


@pytest.fixture
def he(hd, edit_plugin_record, edit_plugin_image):
    hd.kernal_mock.files[b"EDIT"] = edit_plugin_record
    hd.edit_sym = edit_plugin_image[1]
    return hd


def _state(h):
    """(text, view start, view shift, cursor) as offsets into the text. The
    pointers are in zero page; the gap is the cursor."""
    e = h.edit_sym
    w = lambda k: h.read_word(e[k])
    bs, be, gs, ge = (w(k) for k in ("edit_buf_start", "edit_buf_end",
                                     "edit_gap_start", "edit_gap_end"))
    assert bs <= gs <= ge <= be
    mem = h.mpu.memory
    text = bytes(mem[bs:gs]) + bytes(mem[ge:be])
    view, line = w("edit_view_start"), w("edit_line")
    assert bs <= view <= line <= gs, "view / line start not left of the cursor"
    assert line == bs or mem[line - 1] == 0x0D, "edit_line not at a line start"
    assert 0x0D not in mem[line:gs], "edit_line is not the cursor's line"
    shift = h.read_word(h.read_word(SB_ZP) + e["lv_shift"])
    return text, view - bs, shift, gs - bs


def _model(text, view, shift):
    lines = text[view:].split(b"\r")
    rows = []
    for r in range(ROWS):
        ln = lines[r] if r < len(lines) else b""
        seg = ln[shift:shift + COLS]
        rows.append(bytes(_scr(c) for c in seg) + b"\x20" * (COLS - len(seg)))
    return rows


def _check(h, n):
    text, view, shift, pos = _state(h)
    assert view == 0 or text[view - 1] == 0x0D, f"key {n}: view_start not at a line start"
    want = _model(text, view, shift)
    scr = bytearray(h.mpu.memory[SCREEN:SCREEN + ROWS * COLS])
    cr, cc = h.mpu.memory[SCREEN_ROW], h.mpu.memory[SCREEN_COL]
    scr[cr * COLS + cc] &= 0x7F                      # the cursor's reverse bit
    for r in range(ROWS):
        got = bytes(scr[r * COLS:(r + 1) * COLS])
        assert got == want[r], f"key {n}: row {r} differs\n got {got!r}\nwant {want[r]!r}"
    # cursor: row/col of pos relative to the view
    before = text[view:pos]
    assert cr == before.count(b"\r") and cc == len(before) - (before.rfind(b"\r") + 1) - shift, \
        f"key {n}: cursor ({cr},{cc})"


def _run_edit(h, seed: bytes, keys: bytes, max_steps=300_000_000):
    """EDIT(seed) with the cursor taken to the top first (it starts at the
    end of the seed), then `keys`, then F1. Returns the saved text."""
    keys = bytes([UP] * seed.count(b"\r")) + keys
    _stub_getin_queue(h, keys + bytes([F1]))
    lit = "".join("\\r" if c == 0x0D else chr(c) for c in seed)
    src = f'E = LOAD("EDIT")\nE("{lit}")'
    h.rs_push(place_str(h, h.scratch, list(src.encode("ascii"))))
    h.mpu.pc = h.sym["parser_eval"]
    sentinel = 0xFFFE
    for v in (sentinel >> 8, sentinel & 0xFF):
        h.mpu.memory[0x100 + h.mpu.sp] = v
        h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    panic = h.sym["error_handler"]
    n = 0
    for _ in range(max_steps):
        pc = h.mpu.pc
        if pc == sentinel + 1:
            break
        assert pc != panic, "panic"
        if pc == KERNAL_GETIN and n < len(keys) + 1:
            _check(h, n)
            n += 1
        if h.kernal_mock is not None and h.kernal_mock.step_hook():
            continue
        h.mpu.step()
    else:
        raise TimeoutError
    assert n == len(keys) + 1
    rv = h.read_word(RV)
    obj = h.read_word(rv)
    return bytes(h.mpu.memory[obj + 2:obj + 2 + h.read_word(obj)])


def _text(n_lines=40, long_every=7):
    out = []
    for i in range(n_lines):
        s = f"LINE {i:02d} " + ("ABCDEFGHIJ" * (i % 3))
        if i % long_every == 3:
            s += "X" * 30                            # longer than the screen
        out.append(s.encode())
    return b"\r".join(out) + b"\r"                # empty last line: column 0


def test_scroll_down_and_up(he):
    keys = bytes([DOWN] * 30 + [UP] * 30)
    _run_edit(he, _text(), keys)


def test_return_mid_screen_bottom_and_top(he):
    keys = bytes([DOWN] * 5 + [RIGHT] * 3 + [RET] + [DOWN] * 20 + [RET, RET]
                 + [UP] * 26 + [RET] + [RIGHT] + [RET])
    _run_edit(he, _text(), keys)


def test_backspace_joins_lines(he):
    keys = bytes([DOWN] * 4 + [BS] + [DOWN] * 21 + [BS, BS] + [UP] * 22 + [BS]
                 + [DOWN] * 30 + [BS] * 3)
    _run_edit(he, _text(), keys)


def test_kill_newline_and_yank(he):
    keys = bytes([DOWN] * 3 + [F3, F3, F3] + [DOWN] * 5 + [F4] + [DOWN] * 20
                 + [F4, F3, F3, F4, F4] + [UP] * 30 + [F4])
    _run_edit(he, _text(), keys)


def test_edit_after_gap_moves_right_past_view(he):
    """Type near the top (gap there), scroll the view well past the gap,
    then edit: the gap moves right across view_start."""
    keys = bytes([DOWN] * 2 + [0x41] + [DOWN] * 35 + [0x42, RET, 0x43]
                 + [UP] * 3 + [BS] + [DOWN] * 2 + [RET])
    _run_edit(he, _text(60), keys)


def test_mixed_columns(he):
    """The same edits away from column 0 (BS deletes a char there)."""
    keys = bytes([DOWN] * 3 + [RIGHT] * 9 + [DOWN] * 21 + [RET, BS, BS, LEFT, BS]
                 + [DOWN] * 3 + [RIGHT] * 5 + [F3, F3, F4, UP, F4])
    _run_edit(he, _text(), keys)


def test_short_buffer_and_tail_rows(he):
    keys = bytes([DOWN, RET, RET, UP, BS, BS, DOWN, DOWN, F3, F3, F4, F4])
    _run_edit(he, b"A\rB\rC", keys)


def test_return_indent_after_gap_moved_right(he):
    """RETURN copies the indent of its line even when the gap move slides
    that line's bytes (gap left behind near the top)."""
    seed = b"A\r    B\r" + b"\r".join(b"    L%02d" % i for i in range(30)) + b"\r"
    keys = bytes([0x58] + [DOWN] * 27 + [RIGHT] * 6 + [RET, 0x5A])
    out = _run_edit(he, seed, keys)
    lines = seed.split(b"\r")
    lines[0] = b"X" + lines[0]
    lines[27:28] = [lines[27], b"    Z"]
    assert out == b"\r".join(lines)
