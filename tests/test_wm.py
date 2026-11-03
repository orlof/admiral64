"""Window manager: the WM library (examples/wm.admiral over plugins/wmcore.asm)
on top of the kernel core (src/wmcore.asm) — WINDOW/USE/CLOSE/AT/REFRESH +
the kernel's write-through.

The library is loaded from the mock disk (`hw` fixture): every source starts
with `WM = LOAD("WM")` (LOADW) because the harness gives each parser_eval
call a fresh scope. Screen state is inspected straight from $0400 in py65;
MAP/buffers via the window dicts. Screen codes: 'A'=$01, 'B'=$02, space=$20,
border corners $70/$6E/$6D/$7D, horizontal $40, vertical $5D.
"""
from __future__ import annotations

import pytest

from conftest import RV, ERROR_CODE_ZP, ERR_TYPE
from test_str import place_str
from test_parser import _eval

SCREEN = 0x0400
LOADW = 'WM = LOAD("WM")\n'


def scr(h, col, row):
    return h.mpu.memory[SCREEN + row * 40 + col]


def col(h, c, r):
    return h.mpu.memory[0xD800 + r * 40 + c] & 0x0F


def run(h, src, max_steps=30_000_000):
    """Run `src` with the WM library bound first; RV of the last statement."""
    payload = list((LOADW + src).encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    h.call("parser_eval", max_steps=max_steps)
    return h.read_word(RV)


def run_panics(h, src, max_steps=30_000_000):
    payload = list((LOADW + src).encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    with pytest.raises(Exception):
        h.call("parser_eval", max_steps=max_steps)
    return h.mpu.memory[ERROR_CODE_ZP]


def eval_int(h, src, max_steps=30_000_000):
    return _eval(h, LOADW + src, max_steps=max_steps)


# --- creation ----------------------------------------------------------------

def test_window_returns_dict_with_fields(hw):
    assert eval_int(hw, 'P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")\nP.X + P.Y + P.W + P.H') \
        == 5 + 3 + 10 + 5


def test_window_records_its_owner_task(hw):
    # "O" = the task that opened it; the kernel closes a dying task's windows.
    assert eval_int(hw, 'P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")\nP.O') == 0


def test_window_binds_root(hw):
    assert eval_int(hw, 'P = WM.WINDOW(X=0, Y=0, W=10, H=3)\nROOT.W') == 40


def test_core_accepts_none_title_as_borderless(hw):
    # The native core takes T=NONE for borderless; the WINDOW wrapper spells
    # it by omitting T (a NONE-valued name reads as unbound in a lambda).
    run(hw, 'P = WM._C(0, 5, 3, 10, 5, NONE)\nPRINT "A"')
    assert scr(hw, 5, 3) == 0x01          # 'A' at the outer origin: no frame


def test_border_glyphs_and_title(hw):
    run(hw, 'P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="TI")')
    assert scr(hw, 5, 3) == 0x70          # top-left corner
    assert scr(hw, 14, 3) == 0x6E         # top-right corner
    assert scr(hw, 5, 7) == 0x6D          # bottom-left corner
    assert scr(hw, 14, 7) == 0x7D         # bottom-right corner
    assert scr(hw, 5, 5) == 0x5D          # left side
    assert scr(hw, 14, 5) == 0x5D         # right side
    assert scr(hw, 6, 3) == 0x14          # 'T' of the title
    assert scr(hw, 7, 3) == 0x09          # 'I'
    assert scr(hw, 8, 3) == 0x40          # horizontal run after the title


def test_titled_window_clears_interior(hw):
    # Put junk on the screen where the interior will be, then open a window.
    hw.mpu.memory[SCREEN + 4 * 40 + 6] = 0x33
    run(hw, 'P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")')
    assert scr(hw, 6, 4) == 0x20


@pytest.mark.parametrize("src", [
    'WM.WINDOW(X=35, Y=0, W=10, H=5, T="T")',     # x+w > 40
    'WM.WINDOW(X=0, Y=22, W=5, H=5, T="T")',      # y+h > 25
    'WM.WINDOW(X=0, Y=0, W=2, H=5, T="T")',       # bordered w < 3
    'WM.WINDOW(X=0, Y=0, W=0, H=5)',              # w == 0
    'WM.WINDOW(X="A", Y=0, W=5, H=5)',            # non-int coordinate
    'WM.WINDOW(X=0, Y=0, W=5, H=5, T=7)',         # non-string title
])
def test_bad_geometry_panics(hw, src):
    assert run_panics(hw, src) == ERR_TYPE


def test_core_selector_is_checked(hw):
    # The native core refuses an unknown op and too few args for an op (so a
    # stray `WM._C(...)` cannot read garbage handles). No args at all is the
    # kernel's repaint call (wm_idle_paint) = REFRESH, harmless from user code.
    assert run_panics(hw, 'WM._C(9)') == ERR_TYPE
    assert run_panics(hw, 'WM._C("X")') == ERR_TYPE
    from conftest import ERR_ARITY
    assert run_panics(hw, 'WM._C(0, 1, 2)') == ERR_ARITY
    assert run(hw, 'WM._C()') == hw.sym["NONE"]


# --- output + write-through --------------------------------------------------

def test_print_lands_in_window_interior(hw):
    run(hw, 'P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")\nPRINT "AB"')
    assert scr(hw, 6, 4) == 0x01          # 'A' at interior origin
    assert scr(hw, 7, 4) == 0x02          # 'B'


def test_use_returns_none_and_cur_tracks_target(hw):
    # USE returns NONE (a window dict's repr dumps raw BUF bytes — the REPL
    # must not auto-print it); CUR() hands back the current window.
    src = ('P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")\n'
           'A = WM.CUR()\n'
           'WM.USE(P=ROOT)\n'
           'B = WM.CUR()\n'
           'A.X + B.W')
    assert eval_int(hw, src) == 5 + 40
    from test_parser import _eval_bool
    # (ROOT was bound in the first run's scope; use CUR() here.)
    assert _eval_bool(hw, LOADW + 'WM.USE(P=WM.CUR()) == NONE') is True


def test_cur_is_none_before_start(hw):
    assert eval_int(hw, 'WM.CUR() == NONE') == 1


def test_print_to_root_under_window_stays_hidden(hw):
    src = ('P = WM.WINDOW(X=0, Y=0, W=12, H=4, T="T")\n'
           'WM.USE(P=ROOT)\n'
           'WM.AT(P=ROOT, X=1, Y=1)\n'
           'PRINT "HELLO"')
    run(hw, src)
    # Cells under the window: screen still shows the window, not HELLO.
    assert scr(hw, 1, 1) != 0x08          # 'H' hidden (window owns the cell)
    # But ROOT's buffer holds the text (verified after CLOSE below).


def test_close_reveals_underlying_window_content(hw):
    src = ('P = WM.WINDOW(X=0, Y=0, W=12, H=4, T="T")\n'
           'WM.USE(P=ROOT)\n'
           'WM.AT(P=ROOT, X=1, Y=1)\n'
           'PRINT "HELLO"\n'
           'WM.CLOSE(P=P)')
    run(hw, src)
    assert scr(hw, 1, 1) == 0x08          # 'H'
    assert scr(hw, 5, 1) == 0x0F          # 'O'


def test_write_through_outside_overlap(hw):
    src = ('P = WM.WINDOW(X=0, Y=0, W=12, H=4, T="T")\n'
           'WM.USE(P=ROOT)\n'
           'WM.AT(P=ROOT, X=0, Y=10)\n'
           'PRINT "XY"')
    run(hw, src)
    assert scr(hw, 0, 10) == 0x18         # 'X' visible (ROOT owns row 10)
    assert scr(hw, 1, 10) == 0x19         # 'Y'


def test_at_moves_cursor_of_current_window(hw):
    src = ('P = WM.WINDOW(X=5, Y=3, W=20, H=6, T="T")\n'
           'WM.AT(P=P, X=3, Y=2)\n'
           'PRINT "Z"')
    run(hw, src)
    assert scr(hw, 6 + 3, 4 + 2) == 0x1A  # 'Z' at interior (3,2)


def test_close_root_panics(hw):
    assert run_panics(hw, 'P = WM.WINDOW(X=0, Y=0, W=5, H=3)\nWM.CLOSE(P=ROOT)') == ERR_TYPE


def test_use_of_closed_window_panics(hw):
    src = ('P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")\n'
           'WM.CLOSE(P=P)\n'
           'WM.USE(P=P)')
    assert run_panics(hw, src) == ERR_TYPE


def test_close_current_falls_back_to_root(hw):
    # After closing the current window, PRINT goes to ROOT (fullscreen).
    src = ('P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")\n'
           'WM.CLOSE(P=P)\n'
           'WM.AT(P=ROOT, X=0, Y=20)\n'
           'PRINT "Q"')
    run(hw, src)
    assert scr(hw, 0, 20) == 0x11         # 'Q'


def test_root_inherits_screen_contents(hw):
    # Whatever was on screen before the WM starts becomes ROOT's buffer.
    hw.mpu.memory[SCREEN + 22 * 40 + 3] = 0x2A   # some glyph low-right
    run(hw, 'P = WM.WINDOW(X=0, Y=0, W=10, H=3, T="T")')
    assert scr(hw, 3, 22) == 0x2A         # still visible (ROOT owns it)


def test_window_scrolls_inside_itself(hw):
    # 3 interior rows; each PRINT ends in a newline, so after the 4th print
    # two scrolls have happened: rows = CC, DD, blank.
    src = ('P = WM.WINDOW(X=5, Y=3, W=12, H=5, T="T")\n'
           'PRINT "AA"\nPRINT "BB"\nPRINT "CC"\nPRINT "DD"')
    run(hw, src)
    assert scr(hw, 6, 4) == 0x03          # 'C' on interior row 0
    assert scr(hw, 6, 5) == 0x04          # 'D' on interior row 1
    assert scr(hw, 6, 6) == 0x20          # blank last row
    # border intact
    assert scr(hw, 5, 3) == 0x70
    assert scr(hw, 5, 7) == 0x6D


def test_attr_reverses_cells_and_mirrors(hw):
    src = ('P = WM.WINDOW(X=5, Y=3, W=12, H=5, T="T")\n'
           'PRINT "ABCD"\n'
           'WM.ATTR(P=P, X=1, Y=0, W=2, F=1)')
    run(hw, src)
    assert scr(hw, 6, 4) == 0x01          # 'A' untouched
    assert scr(hw, 7, 4) == 0x82          # 'B' reversed
    assert scr(hw, 8, 4) == 0x83          # 'C' reversed
    assert scr(hw, 9, 4) == 0x04          # 'D' untouched
    run(hw, 'WM.ATTR(P=WM.CUR(), X=1, Y=0, W=2, F=2)')
    assert scr(hw, 7, 4) == 0x02          # reverse cleared


def test_attr_out_of_range_panics(hw):
    src = 'P = WM.WINDOW(X=5, Y=3, W=12, H=5, T="T")\nWM.ATTR(P=P, X=9, Y=0, W=2, F=1)'
    assert run_panics(hw, src) == ERR_TYPE


def test_gc_pressure_keeps_window_alive(hw):
    # Churn enough to trigger mark/sweep/compact; window + MAP (kernel root
    # slots) survive and write-through still lands correctly afterwards.
    src = ('P = WM.WINDOW(X=5, Y=3, W=12, H=5, T="T")\n'
           'i = 0\n'
           'WHILE i < 40:\n'
           '  junk = "x" * 40\n'
           '  i = i + 1\n'
           'PRINT "OK"')
    run(hw, src, max_steps=80_000_000)
    assert scr(hw, 6, 4) == 0x0F          # 'O'
    assert scr(hw, 7, 4) == 0x0B          # 'K'


def test_repl_line_editing_mirrors_into_window(hw):
    """Typed characters must be VISIBLE in a window: _rpl_redraw goes through
    the write-through path, bounded by the window width (regression for the
    invisible-typing bug found under VICE)."""
    from test_repl import _drive_read_line
    h = hw
    run(h, 'P = WM.WINDOW(X=5, Y=3, W=20, H=8, T="T")')   # current target = P's interior
    # Simulate the prompt: '>' then read a line at the current cursor.
    h.call("screen_put_char", a=0x3E)
    anchor = h.mpu.memory[0x33]                # SCREEN_ROW (window-relative)
    h.mpu.memory[h.sym["repl_line_anchor_row"]] = anchor
    _drive_read_line(h, [ord("P"), ord("R")], anchor_row=anchor)
    # Interior origin is (6,4); prompt at col 0, chars at cols 1..2 -> screen.
    assert scr(h, 6, 4) == 0x3E                # '>'
    assert scr(h, 7, 4) == 0x10                # 'P'
    assert scr(h, 8, 4) == 0x12                # 'R'


def test_repl_redraw_scrolls_in_narrow_window(hw):
    """A line longer than the window horizontally scrolls: the prompt cell
    turns into '<' and the tail stays visible at the cursor. Nothing spills
    into the next buffer row (the original clip bug)."""
    from test_repl import _drive_read_line
    h = hw
    run(h, 'P = WM.WINDOW(X=5, Y=3, W=12, H=6, T="T")')   # interior 10 wide
    h.call("screen_put_char", a=0x3E)
    anchor = h.mpu.memory[0x33]
    h.mpu.memory[h.sym["repl_line_anchor_row"]] = anchor
    _drive_read_line(h, [ord("A")] * 15, anchor_row=anchor)
    # Scrolled view: col 0 = '<', then the LAST 8 chars + cursor cell.
    assert scr(h, 6, 4) == 0x3C                # '<' scroll indicator
    assert scr(h, 7, 4) == 0x01                # 'A'
    assert scr(h, 14, 4) == 0x01               # last text column before cursor
    assert scr(h, 16, 4) == 0x5D               # border intact
    # Next interior row untouched (no spill through the buffer stride).
    assert scr(h, 6, 5) == 0x20


def test_root_inherits_live_cursor(hw):
    """The first USE(ROOT) must continue from where the pre-WM cursor was —
    not jump to (0,0) over the boot banner (VICE finding)."""
    src = ('CURSOR(3, 7)\n'
           'P = WM.WINDOW(X=20, Y=3, W=10, H=5, T="T")\n'
           'WM.USE(P=ROOT)\n'
           'PRINT "Z"')
    run(hw, src)
    assert scr(hw, 3, 7) == 0x1A          # 'Z' where the cursor was left
    assert scr(hw, 0, 0) in (0x00, 0x20)  # top-left untouched (py65 has no
                                          # screen_init -> raw RAM default)


# --- z-order: TOP and the focus raise ----------------------------------------

# P (2,2 10x5) under Q (5,4 10x5): (5,4) is Q's top-left corner while Q is on
# top, P's interior (space) once P is raised.
OVERLAP = ('P = WM.WINDOW(X=2, Y=2, W=10, H=5, T="A")\n'
           'Q = WM.WINDOW(X=5, Y=4, W=10, H=5, T="B")\n')


def test_raise_moves_window_to_top(hw):
    run(hw, OVERLAP + 'WM.TOP(P=P)')
    assert scr(hw, 5, 4) == 0x20                   # P's interior over Q's corner
    assert scr(hw, 2, 2) == 0x70                   # P's own corner


def test_raise_of_the_top_window_is_a_noop(hw):
    run(hw, OVERLAP + 'WM.TOP(P=Q)')
    assert scr(hw, 5, 4) == 0x70


def test_output_into_a_covered_window_stays_in_its_buffer(hw):
    # Q's cursor cell (6,5) lies inside P's interior.
    run(hw, OVERLAP + 'WM.TOP(P=P)\nWM.USE(P=Q)\nPRINT "Z"')
    assert scr(hw, 6, 5) == 0x20


def test_raise_reveals_covered_output(hw):
    run(hw, OVERLAP + 'WM.TOP(P=P)\nWM.USE(P=Q)\nPRINT "Z"\nWM.TOP(P=Q)')
    assert scr(hw, 6, 5) == 0x1A


def test_raise_of_a_non_window_panics(hw):
    assert run_panics(hw, OVERLAP + 'WM.TOP(P=1)') == ERR_TYPE


# A task's window Q covers main's P; main (task 0) has the focus.
TASK_Q = ('P = WM.WINDOW(X=2, Y=2, W=10, H=5, T="A")\n'
          'SPAWN("Q = WM.WINDOW(X=5, Y=4, W=10, H=5, T=\\"B\\")\\nYIELD()", <"WM": WM>)\n'
          'YIELD()')


def test_focus_change_raises_focused_window(hw):
    # Request value 2 (the kernel's "focus changed") makes the painter raise
    # the focused task's current window before painting.
    run(hw, TASK_Q, max_steps=40_000_000)
    assert scr(hw, 5, 4) == 0x70                   # Q on top
    pend = hw.sym["WM_REFRESH_PENDING"]
    hw.mpu.memory[pend] = 2
    hw.call("wm_idle_paint", max_steps=5_000_000)  # the kernel's own repaint call
    assert scr(hw, 5, 4) == 0x20                   # P raised
    assert hw.mpu.memory[pend] == 0


def test_plain_repaint_keeps_z_order(hw):
    run(hw, TASK_Q, max_steps=40_000_000)
    pend = hw.sym["WM_REFRESH_PENDING"]
    hw.mpu.memory[pend] = 1
    hw.call("wm_idle_paint", max_steps=5_000_000)
    assert scr(hw, 5, 4) == 0x70                   # Q still on top
    assert hw.mpu.memory[pend] == 0


# --- focus colours -----------------------------------------------------------

def test_focused_window_cells_are_white(hw):
    # The focused window's cells (border + interior) get white ($01); the rest
    # (ROOT) stay light green (COLOR_FG $0D). Main (task 0) is focused and its
    # current window is W, so W is white.
    run(hw, 'W = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")')
    assert col(hw, 6, 4) == 0x01        # W interior -> white (focused)
    assert col(hw, 5, 3) == 0x01        # W border corner -> white
    assert col(hw, 0, 0) == 0x0D        # ROOT area -> light green (unfocused)


TASK_B = 'SPAWN("B = WM.WINDOW(X=20, Y=3, W=10, H=5, T=\\"B\\")\\nYIELD()", <"WM": WM>)\n'


def test_unfocused_window_is_green(hw):
    # A task opens window B (WM handed over through the task's ENV); main
    # opens window A. Main (task 0) is focused, so A is white and B green.
    src = (TASK_B +
           'YIELD()\n'                             # task opens B, yields (stays alive)
           'A = WM.WINDOW(X=2, Y=3, W=10, H=5, T="A")')   # main opens A, refresh colors
    run(hw, src, max_steps=40_000_000)
    assert col(hw, 3, 4) == 0x01        # A interior -> white (main focused)
    assert col(hw, 21, 4) == 0x0D       # B interior -> green (task unfocused)


def test_focus_change_recolors(hw):
    # Two windows (main's A, task's B). Move focus to the task, REFRESH(), and
    # the colors flip: B white, A green.
    h = hw
    src = (TASK_B +
           'YIELD()\n'
           'A = WM.WINDOW(X=2, Y=3, W=10, H=5, T="A")')
    run(h, src, max_steps=40_000_000)
    assert col(h, 3, 4) == 0x01 and col(h, 21, 4) == 0x0D    # A white, B green
    # Hand focus to the task (index 1) and repaint via REFRESH().
    h.mpu.memory[h.sym["TASK_FOCUS"]] = 1
    run(h, 'WM.REFRESH()')
    assert col(h, 21, 4) == 0x01       # B now white (task focused)
    assert col(h, 3, 4) == 0x0D        # A now green


SCREEN_ROW_ZP = 0x33


def test_panic_reset_keeps_live_cursor_in_root(hw):
    """Task 0 panicking while already in ROOT keeps its live cursor: ROOT's
    saved R/C is only written when USE leaves it (here: row 0, the cursor at
    the WM start), not by printing."""
    h = hw
    run(h, 'P = WM.WINDOW(X=20, Y=0, W=10, H=5)\nWM.USE(P=ROOT)')
    h.mpu.memory[SCREEN_ROW_ZP] = 15     # task 0 printed its way down
    h.call("wm_panic_reset")
    assert h.mpu.memory[SCREEN_ROW_ZP] == 15
    assert h.mpu.memory[h.sym["WM_REFRESH_PENDING"]] == 1


def test_panic_reset_from_window_returns_to_root_cursor(hw):
    """Task 0 panicking inside another window goes back to ROOT at the cursor
    USE saved when it left ROOT."""
    h = hw
    run(h, 'P = WM.WINDOW(X=20, Y=0, W=10, H=5)\nWM.USE(P=ROOT)\n'
           'POKE(51, 12)\nWM.USE(P=P)\nPOKE(51, 2)')  # USE saves ROOT's R = 12
    h.call("wm_panic_reset")
    assert h.mpu.memory[SCREEN_ROW_ZP] == 12


def test_key_wait_repaints_pending_desktop(hw):
    """A pending repaint runs from the keyboard wait (wm_idle_paint calls the
    core registered by wm_on with argc 0): no WM.REFRESH() in user code."""
    from test_parser import _stub_getin_queue
    h = hw
    _stub_getin_queue(h, b'\r')
    run(h, 'P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")\n'
           'P["X"] = 20\nPOKE(679, 1)\nINPUT()')
    assert h.mpu.memory[h.sym["WM_REFRESH_PENDING"]] == 0
    assert scr(h, 20, 3) == 0x70       # frame corner repainted at the new X
    assert scr(h, 5, 3) != 0x70        # ...and gone from the old one


def test_key_wait_drops_request_without_wm(h):
    """WM never started: nothing is called and the request is dropped — left
    standing, every parser_stmt would call wm_stmt_paint from then on."""
    from test_parser import _stub_getin_queue, _eval_to_str
    _stub_getin_queue(h, b'\r')
    h.mpu.memory[h.sym["WM_REFRESH_PENDING"]] = 1
    assert _eval_to_str(h, 'INPUT()') == b''
    assert h.mpu.memory[h.sym["WM_REFRESH_PENDING"]] == 0


def test_refresh_clears_pending_flag(hw):
    h = hw
    pend = h.sym["WM_REFRESH_PENDING"]
    h.mpu.memory[pend] = 1
    run(h, 'WM.REFRESH()')             # WM off: no-op, but the flag is consumed
    assert h.mpu.memory[pend] == 0
    assert eval_int(h, 'P = WM.WINDOW(X=5, Y=3, W=10, H=5, T="T")\nPOKE(679, 1)\nWM.REFRESH()\nPEEK(679)') == 0
