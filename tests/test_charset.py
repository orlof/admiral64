"""The two character sets (2026-12): upper case + graphics, lower + upper case.

The model is the C64's own. The character set is one bit — bit 1 of $D018 —
and nothing else in the kernel knows it: a byte is the same byte in both sets,
only the glyph differs. The letters are PETSCII's: $41-$5A unshifted (what the
keyboard types, what the keywords are made of), $C1-$DA shifted (graphics in
the first set, upper case in the second).

  * the bit: the KERNAL's SCNKEY flips it on SHIFT+C= (not simulated here),
    `PRINT CHR(14)` / `CHR(142)` set and clear it, and `view_apply` carries it
    over in both views instead of writing a fixed character set
  * the line editor takes the shifted letters and the graphics
  * shifted letters are data: fine in a string, `ERR_LEX` outside one
  * `UPPER` / `LOWER` / `ISALPHA` go by the PETSCII letters
"""

from __future__ import annotations

import pytest

import test_parser as tp
from conftest import ERROR_CODE_ZP, mem, run_src, scr
from test_console import describe
from test_lineedit import SCREEN_BASE, _drive_read_line, _line
from test_str import place_str

D018 = 0xD018
ERR_LEX = 0x04


def run_raw(h, src: bytes, expect_panic=False):
    """parser_eval over raw source bytes (run_src takes ASCII only)."""
    h.rs_push(place_str(h, h.scratch, list(src)))
    h.call("parser_eval", max_steps=15_000_000, expect_panic=expect_panic)


# --- the bit survives every change of view -----------------------------------

@pytest.mark.parametrize("before,after", [
    (0x15, 0x15), (0x17, 0x17),          # text → text
    (0x78, 0x15), (0x7A, 0x17),          # bitmap → text
])
def test_text_view_keeps_the_character_set(h, before, after):
    h.mpu.memory[D018] = before
    h.call("view_apply", a=0)
    assert h.mpu.memory[D018] == after


@pytest.mark.parametrize("before,after", [
    (0x15, 0x78), (0x17, 0x7A),          # text → bitmap
    (0x78, 0x78), (0x7A, 0x7A),          # bitmap → bitmap (a stale view)
])
def test_bitmap_view_keeps_the_character_set(h, before, after):
    describe(h)
    h.mpu.memory[D018] = before
    h.call("view_apply", a=1)
    assert h.mpu.memory[D018] == after


def test_a_round_trip_through_the_bitmap_keeps_lower_case(h):
    describe(h)
    h.mpu.memory[D018] = 0x17
    h.call("view_apply", a=1)
    h.call("view_apply", a=0)
    assert h.mpu.memory[D018] == 0x17


def test_a_warm_boot_keeps_the_character_set(h):
    """screen_init (BITMAP()'s warm boot) goes through view_apply."""
    h.mpu.memory[D018] = 0x17
    h.call("screen_init", max_steps=200_000)
    assert h.mpu.memory[D018] == 0x17 and mem(h, "VIC_ON") == 0


# --- CHR(14) / CHR(142) -------------------------------------------------------

def test_chr_14_selects_lower_case_and_142_upper(h):
    m = h.mpu.memory
    m[D018] = 0x15
    run_src(h, "PRINT CHR(14)\n")
    assert m[D018] == 0x17
    run_src(h, "PRINT CHR(14)\n")                        # set, not toggled
    assert m[D018] == 0x17
    run_src(h, "PRINT CHR(142)\n")
    assert m[D018] == 0x15
    run_src(h, "PRINT CHR(142)\n")
    assert m[D018] == 0x15


def test_the_control_codes_write_no_cell_and_keep_the_bank(h):
    m = h.mpu.memory
    m[D018] = 0x15
    bank = m[0x01]
    run_src(h, 'PRINT CHR(14)+"A"+CHR(142)+"B"+CHR(14)\n')
    assert (scr(h, 0, 0), scr(h, 1, 0), scr(h, 2, 0)) == (0x01, 0x02, 0x00)
    assert m[D018] == 0x17 and m[0x01] == bank


def test_the_control_codes_leave_the_bitmap_view_alone(h):
    """Under the bitmap only the (ignored) character-set bit moves."""
    m = h.mpu.memory
    m[D018] = 0x78
    run_src(h, "PRINT CHR(14)\n")
    assert m[D018] == 0x7A
    run_src(h, "PRINT CHR(142)\n")
    assert m[D018] == 0x78


# --- the line editor ----------------------------------------------------------

def test_line_editor_takes_shifted_letters(h):
    """SHIFT + letter is $C1-$DA from the KERNAL; its cell is screen code
    $41-$5A — an upper-case letter in the lower + upper character set."""
    keys = [0x48, 0xC5, 0xCC, 0xCC, 0xCF]
    _drive_read_line(h, keys)
    assert _line(h) == bytes(keys)
    cells = bytes(h.mpu.memory[SCREEN_BASE + 1:SCREEN_BASE + 6])
    assert cells == bytes([0x08, 0x45, 0x4C, 0x4C, 0x4F])


def test_line_editor_takes_graphics_and_pi(h):
    keys = [0xA1, 0xBF, 0xC0, 0xDB, 0xFE, 0xFF]
    _drive_read_line(h, keys)
    assert _line(h) == bytes(keys)


def test_line_editor_still_drops_control_codes(h):
    _drive_read_line(h, [0x41, 0x0E, 0x7F, 0x80, 0x8E, 0x9F, 0x42])
    assert _line(h) == b"AB"


# --- shifted letters in a source ----------------------------------------------

def test_shifted_letters_are_data_in_a_string(h):
    run_raw(h, b'A="H\xC5\xCC\xCC\xCF"\nPRINT LEN(A),ORD(A[1]),A\n')
    row = bytes(h.mpu.memory[SCREEN_BASE:SCREEN_BASE + 11])
    assert row == bytes([0x35, 0x20, 0x31, 0x39, 0x37, 0x20, 0x08, 0x45, 0x4C, 0x4C, 0x4F])


def test_a_shifted_letter_outside_a_string_is_a_lex_error(h):
    """Upper-case code in the lower + upper set — BASIC's ?SYNTAX ERROR."""
    run_raw(h, b"P\xD2INT 1\n", expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == ERR_LEX


# --- UPPER / LOWER / ISALPHA ----------------------------------------------------

def _upper(c):
    return c | 0x80 if 0x41 <= c <= 0x5A else c


def _lower(c):
    return c & 0x7F if 0xC1 <= c <= 0xDA else c


_EDGES = [0x20, 0x30, 0x40, 0x41, 0x4D, 0x5A, 0x5B, 0x60, 0x61, 0x7A, 0x7B,
          0xA1, 0xC0, 0xC1, 0xCD, 0xDA, 0xDB, 0xE1, 0xFF]


@pytest.mark.parametrize("c", _EDGES)
def test_upper_and_lower_go_by_the_petscii_letters(h, c):
    lit = f'"\\x{c:02X}"'
    got = tp._eval(h, f"ORD({lit}.UPPER())*256+ORD({lit}.LOWER())")
    assert (got >> 8, got & 0xFF) == (_upper(c), _lower(c))


@pytest.mark.parametrize("c", _EDGES)
def test_isalpha_goes_by_the_petscii_letters(h, c):
    want = 0x41 <= c <= 0x5A or 0xC1 <= c <= 0xDA
    assert tp._eval_bool(h, f'"\\x{c:02X}".ISALPHA()') is want


def test_upper_then_lower_is_the_unshifted_text(h):
    src = '"H\\xC5LLO, W\\xCFRLD 1".UPPER().LOWER()'
    assert tp._eval_str(h, src) == b"HELLO, WORLD 1"


def test_case_methods_do_not_read_the_character_set(h):
    """The result is data: the same under either set."""
    m = h.mpu.memory
    got = []
    for d018 in (0x15, 0x17):
        m[D018] = d018
        got.append(tp._eval_str(h, '"AB\\xC3".UPPER()+"AB\\xC3".LOWER()'))
        assert m[D018] == d018
    assert got[0] == got[1] == b"\xC1\xC2\xC3ABC"
