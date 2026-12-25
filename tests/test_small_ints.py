"""Small INTs (PLANS/small-ints.md): an integer -16384..16383 is the odd value
word 2n + 1 — no handle, no allocation — and every other value word is 0 or
an even handle address.

  - the makers pick the form by the value, and a small one costs nothing
  - every handle is at an even address, in both configurations
  - the readers take either form (a TYPE_INT handle may hold a small value:
    LOAD's placeholders, a test's hand-placed operand)
  - arithmetic and comparison at the edges of the range, against a model;
    every result is in its normal form (`IS`)
  - the words $0001..$00FF (0..127): high byte 0, and no "empty slot"
  - `IS`, `ID`, dict keys, the counting loop across the edge
  - a small INT where an object is needed is ERR_TYPE, never a read through it
  - the collector, at every allocation; SAVE / LOAD; a payload's arguments
    (SYS_ARG_INT)
"""

from __future__ import annotations

import pytest

from conftest import (B0, B3, ERROR_CODE_ZP, FREE_HEAD_ZP, NEXT_HANDLE_ZP, RESERVED_HEAD_ZP,
                      RV, TYPE_INT, W0, W1, W2, W3, screen_rows, small)
from test_names import _count, _fresh
from test_regressions import _text, err, out
from test_str import place_str
from test_val_cmp import run_cmp
from test_val_eq import run_val_eq

ERR_TYPE, ERR_INDEX, ERR_DIV_ZERO = 0x05, 0x0C, 0x02
GC_COUNTER, GC_END = 0x48, 0x0A
LO, HI = -16384, 16383
H_NEXT, H_FLAGS = 4, 7

EDGES = [-70000, -16385, -16384, -16383, -129, -128, -1, 0, 1, 127, 128, 16383, 16384, 70000]


def wrap(v: int) -> int:
    v &= 0xFFFF_FFFF
    return v - (1 << 32) if v & 0x8000_0000 else v


def is_small(v: int) -> bool:
    return LO <= v <= HI


def lit(n: int) -> str:
    return str(n) if n >= 0 else "(%d)" % n


def tf(b: bool) -> str:
    return "TRUE" if b else "FALSE"


# --- the makers -------------------------------------------------------------------

@pytest.mark.parametrize("n", [0, 1, -1, 5, 127, 128, 255, 256, -128, -129, HI, LO,
                               HI + 1, LO - 1, 65535, 65536, -65536, 2**31 - 1, -2**31])
def test_the_maker_picks_the_form_by_the_value(h, n):
    w = h.int_word(n)
    assert h.int_of(w) == n and h.type_of(w) == TYPE_INT
    if is_small(n):
        assert w == small(n) and w & 1
    else:
        assert w & 1 == 0 and w >= h.heap_base
        assert h.mpu.memory[w + 6] == TYPE_INT


def test_alloc_int_a_sa_ax(h):
    for a in range(256):
        h.call("alloc_int_a", a=a)
        assert h.read_word(RV) == small(a)
        h.call("alloc_int_sa", a=a)
        assert h.read_word(RV) == small(a - 256 if a >= 128 else a)
    for v in [0, 1, 255, 256, 0x3FFF, 0x4000, 0x4001, 0x7FFF, 0x8000, 0xFFFF]:
        h.call("alloc_int_ax", a=v & 0xFF, x=v >> 8)
        w = h.read_word(RV)
        assert h.int_of(w) == v
        assert bool(w & 1) == (v <= HI)


def test_alloc_int_b0_reads_the_value_where_it_is(h):
    for n in [5, -5, HI, LO, HI + 1, LO - 1, 0x12345678]:
        h.write_bytes(B0, list((n & 0xFFFFFFFF).to_bytes(4, "little")))
        h.call("alloc_int_b0")
        assert h.int_of(h.read_word(RV)) == n
        assert bool(h.read_word(RV) & 1) == is_small(n)
        assert h.read_bytes(B0, 4) == list((n & 0xFFFFFFFF).to_bytes(4, "little"))


def test_a_small_int_is_no_allocation(h):
    """No handle taken, no tick towards a collection, nothing on any list."""
    table, free, res = h.read_word(NEXT_HANDLE_ZP), h.read_word(FREE_HEAD_ZP), h.read_word(RESERVED_HEAD_ZP)
    counter = h.mpu.memory[0x48]                      # GC_COUNTER
    for n in (0, 1, -1, 127, 128, HI, LO) * 100:
        assert h.int_word(n) == small(n)
    assert (h.read_word(NEXT_HANDLE_ZP), h.read_word(FREE_HEAD_ZP),
            h.read_word(RESERVED_HEAD_ZP), h.mpu.memory[0x48]) == (table, free, res, counter)


def test_the_boxing_makers_always_make_a_handle(h):
    w = h.make_int(5)                                 # alloc_int_box
    assert w & 1 == 0 and h.mpu.memory[w + 6] == TYPE_INT and h.int_of(w) == 5
    h.call("alloc_int_zbox")
    z = h.read_word(RV)
    assert z & 1 == 0 and z != w and h.read_bytes(z, 4) == [0, 0, 0, 0]
    assert h.mpu.memory[z + 6] == TYPE_INT


# --- every handle is at an even address ---------------------------------------------

def _handles(h):
    out_, node = [], h.read_word(RESERVED_HEAD_ZP)
    while node:
        out_.append(node)
        node = h.read_word(node + H_NEXT)
    node = h.read_word(FREE_HEAD_ZP)
    while node:
        out_.append(node)
        node = h.read_word(node + H_NEXT)
    return out_


def test_every_handle_is_even_in_the_text_configuration(hfp):
    h = hfp
    assert h.handle_top & 1 == 0
    out(h, 'L=[]\nFOR I=0 TO 60: L.APPEND([I+70000,STR(I),(I,1.5)])\nL=0\nX=MEM()\n'
           'D=["A":1,"B":[1,2]]\nPRINT ID(D)%2,ID("A")%2,ID(70000)%2,ID(1.5)%2,ID(NONE)%2,ID(TRUE)%2\n')
    assert [t for t in map(_text, screen_rows(h)) if t] == ["0 0 0 0 0 0"]
    hs = _handles(h)
    assert len(hs) > 100 and all(x & 1 == 0 for x in hs)


def test_every_handle_is_even_in_the_graphics_configuration(built):
    from conftest import Harness, _boot, _load_prg, _load_symbols
    from py65.devices.mpu6502 import MPU
    mpu = MPU(); mpu.sp = 0xFF
    _load_prg(mpu, built[0])
    hh = Harness(mpu=mpu, sym=_load_symbols(built[1]))
    mpu.memory[hh.sym["GFX_CONFIG"]] = 1
    _boot(hh)
    assert hh.handle_top & 1 == 0 and hh.handle_top < 0xE000
    made = [hh.make_int(70000 + i) for i in range(20)] + [hh.alloc_str(3), hh.alloc_dict()]
    assert all(x & 1 == 0 for x in made + _handles(hh))


def test_the_statics_are_even(h):
    for name in ("NONE", "TRUE", "FALSE", "INT_MAX", "FLOAT_ONE", "STR_TRUE", "STR_FALSE",
                 "STR_NONE", "STR_CODE", "BUILTIN_FN", "STR_PARENT", "STR_SYS", "STR_ME",
                 "STR_SH_NAME"):
        assert h.sym[name] & 1 == 0, name
    assert "INT_0" not in h.sym and "INT_1" not in h.sym      # value words now


# --- the readers take either form ---------------------------------------------------

def _forms(h, n):
    """Every value word that stands for n: the normal one, and a handle.
    (Nothing roots them: the periodic collection is put off.)"""
    h.mpu.memory[GC_COUNTER] = 0xFF
    return [h.int_word(n)] + ([h.make_int(n)] if is_small(n) else [])


def _op(h, label, a, b):
    rsp = h.rsp
    h.rs_push(a); h.rs_push(b)
    h.call(label, max_steps=400_000)
    assert h.rsp == rsp
    return h.read_word(RV)


@pytest.mark.parametrize("label, model", [
    ("int_add", lambda a, b: a + b),
    ("int_sub", lambda a, b: a - b),
    ("int_mul", lambda a, b: a * b),
    ("int_div", lambda a, b: a // b),
    ("int_mod", lambda a, b: a % b),
    ("int_bitwise_and", lambda a, b: a & b),
    ("int_bitwise_or", lambda a, b: a | b),
    ("int_bitwise_xor", lambda a, b: a ^ b),
])
def test_binary_operations_on_every_pair_of_forms(h, label, model):
    for a in (-70000, LO, -1, 0, 1, 127, 128, HI, 70000):
        for b in (LO - 1, -128, -1, 1, 3, 255, HI, HI + 1):
            want = wrap(model(a, b))
            for wa in _forms(h, a):
                for wb in _forms(h, b):
                    r = _op(h, label, wa, wb)
                    assert h.int_of(r) == want, (label, a, b)
                    assert bool(r & 1) == is_small(want), (label, a, b)


def test_val_cmp_and_val_eq_on_every_pair_of_forms(h):
    for a in EDGES:
        for b in EDGES:
            want = (a > b) - (a < b)
            for wa in _forms(h, a):
                for wb in _forms(h, b):
                    assert run_cmp(h, wa, wb) == want, (a, b)
                    assert run_val_eq(h, wa, wb) == (a == b), (a, b)


def test_val_cmp_keeps_the_register_file_for_mixed_forms(h):
    a, b = h.make_int(5), small(7)
    for x, y in ((a, b), (b, a), (b, b), (small(-1), small(0))):
        h.write_bytes(0x10, list(range(0xA0, 0xB0)))
        run_cmp(h, x, y)
        assert h.read_bytes(0x10, 16) == list(range(0xA0, 0xB0))


@pytest.mark.parametrize("n, want", [(0, 0), (1, 1), (-1, 1), (127, 1), (128, 1), (LO, 1), (HI, 1)])
def test_val_truthy(h, n, want):
    for w in _forms(h, n):
        h.write_word(W0, w)
        h.call("val_truthy")
        assert h.mpu.a == want


def test_small_ints_against_other_types(h):
    s = place_str(h, h.scratch, list(b"A"))
    assert run_cmp(h, small(5), s) < 0 and run_cmp(h, s, small(5)) > 0      # a number < a string
    assert run_val_eq(h, small(1), h.sym["TRUE"]) == 1
    assert run_val_eq(h, small(0), h.sym["FALSE"]) == 1
    assert run_val_eq(h, small(0), h.sym["NONE"]) == 0
    assert run_val_eq(h, h.sym["NONE"], small(0)) == 0
    assert run_val_eq(h, small(1), small(1)) == 1 and run_val_eq(h, small(0), small(1)) == 0


# --- arithmetic at the edges, through the interpreter -------------------------------------

def _rows(h, src):
    return out(h, "CLS\n" + src, max_steps=40_000_000)


@pytest.mark.parametrize("a", EDGES)
def test_operators_at_the_edges_against_a_model(h, a):
    for b in EDGES:
        add, sub, mul = wrap(a + b), wrap(a - b), wrap(a * b)
        src = "A=%s\nB=%s\n" % (lit(a), lit(b))
        want = []
        src += "PRINT A+B,A-B,A*B\n"
        want.append("%d %d %d" % (add, sub, mul))
        if b:
            src += "PRINT A//B,A%B\n"
            want.append("%d %d" % (a // b, a % b))
        src += "PRINT A&B,A!B,A^B\n"
        want.append("%d %d %d" % (a & b, a | b, a ^ b))
        src += "PRINT A<B,A<=B,A==B,A<>B,A>B,A>=B\n"
        want.append(" ".join(tf(x) for x in (a < b, a <= b, a == b, a != b, a > b, a >= b)))
        # Every result is in its normal form: a small one is the same word
        # as a literal's, a wide one is an object of its own.
        src += "PRINT (A+B) IS %s,(A-B) IS %s,(A*B) IS %s\n" % (lit(add), lit(sub), lit(mul))
        want.append(" ".join(tf(is_small(x)) for x in (add, sub, mul)))
        src += "PRINT -A,^B,A IS %s\n" % lit(a)
        want.append("%d %d %s" % (wrap(-a), ~b, tf(is_small(a))))
        assert _rows(h, src) == want, (a, b)


@pytest.mark.parametrize("src, want", [
    ("PRINT 1<<13, 1<<14, (1<<13) IS 8192, (1<<14) IS 16384\n", ["8192 16384 TRUE FALSE"]),
    ("PRINT 16384>>1, (16384>>1) IS 8192, (-16385)>>1, 70000>>3\n", ["8192 TRUE -8193 8750"]),
    ("PRINT 2**13, 2**14, (2**14-1) IS 16383, (-2)**15, 0**0\n", ["8192 16384 TRUE -32768 1"]),
    ("PRINT 128*128, 128*127 IS 16256, 16384-1 IS 16383, -16385+1 IS -16384\n",
     ["16384 TRUE TRUE TRUE"]),
    ("PRINT 70000-60000 IS 10000, 70000-70000 IS 0, ABS(-16384), ABS(-16384) IS 16384\n",
     ["TRUE TRUE 16384 FALSE"]),
    ("PRINT -(-16384), -(-16383) IS 16383, +5 IS 5, -0 IS 0\n", ["16384 TRUE TRUE TRUE"]),
    ("PRINT 16383+1, 16383+1 IS 16384, -16384-1, 16383*2, -16384*2\n",
     ["16384 FALSE -16385 32766 -32768"]),
    ("PRINT 2147483647+1, -2147483647-2, 65536*65536\n", ["-2147483648 2147483647 0"]),
    ("X=16380\nX+=3\nPRINT X IS 16383\nX+=1\nPRINT X, X IS 16384\nX-=1\nPRINT X IS 16383\n",
     ["TRUE", "16384 FALSE", "TRUE"]),
    ("X=-16380\nX-=4\nPRINT X IS -16384\nX-=1\nPRINT X\nX+=1\nPRINT X IS -16384\n",
     ["TRUE", "-16385", "TRUE"]),
    ("PRINT 7//2, -7//2, 7%-3, -7%3, 7/2, 1/1 IS 1\n", ["3 -4 -2 2 3 TRUE"]),
    ("PRINT 5+1.5, 1.5+5, 5*0.5, 5==5.0, 5<5.5, 0==0.0, -1<0.0\n",
     ["6.5 6.5 2.5 TRUE TRUE TRUE TRUE"]),
    ("PRINT TRUE+1, 1+TRUE, TRUE+TRUE IS 2, 5-FALSE, TRUE==1, 1==TRUE, 0==FALSE\n",
     ["2 2 TRUE 5 TRUE TRUE TRUE"]),
    ("PRINT INT(\"12\") IS 12, INT(3.7) IS 3, INT(-3.7), INT(70000.0), INT(TRUE) IS 1\n",
     ["TRUE TRUE -3 70000 TRUE"]),
    ("PRINT LEN(\"ABC\") IS 3, LEN([1,2]) IS 2, ORD(\"A\") IS 65, CMP(1,2) IS -1, CMP(2,1) IS 1\n",
     ["TRUE TRUE TRUE TRUE TRUE"]),
])
def test_normal_form_of_results(hfp, src, want):
    assert out(hfp, src) == want


def test_division_by_a_small_zero(h):
    assert err(h, "PRINT 5//0\n") == ERR_DIV_ZERO
    assert err(h, "X=0\nPRINT 70000%X\n") == ERR_DIV_ZERO


# --- 0..127: the words $0001..$00FF ----------------------------------------------------

def test_the_low_words_in_every_kind_of_slot(h):
    """A word with a zero high byte is a value, not an empty slot and not a
    handle in page 0: lists, tuples, dicts (key and value), names, attributes."""
    src = ("L=[]\nFOR I=0 TO 130: L.APPEND(I)\n"
           "S=0\nFOR X IN L: S+=X\n"
           "PRINT S,L[0],L[1],L[127],L[128],L[-131],LEN(L)\n"
           "T=(0,1,127,0)\nPRINT T,T[0]+T[1]+T[2],0 IN T,2 IN T\n"
           "D=[0:0,1:127,127:1]\nPRINT D,D[0],D[1],D[127],0 IN D,2 IN D\nPRINT D[2]\n"
           "O=[:]\nO.A=0\nO.B=1\nPRINT O.A,O.B,O.A IS 0,O\n"
           "Z=0\nPRINT Z,Z IS 0,NOT Z,Z OR 7,Z AND 7,BOOL(Z),[Z]*3\n")
    assert out(h, src, max_steps=60_000_000) == [
        "8515 0 1 127 128 0 131",
        "(0,1,127,0) 128 TRUE FALSE",
        "[0:0,1:127,127:1] 0 127 1 TRUE FALSE", "NONE",
        "0 1 TRUE ['A':0,'B':1]",
        "0 TRUE TRUE 7 0 FALSE [0,0,0]"]


def test_the_collector_leaves_page_zero_alone(h):
    """A list whose slots hold every word $0001..$00FF: nothing is marked
    through them (the mark of a "handle" at $00xx would be a bit set in zero
    page), and the handle behind them is still reached."""
    lst = h.alloc_list(130)
    h.rs_push(lst)
    payload = h.read_word(lst) + 2
    for i in range(128):
        h.write_word(payload + 2 * i, 2 * i + 1)
    far = h.alloc_str(3)
    h.write_word(payload + 2 * 128, far)
    h.write_word(payload + 2 * 129, small(-1))
    dead = h.alloc_str(3)
    before = h.read_bytes(0, 0x200)
    h.call("gc_mark", max_steps=1_000_000)
    after = h.read_bytes(0, 0x200)
    own = set(range(0x10, 0x20)) | {GC_END, GC_END + 1}         # the collector's registers
    newly = [a for a in range(0x200) if (after[a] & ~before[a]) & 0x80 and a not in own]
    assert all(a >= 0x1F0 for a in newly)                       # (the HW stack: the call itself)
    assert before[0x08:0x0A] == after[0x08:0x0A]                # $0001 + H_FLAGS is SB
    assert h.mpu.memory[far + H_FLAGS] & 0x80 and not h.mpu.memory[dead + H_FLAGS] & 0x80
    h.call("gc_sweep", max_steps=1_000_000)
    h.call("gc_compact", max_steps=1_000_000)
    payload = h.read_word(lst) + 2
    assert [h.read_word(payload + 2 * i) for i in range(128)] == [2 * i + 1 for i in range(128)]
    assert h.read_word(payload + 2 * 128) == far and h.read_word(payload + 2 * 129) == 0xFFFF


def _out_collecting(h, src, max_steps=120_000_000):
    """Run src with a full gc_collect before every allocation — of a data
    block or of an INT handle; return the screen rows."""
    m = h.mpu
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    sentinel = 0xFFFE
    m.memory[0x100 + m.sp] = 0xFF; m.sp -= 1
    m.memory[0x100 + m.sp] = 0xFE; m.sp -= 1
    m.pc = h.sym["parser_eval"]
    at, hits = {h.sym["alloc"], h.sym["alloc_int_box"]}, 0
    for _ in range(max_steps):
        if m.pc == sentinel + 1:
            assert hits > 10
            return [t for t in map(_text, screen_rows(h)) if t]
        assert m.pc != h.sym["error_handler"], "panic $%02X" % m.memory[ERROR_CODE_ZP]
        if m.pc in at:
            hits += 1
            saved = (m.pc, m.a, m.x, m.y, m.p, list(m.memory[0x10:0x20]))
            h.call("gc_collect", max_steps=2_000_000)
            m.pc, m.a, m.x, m.y, m.p = saved[:5]
            m.memory[0x10:0x20] = saved[5]     # the allocators keep the W/B file
        m.step()
    raise TimeoutError


@pytest.mark.parametrize("src, want", [
    # Small and wide INTs side by side in every container, on RS while a
    # literal is built, in names; garbage in between.
    ('L=[0,1,70000,127,128,-1,80000,16383,-16384]\nG="X"*300\nG=0\n'
     'T=(0,L[2]+1,1,"A"+STR(L[3]))\nD=[0:1,70000:0,1:L,"K":0]\n'
     'S=0\nFOR X IN L: S+=X\nPRINT S\nPRINT T\nPRINT D[0],D[70000],D[1][4],D["K"]\n'
     'PRINT L[0:5]\nPRINT L[5:]\n',
     ["150254", "(0,70001,1,'A127')", "1 0 128 0", "[0,1,70000,127,128]",
      "[-1,80000,16383,-16384]"]),
    # Arithmetic that crosses the edge both ways while everything moves.
    ('A=16380\nL=[]\nFOR I=0 TO 7:\n A+=1\n L.APPEND(A)\n L.APPEND(STR(A))\nPRINT L[0],L[6],L[8],L[14]\n'
     'FOR I=0 TO 7: A-=1\nPRINT A, A IS 16380\n',
     ["16381 16384 16385 16388", "16380 TRUE"]),
    ('D=[:]\nFOR I=-3 TO 3: D[I*20000]=I\nD["A"]=0\nPRINT D.KEYS()[0:4]\nPRINT D.KEYS()[4:]\nPRINT D.VALUES()\n'
     'DEL D[0]\nPRINT LEN(D),-20000 IN D,0 IN D,D[60000]\n',
     ["[-60000,-40000,-20000,0]", "[20000,40000,60000,'A']", "[-3,-2,-1,0,1,2,3,0]",
      "7 TRUE FALSE 3"]),
])
def test_under_a_collection_at_every_allocation(h, src, want):
    assert _out_collecting(h, src) == want


# --- IS, ID -------------------------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("PRINT 5 IS 5, 0 IS 0, -1 IS -1, 5 IS 6, 5 IS NOT 5, 5 IS 5.0, 1 IS TRUE\n",
     ["TRUE TRUE TRUE FALSE FALSE FALSE FALSE"]),
    ("X=5\nY=X\nZ=2+3\nPRINT X IS Y, X IS Z, [5][0] IS X, LEN(\"ABCDE\") IS X\n",
     ["TRUE TRUE TRUE TRUE"]),
    ("X=70000\nY=X\nZ=69999+1\nPRINT X IS Y, X IS Z, X==Z\n", ["TRUE FALSE TRUE"]),
    # ID is the value word: 2n + 1 for a small INT, a handle's (even) address.
    ("PRINT ID(0), ID(1), ID(5), ID(127), ID(128), ID(16383), ID(-1), ID(-16384)\n",
     ["1 3 11 255 257 32767 65535 32769"]),
    ("X=70000\nPRINT ID(X)==ID(X), ID(X)%2, ID(X)>ID(16383)\n", ["TRUE 0 TRUE"]),
])
def test_is_and_id(hfp, src, want):
    assert out(hfp, src) == want


# --- dict keys ----------------------------------------------------------------------------

def test_integer_keys_of_both_forms_are_one_ordered_run(hfp):
    keys = [5, -3, 0, 127, 128, -128, 16383, 16384, -16384, -16385, 70000, -70000, 1, 255, 256]
    src = "D=[:]\n" + "".join("D[%s]=%d\n" % (lit(k), i) for i, k in enumerate(keys))
    src += 'D["A"]=99\nD[2.5]=98\n'
    src += "K=D.KEYS()\nPRINT LEN(D)\nFOR I=0 TO 7: PRINT K[I],\nPRINT\nFOR I=8 TO 16: PRINT K[I],\nPRINT\n"
    order = sorted(keys + [2.5])
    for k in (0, -3, 16384, -16385, 16383, 127):
        src += "PRINT D[%s],\n" % lit(k)
    src += "PRINT\nPRINT D[1.0], D[TRUE], D[FALSE], 127 IN D, 126 IN D, 70000 IN D, 70001 IN D\n"
    rows = out(hfp, src, max_steps=60_000_000)
    assert rows[0] == "17"
    assert rows[1] == "".join(str(k) for k in order[:8])
    assert rows[2] == "".join(str(k) for k in order[8:]) + "A"
    assert rows[3] == "".join(str(keys.index(k)) for k in (0, -3, 16384, -16385, 16383, 127))
    assert rows[4] == "%d %d %d TRUE FALSE TRUE FALSE" % (keys.index(1), keys.index(1), keys.index(0))


def test_a_key_is_found_by_either_form(h):
    """A dict holding the key 5 as a word is searched with a handle that
    holds 5 (and the other way round)."""
    d = h.alloc_dict()
    h.rs_push(d)
    for key, val in ((small(5), small(1)), (h.make_int(9), small(2))):
        h.rs_push(d); h.rs_push(key); h.rs_push(val)
        h.call("dict_set", max_steps=400_000)
    for key, hit in ((small(5), 1), (h.make_int(5), 1), (small(9), 1), (h.make_int(9), 1),
                     (small(7), 0), (h.make_int(7), 0), (small(0), 0)):
        h.write_word(W0, d); h.write_word(W1, key)
        h.call("dict_search", max_steps=400_000)
        assert h.mpu.a == hit, key


# --- the counting loop across the edge ------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("FOR I=16381 TO 16386: PRINT I,\nPRINT\nPRINT I, I IS 16387\n",
     ["163811638216383163841638516386", "16387 FALSE"]),
    ("FOR I=-16382 TO -16386 STEP -1: PRINT I,\nPRINT\nPRINT I\n",
     ["-16382-16383-16384-16385-16386", "-16387"]),
    ("FOR I=16386 TO 16381 STEP -2: PRINT I,\nPRINT\nPRINT I IS 16380\n",
     ["163861638416382", "TRUE"]),
    ("FOR I=0 TO 40000 STEP 20000: PRINT I,\nPRINT\nFOR I=40000 TO 0 STEP -20000: PRINT I,\n",
     ["02000040000", "40000200000"]),
    ("FOR I=0 TO 3 STEP TRUE: PRINT I,\nPRINT\nFOR I=3 TO 0 STEP -1: PRINT I,\n", ["0123", "3210"]),
    ("FOR I=5 TO 1: PRINT I,\nPRINT \"-\"\nFOR I=1 TO 5 STEP -1: PRINT I,\nPRINT \"-\"\n", ["-", "-"]),
    ("N=0\nFOR I=-2 TO 2: N+=I*I\nPRINT N, I IS 3\n", ["10 TRUE"]),
])
def test_the_counting_loop(h, src, want):
    assert out(h, src) == want


# --- where an object is needed ------------------------------------------------------------

@pytest.mark.parametrize("value", ["0", "1", "5", "127", "128", "(-1)", "70000"])
@pytest.mark.parametrize("stmt", [
    "PRINT X.A\n", "X.A=1\n", "X.A+=1\n", "PRINT X[0]\n", "X[0]=1\n", "X[0]+=1\n", "X()\n",
    "PRINT LEN(X)\n", "FOR A IN X: PASS\n", "DEL X[0]\n", "PRINT 1 IN X\n", "X.APPEND(1)\n",
    "PRINT X.UPPER()\n", "PRINT X.KEYS()\n", "PRINT X+NONE\n", "PRINT NONE+X\n", "PRINT X+[1]\n",
    "PRINT [1]+X\n", "PRINT X-\"A\"\n", "PRINT ORD(X)\n", "PRINT \"-\".JOIN(X)\n",
    "PRINT \"-\".JOIN([X])\n", "PRINT \"ABC\".FIND(X)\n", "PRINT X IN \"ABC\"\n", "PRINT X[0:1]\n",
    "PRINT \"ABC\"[\"A\":X]\n", "PRINT [1,2][X:\"A\"]\n", "PRINT [1,2][\"A\"]\n",
    "PRINT FLOAT(\"1\").A\n" , "PRINT -\"A\"+X\n", "PRINT X<<\"A\"\n", "PRINT \"A\"**X\n",
])
def test_a_small_int_is_no_object(hfp, value, stmt):
    assert err(hfp, "X=%s\n%s" % (value, stmt)) == ERR_TYPE


def test_a_pattern_does_not_take_an_int(h):
    for v in ("0", "5", "70000"):
        assert err(h, "X=%s\nA,B=X\n" % v) == ERR_TYPE


@pytest.mark.parametrize("src, want", [
    ('X=5\nPRINT "A"+X, X+"A", STR(X)+"!", REPR(X), [X]*3, "AB"*2, 2*"AB", [X,0]*2\n',
     ["A5 5A 5! 5 [5,5,5] ABAB ABAB [5,0,5,0]"]),
    ('L=[10,20,30,40]\nX=1\nPRINT L[X], L[-1], L[0:X], L[X:], L[-2:], "ABCD"[X], "ABCD"[X:3]\n',
     ["20 40 [10] [20,30,40] [30,40] B BC"]),
    ('X=1\nPRINT CHR(X+64), HEX(255), HEX(-1), ABS(-5), ABS(5) IS 5, TYPE(X)==TYPE(70000)\n',
     ["A 0XFF -0X01 5 TRUE TRUE"]),
    ('L=[3,1,2]\nL.INSERT(0,9)\nL.INSERT(-1,8)\nPRINT L, L.POP(), L.POP() IS 8\n'
     'POKE(704,7)\nPRINT PEEK(704), PEEK(704) IS 7\n',
     ["[9,3,1,8,2] 2 TRUE", "7 TRUE"]),
    ('PRINT [0,1,-1,127,128,16383,-16384,16384,-16385]\nPRINT (0,), [0:0], STR(-16384), STR(0)\n',
     ["[0,1,-1,127,128,16383,-16384,16384,-1638", "5]", "(0,) [0:0] -16384 0"]),
    ('IF 0: PRINT "T"\nELSE: PRINT "F"\nIF 1: PRINT "T"\nW=3\nWHILE W: W-=1\nPRINT W IS 0\n',
     ["F", "T", "TRUE"]),
    ('L=[5,6]\nL[0]=L[1]+2\nL[1]+=L[0]\nA,B=L\nA,B=B,A\nPRINT L,A,B,A IS 14\n', ["[8,14] 14 8 TRUE"]),
    ('F="RETURN N*2"\nG="RETURN N"\nPRINT F(N=21), G(N=0) IS 0, F(N=8192), F(N=8191) IS 16382\n',
     ["42 TRUE 16384 TRUE"]),
    ('PRINT 5.5//1 IS 5, RND(1) IS 0, 3 IN [1.0,3.0], 3.0 IN [3], [1,2]==[1.0,2.0]\n',
     ["FALSE TRUE TRUE TRUE TRUE"]),
])
def test_small_ints_as_values(hfp, src, want):
    assert out(hfp, src) == want


def test_a_bad_index_is_still_an_index_error(h):
    assert err(h, "L=[1,2]\nPRINT L[2]\n") == ERR_INDEX
    assert err(h, "L=[1,2]\nPRINT L[-3]\n") == ERR_INDEX
    assert err(h, "L=[1,2]\nPRINT L[70000]\n") == ERR_INDEX


# --- nothing is allocated ---------------------------------------------------------------------

@pytest.mark.parametrize("base, more", [
    ("X=1\nL=[1,2]\n", "X=5\nX+=1\nX=X*3-2\nL[0]=L[1]+2\nL[1]=X\nX=L[0]-L[1]\nX=-X\nX=X//3%7\n"),
    ("X=1\nO=[\"A\":1]\n", "O.A=X+1\nO.A=O.A+1\nX=O.A*2\nX=X&3!8^1\nX=X<<2>>1\n"),
    ("X=1\nB=X<2\n", "B=X<2\nB=X==1\nB=X<>X+1\nB=X IS 1\nB=1 IN [X]\nB=NOT X\n"),
    ("X=1\nS=\"A\"\n", "X=LEN(S)\nX=ORD(S)\nX=CMP(X,1)\nX=ABS(-X)\nX=INT(X)\n"),
])
def test_small_arithmetic_takes_no_handle(h, built, base, more):
    """Whatever the statements leave in a name that is bound already: no
    handle and no data block."""
    labels = ["_handle_take", "alloc"]
    n0 = _count(_fresh(built), base, labels)
    n1 = _count(_fresh(built), base + more + more, labels)
    # (a list literal — `1 IN [X]` — is a block of its own each time)
    extra = 2 * more.count("[X]")
    assert n1["_handle_take"] == n0["_handle_take"] + extra
    assert n1["alloc"] == n0["alloc"] + extra


def test_the_counting_loop_takes_no_handle(h, built):
    labels = ["_handle_take", "preamble"]
    n1 = _count(_fresh(built), "X=0\nFOR I=0 TO 0: X=X+I\n", labels)
    n100 = _count(_fresh(built), "X=0\nFOR I=0 TO 99: X=X+I\n", labels, max_steps=20_000_000)
    assert n100 == n1


def test_a_list_of_small_ints_is_its_slots(h):
    """1000 small INTs: the list's block and nothing else."""
    hh = h
    before = hh.read_word(NEXT_HANDLE_ZP)
    out(hh, "L=[0]*1000\nFOR I=0 TO 999: L[I]=I*3-1500\nPRINT L[0],L[999],MEM()>0\n",
        max_steps=120_000_000)
    assert [t for t in map(_text, screen_rows(hh)) if t] == ["-1500 1497 TRUE"]
    assert (before - hh.read_word(NEXT_HANDLE_ZP)) // 8 < 40          # no handle per element


# --- the fast pair in int_add / int_sub ----------------------------------------------------------

def test_small_pairs_do_not_unpack(h, built):
    """Two small INTs whose sum is small never reach int_enter2; a sum past
    the edge, or a handle on either side, does."""
    def enters(src):
        return _count(_fresh(built), src, ["int_enter2"])["int_enter2"]
    assert enters("X=5\nY=X+3\nY=X-3\nY=X+X-X\nY+=1\nY-=1\n") == 0
    assert enters("X=16383\nY=X+1\n") == 1
    assert enters("X=-16384\nY=X-1\n") == 1
    assert enters("X=70000\nY=X+1\nY=1-X\n") == 2
    assert enters("X=5\nY=X+TRUE\n") == 1


# --- SAVE / LOAD ------------------------------------------------------------------------------

@pytest.mark.parametrize("value", [
    "[0,1,-1,127,128,16383,-16384,16384,-16385,70000,[5,5],\"A\"]",
    "(0,(1,(127,128)),[0:0,1:1,-1:70000])",
    "[5:[5:5]]", "0", "5", "-1", "16383", "-16384", "16384", "[0]*300",
])
def test_save_load_round_trip(hd, value):
    src = ('L=%s\nSAVE("T",L)\nM=LOAD("T")\nPRINT M==L, TYPE(M)==TYPE(L), STR(M)==STR(L)\n' % value)
    assert out(hd, src, max_steps=120_000_000) == ["TRUE TRUE TRUE"]


def test_loaded_small_ints_are_words(hd):
    src = ('SAVE("T",[0,5,16383,-16384,16384,70000])\nM=LOAD("T")\n'
           'PRINT M[0] IS 0, M[1] IS 5, M[2] IS 16383, M[3] IS -16384, M[4] IS 16384, M[1]+M[5]\n')
    assert out(hd, src) == ["TRUE TRUE TRUE TRUE FALSE 70005"]


# --- a payload's arguments: SYS_ARG_INT -----------------------------------------------------------

SYS_ARG_INT = 0x0820 + 3 * 51
REGS = (W1, W2, W3, B0, B0 + 2, B0 + 4)


def test_the_slot_and_the_kernels_start(h):
    m = h.mpu.memory
    target = h.sym["arg_int_x"]
    assert list(m[SYS_ARG_INT:SYS_ARG_INT + 3]) == [0x4C, target & 0xFF, target >> 8]
    assert h.sym["cold"] == SYS_ARG_INT + 3 == 0x08BC
    assert bytes(m[0x0801:0x080D]) == bytes([0x0B, 0x08, 0x0A, 0x00, 0x9E]) + b"2236" + bytes(3)
    assert (h.read_word(0x0816), h.read_word(0x0818)) == (small(0), small(1))   # SYSD_INT0 / 1


@pytest.mark.parametrize("n", [0, 1, 5, 127, 128, 255, 256, -1, -128, HI, LO, HI + 1, LO - 1,
                               65535, 70000, -70000, 0x12345678])
def test_arg_int_x(h, n):
    """The value word in an argument register becomes the integer's low 16
    bits; A is its low byte and X the next register."""
    for reg in REGS:
        for w in _forms(h, n):
            h.write_bytes(0x10, [0xEE] * 16)
            h.write_word(reg, w)
            h.mpu.pc = 0                                   # (call sets it)
            h.call("arg_int_x", x=reg)
            assert h.read_word(reg) == n & 0xFFFF
            assert h.mpu.a == n & 0xFF and h.mpu.x == reg + 2
            others = [a for a in range(0x10, 0x20) if a not in (reg, reg + 1)]
            assert all(h.mpu.memory[a] == 0xEE for a in others)


def test_arg_int_x_takes_integers_only(h):
    s = place_str(h, h.scratch, list(b"A"))
    for w in (s, h.sym["TRUE"], h.sym["NONE"], h.alloc_list(1)):
        h.write_word(W1, w)
        h.call("arg_int_x", x=W1, expect_panic=True)
        assert h.mpu.memory[ERROR_CODE_ZP] == ERR_TYPE


def test_a_payload_gets_its_arguments_as_value_words(h):
    # LDX #W1 ; JSR SYS_ARG_INT ; JSR SYS_ARG_INT ; SEC ; LDA W1 ; SBC W2 ; STA W0 ;
    # LDA W1+1 ; SBC W2+1 ; STA W0+1 ; CLC ; RTS  →  the low 16 bits of a - b
    code = ("\\xA2\\x12\\x20\\xB9\\x08\\x20\\xB9\\x08\\x38\\xA5\\x12\\xE5\\x14\\x85\\x10"
            "\\xA5\\x13\\xE5\\x15\\x85\\x11\\x18\\x60")
    src = ('F=CODE("%s")\nPRINT F(7,2), F(70000,1), F(300,70000-65536), F(0,0) IS 0\n' % code)
    assert out(h, src) == ["5 4463 61372 TRUE"]
    assert err(h, 'F=CODE("%s")\nF("A",1)\n' % code) == ERR_TYPE
    # C set on return: W0 is a value word — an argument handed straight back.
    back = "\\xA5\\x12\\x85\\x10\\xA5\\x13\\x85\\x11\\x38\\x60"     # W0 = W1 ; SEC ; RTS
    src = 'CLS\nF=CODE("%s")\nL=[1]\nPRINT F(5) IS 5, F(0) IS 0, F(-1), F(L) IS L, F(70000)\n' % back
    assert out(h, src) == ["TRUE TRUE -1 TRUE 70000"]
