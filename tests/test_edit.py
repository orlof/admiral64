"""Unit tests for plugins/edit.asm — the gap buffer whose gap is the cursor.

The routines are driven directly, on a hand-placed buffer (or a real heap
string where the handle matters). The pointers are zero-page cells:

    BS <= VS <= LN <= GS <= GE <= BE
    text = [BS, GS) + [GE, BE)       cursor = GS - BS       column = GS - LN

LN is the start of the cursor's line, VS the start of the view's top line,
SCREEN_ROW the cursor's row (lines from VS to LN). D0..D1 are the rows a
handler marked for drawing (D0 > D1: none).
"""
from __future__ import annotations

import pytest
from conftest import inject_edit_image

BASE = 0xC800
SCREEN = 0x0400
COLS, ROWS = 40, 25
SCREEN_ROW, SCREEN_COL = 0x33, 0x34
CR = 0x0D

_PTSC = [0x80, 0x00, 0xC0, 0xE0, 0x40, 0xC0, 0x80, 0x80]


def scr_code(c: int) -> int:
    return 0x5E if c == 0xFF else (c + _PTSC[c >> 5]) & 0xFF


@pytest.fixture
def h(h, edit_plugin_image):
    """The editor lives in plugins/edit.asm — inject the assembled image
    (at EDIT_IMAGE_BASE) and its symbols into a fresh harness."""
    return inject_edit_image(h, edit_plugin_image)


# --- state ------------------------------------------------------------------

def zp(h, name: str) -> int:
    return h.read_word(h.sym["edit_" + name])


def set_zp(h, name: str, value: int) -> None:
    h.write_word(h.sym["edit_" + name], value)


def place(h, base: int, text: bytes, cursor: int, cap: int, top: int = 0) -> None:
    """A buffer of `cap` bytes at `base` holding `text`, the cursor after
    `cursor` bytes, the view starting at line number `top`. Nothing marked."""
    assert cap >= len(text)
    mem = h.mpu.memory
    tail = text[cursor:]
    ge = base + cap - len(tail)
    for i, c in enumerate(text[:cursor]):
        mem[base + i] = c
    for i, c in enumerate(tail):
        mem[ge + i] = c
    starts = [0] + [i + 1 for i, c in enumerate(text) if c == CR]
    line = text.count(b"\r", 0, cursor)
    assert top <= line < top + ROWS
    set_zp(h, "buf_start", base)
    set_zp(h, "buf_end", base + cap)
    set_zp(h, "gap_start", base + cursor)
    set_zp(h, "gap_end", ge)
    set_zp(h, "line", base + starts[line])
    set_zp(h, "view_start", base + starts[top])
    mem[SCREEN_ROW] = line - top
    mem[SCREEN_COL] = 0
    mem[h.sym["edit_draw_from"]] = 0xFF
    mem[h.sym["edit_draw_to"]] = 0
    h.write_word(h.sym["lv_shift"], 0)
    mem[h.sym["lv_clip_cut"]] = 0
    mem[h.sym["lv_clip_len"]] = 0


def setup(h, text: bytes, cursor: int, cap: int | None = None, top: int = 0) -> None:
    place(h, BASE, text, cursor, cap if cap is not None else len(text) + 16, top)


def text_of(h) -> bytes:
    mem = h.mpu.memory
    return (bytes(mem[zp(h, "buf_start"):zp(h, "gap_start")])
            + bytes(mem[zp(h, "gap_end"):zp(h, "buf_end")]))


def cursor_of(h) -> int:
    return zp(h, "gap_start") - zp(h, "buf_start")


def marks(h) -> tuple[int, int] | None:
    d0, d1 = h.mpu.memory[h.sym["edit_draw_from"]], h.mpu.memory[h.sym["edit_draw_to"]]
    return None if d0 > d1 else (d0, d1)


def row_of(h) -> int:
    return h.mpu.memory[SCREEN_ROW]


def check(h) -> tuple[bytes, int]:
    """The invariants every routine keeps. Returns (text, cursor)."""
    bs, be = zp(h, "buf_start"), zp(h, "buf_end")
    gs, ge = zp(h, "gap_start"), zp(h, "gap_end")
    ln, vs = zp(h, "line"), zp(h, "view_start")
    assert bs <= vs <= ln <= gs <= ge <= be
    text, cur = text_of(h), gs - bs
    assert ln - bs == text.rfind(b"\r", 0, cur) + 1, "LN is not the cursor's line"
    v = vs - bs
    assert v == 0 or text[v - 1] == CR, "VS is not a line start"
    assert row_of(h) == text.count(b"\r", v, cur), "SCREEN_ROW is not the cursor's row"
    assert row_of(h) < ROWS
    return text, cur


def call(h, name: str, *, carry: bool | None = None, **kw) -> bool:
    """Call edit_<name>; returns the carry it left."""
    if carry is not None:
        h.mpu.p = (h.mpu.p | 1) if carry else (h.mpu.p & 0xFE)
    h.call("edit_" + name, max_steps=5_000_000, **kw)
    return bool(h.mpu.p & 1)


def model(h) -> list[bytes]:
    """The 25 rows the screen must show for the editor's state."""
    text = text_of(h)
    shift = h.read_word(h.sym["lv_shift"])
    lines = text[zp(h, "view_start") - zp(h, "buf_start"):].split(b"\r")
    rows = []
    for r in range(ROWS):
        seg = (lines[r] if r < len(lines) else b"")[shift:shift + COLS]
        rows.append(bytes(scr_code(c) for c in seg) + b"\x20" * (COLS - len(seg)))
    return rows


def screen(h) -> list[bytes]:
    return [bytes(h.mpu.memory[SCREEN + r * COLS:SCREEN + (r + 1) * COLS]) for r in range(ROWS)]


def paint(h) -> None:
    """Row r holds $A0 + r in every cell: a scroll or a draw shows."""
    for r in range(ROWS):
        for c in range(COLS):
            h.mpu.memory[SCREEN + r * COLS + c] = 0xA0 + r


def draw_all(h) -> None:
    h.mpu.memory[h.sym["edit_draw_from"]] = 0
    h.mpu.memory[h.sym["edit_draw_to"]] = ROWS - 1
    call(h, "refresh")
    assert screen(h) == model(h)


def key(h, name: str, **kw) -> None:
    """One key the way the key loop runs it: the handler, then the refresh.
    The screen must show the text afterwards."""
    call(h, name, **kw)
    check(h)
    call(h, "refresh")
    assert marks(h) is None
    got, want = screen(h), model(h)
    for r in range(ROWS):
        assert got[r] == want[r], f"row {r}:\n got {got[r]!r}\nwant {want[r]!r}"
    text, cur = text_of(h), cursor_of(h)
    col = cur - (text.rfind(b"\r", 0, cur) + 1)
    assert h.mpu.memory[SCREEN_COL] == col - h.read_word(h.sym["lv_shift"])


def lines(n: int, width: int = 6) -> bytes:
    return b"\r".join(b"L%02d" % i + b"x" * (width - 3) for i in range(n))


# --- edit_left_to / edit_to_col / edit_eol / edit_run / edit_bol -------------

def test_left_to_moves_the_bytes_across_the_gap(h):
    setup(h, b"HELLO", 5, cap=10)
    h.write_word(0x14, BASE + 2)                      # W2
    call(h, "left_to")
    assert cursor_of(h) == 2
    assert zp(h, "gap_end") == BASE + 10 - 3
    assert text_of(h) == b"HELLO"


def test_left_to_with_a_gap_shorter_than_the_move(h):
    """The source and the target overlap: the copy runs last byte first."""
    setup(h, b"ABCDEFGH", 8, cap=10)                  # gap of 2
    h.write_word(0x14, BASE)
    call(h, "left_to")
    assert cursor_of(h) == 0
    assert text_of(h) == b"ABCDEFGH"


def test_left_to_the_cursor_itself_is_nothing(h):
    setup(h, b"AB", 1, cap=8)
    h.write_word(0x14, BASE + 1)
    call(h, "left_to")
    assert cursor_of(h) == 1 and text_of(h) == b"AB"


@pytest.mark.parametrize("col, want", [(0, 3), (2, 5), (4, 7), (5, 7), (300, 7)])
def test_to_col_goes_back_but_never_forward(h, col, want):
    setup(h, b"AB\rCDEF", 7)                           # cursor at the end of "CDEF"
    h.write_word(0x0E, col)                           # RV
    call(h, "to_col")
    assert cursor_of(h) == want
    check(h)


def test_to_col_with_a_column_that_wraps_the_address_space(h):
    setup(h, b"ABCD", 4)
    h.write_word(0x0E, 0xFFFF)
    call(h, "to_col")
    assert cursor_of(h) == 4 and text_of(h) == b"ABCD"


def test_eol_stops_before_the_line_end(h):
    setup(h, b"AB\rCD", 0)
    assert call(h, "eol") is False                    # a line end follows
    assert cursor_of(h) == 2
    assert check(h)[0] == b"AB\rCD"


def test_eol_on_the_last_line_reaches_the_end_of_the_text(h):
    setup(h, b"AB\rCD", 3)
    assert call(h, "eol") is True
    assert cursor_of(h) == 5


def test_eol_at_a_line_end_stays(h):
    setup(h, b"AB\rCD", 2)
    assert call(h, "eol") is False
    assert cursor_of(h) == 2


def test_run_crosses_the_line_ends(h):
    setup(h, b"AB\rCD\r\rE", 1, cap=12)
    assert call(h, "run", x=1) is True
    assert cursor_of(h) == 8
    assert zp(h, "gap_end") == zp(h, "buf_end")
    assert bytes(h.mpu.memory[BASE:BASE + 8]) == b"AB\rCD\r\rE"   # one run from BS


@pytest.mark.parametrize("at, want", [(0, 0), (2, 0), (3, 3), (5, 3), (6, 6), (7, 7), (9, 7)])
def test_bol(h, at, want):
    text = b"AB\rCD\r\rEF"
    setup(h, text, len(text))
    h.write_word(0x0E, BASE + at)
    call(h, "bol", x=0x0E)                            # the pointer in RV
    assert h.read_word(0x0E) == BASE + want


# --- edit_insert_char -------------------------------------------------------

def test_insert_appends_and_marks_the_row(h):
    setup(h, b"AB", 2)
    assert call(h, "insert_char", a=ord("C")) is True
    assert check(h) == (b"ABC", 3)
    assert marks(h) == (0, 0)


def test_insert_in_the_middle(h):
    setup(h, b"AB", 1)
    call(h, "insert_char", a=ord("X"))
    assert check(h) == (b"AXB", 2)


def test_insert_marks_the_cursors_row(h):
    setup(h, lines(5), 9)                             # in line 1
    call(h, "insert_char", a=ord("X"))
    assert marks(h) == (1, 1)


def test_insert_line_end_opens_a_row(h):
    """The rows below the cursor's go down one; the line that was cut and
    the new one are marked."""
    text = lines(6)
    setup(h, text, 10)                                # in line 1 (row 1)
    paint(h)
    assert call(h, "insert_char", a=CR) is True
    assert check(h) == (text[:10] + b"\r" + text[10:], 11)
    assert row_of(h) == 2
    assert marks(h) == (1, 2)
    rows = screen(h)
    assert rows[0][0] == 0xA0 and rows[1][0] == 0xA1
    assert [rows[r][0] for r in range(3, ROWS)] == [0xA0 + r - 1 for r in range(3, ROWS)]


def test_insert_line_end_on_the_last_row_moves_the_view(h):
    text = lines(30)
    cur = len(lines(25))                              # the end of line 24: row 24
    setup(h, text, cur, cap=400)
    paint(h)
    call(h, "insert_char", a=CR)
    check(h)
    assert row_of(h) == 24
    assert zp(h, "view_start") == BASE + len(lines(1)) + 1      # line 1 on top
    assert marks(h) == (23, 24)
    rows = screen(h)
    assert [rows[r][0] for r in range(24)] == [0xA0 + r + 1 for r in range(24)]


def test_typing_keeps_the_screen_right(h):
    setup(h, lines(4), 3, cap=200)
    draw_all(h)
    for c in b"AB\rCD\r\rE":
        key(h, "insert_char", a=c)
    assert text_of(h) == b"L00AB\rCD\r\rExxx\r" + lines(4)[7:]


# --- growing: SYS_HEAP_REALLOC ---------------------------------------------

H_PTR, H_SIZE = 0, 2
O_HEADER = 2
NEXT_HANDLE_ZP, NEXT_DATA_ZP, RESERVED_TAIL_ZP = 0x20, 0x22, 0x2D
GROW = 1024


def heap_buffer(h, text: bytes, cursor: int, cap: int) -> int:
    """The buffer as a real TYPE_STR, the way the plugin's entry makes it."""
    handle = h.alloc_str(cap)
    place(h, h.read_word(handle + H_PTR) + O_HEADER, text, cursor, cap)
    h.write_word(h.sym["lv_handle"], handle)
    return handle


def test_full_buffer_grows_in_place_when_topmost(h):
    handle = heap_buffer(h, b"ABCD", 4, 4)
    ptr, nd = h.read_word(handle + H_PTR), h.read_word(NEXT_DATA_ZP)
    assert call(h, "insert_char", a=ord("E")) is True
    assert check(h) == (b"ABCDE", 5)
    assert h.read_word(handle + H_PTR) == ptr
    assert h.read_word(handle + H_SIZE) == 4 + GROW + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == nd + GROW
    assert zp(h, "buf_start") == ptr + O_HEADER
    assert zp(h, "buf_end") == ptr + O_HEADER + 4 + GROW
    assert zp(h, "gap_end") - zp(h, "gap_start") == GROW - 1


def test_full_buffer_grows_by_copy_when_buried(h):
    """Something allocated above the buffer (the other task, say): the
    payload moves, every pointer follows it, and the bytes right of the
    cursor go to the new end."""
    handle = heap_buffer(h, b"AB\rCD", 4, 5)             # full; cursor between C and D
    blocker = h.alloc_str(3)
    bptr = h.read_word(blocker + H_PTR)
    assert call(h, "insert_char", a=ord("X")) is True
    assert check(h) == (b"AB\rCXD", 5)
    new = h.read_word(handle + H_PTR)
    assert new > bptr
    assert h.read_word(handle + H_SIZE) == 5 + GROW + O_HEADER
    assert zp(h, "buf_start") == new + O_HEADER
    assert zp(h, "buf_end") == new + O_HEADER + 5 + GROW
    assert zp(h, "gap_end") == zp(h, "buf_end") - 1
    assert zp(h, "view_start") == new + O_HEADER
    assert h.read_word(RESERVED_TAIL_ZP) == handle
    assert h.read_word(blocker + H_PTR) == bptr


def test_full_buffer_and_full_heap_drop_the_key(h):
    """No room anywhere: nothing changes and nothing panics — the editor
    goes on with the text it has."""
    handle = heap_buffer(h, b"ABCD", 2, 4)
    h.write_word(NEXT_HANDLE_ZP, h.read_word(NEXT_DATA_ZP) + 6)
    nd = h.read_word(NEXT_DATA_ZP)
    assert call(h, "insert_char", a=ord("E")) is False
    assert check(h) == (b"ABCD", 2)
    assert marks(h) is None
    assert h.read_word(handle + H_SIZE) == 4 + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == nd
    assert h.mpu.memory[0x27] == 0                      # ERROR_CODE


def test_refused_growth_still_follows_a_moved_buffer(h):
    """The realloc collects before it gives up: the buffer has moved (there
    was garbage below it) although it did not grow."""
    h.alloc_str(100)                                    # garbage: nothing roots it
    handle = heap_buffer(h, b"AB\rCD", 4, 5)
    old = h.read_word(handle + H_PTR)
    h.write_word(NEXT_HANDLE_ZP, h.read_word(NEXT_DATA_ZP) + 6)
    assert call(h, "insert_char", a=ord("E")) is False
    new = h.read_word(handle + H_PTR)
    assert new == old - 100 - O_HEADER                  # the setup did move it
    assert zp(h, "buf_start") == new + O_HEADER
    assert check(h) == (b"AB\rCD", 4)
    assert h.read_word(handle + H_SIZE) == 5 + O_HEADER


def test_newline_into_a_full_heap_makes_no_spaces(h):
    """RETURN on an indented line: without room for the line end the spaces
    of the new line must not go into the old one."""
    heap_buffer(h, b"  AB", 4, 4)
    h.write_word(NEXT_HANDLE_ZP, h.read_word(NEXT_DATA_ZP) + 6)
    sp = h.mpu.sp
    call(h, "key_newline")
    assert check(h) == (b"  AB", 4)
    assert h.mpu.sp == sp


def test_rebase_follows_a_moved_payload(h):
    """What the key loop does after every key wait: the other task's
    collection may have moved the buffer."""
    text = b"AB\rCD\rEF"
    handle = heap_buffer(h, text, 5, 32)
    old = h.read_word(handle + H_PTR)
    new = old + 0x234
    for i in range(32 + O_HEADER):
        h.mpu.memory[new + i] = h.mpu.memory[old + i]
        h.mpu.memory[old + i] = 0xEE
    h.write_word(handle + H_PTR, new)
    before = {k: zp(h, k) for k in ("buf_start", "buf_end", "gap_start", "gap_end",
                                    "line", "view_start")}
    call(h, "rebase")
    for k, v in before.items():
        assert zp(h, k) == v + 0x234, k
    assert check(h) == (text, 5)


# --- the cursor keys ---------------------------------------------------------

def test_left_and_right_inside_a_line(h):
    setup(h, b"HELLO", 3)
    call(h, "key_left")
    assert check(h) == (b"HELLO", 2)
    assert marks(h) is None
    call(h, "key_right")
    call(h, "key_right")
    assert check(h) == (b"HELLO", 4)
    assert marks(h) is None


def test_left_at_the_start_and_right_at_the_end_do_nothing(h):
    setup(h, b"HELLO", 0)
    sp = h.mpu.sp
    call(h, "key_left")
    assert check(h) == (b"HELLO", 0) and h.mpu.sp == sp
    setup(h, b"HELLO", 5)
    call(h, "key_right")
    assert check(h) == (b"HELLO", 5)


def test_right_over_a_line_end_takes_the_next_row(h):
    setup(h, b"AB\rCD", 2)
    call(h, "key_right")
    assert check(h) == (b"AB\rCD", 3)
    assert row_of(h) == 1 and marks(h) is None


def test_left_over_a_line_end_takes_the_row_above(h):
    setup(h, b"AB\rCD", 3)
    call(h, "key_left")
    assert check(h) == (b"AB\rCD", 2)
    assert row_of(h) == 0 and marks(h) is None


def test_right_from_the_last_row_scrolls_the_view(h):
    text = lines(30)
    setup(h, text, len(lines(25)), cap=400)            # end of line 24, row 24
    paint(h)
    call(h, "key_right")
    check(h)
    assert row_of(h) == 24
    assert zp(h, "view_start") == BASE + 7
    assert marks(h) == (24, 24)
    assert [screen(h)[r][0] for r in range(24)] == [0xA1 + r for r in range(24)]


def test_left_from_the_top_row_scrolls_the_view(h):
    text = lines(30)
    setup(h, text, 21, cap=400, top=3)                 # start of line 3, row 0
    paint(h)
    call(h, "key_left")
    check(h)
    assert row_of(h) == 0
    assert zp(h, "view_start") == BASE + 14            # line 2
    assert marks(h) == (0, 0)
    assert [screen(h)[r][0] for r in range(1, ROWS)] == [0xA0 + r - 1 for r in range(1, ROWS)]


@pytest.mark.parametrize("cursor, want", [
    (1, 4),      # "AB|" col 1 → "CDEF" col 1
    (2, 5),
    (3, 8),      # column 0 → column 0
    (4, 9),      # line 1 col 1 → "G" has one byte: its end
    (7, 9),      # line 1 col 4 → the end of the shorter line
    (8, 8),      # the last line: stays
    (9, 9),
])
def test_down(h, cursor, want):
    text = b"AB\rCDEF\rG"
    setup(h, text, cursor)
    call(h, "key_down")
    assert check(h) == (text, want)


@pytest.mark.parametrize("cursor, want", [
    (0, 0), (2, 2),          # the first line: stays
    (3, 0), (4, 1), (5, 2),
    (7, 2),                  # col 4 → the end of "AB"
    (8, 3), (9, 4),
])
def test_up(h, cursor, want):
    text = b"AB\rCDEF\rG"
    setup(h, text, cursor)
    sp = h.mpu.sp
    call(h, "key_up")
    assert check(h) == (text, want)
    assert h.mpu.sp == sp


def test_up_and_down_through_an_empty_line(h):
    text = b"ABC\r\rDEF"
    setup(h, text, 2)
    call(h, "key_down")
    assert check(h) == (text, 4)
    call(h, "key_down")
    assert check(h) == (text, 5)                       # the column is the empty line's now
    call(h, "key_up")
    call(h, "key_up")
    assert check(h) == (text, 0)


def test_up_and_down_keep_a_column_past_255(h):
    text = b"A" * 400 + b"\r" + b"B" * 400
    setup(h, text, 300)
    call(h, "key_down")
    assert check(h) == (text, 401 + 300)
    call(h, "key_up")
    assert check(h) == (text, 300)


def test_cursor_keys_keep_the_screen_right(h):
    text = lines(40, width=9)
    setup(h, text, 0, cap=600)
    draw_all(h)
    for name in ["key_down"] * 30 + ["key_right"] * 12 + ["key_up"] * 33 + ["key_left"] * 15:
        key(h, name)
    assert text_of(h) == text


# --- backspace ---------------------------------------------------------------

def test_backspace_drops_the_byte_before_the_cursor(h):
    setup(h, b"HELLO", 3)
    call(h, "key_bs")
    assert check(h) == (b"HELO", 2)
    assert marks(h) == (0, 0)


def test_backspace_at_the_start_does_nothing(h):
    setup(h, b"HELLO", 0)
    sp = h.mpu.sp
    call(h, "key_bs")
    assert check(h) == (b"HELLO", 0)
    assert marks(h) is None and h.mpu.sp == sp


def test_backspace_at_column_0_joins_the_lines(h):
    setup(h, b"AB\rCD\rEF", 3)
    call(h, "key_bs")
    assert check(h) == (b"ABCD\rEF", 2)
    assert row_of(h) == 0
    assert marks(h) == (0, 24)                         # the rows below come up


def test_backspace_on_the_top_row_joins_into_the_line_above_the_view(h):
    text = lines(6)
    setup(h, text, 14, top=2)                          # start of line 2 = the top row
    call(h, "key_bs")
    assert check(h) == (text[:13] + text[14:], 13)
    assert row_of(h) == 0
    assert zp(h, "view_start") == BASE + 7             # the joined line starts the view
    assert marks(h) == (0, 0)


def test_backspace_keeps_the_screen_right(h):
    setup(h, lines(30), 21, cap=400, top=2)
    draw_all(h)
    for _ in range(25):
        key(h, "key_bs")


# --- RETURN ------------------------------------------------------------------

def test_newline_on_an_unindented_line(h):
    setup(h, b"abc", 3)
    call(h, "key_newline")
    assert check(h) == (b"abc\r", 4)


def test_newline_copies_the_leading_spaces(h):
    setup(h, b"    abc", 7, cap=32)
    call(h, "key_newline")
    assert check(h) == (b"    abc\r    ", 12)
    assert marks(h) == (0, 1)


def test_newline_stops_at_the_first_other_byte(h):
    setup(h, b"  x  y", 6, cap=32)
    call(h, "key_newline")
    assert check(h)[0] == b"  x  y\r  "


def test_newline_at_column_0_makes_no_indent(h):
    setup(h, b"    abc", 0, cap=32)
    call(h, "key_newline")
    assert check(h) == (b"\r    abc", 1)


def test_newline_inside_the_indent_copies_what_is_left_of_the_cursor(h):
    setup(h, b"    abc", 2, cap=32)
    call(h, "key_newline")
    assert check(h) == (b"  \r    abc", 5)


def test_newline_in_the_middle_of_an_indented_line(h):
    setup(h, b"    abc", 4, cap=32)
    call(h, "key_newline")
    assert check(h) == (b"    \r    abc", 9)


def test_newline_indents_from_the_cursors_own_line(h):
    setup(h, b"  a\r      b\rc", 11, cap=40)
    call(h, "key_newline")
    assert check(h)[0] == b"  a\r      b\r      \rc"


def test_newline_keeps_the_screen_right(h):
    setup(h, b"  " + lines(30), 5, cap=500)
    draw_all(h)
    for _ in range(4):
        key(h, "key_newline")
    for _ in range(24):
        key(h, "key_down")
    for _ in range(3):
        key(h, "key_newline")


# --- F3 / F4 -----------------------------------------------------------------

CLIP_CAP = 80


def clip(h) -> bytes:
    n = h.mpu.memory[h.sym["lv_clip_len"]]
    return bytes(h.mpu.memory[h.sym["lv_clip"]:h.sym["lv_clip"] + n])


def test_kill_cuts_to_the_end_of_the_line(h):
    setup(h, b"HELLO\rX", 2)
    call(h, "key_kill")
    assert check(h) == (b"HE\rX", 2)
    assert clip(h) == b"LLO"
    assert marks(h) == (0, 0)


def test_kill_at_a_line_end_cuts_the_line_end(h):
    setup(h, b"HE\rX\rY", 2)
    call(h, "key_kill")
    assert check(h) == (b"HEX\rY", 2)
    assert clip(h) == b"\r"
    assert marks(h) == (0, 24)


def test_kill_at_the_end_of_the_text_cuts_nothing(h):
    setup(h, b"HELLO", 5)
    call(h, "key_kill")
    assert check(h) == (b"HELLO", 5)
    assert clip(h) == b""


def test_a_run_of_kills_fills_one_clipboard(h):
    setup(h, b"AB\rCD\rEF", 0)
    for _ in range(4):
        call(h, "key_kill")
    assert check(h) == (b"EF", 0)
    assert clip(h) == b"AB\rCD\r"


def test_a_kill_after_another_key_starts_over(h):
    setup(h, b"AB\rCD", 0)
    call(h, "key_kill")
    h.mpu.memory[h.sym["lv_clip_cut"]] = 0             # what the key loop does
    call(h, "key_right")
    call(h, "key_kill")
    assert clip(h) == b"CD"


def test_kill_longer_than_the_clipboard_leaves_the_rest_in_the_text(h):
    """The old editor deleted what it could not keep."""
    text = b"A" * 100 + b"\rB"
    setup(h, text, 0)
    call(h, "key_kill")
    assert clip(h) == b"A" * CLIP_CAP
    assert check(h) == (b"A" * 20 + b"\rB", 0)
    call(h, "key_kill")                                # the clipboard is full
    assert check(h) == (b"A" * 20 + b"\rB", 0)
    assert clip(h) == b"A" * CLIP_CAP


def test_full_clipboard_does_not_cut_a_line_end(h):
    setup(h, b"A" * CLIP_CAP + b"\rB", 0)
    call(h, "key_kill")
    call(h, "key_kill")
    assert check(h) == (b"\rB", 0)


def test_yank_puts_the_clipboard_at_the_cursor(h):
    setup(h, b"HELLO\rX", 2, cap=40)
    call(h, "key_kill")
    call(h, "key_down")
    call(h, "key_yank")
    assert check(h) == (b"HE\rXLLO", 7)
    assert clip(h) == b"LLO"                           # still there
    sp = h.mpu.sp
    call(h, "key_yank")
    assert check(h)[0] == b"HE\rXLLOLLO" and h.mpu.sp == sp


def test_yank_of_nothing_is_nothing(h):
    setup(h, b"X", 1)
    call(h, "key_yank")
    assert check(h) == (b"X", 1)
    assert marks(h) is None


def test_kill_and_yank_keep_the_screen_right(h):
    setup(h, lines(40, width=9), 0, cap=700)
    draw_all(h)
    for name in (["key_down"] * 3 + ["key_kill"] * 4 + ["key_down"] * 22 + ["key_yank"] * 3
                 + ["key_up"] * 5 + ["key_kill", "key_kill", "key_yank", "key_yank"]):
        if name != "key_kill":
            h.mpu.memory[h.sym["lv_clip_cut"]] = 0
        key(h, name)


# --- edit_refresh: the column and the rows -----------------------------------

def test_refresh_sets_the_cursors_column(h):
    setup(h, b"AB\rHELLO", 6)
    call(h, "refresh")
    assert h.mpu.memory[SCREEN_COL] == 3
    assert h.read_word(h.sym["lv_shift"]) == 0


def test_refresh_moves_the_view_right_for_a_far_column(h):
    setup(h, b"X" * 50, 45, cap=60)
    paint(h)
    call(h, "refresh")
    assert h.read_word(h.sym["lv_shift"]) == 6          # 45 - 39
    assert h.mpu.memory[SCREEN_COL] == 39
    assert screen(h) == model(h)                         # every row drawn


def test_refresh_moves_the_view_back_left(h):
    setup(h, b"X" * 50, 3, cap=60)
    h.write_word(h.sym["lv_shift"], 10)
    paint(h)
    call(h, "refresh")
    assert h.read_word(h.sym["lv_shift"]) == 3
    assert h.mpu.memory[SCREEN_COL] == 0
    assert screen(h) == model(h)


def test_refresh_draws_nothing_when_nothing_is_marked(h):
    setup(h, b"HELLO", 2)
    paint(h)
    call(h, "refresh")
    assert [r[0] for r in screen(h)] == [0xA0 + r for r in range(ROWS)]


def test_a_line_of_a_thousand_bytes(h):
    """Columns are 16 bits: the old editor's 8-bit column wrapped."""
    text = bytes(0x41 + i % 26 for i in range(1000)) + b"\rSHORT"
    setup(h, text, 0, cap=1100)
    draw_all(h)
    for at in (700, 999, 1000, 300, 0):
        set_cur = at - cursor_of(h)
        for _ in range(abs(set_cur)):
            call(h, "key_right" if set_cur > 0 else "key_left")
        check(h)
        call(h, "refresh")
        shift = h.read_word(h.sym["lv_shift"])
        assert shift <= at < shift + COLS
        assert h.mpu.memory[SCREEN_COL] == at - shift
        assert screen(h) == model(h)


# --- edit_redraw -------------------------------------------------------------

def redraw(h, d0: int, d1: int) -> None:
    h.mpu.memory[h.sym["edit_draw_from"]] = d0
    h.mpu.memory[h.sym["edit_draw_to"]] = d1
    call(h, "redraw")
    assert marks(h) is None


def test_redraw_pads_a_short_line_with_blanks(h):
    setup(h, b"ABC", 3)
    paint(h)
    redraw(h, 0, 0)
    assert screen(h)[0] == bytes([1, 2, 3]) + b"\x20" * 37
    assert screen(h)[1][0] == 0xA1                      # not marked: untouched


def test_redraw_cuts_a_long_line_at_the_right_edge(h):
    setup(h, b"X" * 50 + b"\rAB", 50)
    paint(h)
    redraw(h, 0, 1)
    assert screen(h)[0] == bytes([0x18]) * 40
    assert screen(h)[1][:3] == bytes([1, 2, 0x20])     # the next line starts after it


def test_redraw_skips_the_bytes_left_of_the_view(h):
    setup(h, b"ABCDE\rF\r" + b"G" * 60, 5)
    h.write_word(h.sym["lv_shift"], 2)
    paint(h)
    redraw(h, 0, 2)
    assert screen(h) == [bytes([3, 4, 5]) + b"\x20" * 37,
                         b"\x20" * 40,                  # ended left of the view
                         bytes([7]) * 40] + [bytes([0xA0 + r]) * 40 for r in range(3, ROWS)]


def test_redraw_steps_over_the_gap(h):
    setup(h, b"HELLO\rAB", 2, cap=20)
    paint(h)
    redraw(h, 0, 1)
    assert screen(h)[0][:6] == bytes([8, 5, 12, 12, 15, 0x20])
    assert screen(h)[1][:3] == bytes([1, 2, 0x20])


def test_redraw_with_no_gap_at_the_end_of_the_text(h):
    setup(h, b"AB", 2, cap=2)                           # GS == GE == BE
    paint(h)
    redraw(h, 0, 2)
    assert screen(h)[0][:3] == bytes([1, 2, 0x20])
    assert screen(h)[1] == b"\x20" * 40 and screen(h)[2] == b"\x20" * 40


def test_redraw_rows_past_the_text_are_blank(h):
    setup(h, b"AB\rCD", 5)
    paint(h)
    redraw(h, 0, 24)
    assert screen(h) == model(h)
    assert screen(h)[2:] == [b"\x20" * 40] * 23


def test_redraw_starts_at_the_marked_row_above_the_cursor(h):
    """Rows above the cursor's are found by walking back from its line."""
    text = lines(10)
    setup(h, text, len(text))                           # row 9
    paint(h)
    redraw(h, 7, 8)
    want = model(h)
    assert screen(h)[7] == want[7] and screen(h)[8] == want[8]
    assert screen(h)[6][0] == 0xA6 and screen(h)[9][0] == 0xA9


def test_redraw_from_an_empty_line_above(h):
    setup(h, b"A\r\r\rB", 5)                            # row 3
    paint(h)
    redraw(h, 1, 3)
    assert screen(h)[1] == b"\x20" * 40 and screen(h)[2] == b"\x20" * 40
    assert screen(h)[3][:2] == bytes([2, 0x20])
    assert screen(h)[0][0] == 0xA0


# --- edit_scroll ---------------------------------------------------------------

@pytest.mark.parametrize("row", [0, 1, 12, 23, 24])
def test_scroll_up_from_a_row(h, row):
    paint(h)
    call(h, "scroll", a=row, carry=False)
    want = ([0xA0 + r for r in range(row)] + [0xA0 + r + 1 for r in range(row, 24)] + [0xA0 + 24])
    assert [r[0] for r in screen(h)] == want
    assert all(len(set(r)) == 1 for r in screen(h))


@pytest.mark.parametrize("row", [0, 1, 12, 23, 24])
def test_scroll_down_from_a_row(h, row):
    paint(h)
    call(h, "scroll", a=row, carry=True)
    want = ([0xA0 + r for r in range(row + 1)] + [0xA0 + r - 1 for r in range(row + 1, 25)])
    assert [r[0] for r in screen(h)] == want
    assert all(len(set(r)) == 1 for r in screen(h))


def test_scroll_touches_nothing_outside_the_screen(h):
    for a in (SCREEN - 1, SCREEN + ROWS * COLS):
        h.mpu.memory[a] = 0x5A
    paint(h)
    for carry in (False, True):
        call(h, "scroll", a=0, carry=carry)
    assert h.mpu.memory[SCREEN - 1] == 0x5A
    assert h.mpu.memory[SCREEN + ROWS * COLS] == 0x5A
