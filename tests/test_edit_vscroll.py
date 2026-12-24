"""The cursor going up through a real text, one key at a time: the HELP
text loaded with the cursor at its end, then 30 x cursor-up through the key
handler and the refresh, the screen compared with the text after each.

Regression: in the first editor, edit_prevline mis-detected gap_end when
only the low byte matched, and the cursor warped back to the last line on
the 13th UP — without the screen scrolling.
"""
from pathlib import Path

import pytest
from conftest import inject_edit_image
from test_edit import ROWS, check, draw_all, key, row_of, setup, text_of, zp

HELP = (Path(__file__).parent.parent / "examples" / "help.admiral").read_bytes().replace(b"\n", b"\r")


@pytest.fixture
def h(h, edit_plugin_image):
    return inject_edit_image(h, edit_plugin_image)


def test_up_arrow_does_not_warp(h):
    n_lines = HELP.count(b"\r")
    assert n_lines > 40
    setup(h, HELP, len(HELP), top=n_lines - (ROWS - 1))   # the cursor on the last row
    draw_all(h)
    trace = [(row_of(h), zp(h, "view_start"))]
    for _ in range(30):
        key(h, "key_up")
        trace.append((row_of(h), zp(h, "view_start")))

    # The cursor never goes DOWN, and the view goes up once it is on row 0.
    for i in range(1, len(trace)):
        (prev_y, prev_vs), (y, vs) = trace[i - 1], trace[i]
        assert y == prev_y - 1 and vs == prev_vs or (prev_y == 0 and y == 0 and vs < prev_vs), \
            f"step {i}: row {prev_y} -> {y}, view ${prev_vs:04X} -> ${vs:04X}. Trace: {trace}"
    assert trace[-1][1] < trace[0][1], "the view never moved"
    assert text_of(h) == HELP
    assert check(h)[1] <= len(HELP)


def test_down_again_comes_back_to_the_end(h):
    n_lines = HELP.count(b"\r")
    setup(h, HELP, len(HELP), top=n_lines - (ROWS - 1))
    draw_all(h)
    top = zp(h, "view_start")
    for _ in range(40):
        key(h, "key_up")
    for _ in range(45):
        key(h, "key_down")
    assert zp(h, "view_start") == top and row_of(h) == ROWS - 1
    assert text_of(h) == HELP
