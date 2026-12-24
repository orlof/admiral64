"""Tests for print.asm's screen output: print_value (a string as it is, a
number as its text) and the kernel's own numbers and texts — out_dec_ax,
out_hex_a, kmsg (shell.asm) — which take no object.

Relies on test_screen.py's knowledge of screen RAM layout. We call
print_value with a placed handle and inspect the resulting screen codes.
"""

from __future__ import annotations

import pytest

from conftest import RV
from test_screen import (
    SCREEN_BASE,
    SCREEN_COL_ZP,
    SCREEN_ROW_ZP,
    _screen_offset,
)
from test_str import place_str
from test_int_add import place_int


_PTSC_TABLE = [0x80, 0x00, 0xC0, 0xE0, 0x40, 0xC0, 0x80, 0x80]


def petscii_to_screen_code(b: int) -> int:
    """Mirror screen.asm's full PETSCII → screen-code lookup. Top 3 bits of
    the byte index a fixed offset table; result is `(table[b >> 5] + b) & 0xFF`.
    The single special case is PETSCII $FF (π) → screen $5E (also π).
    Internal storage is PETSCII uppercase ($41-$5A), which the general formula
    maps to screen codes $01-$1A directly (A..Z in the unshifted charset).
    """
    if b == 0xFF:
        return 0x5E
    return (_PTSC_TABLE[b >> 5] + b) & 0xFF


def _screen_codes(text: str) -> list[int]:
    return [petscii_to_screen_code(ord(c)) for c in text]


# --- print_value: a string -----------------------------------------------------

def test_print_str_writes_payload(h):
    h.call("screen_init")
    s = place_str(h, h.scratch, [ord("H"), ord("I")])
    h.rs_push(s)
    h.call("print_value")

    # 'H' → $08, 'I' → $09.
    assert h.mpu.memory[_screen_offset(0, 0)] == 0x08
    assert h.mpu.memory[_screen_offset(0, 1)] == 0x09
    assert h.mpu.memory[SCREEN_COL_ZP] == 2
    assert h.mpu.memory[SCREEN_ROW_ZP] == 0


def test_print_str_empty_string_is_noop(h):
    h.call("screen_init")
    s = place_str(h, h.scratch, [])
    h.rs_push(s)
    h.call("print_value")
    assert h.mpu.memory[SCREEN_COL_ZP] == 0
    assert h.mpu.memory[SCREEN_ROW_ZP] == 0


def test_print_str_with_embedded_newline(h):
    h.call("screen_init")
    # "A\rB" — A at (0,0), CR advances to row 1, B at (1,0).
    s = place_str(h, h.scratch, [ord("A"), 0x0D, ord("B")])
    h.rs_push(s)
    h.call("print_value")
    assert h.mpu.memory[_screen_offset(0, 0)] == 0x01
    assert h.mpu.memory[_screen_offset(1, 0)] == 0x02
    assert h.mpu.memory[SCREEN_ROW_ZP] == 1
    assert h.mpu.memory[SCREEN_COL_ZP] == 1


def test_print_str_consumes_stack_arg(h):
    h.call("screen_init")
    rsp_initial = h.rsp
    s = place_str(h, h.scratch, [ord("X")])
    h.rs_push(s)
    h.call("print_value")
    assert h.rsp == rsp_initial, f"print_value leaked RS: {h.rsp:04X} vs {rsp_initial:04X}"


# --- print_value: an integer ---------------------------------------------------

def test_print_int_renders_decimal(h):
    h.call("screen_init")
    # 1000 → "1000"
    x = place_int(h, h.scratch, [0xE8, 0x03])
    h.rs_push(x)
    h.call("print_value")
    expected = _screen_codes("1000")
    for col, code in enumerate(expected):
        assert h.mpu.memory[_screen_offset(0, col)] == code, f"col {col}"
    assert h.mpu.memory[SCREEN_COL_ZP] == len(expected)


def test_print_int_negative(h):
    h.call("screen_init")
    # -128 → "-128"
    x = place_int(h, h.scratch, [0x80])
    h.rs_push(x)
    h.call("print_value")
    expected = _screen_codes("-128")
    for col, code in enumerate(expected):
        assert h.mpu.memory[_screen_offset(0, col)] == code


def test_print_int_zero(h):
    h.call("screen_init")
    x = place_int(h, h.scratch, [0x00])
    h.rs_push(x)
    h.call("print_value")
    assert h.mpu.memory[_screen_offset(0, 0)] == 0x30  # '0'
    assert h.mpu.memory[SCREEN_COL_ZP] == 1


def test_print_int_consumes_stack_arg(h):
    h.call("screen_init")
    rsp_initial = h.rsp
    x = place_int(h, h.scratch, [0x2A])  # 42
    h.rs_push(x)
    h.call("print_value")
    assert h.rsp == rsp_initial


# --- the kernel's own output: no object, nothing allocated ---------------------

def _text(h, row: int, n: int) -> list[int]:
    return [h.mpu.memory[_screen_offset(row, c)] for c in range(n)]


@pytest.mark.parametrize("n", [0, 7, 10, 99, 100, 255, 256, 1000, 9999, 10000, 32767, 65535])
def test_out_dec_ax(h, n):
    """A:X in decimal through the sink: the boot banner's free bytes, the
    line of an error. No leading zeros, 0 is "0"."""
    h.call("screen_init")
    h.call("out_screen")
    handles = h.read_word(0x20)                      # NEXT_HANDLE: nothing allocates
    h.call("out_dec_ax", a=n & 0xFF, x=n >> 8)
    assert _text(h, 0, len(str(n)) + 1) == _screen_codes(str(n)) + [0x20]
    assert h.mpu.memory[SCREEN_COL_ZP] == len(str(n))
    assert h.read_word(0x20) == handles


@pytest.mark.parametrize("b", [0x00, 0x09, 0x0A, 0x0D, 0x1F, 0x99, 0xA0, 0xFF])
def test_out_hex_a(h, b):
    """A as two upper-case hex digits: an error's code, HEX's digits."""
    h.call("screen_init")
    h.call("out_screen")
    h.call("out_hex_a", a=b)
    assert _text(h, 0, 3) == _screen_codes(f"{b:02X}") + [0x20]


def test_out_dec_ax_goes_where_the_sink_is(h):
    """The digits go through out_char: inside a string builder they are
    collected, not printed."""
    from test_str import read_str
    h.call("screen_init")
    h.call("out_begin")
    h.call("out_dec_ax", a=0x39, x=0x30)             # 12345
    h.call("out_str")
    assert bytes(read_str(h, h.read_word(RV))) == b"12345"
    assert h.mpu.memory[_screen_offset(0, 0)] == 0x20


def test_kmsg_texts(h):
    """kmsg prints one of the kernel's texts up to its NUL and no further."""
    sym = h.sym
    h.call("screen_init")
    h.call("kmsg", x=sym["MSG_SH"])
    assert _text(h, 0, 4) == _screen_codes("?SH") + [0x20]
    assert (h.mpu.memory[SCREEN_ROW_ZP], h.mpu.memory[SCREEN_COL_ZP]) == (1, 0)
    h.call("kmsg", x=sym["MSG_IN"])
    assert _text(h, 1, 5) == _screen_codes(" IN ") + [0x20]
    h.call("kmsg", x=sym["MSG_ERR"])                 # a fresh row first
    assert _text(h, 2, 6) == _screen_codes("?ERR ") + [0x20]


def test_boot_banner(h):
    """The banner as the boot writes it: two texts around the free bytes."""
    sym = h.sym
    h.call("screen_init")
    h.call("out_screen")
    h.call("kmsg", x=sym["MSG_BANNER"])
    h.call("heap_free_ax")
    free = h.mpu.a | (h.mpu.x << 8)
    assert free == h.read_word(0x20) - h.read_word(0x22)       # NEXT_HANDLE - NEXT_DATA
    h.call("out_dec_ax", a=h.mpu.a, x=h.mpu.x)
    h.call("kmsg", x=sym["MSG_FREE"])
    row0 = "     **** COMMODORE 64 ADMIRAL ****"
    row1 = f" 64K RAM SYSTEM  {free} HEAP BYTES FREE"
    assert _text(h, 0, 40) == _screen_codes(row0.ljust(40))
    assert _text(h, 1, 40) == _screen_codes(row1.ljust(40))
    assert (h.mpu.memory[SCREEN_ROW_ZP], h.mpu.memory[SCREEN_COL_ZP]) == (2, 0)
