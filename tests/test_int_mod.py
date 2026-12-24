"""Tests for int_mod — signed integer remainder, floored like Python's `%`.

a % b == a - floor(a / b) * b: the remainder has the sign of the divisor
(the float `%` follows the same rule).
"""

from __future__ import annotations

from conftest import RV
from test_int_add import place_int, read_int


def run_mod(h, a_bytes: list[int], b_bytes: list[int]) -> list[int]:
    rsp_initial = h.rsp
    a = place_int(h, h.scratch, a_bytes)
    b = place_int(h, h.scratch + 0x500, b_bytes)
    h.rs_push(a)
    h.rs_push(b)
    h.call("int_mod")
    assert h.rsp == rsp_initial
    return read_int(h, h.read_word(RV))


# --- zero dividend -----------------------------------------------------------

def test_0_mod_1(h):
    assert run_mod(h, [0x00], [0x01]) == [0x00]


def test_0_mod_large(h):
    assert run_mod(h, [0x00], [0xE8, 0x03]) == [0x00]


# --- divide by 1 / self -----------------------------------------------------

def test_5_mod_1(h):
    assert run_mod(h, [0x05], [0x01]) == [0x00]


def test_5_mod_5(h):
    assert run_mod(h, [0x05], [0x05]) == [0x00]


# --- smaller dividend → r = a ----------------------------------------------

def test_3_mod_10(h):
    assert run_mod(h, [0x03], [0x0A]) == [0x03]


def test_neg3_mod_10(h):
    # -3 mod 10 → 7 (floored: -3 = 10 * (-1) + 7).
    assert run_mod(h, [0xFD], [0x0A]) == [0x07]


# --- small positive ---------------------------------------------------------

def test_10_mod_3(h):
    # 10 mod 3 = 1
    assert run_mod(h, [0x0A], [0x03]) == [0x01]


def test_100_mod_7(h):
    # 100 mod 7 = 2
    assert run_mod(h, [0x64], [0x07]) == [0x02]


def test_127_mod_2(h):
    # 127 mod 2 = 1
    assert run_mod(h, [0x7F], [0x02]) == [0x01]


# --- signed combinations (sign of the divisor) ------------------------------

def test_neg10_mod_3(h):
    # -10 mod 3 → 2 (since -10 = 3 * (-4) + 2)
    assert run_mod(h, [0xF6], [0x03]) == [0x02]


def test_10_mod_neg3(h):
    # 10 mod -3 → -2 (since 10 = (-3) * (-4) + (-2))
    assert run_mod(h, [0x0A], [0xFD]) == [0xFE]


def test_neg9_mod_3_exact(h):
    # An exact division has no remainder to move: -9 mod 3 → 0.
    assert run_mod(h, [0xF7], [0x03]) == [0x00]


def test_9_mod_neg3_exact(h):
    assert run_mod(h, [0x09], [0xFD]) == [0x00]


def test_neg10_mod_neg3(h):
    # -10 mod -3 → -1
    assert run_mod(h, [0xF6], [0xFD]) == [0xFF]


# --- boundary ---------------------------------------------------------------

def test_neg128_mod_1(h):
    assert run_mod(h, [0x80], [0x01]) == [0x00]


def test_neg128_mod_neg1(h):
    assert run_mod(h, [0x80], [0xFF]) == [0x00]


def test_neg128_mod_3(h):
    # -128 mod 3 = 1 (since -128 = 3*(-43) + 1)
    assert run_mod(h, [0x80], [0x03]) == [0x01]


# --- multi-byte ---------------------------------------------------------

def test_1000_mod_10(h):
    assert run_mod(h, [0xE8, 0x03], [0x0A]) == [0x00]


def test_1000_mod_7(h):
    # 1000 mod 7 = 6
    assert run_mod(h, [0xE8, 0x03], [0x07]) == [0x06]


def test_1000_mod_neg7(h):
    # 1000 mod -7 → -1 (since 1000 = (-7) * (-143) + (-1))
    assert run_mod(h, [0xE8, 0x03], [0xF9]) == [0xFF]


def test_neg1000_mod_7(h):
    # -1000 mod 7 → 1 (since -1000 = 7 * (-143) + 1)
    assert run_mod(h, [0x18, 0xFC], [0x07]) == [0x01]


# --- the identity q * b + r == a, r in [0, b) or (b, 0] ----------------------

def test_floor_identity_all_signs(h):
    from test_int_div import run_div
    for a in (0, 1, 6, 7, 255, 256, 1000, 65535, 65536, 123456789, 2**31 - 1):
        for b in (1, 2, 3, 7, 255, 256, 1000, 70000, 2**31 - 1):
            for sa, sb in ((1, 1), (-1, 1), (1, -1), (-1, -1)):
                x, y = sa * a, sb * b
                q = int.from_bytes(bytes(run_div(h, list(x.to_bytes(4, "little", signed=True)),
                                                 list(y.to_bytes(4, "little", signed=True)))),
                                   "little", signed=True)
                r = int.from_bytes(bytes(run_mod(h, list(x.to_bytes(4, "little", signed=True)),
                                                 list(y.to_bytes(4, "little", signed=True)))),
                                   "little", signed=True)
                assert (q, r) == (x // y, x % y), (x, y, q, r)
