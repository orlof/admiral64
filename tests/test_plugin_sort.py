"""SORT as a disk-loaded PIC TYPE_CODE plugin — end-to-end through LOAD().

Covers the whole plugin pipeline: tools/build_plugin.py (three-base assembly
+ PIC verification), the TYPE_CODE record framing, disk deserialization, the
_llp_code_call signature probe (LH/SB save + carry-set handle return), and
the SYS_LENTER/SYS_LCALL/SYS_LJMP/SYS_GATE trampolines working after the payload
moves in a GC compaction (nothing pinned, no re-linking needed).
"""

import pathlib
import subprocess
import sys

import pytest

from test_parser import _eval, _eval_str

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUILD = ROOT / "build" / "plugin_sort.bin"


@pytest.fixture(scope="session")
def sort_record() -> bytes:
    r = subprocess.run(
        [sys.executable, str(ROOT / "tools" / "build_plugin.py"),
         str(ROOT / "plugins" / "sort.asm"), str(BUILD)],
        cwd=ROOT, capture_output=True, text=True)
    assert r.returncode == 0, f"build_plugin failed:\n{r.stdout}{r.stderr}"
    return BUILD.read_bytes()


@pytest.fixture
def hs(hd, sort_record):
    hd.kernal_mock.files[b"SORT"] = sort_record
    return hd


# NOTE: name it S, not SORT — until builtin_sort is removed from the name table,
# a bare S(...) call resolves to the kernel builtin, not this plugin.
LOADS = 'S = LOAD("SORT")\n'


def test_sort_str_returns_copy(hs):
    assert _eval_str(hs, LOADS + 'S("cba")') == b"abc"


def test_sort_str_original_untouched(hs):
    src = LOADS + 's = "cba"\nS(s)\ns'
    assert _eval_str(hs, src) == b"cba"


def test_sort_str_reverse(hs):
    assert _eval_str(hs, LOADS + 'S("banana", TRUE)') == b"nnbaaa"


def test_sort_str_reverse_falsy(hs):
    assert _eval_str(hs, LOADS + 'S("cba", 0)') == b"abc"


def test_sort_empty_str(hs):
    assert _eval_str(hs, LOADS + 'S("")') == b""


def test_sort_list_in_place(hs):
    src = LOADS + 'lst = [3, 1, 2, 5, 4]\nS(lst)\nlst[0]'
    assert _eval(hs, src) == 1


def test_sort_list_returns_same_list(hs):
    src = LOADS + 'lst = [3, 1, 2]\nr = S(lst)\nr[2]'
    assert _eval(hs, src) == 3


def test_sort_list_reverse(hs):
    src = LOADS + 'lst = [3, 1, 2, 5, 4]\nS(lst, TRUE)\nlst[0]'
    assert _eval(hs, src) == 5


def test_sort_tuple_copy(hs):
    src = LOADS + 't = (3, 1, 2)\nr = S(t)\nr[0] + t[0]'
    assert _eval(hs, src) == 4  # sorted copy [1,..], original (3,..)


def test_sort_mixed_calls_survive_gc(hs):
    # Enough churn between the two calls to trigger mark/sweep/compact —
    # the payload moves; v3 PIC code must keep working with no re-link.
    src = LOADS + (
        'i = 0\n'
        'WHILE i < 40:\n'
        '  junk = "x" * 50\n'
        '  i = i + 1\n'
        'a = S("dcba")\n'
        'i = 0\n'
        'WHILE i < 40:\n'
        '  junk = "y" * 50\n'
        '  i = i + 1\n'
        'b = S("hgfe")\n'
        'a + b'
    )
    from test_str import place_str, read_str
    from conftest import RV
    handle = place_str(hs, hs.scratch, list(src.encode("ascii")))
    hs.rs_push(handle)
    hs.call("parser_eval", max_steps=30_000_000)
    assert bytes(read_str(hs, hs.read_word(RV))) == b"abcdefgh"


# --- cases ported from the old builtin_sort suites ---------------------------

def test_sort_str_already_sorted(hs):
    assert _eval_str(hs, LOADS + 'S("abc")') == b"abc"


def test_sort_str_with_duplicates(hs):
    assert _eval_str(hs, LOADS + 'S("banana")') == b"aaabnn"


def test_sort_str_reverse_truthy_int(hs):
    assert _eval_str(hs, LOADS + 'S("cba", 1)') == b"cba"


def test_sort_str_reverse_false_explicit(hs):
    assert _eval_str(hs, LOADS + 'S("cba", FALSE)') == b"abc"


def test_sort_tuple_does_not_modify_original(hs):
    src = LOADS + 't = (3, 1, 2)\nS(t)\nt[0]'
    assert _eval(hs, src) == 3


def test_sort_list_strings(hs):
    src = LOADS + 'lst = ["banana", "apple", "cherry"]\nS(lst)\nlst[0]'
    assert _eval_str(hs, src) == b"apple"


def test_sort_list_reverse_wraps(hs):
    src = LOADS + 'lst = [3, 1, 2, 5, 4]\nS(lst, TRUE)\nlst[4]'
    assert _eval(hs, src) == 1


# --- arguments are value words: a small INT is no handle ----------------------------

@pytest.mark.parametrize("arg", ["0", "1", "5", "127", "128", "-1", "70000", "NONE", "1.5"])
def test_sort_of_a_number_is_a_type_error(hs, arg):
    """An INT -16384..16383 arrives as an odd word (2n + 1), not as a handle:
    SORT looks at the word before it reads a type through it."""
    from conftest import load_basic_rom
    from test_regressions import err
    load_basic_rom(hs.mpu)                    # (the float literal)
    assert err(hs, LOADS + "S(%s)\n" % arg) == 0x05


def test_sort_small_ints_and_a_small_int_flag(hs):
    from test_regressions import out
    src = LOADS + ('L=[3,-1,70000,0,127,128,-16384,16383,-70000,1]\nS(L)\nPRINT L[0:5]\nPRINT L[5:]\n'
                   'S(L,1)\nPRINT L[0:5]\nS(L,0)\nPRINT L[0] IS -70000, L[1] IS -16384\n')
    assert out(hs, src, max_steps=60_000_000) == [
        "[-70000,-16384,-1,0,1]", "[3,127,128,16383,70000]", "[70000,16383,128,127,3]", "FALSE TRUE"]
