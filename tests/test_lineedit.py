"""Tests for the line editor — `ledit_read` (lineedit.asm), what INPUT runs.

Drives the routine by intercepting `kbd_getchar` from Python. Each test
defines a sequence of PETSCII bytes the "user typed"; the driver injects them
one per `kbd_getchar` call and runs the MPU until `ledit_read` returns.

The editor has no cells of its own: the line lies in the LEDIT_ROOM bytes its
caller carved from FS, the state in the register file (B0 = the length, B1 =
the cursor, ...; W1 = the history list). The driver sets that up the way
builtin_input does and the tests read the line back from where it was.

Driving via the kbd_getchar entry address (rather than calling the line
editor and stepping the keyboard helper for real) lets each test run in a
few thousand instructions without involving KERNAL_GETIN's spin loop.
"""

from __future__ import annotations

import pytest

from conftest import ERROR_CODE_ZP, FSP_ZP
from test_str import place_str
from test_list import place_list

# PETSCII control bytes used by the editor.
PET_RETURN = 0x0D
PET_DOWN = 0x11
PET_HOME = 0x13
PET_DEL = 0x14
PET_RIGHT = 0x1D
PET_UP = 0x91
PET_SHIFT_HOME = 0x93
PET_INS = 0x94
PET_LEFT = 0x9D
PET_SHIFT_SPACE = 0xA0

SCREEN_BASE = 0x0400
SCREEN_ROW_ZP = 0x33
SCREEN_COL_ZP = 0x34

# lineedit.asm / defs.asm
LEDIT_CAP = 64
LEDIT_ROOM = 2 * LEDIT_CAP
W1_ZP = 0x12                      # the history list's handle
LE_LEN, LE_POS, LE_SHIFT = 0x18, 0x19, 0x1A      # B0, B1, B2


def _place_history(h, entries: list[bytes], base_off: int = 0x200) -> int:
    """Hand-place `entries` as TYPE_STRs plus a TYPE_LIST of them in the
    scratch window; return the list handle (what INPUT's 2nd arg would be)."""
    addr = h.scratch + base_off
    handles = []
    for e in entries:
        handles.append(place_str(h, addr, list(e)))
        addr += (10 + len(e) + 15) & ~15          # handle 8 + O_HEADER 2 + bytes
    return place_list(h, addr, handles)


def _drive_read_line(h, keys: list[int], anchor_row: int = 0,
                     max_steps: int = 2_000_000, hist: list[bytes] | None = None,
                     hist_handle: int | None = None, on_key=None,
                     col: int = 1) -> None:
    """Call `ledit_read`, intercepting `kbd_getchar` to feed `keys`.

    `kbd_getchar` is replaced with a Python hook: the next byte from `keys`
    is loaded into A, the JSR return address is popped off the HW stack,
    and execution resumes at the instruction after the JSR. When `keys` is
    exhausted the driver injects $0D so the routine terminates cleanly.

    The harness pre-arms the state the way builtin_input does after it has
    printed a `>` prompt: the cursor at (anchor_row, col), LEDIT_ROOM bytes
    carved from FS, the history list's handle in W1.

    `hist` (list of byte strings, oldest first) is placed as a TYPE_LIST of
    TYPE_STRs; `hist_handle` passes a raw handle instead (0 = no history).
    `on_key(idx)` runs before each fed key (idx = 0-based key number).

    Afterwards `h.le_buf` is where the line is, `h.le_pos` where the cursor
    was when RETURN came (RETURN itself moves it to the end of the line),
    `h.le_shift` the sideways scroll at that moment.
    """
    sym = h.sym
    if hist_handle is None:
        hist_handle = _place_history(h, hist) if hist else 0
    fsp0 = h.read_word(FSP_ZP)
    fsp = (fsp0 - LEDIT_ROOM) & 0xFFFF
    h.write_word(FSP_ZP, fsp)
    h.le_buf = fsp
    h.write_word(W1_ZP, hist_handle)
    h.mpu.memory[SCREEN_ROW_ZP] = anchor_row
    h.mpu.memory[SCREEN_COL_ZP] = col
    # The prompt's last cell (col - 1), which the editor restores when the
    # view is not scrolled.
    if col:
        h.mpu.memory[0x0400 + anchor_row * 40 + col - 1] = 0x3E   # '>'  screencode

    sentinel = 0xFFFE
    h.mpu.memory[0x0100 + h.mpu.sp] = (sentinel >> 8) & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = sentinel & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = sym["ledit_read"]

    panic_pc = sym.get("error_handler", -1)
    kbd_pc = sym["kbd_getchar"]
    feed = list(keys) + [PET_RETURN]
    idx = 0

    for _ in range(max_steps):
        pc = h.mpu.pc
        if pc == sentinel + 1:
            assert h.read_word(FSP_ZP) == fsp, "ledit_read moved FSP"
            assert h.mpu.a == h.mpu.memory[LE_LEN], "A is the line's length"
            h.write_word(FSP_ZP, fsp0)         # give the room back
            return
        if pc == panic_pc:
            h.write_word(FSP_ZP, fsp0)
            raise AssertionError(
                f"ledit_read() panicked with ERROR_CODE="
                f"${h.mpu.memory[ERROR_CODE_ZP]:02X}"
            )
        if pc == kbd_pc:
            if on_key is not None:
                on_key(idx)
            byte = feed[idx] if idx < len(feed) else PET_RETURN
            if idx >= len(feed) - 1:           # the closing RETURN
                h.le_pos = h.mpu.memory[LE_POS]
                h.le_shift = h.mpu.memory[LE_SHIFT]
            if idx < len(feed):
                idx += 1
            h.mpu.a = byte & 0xFF
            sp = h.mpu.sp
            lo = h.mpu.memory[0x0100 + ((sp + 1) & 0xFF)]
            hi = h.mpu.memory[0x0100 + ((sp + 2) & 0xFF)]
            h.mpu.sp = (sp + 2) & 0xFF
            h.mpu.pc = (((hi << 8) | lo) + 1) & 0xFFFF
            continue
        h.mpu.step()
    raise TimeoutError(
        f"ledit_read did not return within {max_steps} steps "
        f"(pc=${h.mpu.pc:04X}, fed {idx}/{len(feed)})"
    )


def _line(h) -> bytes:
    """The line `ledit_read` returned."""
    n = h.mpu.memory[LE_LEN]
    return bytes(h.mpu.memory[h.le_buf + i] for i in range(n))


def _len(h) -> int:
    return h.mpu.memory[LE_LEN]


def _pos(h) -> int:
    """The cursor when RETURN was pressed."""
    return h.le_pos


def _row(h, row: int = 0) -> bytes:
    return bytes(h.mpu.memory[SCREEN_BASE + row * 40:SCREEN_BASE + row * 40 + 40])


# --- basic typing ------------------------------------------------------------

def test_empty_line_returns_immediately(h):
    """RETURN with no input → empty buffer."""
    _drive_read_line(h, [])
    assert _len(h) == 0
    assert _line(h) == b""


def test_typing_appends_to_buffer(h):
    _drive_read_line(h, [ord(c) for c in "hi"])
    assert _line(h) == b"hi"
    assert _len(h) == 2


def test_keyboard_bytes_pass_through_unchanged(h):
    """Internal storage is PETSCII uppercase ($41-$5A), which is exactly what
    the keyboard produces in the default unshifted mode. The line reader does
    no case fold — bytes pass through verbatim."""
    _drive_read_line(h, [ord(c) for c in "PrInT 1"])
    assert _line(h) == b"PrInT 1"


def test_shift_space_normalizes_to_plain_space(h):
    """VICE keymaps occasionally emit $A0 (shift-space) when modifiers drag."""
    _drive_read_line(h, [ord("a"), PET_SHIFT_SPACE, ord("b")])
    assert _line(h) == b"a b"


def test_non_printable_chars_dropped(h):
    """$00..$1F (except the editing keys we handle) and $7F..$9F (non-cursor)
    bytes must not enter the buffer."""
    _drive_read_line(h, [ord("a"), 0x05, 0x7F, 0x80, ord("b")])
    assert _line(h) == b"ab"


def test_buffer_full_drops_extra_chars(h):
    """LEDIT_CAP = 64; extra chars beyond that are silently dropped."""
    keys = [ord("x")] * 80
    _drive_read_line(h, keys)
    assert _len(h) == 64
    assert _line(h) == b"x" * 64


# --- backspace / delete ------------------------------------------------------

def test_backspace_at_end(h):
    _drive_read_line(h, [ord("a"), ord("b"), ord("c"), PET_DEL])
    assert _line(h) == b"ab"
    assert _pos(h) == 2


def test_backspace_at_start_is_noop(h):
    _drive_read_line(h, [PET_DEL, ord("x")])
    assert _line(h) == b"x"


def test_backspace_mid_line(h):
    """Move cursor left twice (`abcd|` → `ab|cd`), backspace deletes the `b`."""
    _drive_read_line(h, [
        ord("a"), ord("b"), ord("c"), ord("d"),
        PET_LEFT, PET_LEFT,
        PET_DEL,
    ])
    assert _line(h) == b"acd"
    assert _pos(h) == 1


# --- cursor navigation -------------------------------------------------------

def test_left_clamps_at_zero(h):
    _drive_read_line(h, [ord("x"), PET_LEFT, PET_LEFT, PET_LEFT])
    assert _pos(h) == 0


def test_right_clamps_at_len(h):
    _drive_read_line(h, [ord("x"), ord("y"), PET_RIGHT, PET_RIGHT])
    # Already at end after typing; RIGHT should be no-op.
    assert _pos(h) == 2


def test_home_jumps_to_zero(h):
    _drive_read_line(h, [ord("a"), ord("b"), ord("c"), PET_HOME])
    assert _pos(h) == 0


def test_shift_home_jumps_to_end(h):
    _drive_read_line(h, [
        ord("a"), ord("b"), ord("c"),
        PET_HOME,                       # pos = 0
        PET_SHIFT_HOME,                 # pos = len
    ])
    assert _pos(h) == 3


def test_finish_parks_cursor_at_end(h):
    """RETURN must position SCREEN_COL = 1 + len even if user finished
    mid-line, so the caller's `$0D` lands past the typed text."""
    _drive_read_line(h, [
        ord("a"), ord("b"), ord("c"),
        PET_LEFT, PET_LEFT,             # finish with pos=1
    ])
    assert h.mpu.memory[SCREEN_COL_ZP] == 4   # 1 (anchor) + 3 (len)


# --- mid-line insert ---------------------------------------------------------

def test_typing_mid_line_inserts(h):
    """`ABC` then HOME then RIGHT then `X` → `AXBC`."""
    _drive_read_line(h, [
        ord("A"), ord("B"), ord("C"),
        PET_HOME, PET_RIGHT,            # pos = 1
        ord("X"),
    ])
    assert _line(h) == b"AXBC"
    assert _pos(h) == 2


def test_insert_blank_opens_hole(h):
    """SHIFT-INST inserts a space and leaves the cursor put — so the next
    typed char overwrites the blank from the user's perspective."""
    _drive_read_line(h, [
        ord("a"), ord("b"),
        PET_HOME,                        # pos = 0
        PET_INS,                         # blank inserted at pos 0; pos still 0
    ])
    assert _line(h) == b" ab"
    assert _pos(h) == 0


def test_insert_blank_at_end(h):
    _drive_read_line(h, [
        ord("a"), ord("b"),              # pos = 2 = len
        PET_INS,
    ])
    assert _line(h) == b"ab "
    assert _pos(h) == 2


def test_insert_blank_full_buffer_noop(h):
    keys = [ord("x")] * 64 + [PET_HOME, PET_INS]
    _drive_read_line(h, keys)
    assert _len(h) == 64
    assert _line(h) == b"x" * 64


# --- redraw / screen contents -------------------------------------------------

def test_redraw_paints_buffer(h):
    """After typing, screen row 0 col 1.. should hold the screen-codes for
    the buffer. A trailing space pads col len+1."""
    _drive_read_line(h, [ord("H"), ord("I")])
    # PETSCII $48/$49 → screen-codes $08/$09 via petscii_to_screen_code's
    # general octant table.
    assert h.mpu.memory[SCREEN_BASE + 1] == 0x08    # 'H'
    assert h.mpu.memory[SCREEN_BASE + 2] == 0x09    # 'I'
    assert h.mpu.memory[SCREEN_BASE + 3] == 0x20    # trailing pad


def test_delete_erases_trailing_cell(h):
    """A delete at the end of the line must blank the cell where the
    deleted char used to be, not leave the old glyph behind."""
    _drive_read_line(h, [ord("A"), ord("B"), ord("C"), PET_DEL])
    # 'A','B' remain at cols 1,2; col 3 must be the trailing pad ($20),
    # NOT the old 'C' screen-code.
    assert h.mpu.memory[SCREEN_BASE + 1] == 0x01    # 'A'
    assert h.mpu.memory[SCREEN_BASE + 2] == 0x02    # 'B'
    assert h.mpu.memory[SCREEN_BASE + 3] == 0x20    # erased


def test_redraw_clears_to_end_of_row(h):
    """After a shorter line replaces a longer one (history recall, repeated
    backspace, etc.), the entire tail of the row must be blanked — not just
    one cell past `len`. Otherwise `UP` onto a short entry leaves the old
    line's tail visible past the new content."""
    # First drive: type a 6-char line. screen row 0 ends up holding the
    # screen-codes for 'A'..'F' at cols 1..6.
    _drive_read_line(h, [ord(c) for c in "ABCDEF"])
    assert h.mpu.memory[SCREEN_BASE + 4] == 0x04    # 'D'
    assert h.mpu.memory[SCREEN_BASE + 6] == 0x06    # 'F'

    # Second drive on the same anchor row with a shorter history entry — UP
    # recalls "XYZ", redraw must blank cells 4..39 even though only cells
    # 4..6 held stale glyphs.
    _drive_read_line(h, [PET_UP], hist=[b"XYZ"])
    assert h.mpu.memory[SCREEN_BASE + 1] == 0x18    # 'X'
    assert h.mpu.memory[SCREEN_BASE + 2] == 0x19    # 'Y'
    assert h.mpu.memory[SCREEN_BASE + 3] == 0x1A    # 'Z'
    # Critical: the trailing 'D','E','F' must be erased.
    assert h.mpu.memory[SCREEN_BASE + 4] == 0x20
    assert h.mpu.memory[SCREEN_BASE + 5] == 0x20
    assert h.mpu.memory[SCREEN_BASE + 6] == 0x20


# --- history -----------------------------------------------------------------

def test_history_no_list_up_is_noop(h):
    """INPUT without a history list (W1 = 0): UP/DOWN do nothing."""
    _drive_read_line(h, [PET_UP, PET_UP, PET_DOWN, ord("a")])
    assert _line(h) == b"a"


def test_history_up_recalls_newest(h):
    _drive_read_line(h, [PET_UP], hist=[b"first", b"second"])
    assert _line(h) == b"second"
    assert _pos(h) == 6                   # cursor at end of recalled line


def test_history_up_then_up_walks_older(h):
    _drive_read_line(h, [PET_UP, PET_UP], hist=[b"older", b"newer"])
    assert _line(h) == b"older"


def test_history_up_clamps_at_oldest(h):
    """Extra UPs after only two entries should not crash or wrap."""
    _drive_read_line(h, [PET_UP, PET_UP, PET_UP, PET_UP], hist=[b"a", b"b"])
    assert _line(h) == b"a"               # still at oldest


def test_history_down_returns_to_empty(h):
    """UP into history then DOWN past it: back at the line being typed —
    empty here."""
    _drive_read_line(h, [PET_UP, PET_DOWN], hist=[b"hello"])
    assert _len(h) == 0


def test_history_keeps_the_line_being_typed(h):
    """UP leaves the line being typed for the history; DOWN back to depth 0
    brings it back as it was — however far the walk went, and whatever was
    done to a recalled line meanwhile."""
    hist = [b"older entry", b"new"]
    _drive_read_line(h, [ord(c) for c in "DRAFT"] + [PET_UP, PET_DOWN], hist=hist)
    assert _line(h) == b"DRAFT" and _pos(h) == 5
    _drive_read_line(h, [ord(c) for c in "DRAFT"] +
                     [PET_UP, PET_UP, ord("!"), PET_DOWN, PET_DOWN], hist=hist)
    assert _line(h) == b"DRAFT"
    # ... and it can be left again: the kept copy is taken anew each time.
    _drive_read_line(h, [ord("A"), PET_UP, PET_DOWN, ord("B"), PET_UP, PET_DOWN],
                     hist=hist)
    assert _line(h) == b"AB"
    # A full line is kept whole.
    _drive_read_line(h, [ord("x")] * 64 + [PET_UP, PET_DOWN], hist=hist)
    assert _line(h) == b"x" * 64


def test_history_recall_survives_the_kept_line(h):
    """The kept line lies next to the line in the same room: recalling a
    full-length entry must not run into it, nor the other way round."""
    long = bytes(0x41 + i % 26 for i in range(64))
    _drive_read_line(h, [ord("y")] * 64 + [PET_UP], hist=[long])
    assert _line(h) == long
    _drive_read_line(h, [ord("y")] * 64 + [PET_UP, PET_DOWN], hist=[long])
    assert _line(h) == b"y" * 64


def test_history_depth_is_the_list_length(h):
    """No ring any more: five entries, five UPs reach the first one."""
    hist = [b"one", b"two", b"three", b"four", b"five"]
    _drive_read_line(h, [PET_UP] * 5, hist=hist)
    assert _line(h) == b"one"
    _drive_read_line(h, [PET_UP] * 3, hist=hist)
    assert _line(h) == b"three"


def test_history_then_edit(h):
    """Recall a line, then append to it — recalled buffer must be writable."""
    _drive_read_line(h, [PET_UP, ord("d")], hist=[b"abc"])
    assert _line(h) == b"abcd"


def test_history_long_entry_is_truncated(h):
    """An entry longer than the 64-byte line buffer is clamped on recall."""
    _drive_read_line(h, [PET_UP], hist=[bytes(range(0x41, 0x41 + 26)) * 3])
    assert _len(h) == 64
    assert _line(h) == (bytes(range(0x41, 0x41 + 26)) * 3)[:64]


def test_history_empty_list_up_is_noop(h):
    """A list with no entries behaves like no list."""
    lst = place_list(h, h.scratch + 0x200, [])
    _drive_read_line(h, [PET_UP, ord("z")], hist_handle=lst)
    assert _line(h) == b"z"


def test_history_must_be_a_list(h):
    """The history argument is checked once, by INPUT itself — the editor
    takes the handle as a list."""
    handle = place_str(h, h.scratch, list(b'INPUT(">", "NOT A LIST")'))
    h.rs_push(handle)
    with pytest.raises(Exception):
        h.call("parser_eval", max_steps=2_000_000)
    assert h.mpu.memory[ERROR_CODE_ZP] == 0x05                 # ERR_TYPE


def test_history_non_str_entry_panics_on_recall(h):
    inner = place_list(h, h.scratch + 0x200, [])
    lst = place_list(h, h.scratch + 0x240, [inner])
    with pytest.raises(AssertionError):
        _drive_read_line(h, [PET_UP], hist_handle=lst)


def test_history_survives_a_move_between_keys(h):
    """The editor re-derefs the list handle on every recall: moving the list
    object and an entry (as a compacting GC would, handles stay put) between
    two UPs must still recall the right text."""
    H_PTR = 0                                  # defs.asm: handle bytes 0-1
    hist = [b"older", b"newer"]
    lst = _place_history(h, hist)
    obj = h.read_word(lst + H_PTR)
    n = h.read_word(obj)                       # O_LEN
    size = 2 + 2 * n
    first = h.read_word(obj + 2)               # entry 0 handle
    first_obj = h.read_word(first + H_PTR)
    first_size = 2 + h.read_word(first_obj)

    def move(idx):
        if idx != 1:
            return
        # Relocate the list object and the first entry's bytes.
        dst = h.scratch + 0x600
        for i in range(size):
            h.mpu.memory[dst + i] = h.mpu.memory[obj + i]
            h.mpu.memory[obj + i] = 0xEE
        h.write_word(lst + H_PTR, dst)
        dst2 = h.scratch + 0x700
        for i in range(first_size):
            h.mpu.memory[dst2 + i] = h.mpu.memory[first_obj + i]
            h.mpu.memory[first_obj + i] = 0xEE
        h.write_word(first + H_PTR, dst2)

    _drive_read_line(h, [PET_UP, PET_UP], hist_handle=lst, on_key=move)
    assert _line(h) == b"older"


def test_history_view_resets_on_new_line(h):
    """The history depth is the editor's own, per call: the next read's UP
    starts from the newest, not from wherever the previous walk left off."""
    hist = [b"one", b"two"]

    # First read: walk back to "one", finish.
    _drive_read_line(h, [PET_UP, PET_UP], hist=hist)
    assert _line(h) == b"one"

    # Second read: a single UP should land on "two", not deeper.
    _drive_read_line(h, [PET_UP], hist=hist)
    assert _line(h) == b"two"


# --- sideways scroll ----------------------------------------------------------

def _codes(txt: bytes) -> bytes:
    """Screen codes of upper-case PETSCII text."""
    return bytes(c - 0x40 if 0x40 <= c < 0x60 else c for c in txt)


def test_long_line_scrolls_sideways(h):
    """A line longer than the row scrolls: the cursor stays on the row, the
    cell before the text shows `<` while something is off to the left."""
    txt = bytes(0x41 + i % 26 for i in range(50))
    _drive_read_line(h, list(txt))
    assert _line(h) == txt
    assert h.mpu.memory[SCREEN_COL_ZP] == 39
    row = _row(h)
    assert row[0] == 0x3C                                   # '<'
    assert row[1:39] == _codes(txt[12:50]) and row[39] == 0x20   # 38 bytes + the cursor's cell
    assert h.le_shift == 12


def test_scroll_follows_the_cursor_back(h):
    """HOME on a scrolled line: the view returns to the start and the
    prompt's last cell is back."""
    txt = bytes(0x41 + i % 26 for i in range(50))
    _drive_read_line(h, list(txt) + [PET_HOME])
    assert _pos(h) == 0 and h.le_shift == 0
    # (RETURN then moved the cursor to the end: the row is scrolled again.)
    assert _row(h)[0] == 0x3C
    _drive_read_line(h, list(txt[:30]) + [PET_HOME])
    row = _row(h)
    assert row[0] == 0x3E and row[1:31] == _codes(txt[:30])  # '>' again
    assert all(c == 0x20 for c in row[31:])


def test_short_recall_after_a_scrolled_line_is_shown(h):
    """A recalled line starts at the view's start: after a line that was
    scrolled far to the right a short entry must not be left off-screen
    behind the `<`."""
    txt = bytes(0x41 + i % 26 for i in range(60))
    _drive_read_line(h, list(txt) + [PET_UP], hist=[b"SHORT"])
    assert _line(h) == b"SHORT" and h.le_shift == 0
    row = _row(h)
    assert row[0] == 0x3E and row[1:6] == _codes(b"SHORT")
    assert all(c == 0x20 for c in row[6:])


@pytest.mark.parametrize("col", [0, 1, 7, 38, 39])
def test_text_may_start_at_any_column(h, col):
    """The text starts where the cursor stood. Column 0: no prompt cell to
    keep. Near the right edge: one or two columns of view."""
    txt = b"ABCDEFGHIJ"
    for c in range(40):
        h.mpu.memory[SCREEN_BASE + c] = 0x2A                # '*' everywhere
    _drive_read_line(h, list(txt), col=col)
    assert _line(h) == txt
    row = _row(h)
    width = 40 - col
    assert all(c == 0x2A for c in row[:max(col - 1, 0)])    # left of the prompt: untouched
    shift = max(0, len(txt) - (width - 1))
    assert h.le_shift == shift
    shown = _codes(txt[shift:shift + width])
    assert row[col:col + len(shown)] == shown
    assert all(c == 0x20 for c in row[col + len(shown):])
    assert h.mpu.memory[SCREEN_COL_ZP] == col + len(txt) - shift


# --- nothing of it is global ---------------------------------------------------

def test_editor_has_no_fixed_cells(h):
    """The line and the editor's state used to be fixed cells swapped on
    every task switch. They are on FS and in the register file now."""
    assert not [n for n in h.sym if n.startswith("repl_")]
    before = bytes(h.mpu.memory[0x033C:0x037C])             # the old repl_line_buf (from
                                                            # $0376: t_blk, set at boot)
    _drive_read_line(h, [ord(c) for c in "SOME TEXT"] + [PET_UP], hist=[b"ENTRY"])
    assert bytes(h.mpu.memory[0x033C:0x037C]) == before
