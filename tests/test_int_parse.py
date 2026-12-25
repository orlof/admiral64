"""Tests for int_parse (decimal, 0x.., 0b..).

int_parse takes a raw byte span (W2 = ptr, A = length, X = the bits a digit:
4 hex, 1 binary, 0 decimal) and produces an INT — a small one as its value
word: the TK_INT / TK_HEX / TK_BIN NUDs and INT("...").
"""

from __future__ import annotations

import random

import pytest

from conftest import RV, W2, TYPE_INT
from test_int_add import H_PTR, H_SIZE, H_TYPE, O_HEADER, O_LEN


def _read_int(h, handle: int) -> int:
    """Read a handle as a small signed integer.

    TYPE_INT is the inline 32-bit value. For boxed types (BOOL, STR, ...) this
    reads the payload bytes as a signed little-endian int — the historical
    behavior many tests rely on (BOOL → 0/1, 1-char STR → its byte value).
    """
    if handle & 1:                        # a small INT: the value is the word
        return h.int_of(handle)
    if h.type_of(handle) == TYPE_INT:
        lo = h.read_word(handle + H_PTR)
        hi = h.read_word(handle + H_SIZE)
        val = lo | (hi << 16)
        if val & 0x8000_0000:
            val -= 0x1_0000_0000
        return val
    obj = h.read_word(handle + H_PTR)
    length = h.read_word(obj + O_LEN)
    payload = bytes(h.read_bytes(obj + O_HEADER, length))
    if not payload:
        return 0
    return int.from_bytes(payload, "little", signed=True)


def _stage_span(h, text: str, addr: int | None = None) -> int:
    """Place raw byte span at addr (default: scratch), set W2 = addr. Returns length."""
    if addr is None:
        addr = h.scratch
    payload = list(text.encode("ascii"))
    for i, b in enumerate(payload):
        h.mpu.memory[addr + i] = b
    h.write_word(W2, addr)
    return len(payload)


_BITS = {"int_parse_dec": 0, "int_parse_hex": 4, "int_parse_bin": 1}


def _parse(h, label: str, text: str) -> int:
    length = _stage_span(h, text)
    h.call("int_parse", a=length, x=_BITS[label])
    return _read_int(h, h.read_word(RV))


# --- int_parse_dec ----------------------------------------------------------

@pytest.mark.parametrize("text,expected", [
    ("0", 0),
    ("1", 1),
    ("9", 9),
    ("10", 10),
    ("99", 99),
    ("100", 100),
    ("255", 255),
    ("256", 256),
    ("1000", 1000),
    ("65535", 65535),
    ("65536", 65536),
    ("123456", 123456),
    ("1000000", 1000000),
    ("16777215", 16777215),       # 2^24 - 1, fits in 3 bytes
    ("16777216", 16777216),       # 2^24, needs 4 bytes
    ("2147483647", 2147483647),   # max int32
])
def test_int_parse_dec(h, text, expected):
    assert _parse(h, "int_parse_dec", text) == expected


def test_int_parse_dec_returns_type_int(h):
    _stage_span(h, "42")
    h.call("int_parse", a=2, x=0)
    handle = h.read_word(RV)
    assert h.type_of(handle) == TYPE_INT
    assert handle == 2 * 42 + 1               # a small INT: the word itself


# --- int_parse_hex ----------------------------------------------------------

@pytest.mark.parametrize("text,expected", [
    ("0X0", 0),
    ("0X1", 1),
    ("0X9", 9),
    ("0XA", 10),
    ("0XF", 15),
    ("0X10", 16),
    ("0XFF", 255),
    ("0X100", 256),
    ("0XDEADBEEF", 0xDEADBEEF - 0x1_0000_0000),  # 32-bit signed: -559038737
    ("0X1A", 26),
    ("0X12345678", 0x12345678),
])
def test_int_parse_hex(h, text, expected):
    assert _parse(h, "int_parse_hex", text) == expected


# --- int_parse_bin ----------------------------------------------------------

@pytest.mark.parametrize("text,expected", [
    ("0B0", 0),
    ("0B1", 1),
    ("0B10", 2),
    ("0B11", 3),
    ("0B101", 5),
    ("0B11111111", 255),
    ("0B100000000", 256),
    ("0B1010", 10),
    ("0B1111111111111111", 65535),
])
def test_int_parse_bin(h, text, expected):
    assert _parse(h, "int_parse_bin", text) == expected


# --- the loop against a model ------------------------------------------------

def _raw(h, text: str, bits: int):
    """int_parse up to its allocation, from a dirty register file.
    Returns (the value in B0..B3, cycles)."""
    for i, b in enumerate(text.encode("ascii")):
        h.mpu.memory[h.scratch + i] = b
    h.mpu.memory[h.scratch + len(text)] = 0x39           # a digit past the span
    m = h.mpu
    m.memory[0x10:0x20] = [0xEE] * 16                    # W0..W3, B0..B7
    h.write_word(W2, h.scratch)
    m.a, m.x, m.y = len(text), bits, 0x77
    m.pc = h.sym["int_parse"]
    stop, c0 = h.sym["alloc_int_b0"], m.processorCycles
    for _ in range(100_000):
        if m.pc == stop:
            break
        m.step()
    else:
        raise AssertionError(f"{text}: never reached alloc_int_b0")
    return int.from_bytes(bytes(m.memory[0x18:0x1C]), "little"), m.processorCycles - c0


def test_int_parse_model(h):
    """Every base against Python: the one-byte multiply's edge (25 / 26, 259 /
    260), leading zeros, carries into every byte, wrapping mod 2^32. The
    register file is dirty at entry, and W0..W3, B6, B7 and S come back as
    they were (INT keeps its sign flag in B6)."""
    rnd = random.Random(1)
    cases = [(0, str(v)) for v in list(range(300)) + [
        2599, 2600, 16383, 16384, 65535, 65536, 16777215, 16777216, 2147483647,
        2147483648, 4294967295, 4294967296, 99999999999]]
    cases += [(0, "0" * k + str(rnd.randrange(10 ** rnd.randrange(1, 12))))
              for k in range(4) for _ in range(60)]
    cases += [(4, "0X%X" % rnd.randrange(16 ** rnd.randrange(1, 10))) for _ in range(300)]
    cases += [(1, "0B" + bin(rnd.randrange(2 ** rnd.randrange(1, 34)))[2:]) for _ in range(150)]
    for bits, text in cases:
        sp = h.mpu.sp
        value, _ = _raw(h, text, bits)
        assert value == int(text, {0: 10, 4: 16, 1: 2}[bits]) % 2**32, text
        m = h.mpu.memory
        assert h.mpu.sp == sp, text
        assert h.read_word(W2) == h.scratch, text
        assert bytes(m[0x10:0x14]) + bytes(m[0x16:0x18]) + bytes(m[0x1E:0x20]) == b"\xEE" * 8, text


def test_int_parse_first_digit_costs_no_multiply(h):
    """A one-digit literal is the setup and one digit; a second digit of a
    decimal is the one-byte multiply."""
    assert _raw(h, "7", 0)[1] <= 60
    assert _raw(h, "0XF", 4)[1] <= 62
    assert _raw(h, "42", 0)[1] <= 130
    assert _raw(h, "255", 0)[1] <= 200


@pytest.mark.parametrize("text,value", [
    ("16383", 16383), ("16384", 16384), ("0X3FFF", 16383), ("0X4000", 16384),
    ("0B11111111111111", 16383), ("0B100000000000000", 16384), ("4294967295", -1),
])
def test_int_parse_picks_the_form_by_the_value(h, text, value):
    """Up to 16383 the result is the value word, past it a handle — and a
    literal that wraps to -1 is the small -1."""
    bits = 4 if text[:2] == "0X" else 1 if text[:2] == "0B" else 0
    length = _stage_span(h, text)
    h.call("int_parse", a=length, x=bits)
    word = h.read_word(RV)
    assert h.int_of(word) == value
    if -16384 <= value <= 16383:
        assert word == h.int_word(value)
    else:
        assert word & 1 == 0 and h.type_of(word) == TYPE_INT


@pytest.mark.parametrize("src", ["X=0X\n", "X=0B\n", "X=0X+5\n", "X=0XG\n", "X=0B2\n"])
def test_prefix_without_digits_is_a_lexer_error(h, src):
    """`0X` and `0B` are no numbers (they used to read as 0)."""
    from test_regressions import err
    assert err(h, src) == 0x04                           # ERR_LEX
