"""The operator round (2026-12): what the operators compute and what they cost.

  - integer `/`, `//`, `%` are floored like Python's (and like the float ones)
  - a FLOAT operation takes any two numbers: no conversion object, no frame
  - comparisons of floats by sign / exponent / mantissa (no subtraction, so
    no overflow), `-F` as a sign flip
  - the ROM's zero-page writes: `_basic_zp_tab` is all of them
  - the text of a number (`FLOAT("...")`, a literal): what FIN takes, what is
    `ERR_TYPE`, the buffer in low RAM, one allocation and no frame
  - nothing of the comparison level chains (`==`, `<`, `IN`, `IS`, ...)
  - `**`, the shifts and unary `+` at their edges
  - a line end inside brackets is white space
  - one copy routine behind `+` and `*` of sequences
  - the spellings a C64 keyboard has: `<>`, `!` for OR, a prefix `^` for NOT

Each test runs a short Admiral program through parser_eval and reads what it
printed or the error it raised; a few count frames (entries of `preamble`),
allocations, or call a routine directly.
"""

import re

import pytest

from conftest import RV, msbasic_to_python, python_to_msbasic
from test_names import _count
from test_regressions import err, out

ERR_DIV_ZERO, ERR_OVERFLOW, ERR_LEX, ERR_TYPE, ERR_SYNTAX = 0x02, 0x03, 0x04, 0x05, 0x0D


def _fresh_fp(built):
    """A new harness like the `hfp` fixture: ROMs loaded, the heap between them."""
    from py65.devices.mpu6502 import MPU
    from conftest import (Harness, NEXT_HANDLE_ZP, _boot, _load_prg, _load_symbols,
                          load_basic_rom, load_kernal_rom)
    mpu = MPU(); mpu.sp = 0xFF
    _load_prg(mpu, built[0])
    load_basic_rom(mpu); load_kernal_rom(mpu)
    hh = Harness(mpu=mpu, sym=_load_symbols(built[1]))
    _boot(hh, heap_base=0xC000)
    hh.write_word(NEXT_HANDLE_ZP, 0xE000); hh.handle_top = 0xE000
    return hh


# --- integer division: floored -------------------------------------------------

@pytest.mark.parametrize("a, b", [
    (7, 2), (-7, 2), (7, -2), (-7, -2), (6, 3), (-6, 3), (6, -3), (-6, -3),
    (0, 5), (0, -5), (1, 1000), (-1, 1000), (1, -1000), (-1, -1000),
    (255, 16), (-255, 16), (256, 255), (65535, 256), (-65536, 255),
    (1000000, 7), (-1000000, 7), (1000000, -7), (123456789, 1000),
    (2147483647, 2), (-2147483647, 2), (2147483647, -1), (2147483647, 2147483647),
    (-2147483647, 2147483647), (16777216, 65536), (16777215, 65536), (-16777217, 65536),
])
def test_int_division_is_floored(h, a, b):
    """`/` and `//` are one operation on integers; q * b + r == a, and r has
    the divisor's sign."""
    rows = out(h, "A=%d\nB=%d\nPRINT A//B, A%%B, A/B, (A//B)*B+A%%B==A\n" % (a, b))
    assert rows == ["%d %d %d TRUE" % (a // b, a % b, a // b)]


def test_int_division_agrees_with_float_division(hfp):
    """The signs that used to disagree: an INT and a FLOAT of the same value
    now divide alike."""
    rows = out(hfp, "PRINT -7//2, -7.0//2, 7//-2, 7//-2.0\nPRINT -7%3, -7.0%3, 7%-3, 7%-3.0\n")
    assert rows == ["-4 -4.0 -4 -4.0", "2 2.0 -2 -2.0"]


def test_augmented_division_is_floored(h):
    assert out(h, "X=-7\nX//=2\nY=-7\nY%=3\nZ=-7\nZ/=2\nPRINT X,Y,Z\n") == ["-4 2 -4"]


@pytest.mark.parametrize("src", ["PRINT 1/0\n", "PRINT 1//0\n", "PRINT 1%0\n", "PRINT 0//0\n",
                                 "PRINT -5%0\n", "X=1\nX//=0\n"])
def test_int_division_by_zero(h, src):
    assert err(h, src) == ERR_DIV_ZERO


def test_int_min_divided(h):
    """-2^31 has no positive twin: the quotient by -1 wraps, like every INT."""
    rows = out(h, "M=-2147483647-1\nPRINT M//-1, M%-1, M//1, M%1\nPRINT M//2, M%2, M//M, M%7, M//3, M%-7\n")
    m = -2**31
    assert rows == ["-2147483648 0 -2147483648 0", "%d 0 1 %d %d %d" % (m // 2, m % 7, m // 3, m % -7)]


def test_division_makes_one_object_and_no_frame(h, built):
    """Quotient or remainder: the half nobody asked for is not allocated."""
    from test_names import _fresh
    labels = ["alloc_int_x", "preamble"]          # every INT is made in alloc_int_x
    base = _count(_fresh(built), "A=1000\nB=7\nR=A\nR=A\n", labels)
    div = _count(_fresh(built), "A=1000\nB=7\nR=A//B\nR=A%B\n", labels)
    assert div["preamble"] == base["preamble"]
    assert div["alloc_int_x"] - base["alloc_int_x"] == 2


# --- multiplication, powers, shifts ---------------------------------------------

@pytest.mark.parametrize("a, b", [
    (0, 0), (1, 1), (7, 6), (-7, 6), (7, -6), (-7, -6), (255, 255), (256, 256), (65535, 65535),
    (65536, 65536), (46341, 46341), (-46341, 46341), (2147483647, 2), (2147483647, -1),
    (-2147483648, -1), (123456, 7890), (3, 1431655765), (1431655765, 3), (-1, -1), (1, -2147483648),
])
def test_multiplication_wraps_at_32_bits(h, a, b):
    want = (a * b + 2**31) % 2**32 - 2**31
    assert out(h, "A=%d\nB=0%+d\nPRINT A*B\n" % (a, b)) == [str(want)]


@pytest.mark.parametrize("src, want", [
    ("PRINT 2**0, 2**1, 2**10, 2**30, 3**4, 7**3, 10**9\n", ["1 2 1024 1073741824 81 343 1000000000"]),
    ("PRINT (-2)**3, (-2)**4, (-3)**3, -2**2, 2**3**2\n", ["-8 16 -27 -4 512"]),
    ("PRINT 0**0, 0**5, 1**1000, (-1)**1001, (-1)**1000\n", ["1 0 1 -1 1"]),
    # The products wrap like every INT.
    ("PRINT 2**31, 2**32, 3**40, 2**100\n", ["-2147483648 0 %d 0" % ((3**40 + 2**31) % 2**32 - 2**31)]),
    # A negative exponent: 1 / base**n as an integer — 0, but for the bases
    # 1 and -1, which are their own reciprocals.
    ("PRINT 2**-1, 10**-3, (-5)**-2, 1**-1, 1**-8, (-1)**-1, (-1)**-2, (-1)**-7\n", ["0 0 0 1 1 -1 1 -1"]),
    ("PRINT TRUE**3, 2**TRUE, FALSE**0\n", ["1 2 1"]),
    ("X=3\nX**=3\nPRINT X\n", ["27"]),
])
def test_integer_power(h, src, want):
    assert out(h, src) == want


def test_zero_to_a_negative_power_is_a_division_by_zero(h):
    assert err(h, "PRINT 0**-1\n") == ERR_DIV_ZERO


def test_integer_power_makes_one_object_and_no_frame(h, built):
    """The loop multiplies raw values (mul32): one INT, at the end."""
    from test_names import _fresh
    labels = ["alloc_int_x", "preamble"]
    base = _count(_fresh(built), "A=7\nB=13\nR=A\n", labels)
    powr = _count(_fresh(built), "A=7\nB=13\nR=A**B\n", labels)
    assert powr["preamble"] == base["preamble"]
    assert powr["alloc_int_x"] - base["alloc_int_x"] == 1


@pytest.mark.parametrize("src, want", [
    ("PRINT 1<<0, 1<<4, 1<<31, 1<<32, 1<<33, 3<<30, -1<<1\n", ["1 16 -2147483648 0 0 -1073741824 -2"]),
    ("PRINT 256>>0, 256>>4, 256>>9, -8>>1, -8>>3, -8>>4, -1>>31\n", ["256 16 0 -4 -1 -1 -1"]),
    # Past the width: what shifting that far leaves.
    ("PRINT 5>>32, 5>>40, -5>>32, -5>>1000, 5<<1000, 1<<70000, -1>>70000\n", ["0 0 -1 -1 0 0 -1"]),
    ("PRINT TRUE<<3, 8>>TRUE\n", ["8 4"]),
    ("X=1\nX<<=5\nX>>=2\nPRINT X\n", ["8"]),
])
def test_shifts(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", ["PRINT 1<<-1\n", "PRINT -8>>-1\n", "PRINT 1<<-2147483647\n", "X=1\nX>>=-3\n"])
def test_a_negative_shift_count_is_an_error(h, src):
    assert err(h, src) == ERR_OVERFLOW


@pytest.mark.parametrize("src", ["PRINT 1.5<<1\n", "PRINT 1>>2.0\n", "PRINT \"A\"<<1\n", "PRINT 1.5&1\n",
                                 "PRINT 2**\"A\"\n", "PRINT [1]//2\n", "PRINT NONE%2\n", "PRINT 1-\"A\"\n",
                                 "PRINT \"A\"-1\n", "PRINT 1.5-\"A\"\n", "PRINT \"A\"*1.5\n", "PRINT [1]*[2]\n"])
def test_operand_type_errors(hfp, src):
    assert err(hfp, src) == ERR_TYPE


# --- unary operators ---------------------------------------------------------------

def test_unary_operators(hfp):
    rows = out(hfp, "PRINT -5, - -5, -(2+3), -TRUE, -FALSE, +5, +-5, +TRUE, +FALSE, ^5, ^^5, ^TRUE\n"
                    "PRINT -1.5, - -1.5, +1.5, -(0.0), TYPE(+TRUE)==TYPE(1), TYPE(-1.5)==TYPE(1.5)\n"
                    "PRINT -2**2, 2**-2.0, -2*-3, 2--2, NOT 0, NOT NOT 3\n")
    assert rows == ["-5 5 -5 -1 0 5 -5 1 0 -6 5 -2", "-1.5 1.5 1.5 0.0 TRUE TRUE", "-4 .25 6 4 TRUE TRUE"]


@pytest.mark.parametrize("src", ["PRINT +\"ABC\"\n", "PRINT +[1]\n", "PRINT +NONE\n", "PRINT -\"A\"\n",
                                 "PRINT -[1]\n", "PRINT -NONE\n", "PRINT ^1.5\n", "PRINT ^\"A\"\n"])
def test_unary_operators_take_numbers_only(hfp, src):
    assert err(hfp, src) == ERR_TYPE


def test_negating_a_float_is_a_sign_flip(hfp, built):
    """No ROM call, no frame; zero stays zero (there is no -0.0)."""
    labels = ["_fp_basic_envelope", "preamble"]
    base = _count(_fresh_fp(built), "F=1.5\nZ=0.0\nG=F\nH=Z\nPRINT G,H,G\n", labels)
    neg = _count(_fresh_fp(built), "F=1.5\nZ=0.0\nG=-F\nH=-Z\nPRINT G,H,-G\n", labels)
    assert neg == base
    assert out(hfp, "F=1.5\nZ=0.0\nG=-F\nH=-Z\nPRINT G,H,-G\n") == ["-1.5 0.0 1.5"]


# --- floats: any two numbers, no conversion object ----------------------------------

@pytest.mark.parametrize("src, want", [
    ("PRINT 1+0.5, 0.5+1, 1-0.5, 0.5-1, 3*0.5, 0.5*3\n", ["1.5 1.5 .5 -.5 1.5 1.5"]),
    ("PRINT 7/2.0, 7.0/2, 7//2.0, 7.0//2, 7%2.5, 7.5%2\n", ["3.5 3.5 3.0 3.0 2.0 1.5"]),
    ("PRINT TRUE+0.5, 0.5*TRUE, FALSE-0.5, 2.0**TRUE\n", ["1.5 .5 -.5 2.0"]),
    ("PRINT 2**0.5, 2.0**3, 4**-0.5, 2.0**-2\n", ["1.41421356 8.0 .5 .25"]),
    ("PRINT 1000000*1.5, -1000000*1.5\nPRINT 2147483647+0.0, -2147483647-1.0\n",
     ["1500000.0 -1500000.0", "2.14748365E+09 -2.14748365E+09"]),
    ("PRINT 0+0.0, 0*1.5, 0.0-0, 1.5-1.5\n", ["0.0 0.0 0.0 0.0"]),
    ("X=1\nX+=0.5\nY=1.5\nY*=2\nZ=7\nZ/=2.0\nPRINT X,Y,Z\n", ["1.5 3.0 3.5"]),
])
def test_mixed_arithmetic(hfp, src, want):
    assert out(hfp, src) == want


@pytest.mark.parametrize("v", [0, 1, -1, 2, 7, 255, 256, 1000, -1000, 65535, 65536, 16777215, 16777217,
                               123456789, -123456789, 2**31 - 1, -2**31 + 1, -2**31, 2**30, 2**24 + 1])
def test_int_to_float_is_exact(hfp, v):
    """An integer is normalised into the FAC by hand: every 32-bit value is
    exact (the mantissa has 32 bits)."""
    hfp.rs_push(hfp.make_int(v))
    hfp.call("int_to_float")
    from test_float import read_float_bytes
    assert bytes(read_float_bytes(hfp, hfp.read_word(RV))) == python_to_msbasic(float(v))


def test_a_float_operation_makes_one_object_and_no_frame(hfp, built):
    """`A + F`: the integer goes into the FAC, not into a FLOAT object, and
    the operation runs in the expression's register file."""
    labels = ["_fp_alloc", "preamble"]
    src0 = "A=3\nF=1.5\nG=2.5\nR=A\nR=A\nR=A\nR=A\nR=A\nR=A\n"
    src1 = "A=3\nF=1.5\nG=2.5\nR=F+G\nR=A+F\nR=F*A\nR=A/G\nR=F-A\nR=A**F\n"
    base = _count(_fresh_fp(built), src0, labels)
    ops = _count(_fresh_fp(built), src1, labels)
    assert ops["preamble"] == base["preamble"]
    assert ops["_fp_alloc"] - base["_fp_alloc"] == 6


# --- the text of a number: FLOAT("...") and a literal -----------------------------------

FIN_END, FIN_MAX = 0x0376, 58          # defs.asm: the text lies right below FIN_END


@pytest.mark.parametrize("text, shown", [
    ("2.5", "2.5"), ("-2.5E2", "-250.0"), ("+.5", ".5"), ("1.", "1.0"), ("0", "0.0"), ("-0", "0.0"),
    ("1E3", "1000.0"), ("1E+3", "1000.0"), ("1E-3", "1E-03"), ("1E38", "1E+38"), ("1E-99", "0.0"),
    (" 7", "7.0"), ("7 ", "7.0"), ("1E", "1.0"),                   # FIN's own: blanks, an empty exponent
    ("0" * (FIN_MAX - 4) + "12.5", "12.5"),                        # the longest text
])
def test_float_of_text_values(hfp, text, shown):
    assert out(hfp, 'PRINT REPR(FLOAT("%s"))\n' % text) == [shown]


@pytest.mark.parametrize("text", [
    "", " ", "-", "+", ".", "E", "-.", "+E", "  ",          # not one digit: FIN would say 0
    "AB", "1.5X", "X1", "1..", "1.5.5", "1E5E5", "--1", "1-", "1:", "1,5",
    "1e5", "1.5e2",                                          # FIN knows the E of the keyboard only
    "1" * (FIN_MAX + 1), "1" * 200, "1" * 300,               # too long (and past a byte's count)
])
def test_float_of_text_that_is_no_number(hfp, text):
    assert err(hfp, 'S="%s"\nX=FLOAT(S)\n' % text) == ERR_TYPE


@pytest.mark.parametrize("src, code", [
    ('X=FLOAT("1E99")\n', ERR_OVERFLOW), ('X=FLOAT("2E38")\n', ERR_OVERFLOW), ("X=2E38\n", ERR_OVERFLOW),
    ("X=1." + "0" * FIN_MAX + "\n", ERR_TYPE),              # a literal longer than the buffer
    # FIN gathers every digit into the mantissa before it scales: more than 38
    # of them overflow whatever the value is.
    ("X=1." + "0" * 40 + "\n", ERR_OVERFLOW), ('X=FLOAT("1' + "0" * 39 + 'E-39")\n', ERR_OVERFLOW),
    ("X=1e5\n", ERR_LEX), ("X=1.5e2\n", ERR_LEX),          # $65 is no letter of the language
])
def test_float_text_errors(hfp, src, code):
    assert err(hfp, src) == code


def test_a_float_literal_is_one_allocation_and_no_frame(hfp, built):
    """The literal's text goes to FIN from the source as it lies: no string
    is made of the span, and float_parse builds no frame."""
    labels = ["alloc", "preamble", "lexer_get_token_as_string"]
    base = _count(_fresh_fp(built), "X=1\nY=2\nZ=3\n", labels)
    lit = _count(_fresh_fp(built), "X=1.5\nY=2.5E3\nZ=.25\n", labels)
    assert lit["alloc"] - base["alloc"] == 3
    assert lit["preamble"] == base["preamble"]
    assert lit["lexer_get_token_as_string"] == base["lexer_get_token_as_string"]
    base = _count(_fresh_fp(built), 'S="1.5"\nX=S\n', labels)
    conv = _count(_fresh_fp(built), 'S="1.5"\nX=FLOAT(S)\n', labels)
    assert conv["alloc"] - base["alloc"] == 1 and conv["preamble"] == base["preamble"]
    assert out(hfp, "X=1.5\nY=2.5E3\nZ=.25\nPRINT X, Y, Z, X+Y*Z\n") == ["1.5 2500.0 .25 626.5"]


def test_the_number_text_lies_in_the_datasette_buffer(hfp):
    """FIN reads with the ROMs banked in, so the text is copied to low RAM:
    right-aligned against a 0 at FIN_END, nothing written on either side —
    the task tables start at the next byte."""
    m = hfp.mpu.memory
    lo, hi = FIN_END - FIN_MAX, FIN_END + 0x30
    for a in range(lo - 8, FIN_END + 1):
        m[a] = 0xEE
    after = bytes(m[FIN_END + 1:hi])
    assert out(hfp, 'PRINT FLOAT("12.5")\n') == ["12.5"]
    assert bytes(m[FIN_END - 4:FIN_END + 1]) == b"12.5\x00"
    assert set(m[lo - 8:FIN_END - 4]) == {0xEE}
    run = "0" * (FIN_MAX - 1) + "1"
    hfp.mpu.memory[0x0400:0x0428] = [0x20] * 40
    out(hfp, 'X=FLOAT("%s")\n' % run)
    assert bytes(m[lo:FIN_END + 1]) == run.encode() + b"\x00"
    assert set(m[lo - 8:lo]) == {0xEE} and bytes(m[FIN_END + 1:hi]) == after
    assert not (hfp.sym["str_to_float"] <= FIN_END < hfp.sym["kernel_end"])      # no buffer in the PRG


# --- float comparison ----------------------------------------------------------------

FCMP = [0.0, 1.0, -1.0, 0.5, -0.5, 1.5, 2.0, -2.0, 1e-10, -1e-10, 1e10, -1e10, 1e38, -1e38,
        1.0000001, 0.9999999, 3.14159265, -3.14159265, 255.0, 256.0, 1e-38, -1e-38]


def _cmp(h, a, b):
    """float_cmp on two hand-placed FLOATs: -1 / 0 / 1; both are consumed."""
    from test_float import place_float
    rsp = h.rsp
    h.rs_push(place_float(h, h.scratch, a))
    h.rs_push(place_float(h, h.scratch + 0x40, b))
    h.call("float_cmp")
    assert h.rsp == rsp
    return {0xFF: -1, 0: 0, 1: 1}[h.mpu.a]


def test_float_cmp_orders_every_pair(hfp):
    packed = sorted({python_to_msbasic(v) for v in FCMP}, key=msbasic_to_python)
    for i, a in enumerate(packed):
        for j, b in enumerate(packed):
            assert _cmp(hfp, a, b) == (i > j) - (i < j), (msbasic_to_python(a), msbasic_to_python(b))


def test_float_cmp_calls_no_rom(hfp, built):
    """Sign, exponent, mantissa: the difference is never computed, so the
    far ends of the range compare without an overflow."""
    n = _count(_fresh_fp(built), "A=1E38\nB=-1E38\nX=A>B\nY=B<A\nZ=A==B\nW=A<>B\nPRINT X,Y,Z,W\n", ["_fp_basic_envelope"])
    assert n["_fp_basic_envelope"] == 2                  # FIN for the two literals, nothing else
    assert out(hfp, "PRINT 1E38>-1E38, -1E38<1E38, 1E38==-1E38, 1E38<=-1E38, -1E38>=1E38\n") == \
        ["TRUE TRUE FALSE FALSE FALSE"]


@pytest.mark.parametrize("src, want", [
    ("PRINT 1==1.0, 1.0==1, 1<1.5, 1.5>1, 2>1.5, 1.5<2, 1<>1.5\n", ["TRUE TRUE TRUE TRUE TRUE TRUE TRUE"]),
    ("PRINT TRUE==1.0, FALSE==0.0, TRUE<1.5, 0.5>FALSE\n", ["TRUE TRUE TRUE TRUE"]),
    ("PRINT 16777217==16777217.0, 16777217<16777218.0, 2147483647<2147483648.0\n", ["TRUE TRUE TRUE"]),
    ("PRINT -2147483647-1==-2147483648.0, -1<-0.5, -1.5<-1, 0==0.0, 0<1E-30, 0>-1E-30\n",
     ["TRUE TRUE TRUE TRUE TRUE TRUE"]),
    ("PRINT 1.0 IN [1], 1 IN [1.0], 2.5 IN [1,2,3], [1,2.0]==[1.0,2], (1,2.5)<(1,3)\n",
     ["TRUE TRUE FALSE TRUE TRUE"]),
    ("PRINT CMP(1,1.5), CMP(1.5,1), CMP(2,2.0), CMP(-1E38,1E38)\n", ["-1 1 0 -1"]),
])
def test_numbers_compare_by_value(hfp, src, want):
    assert out(hfp, src) == want


def test_a_mixed_comparison_allocates_nothing(hfp, built):
    labels = ["alloc", "preamble"]
    base = _count(_fresh_fp(built), "A=3\nF=1.5\nX=TRUE\nX=TRUE\nX=TRUE\n", labels)
    cmpd = _count(_fresh_fp(built), "A=3\nF=1.5\nX=A<F\nX=F==A\nX=F>=F\n", labels)
    assert cmpd["alloc"] == base["alloc"]


# --- the ROM's zero page -------------------------------------------------------------

ROM_ENTRIES = ["BASIC_FADDT", "BASIC_FSUBT", "BASIC_FMULTT", "BASIC_FDIVT", "BASIC_FPWRT", "BASIC_INT",
               "BASIC_FOUT", "BASIC_FIN", "BASIC_EXP", "BASIC_LOG", "BASIC_SQR", "BASIC_SIN", "BASIC_COS",
               "BASIC_TAN", "BASIC_ATN"]


def _zp_tab(h):
    return set(h.mpu.memory[h.sym["_basic_zp_tab"]:h.sym["_basic_zp_save"]])


def _defs():
    from pathlib import Path
    text = (Path(__file__).resolve().parent.parent / "src" / "defs.asm").read_text()
    return {m.group(1): int(m.group(2), 16)
            for m in re.finditer(r"^\.const (BASIC_\w+)\s*=\s*\$([0-9A-Fa-f]{4})", text, re.M)}


def test_basic_zp_tab_is_every_rom_write_below_48(hfp):
    """Walk the ROM from every entry the kernel calls: each zero-page write
    with an absolute operand below $48 must be in `_basic_zp_tab` — the bytes
    `_basic_zp_save` / `_basic_zp_restore` bracket a ROM call with. (Indexed
    writes are checked by running them: the next test.)"""
    from py65.disassembler import Disassembler
    m = hfp.mpu.memory
    dis = Disassembler(hfp.mpu)
    defs = _defs()
    for name in ROM_ENTRIES:
        assert name in defs, name
    used = {v for k, v in defs.items() if 0xA000 <= v <= 0xFFFF}
    in_rom = lambda pc: 0xA000 <= pc < 0xC000 or 0xE000 <= pc <= 0xFFFF
    writes, seen, todo = {}, set(), sorted(used)
    while todo:
        pc = todo.pop()
        while in_rom(pc) and pc not in seen:
            seen.add(pc)
            length, text = dis.instruction_at(pc)
            op, _, arg = text.partition(" ")
            opc = m[pc]
            if op in ("STA", "STX", "STY", "INC", "DEC", "ASL", "LSR", "ROL", "ROR"):
                mm = re.fullmatch(r"\$([0-9a-fA-F]{2})", arg.strip())
                if mm:
                    writes.setdefault(int(mm.group(1), 16), pc)
            if op == "JSR":
                todo.append(m[pc + 1] | m[pc + 2] << 8)
            elif op == "JMP":
                if opc == 0x6C:
                    break                         # the error vector: fp_rom_error
                pc = m[pc + 1] | m[pc + 2] << 8
                continue
            elif op in ("RTS", "RTI", "BRK"):
                break
            elif opc & 0x1F == 0x10:
                off = m[pc + 1]
                todo.append(pc + 2 + (off - 256 if off > 127 else off))
            pc += length
    low = {a: pc for a, pc in writes.items() if a < 0x48}
    missing = {a: pc for a, pc in low.items() if a not in _zp_tab(hfp)}
    assert not missing, {"$%02X" % a: "$%04X" % pc for a, pc in missing.items()}
    assert set(low) <= _zp_tab(hfp) and len(seen) > 1000      # the walk did walk


ZP_PROGRAMS = [
    "A=1.5\nB=-2.25\nC=1000\nPRINT A+B, A-B, A*B, A/B, A//B, A%B, A**2, C+A, C*B, C/A\n",
    "PRINT SIN(1), COS(1), TAN(1), ATAN(1), EXP(1), LOG(10), SQRT(2), SIN(-3.5), COS(100)\n",
    "PRINT 1E38, 1E-38, 123456789.0, .000123, -99999.5, 3.14159265, 1.0E10, 0.1+0.2\n",
    "PRINT INT(3.7), INT(-3.7), INT(1E9), FLOAT(7), FLOAT(-70000), STR(1.5), FLOAT(\"2.5E3\")\n",
    "PRINT 2**0.5, 10**-2.0, 2.0**31, 7.0//2, -7.0//2, 7.5%2, -7.5%2, 1/3.0, 2/3.0\n",
    "X=0.0\nFOR I=1 TO 20:\n X+=I*0.25\n X=X*1.01-I/7.0\nPRINT X, X<I, X==X\n",
]


@pytest.mark.parametrize("src", ZP_PROGRAMS)
def test_a_rom_call_leaves_the_kernels_zero_page_alone(hfp, src):
    """Between `_basic_zp_save` and the end of `_basic_zp_restore` the ROM runs:
    afterwards $02-$47 hold what they held before — all of it, not only the
    saved bytes. And every byte the ROM did change in between is a saved one."""
    from test_str import place_str
    m = hfp.mpu
    save, restore_end = hfp.sym["_basic_zp_save"], hfp.sym["_basic_zp_buf"] - 1
    assert m.memory[restore_end] == 0x60                       # the rts
    tab = _zp_tab(hfp)
    hfp.rs_push(place_str(hfp, hfp.scratch, list(src.encode("ascii"))))
    m.memory[0x100 + m.sp] = 0xFF; m.sp -= 1
    m.memory[0x100 + m.sp] = 0xFE; m.sp -= 1
    m.pc = hfp.sym["parser_eval"]
    before, brackets = None, 0
    for _ in range(20_000_000):
        pc = m.pc
        if pc == 0xFFFF:
            break
        assert pc != hfp.sym["error_handler"]
        if pc == save:
            before = bytes(m.memory[0x02:0x48])
        elif pc == restore_end and before is not None:
            after = bytes(m.memory[0x02:0x48])
            assert after == before, [hex(2 + i) for i in range(len(before)) if before[i] != after[i]]
            before = None
            brackets += 1
        elif before is not None and (0xA000 <= pc < 0xC000 or pc >= 0xE000):
            now = m.memory[0x02:0x48]
            for i in range(len(before)):
                if now[i] != before[i]:
                    assert 2 + i in tab, "the ROM wrote $%02X at $%04X" % (2 + i, pc)
        m.step()
    else:
        raise TimeoutError
    assert brackets >= 8


def test_a_float_result_does_not_depend_on_the_operation_before(hfp):
    """FAC1's rounding byte ($70) is the ROM's, left over from whatever ran
    last: a fresh operand clears it, so the same operation gives the same
    bits whatever preceded it."""
    from test_float import place_float, read_float_bytes
    for name in ("float_add", "float_sub", "float_mul", "float_div"):
        got = set()
        for stale in (0x00, 0x7F, 0x80, 0xFF):
            hfp.rs_push(place_float(hfp, hfp.scratch, python_to_msbasic(2.032794342917394)))
            hfp.rs_push(place_float(hfp, hfp.scratch + 0x40, python_to_msbasic(9.546445999326492)))
            hfp.mpu.memory[0x70] = stale
            hfp.call(name)
            got.add(bytes(read_float_bytes(hfp, hfp.read_word(RV))))
        assert len(got) == 1, name


# --- the comparison level does not chain ---------------------------------------------

@pytest.mark.parametrize("src", [
    "PRINT 1<2<3\n", "PRINT 1==1==1\n", "PRINT 1<2==TRUE\n", "PRINT 1<>2>=0\n",
    "PRINT 1 IN [1]==TRUE\n", "PRINT 1==1 IN [TRUE]\n", "PRINT 1 IN [1] IN [TRUE]\n",
    "PRINT 1 NOT IN [2]==TRUE\n", "PRINT 1<2 NOT IN [3]\n",
    "PRINT 1 IS 1 IS TRUE\n", "PRINT 1 IS NOT 2 IS TRUE\n", "PRINT NONE IS NONE==TRUE\n",
    "PRINT 1==2 IS FALSE\n", "PRINT 1 IN [1] IS TRUE\n", "PRINT 1<2 IS TRUE\n",
    "X=1 IF 1<2<3 ELSE 0\n", "IF 1<2<3: PRINT 1\n", "WHILE 1 IN [1]==1: PASS\n",
])
def test_comparison_level_operators_do_not_chain(h, src):
    assert err(h, src) == ERR_SYNTAX


def test_comparisons_combine_through_brackets_and_logic(h):
    rows = out(h, "PRINT (1<2)==TRUE, (1 IN [1])==TRUE, 1==(1 IN [TRUE]), (NONE IS NONE) IS TRUE\n"
                  "PRINT 1<2 AND 2<3, 1 IN [1] AND 2 NOT IN [1], NOT 1==2, NOT 1 IN [2], 1<2 OR 1 IS 2\n"
                  "PRINT [1<2, 2<1, 1 IN [1]], (1<2, 70000 IS 70000)\nPRINT [(1<2): (2>1)], 1+1==2, 2*3<7, 1<2+3\n")
    assert rows == ["TRUE TRUE TRUE TRUE", "TRUE TRUE TRUE TRUE TRUE",
                    "[TRUE,FALSE,TRUE] (TRUE,FALSE)", "[TRUE:TRUE] TRUE TRUE TRUE"]


# --- val_cmp / val_eq: the frameless front -------------------------------------------

def test_comparing_different_kinds_builds_no_frame(h, built):
    """Different type classes are decided from the tags, the same object from
    the handles: `X == NONE`, `K <> ""` take no frame."""
    from test_names import _fresh
    src = 'X=NONE\nS="A"\nL=[1]\nN=5\nR=N\nR=N\nR=N\nR=N\nR=N\nR=N\n'
    base = _count(_fresh(built), src, ["preamble"])
    cmpd = _count(_fresh(built), src.replace("R=N\nR=N\nR=N\nR=N\nR=N\nR=N\n",
                  'R=X==NONE\nR=N==NONE\nR=S<>5\nR=L==S\nR=N<S\nR=L==L\n'), ["preamble"])
    assert cmpd["preamble"] == base["preamble"]


def test_order_across_kinds_and_identity(h):
    rows = out(h, 'S="A"\nL=[1]\nT=(1,)\nD=[1:2]\n'
                  'PRINT 1<S, S<1, 1==S, NONE==0, NONE==NONE\nPRINT NONE==FALSE, S==S, L==L, D==D, T==T\n'
                  'PRINT L==T, [1]==[1], (1,)==(1,), [1]<[1,0], [2]>[1,9]\n'
                  'PRINT (S<L)<>(L<S), (T<L)<>(L<T), (D<L)<>(L<D), (NONE<1)<>(1<NONE)\n'
                  'PRINT CMP(NONE,NONE), CMP(S,S), CMP(L,L), CMP(1,S), CMP(S,1), CMP("A","B"), CMP("B","A")\n')
    assert rows == ["TRUE FALSE FALSE FALSE TRUE", "FALSE TRUE TRUE TRUE TRUE", "FALSE TRUE TRUE TRUE TRUE",
                    "TRUE TRUE TRUE TRUE", "0 0 0 -1 1 -1 1"]


def test_val_cmp_keeps_the_register_file(h):
    """val_cmp is a plugin ABI slot (SYS_VAL_CMP) and what dict_search and the
    sort call with live pointers: W0..W3 / B0..B7 survive every way out."""
    from test_str import place_str
    from test_int_add import place_int
    s1 = place_str(h, h.scratch, list(b"ABC"))
    s2 = place_str(h, h.scratch + 0x40, list(b"ABD"))
    i1 = place_int(h, h.scratch + 0x80, [5])
    i2 = place_int(h, h.scratch + 0x90, [9])
    none = h.sym["NONE"]
    for a, b, want in [(i1, i2, 0xFF), (i2, i1, 1), (i1, i1, 0), (s1, s2, 0xFF), (s2, s1, 1), (s1, s1, 0),
                       (i1, s1, 0xFF), (s1, i1, 1), (none, none, 0), (none, i1, None)]:
        for routine in ("val_cmp", "val_eq"):
            pattern = [0xA0 + i for i in range(16)]
            h.write_bytes(0x10, pattern)
            rsp = h.rsp
            h.rs_push(a); h.rs_push(b)
            h.call(routine)
            assert h.rsp == rsp
            assert h.read_bytes(0x10, 16) == pattern, (routine, a, b)
            if routine == "val_eq":
                assert h.mpu.a == (1 if want == 0 else 0)
            elif want is not None:
                assert h.mpu.a == want


# --- brackets span lines -------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("PRINT (1 +\n 2)\n", ["3"]),
    ("X = (1 +\n2 *\n      3)\nPRINT X\n", ["7"]),
    ("L = [1,\n     2,\n 3\n]\nPRINT L\n", ["[1,2,3]"]),
    ("L = [\n\n  1,   # one\n\n  2,   # two\n]\nPRINT L\n", ["[1,2]"]),
    ("T = (1,\n     2)\nPRINT T\n", ["(1,2)"]),
    ("D = [1: 2,\n     3:\n       4\n]\nPRINT D\n", ["[1:2,3:4]"]),
    ("D = [\n  1: [2: 3,\n      4: 5],\n  6: [7,\n      8]\n]\nPRINT D\nPRINT 1\n", ["[1:[2:3,4:5],6:[7,8]]", "1"]),
    ("D = [:]\nE = [1:[:]]\nPRINT D\nPRINT E\n", ["[:]", "[1:[:]]"]),
    ("PRINT LEN(\n [1, 2]\n)\n", ["2"]),
    ("L=[5,6,7]\nPRINT L[\n 1\n], L[0:\n 2]\n", ["6 [5,6]"]),
    ('F="RETURN A+B"\nPRINT F(A=1,\n        B=2)\n', ["3"]),
    ("PRINT (1 <\n 2), [1 ==\n 1], [1: (2 >\n 1)]\n", ["TRUE [TRUE] [1:TRUE]"]),
    # The lines inside brackets have no indentation of their own: the block
    # goes on where the statement started.
    ("IF 1:\n X = [1,\n2,\n         3]\n PRINT X\nPRINT 9\n", ["[1,2,3]", "9"]),
    ("IF 1:\n IF 1:\n  X = (1 +\n 1)\n  PRINT X\n PRINT 8\nPRINT 9\n", ["2", "8", "9"]),
    ("X=0 AND [1,\n 2]\nPRINT X\n", ["0"]),                     # a skipped operand
    ("X=1 OR [1:\n 2]\nPRINT X\n", ["1"]),
    ("IF 0:\n X = [1,\n      2]\n PRINT X\nPRINT 9\n", ["9"]),        # a skipped block
])
def test_a_line_end_inside_brackets_is_white_space(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", ["PRINT 1 +\n 2\n", "X = 1 *\n2\n", "PRINT (1 +\n", "L = [1,\n", "D = [1:\n",
                                 "PRINT 1 <\n 2\n"])
def test_a_line_end_outside_brackets_ends_the_statement(h, src):
    assert err(h, src) == ERR_SYNTAX


@pytest.mark.parametrize("src", ["X = {1}\n", "X = 1 @ 2\n", "}\n"])
def test_curly_brackets_and_at_are_not_tokens(h, src):
    assert err(h, src) == ERR_LEX


# --- sequences: + and * ---------------------------------------------------------------

def test_concatenation_across_pages(h):
    rows = out(h, 'S="0123456789"*30\nT="ABCDEFG"*50\nU=S+T\n'
                  'PRINT LEN(U), U[0:3], U[298:303], U[647:650], U[299]=="9", U[300]=="A"\n'
                  'PRINT U==S+T, U[0:300]==S, U[300:650]==T, S+T+S==U+S, LEN(U+U+U)\n'
                  'L=[1,2,3]*100\nM=[7,8]*150\nN=L+M\nPRINT LEN(N), N[299], N[300], N[-1], N[0]\n'
                  'A=(1,2)*130\nB=A+A\nPRINT LEN(B), B[259], B[260], B[519]\n', max_steps=40_000_000)
    assert rows == ["650 012 89ABC EFG TRUE TRUE", "TRUE TRUE TRUE TRUE 1950", "600 3 7 8 1", "520 2 1 2"]


def test_concatenation_and_repeat_edges(hfp):
    rows = out(hfp, 'PRINT "A"+"", ""+"B", LEN(""+""), []+[], [1]+[], []+[2], ()+(), (1,)+()\n'
                    'PRINT "AB"*1, LEN("AB"*0), LEN("AB"*-3), [1]*0, 0*[1], 3*"X", TRUE*"Y", (1,2)*2\n'
                    'PRINT "A"+1, 1+"A", "A"+1.5, [1]+"A", "A"+NONE, "N="+(1,2)\n')
    assert rows == ["A B 0 [] [1] [2] () (1,)", "AB 0 0 [] [] XXX Y (1,2,1,2)", "A1 1A A1.5 [1]A ANONE N=(1,2)"]


@pytest.mark.parametrize("src", ["PRINT [1]+(1,)\n", "PRINT (1,)+[1]\n", "PRINT [1]+1\n", "PRINT 1+[1]\n",
                                 "PRINT [1:2]+[3:4]\n", "PRINT NONE+NONE\n", "PRINT [1]+NONE\n",
                                 "PRINT [1:2]*2\n", "PRINT NONE*2\n", "PRINT \"A\"*\"B\"\n"])
def test_sequence_operator_type_errors(h, src):
    assert err(h, src) == ERR_TYPE


def test_repeat_survives_a_collection_in_the_middle(h):
    """The source is derefed again for every round (the new block's allocation
    may have moved it), and nothing is read through a stale pointer."""
    rows = out(h, 'L=[]\nFOR I=1 TO 40:\n S="AB"+STR(I)\n L.APPEND(S*20)\n T=[I,S]*30\n'
                  'PRINT LEN(L), L[0][0:6], L[39][76:80], LEN(T), T[58], T[59]\n'
                  'N=0\nFOR I=1 TO 40:\n IF L[I-1]==("AB"+STR(I))*20: N+=1\nPRINT N\n', max_steps=60_000_000)
    assert rows == ["40 AB1AB1 AB40 60 40 AB40", "40"]


# --- the operators a C64 keyboard can type -------------------------------------
# The C64 has no key for `|` or `~`, so: not-equal is `<>`, bitwise OR is `!`
# (which makes `!=` the OR-assignment) and bitwise NOT is a prefix `^`.

def test_not_equal_is_two_angle_brackets(hfp):
    rows = out(hfp, 'PRINT 1<>2, 1<>1, "A"<>"B", "A"<>"A", NONE<>NONE\nPRINT 1<>"1", 1<>1.0, 1.5<>1, TRUE<>1\n'
                    'A=3\nB=4\nPRINT A<>B, A <> B, A<>A, (A<B)<>(B<A)\nPRINT NOT A<>B, A<>B AND B<>A, A<>-B\n'
                    'IF A<>B: PRINT "NE"\nWHILE A<>B: A+=1\nPRINT A, A<>B\n')
    assert rows == ["TRUE FALSE TRUE FALSE FALSE", "TRUE FALSE TRUE FALSE",
                    "TRUE TRUE FALSE TRUE", "FALSE TRUE TRUE", "NE", "4 FALSE"]


def test_bang_is_bitwise_or(h):
    rows = out(h, 'PRINT 5!3, 5 ! 3, 1!2!4, 0XF0!0X0F, -1!0, TRUE!2, 1+2!4, 4!1+2, 1!2&3, 6!1^7, 1!1<<4\n'
                  'A=5\nA!=3\nL=[1]\nL[0]!=6\nO=["X":8]\nO.X!=1\nB=0\nC=B!=9\nPRINT A, L, O.X, B, C\n')
    assert rows == ["7 7 7 255 -1 3 7 7 3 6 17", "7 [7] 9 9 9"]


def test_prefix_caret_is_bitwise_not(h):
    rows = out(h, 'PRINT ^5, ^^5, ^-1, ^0, -^5, ^5+1, ^5*2, 6^^3, ^6^3, ^6 ^ ^3, ^TRUE, NOT ^-1, ^ 5\n'
                  'A=5\nA^=^A\nB=12\nB&=^4\nPRINT A, B, [^0, ^1], (^2,), ^(1!2), ^[7][0], LEN([1]*-^2)\n')
    assert rows == ["-6 5 0 -1 6 -5 -12 -6 -6 5 -2 TRUE -6", "-1 8 [-1,-2] (-3,) -4 -8 3"]


def test_skipped_operands_step_over_the_new_operators(h):
    """An operand that is not evaluated is skipped as tokens: a prefix `^`
    is one of the things an operand may start with."""
    rows = out(h, 'PRINT 0 AND ^NOPE, 1 OR ^NOPE ! NOPE, 0 AND NOPE <> ^NOPE, 1 OR NOPE ! ^^NOPE\n'
                  'IF 0 AND ^NOPE ! ^NOPE <> NOPE: PRINT 9\nPRINT 0 AND -^NOPE, 1 OR NOT ^NOPE\n')
    assert rows == ["0 1 0 1", "0 1"]


@pytest.mark.parametrize("src, code", [
    ("PRINT 1 | 2\n", ERR_LEX), ("PRINT ~1\n", ERR_LEX), ("A=1\nA|=2\n", ERR_LEX),
    ("PRINT 1 >< 2\n", ERR_SYNTAX), ("PRINT 1 <> 2 <> 3\n", ERR_SYNTAX), ("PRINT 1 <> 2 == TRUE\n", ERR_SYNTAX),
    ("PRINT 1 ^\n", ERR_SYNTAX), ("PRINT 1 !\n", ERR_SYNTAX), ("PRINT ! 1\n", ERR_SYNTAX), ("PRINT <> 1\n", ERR_SYNTAX),
    ('PRINT ^"A"\n', ERR_TYPE), ("PRINT ^[1]\n", ERR_TYPE), ('PRINT 1 ! "A"\n', ERR_TYPE), ("PRINT NONE ! 1\n", ERR_TYPE),
    # `!=` assigns, so it is no more a condition than `=` is: old habits fail loudly.
    ("A=1\nIF A != 2: PRINT 1\n", ERR_SYNTAX), ("A=1\nWHILE A != 1: PASS\n", ERR_SYNTAX),
    ('S="RETURN A != 2"\nPRINT S(A=1)\n', ERR_SYNTAX), ("A=1\nPRINT A != 2\n", ERR_SYNTAX),
])
def test_operator_errors(h, src, code):
    assert err(h, src) == code


def test_bang_equals_as_a_value_is_an_assignment(h):
    """The one place the old not-equal still parses: an assignment's right-hand
    side, where every `op=` returns its value. It ORs — it does not compare."""
    assert out(h, "A=1\nX = A != 2\nPRINT X, A\n") == ["3 3"]

