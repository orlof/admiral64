"""The array round (2026-12): array.asm's containers and sequence operations.

  - `_array_grow` cannot lose a carry: a block too large to double is ERR_OOM
  - an empty list has room (`list_new`), and an append with room builds no
    frame and touches no W/B register; `_array_grow` has no frame of its own
  - `INSERT` / `DEL` move the slots with mem_copy_up / mem_copy_down, on any
    side of a page boundary — lists and dicts
  - a new container's slots are not initialised, and nothing reads what lies
    past O_LEN (the collector included)
  - slice, `+`, `*` and `IN` take no frame; `+` and `*` allocate one object
    through one allocator for the three sequence types
  - `seq * n` multiplies (mul32): the cost does not depend on n beyond the
    copying itself
  - `dict_alloc` builds no frame

Most tests run a short Admiral program through parser_eval and compare what
it leaves with a Python model; a few call a routine directly or count frames
(entries of `preamble`).
"""

import pytest

from conftest import (B0, ERROR_CODE_ZP, FSP_ZP, RV, TYPE_DICT, TYPE_LIST, TYPE_STR, W0, W1, W2, W3,
                      run_src)
from test_int_add import H_PTR, H_SIZE, H_TYPE, O_HEADER, O_LEN, place_int
from test_list import list_capacity, place_list, read_list
from test_names import _count, _fresh
from test_regressions import err, out

ERR_OOM, ERR_TYPE, ERR_INDEX = 0x01, 0x05, 0x0C
GC_DEST = 0x2F
ALLOC_SIZE = 0x24
TYPE_TUPLE = 0x24


def read_int(h, handle):
    """The value of an inline INT."""
    v = h.read_word(handle + H_PTR) | h.read_word(handle + H_SIZE) << 16
    return v - (1 << 32) if v & 0x80000000 else v


def ints(h, src):
    """Run src, whose last statement is an expression that gives a list (or a
    tuple) of integers; return them."""
    return [read_int(h, x) for x in read_list(h, run_src(h, src, max_steps=60_000_000))]


def regs(h):
    return bytes(h.mpu.memory[W0:W0 + 16])


def set_regs(h):
    for i in range(16):
        h.mpu.memory[W0 + i] = 0xA0 + i


# --- _array_grow: the lost carry -----------------------------------------------

@pytest.mark.parametrize("h_size", [0x8000, 0x8002, 0xC002, 0xFFFE])
def test_grow_of_a_block_past_32k_is_oom(h, h_size):
    """Twice the payload does not fit 16 bits: ERR_OOM — not a request for a
    few bytes, which heap_realloc would take as a cut."""
    lst = place_list(h, h.scratch + 0x80, [])
    h.write_word(lst + H_SIZE, h_size)
    h.write_word(W0, lst)
    h.rs_push(lst)
    h.call("_array_grow", expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == ERR_OOM
    assert h.read_word(lst + H_SIZE) == h_size            # nothing was cut


@pytest.mark.parametrize("slots, want", [(0, 4), (1, 4), (2, 4), (3, 6), (4, 8), (5, 10), (100, 200)])
def test_grow_doubles_with_a_floor(h, slots, want):
    kids = [h.make_int(i) for i in range(slots)]
    lst = h.alloc_list(slots)                             # full: capacity = length
    obj = h.read_word(lst + H_PTR)
    for i, k in enumerate(kids):
        h.write_word(obj + O_HEADER + 2 * i, k)
    h.rs_push(lst)                                        # (a root)
    set_regs(h)
    h.write_word(W0, lst)
    before = regs(h)
    h.call("_array_grow")
    assert list_capacity(h, lst) == want
    assert [read_int(h, x) for x in read_list(h, lst)] == list(range(slots))
    assert regs(h) == before                              # heap_realloc's frame keeps them


# --- the empty list, and append ------------------------------------------------

def test_empty_list_has_room(h):
    lst = run_src(h, "L=[]\nL\n")
    assert h.mpu.memory[lst + H_TYPE] == TYPE_LIST
    assert read_list(h, lst) == [] and list_capacity(h, lst) == 4


@pytest.mark.parametrize("n", [0, 1, 3, 4, 5, 8, 9, 127, 128, 129, 255, 256, 257, 300])
def test_append_n(h, n):
    assert ints(h, "L=[]\nFOR I=1 TO %d: L.APPEND(I*3)\nL\n" % n) == [i * 3 for i in range(1, n + 1)]


def test_append_with_room_builds_no_frame_and_no_realloc(h, built):
    base = "L=[1]\nX=0\n"
    a = _count(_fresh(built), base, ["preamble", "heap_realloc"])
    b = _count(_fresh(built), base + "L.APPEND(2)\nL.APPEND(3)\nL.APPEND(4)\n", ["preamble", "heap_realloc"])
    assert b == a
    # The fifth item: array_insert's frame and heap_realloc's, once.
    c = _count(_fresh(built), base + "L.APPEND(2)\nL.APPEND(3)\nL.APPEND(4)\nL.APPEND(5)\n",
               ["preamble", "heap_realloc"])
    assert c == {"preamble": a["preamble"] + 2, "heap_realloc": a["heap_realloc"] + 1}


def test_list_literal_builds_no_frame_per_item(h, built):
    a = _count(_fresh(built), "L=[1]\n", ["preamble", "heap_realloc"])
    b = _count(_fresh(built), "L=[1,2,3,4]\n", ["preamble", "heap_realloc"])
    assert a == b and a["heap_realloc"] == 0


@pytest.mark.parametrize("have, cap", [(0, 4), (3, 4), (4, 4), (0, 0), (127, 128), (128, 128), (200, 300)])
def test_list_append_keeps_the_register_file(h, have, cap):
    """With room or without (the slow path has a frame): W0..W3 / B0..B7 are
    the caller's — the plugin slot's contract, and SPLIT's and the disk's."""
    kids = [place_int(h, h.scratch + 0x400 + 8 * i, i) for i in range(have + 1)]
    lst = h.alloc_list(cap)
    h.write_word(h.read_word(lst + H_PTR) + O_LEN, have)
    obj = h.read_word(lst + H_PTR)
    for i in range(have):
        h.write_word(obj + O_HEADER + 2 * i, kids[i])
    h.rs_push(lst)                                         # (a root)
    rsp = h.rsp
    h.rs_push(lst); h.rs_push(kids[have])
    set_regs(h)
    before = regs(h)
    h.call("list_append")
    assert regs(h) == before and h.rsp == rsp
    assert read_list(h, lst) == kids


# --- insert / del: the slot moves ----------------------------------------------

@pytest.mark.parametrize("n, at", [
    (0, 0), (1, 0), (1, 1), (5, 0), (5, 2), (5, 5), (5, 99),
    (127, 0), (128, 0), (129, 0), (129, 1), (130, 127), (130, 128), (130, 129),
    (255, 0), (256, 0), (257, 0), (257, 128), (257, 256), (257, 257), (300, 1), (300, 299),
    (300, -1), (300, -300), (300, -301),
])
def test_insert_moves_the_tail(h, n, at):
    model = list(range(n))
    model.insert(at, 999)
    got = ints(h, "L=[]\nFOR I=0 TO %d: L.APPEND(I)\nL.INSERT(%d,999)\nL\n" % (n - 1, at))
    assert got == model


@pytest.mark.parametrize("n, at", [
    (1, 0), (2, 0), (2, 1), (5, 2), (5, -1), (128, 0), (129, 0), (129, 127), (129, 128),
    (257, 0), (257, 1), (257, 128), (257, 255), (257, 256), (300, 0), (300, 299), (300, -300),
])
def test_del_closes_the_gap(h, n, at):
    model = list(range(n))
    del model[at]
    assert ints(h, "L=[]\nFOR I=0 TO %d: L.APPEND(I)\nDEL L[%d]\nL\n" % (n - 1, at)) == model


def test_array_del_past_the_end_does_nothing(h):
    kids = [h.make_int(i) for i in range(3)]
    lst = place_list(h, h.scratch + 0x80, kids, capacity=4)
    for index in (3, 4, 0x100, 0xFFFF):
        h.rs_push(lst)
        h.write_word(FSP_ZP, h.read_word(FSP_ZP) - 2)
        h.write_word(h.read_word(FSP_ZP), index)
        h.call("array_del")
        assert read_list(h, lst) == kids


def test_insert_and_del_in_turns(h):
    """A mixed run against the model: fronts, middles, ends, growth in between."""
    model, src = [], ["L=[]\n"]
    seed = 7
    for step in range(260):
        seed = (seed * 73 + 41) % 1021
        if model and seed % 5 == 0:
            i = seed % len(model)
            del model[i]
            src.append("DEL L[%d]\n" % i)
        else:
            i = seed % (len(model) + 1)
            model.insert(i, step)
            src.append("L.INSERT(%d,%d)\n" % (i, step))
    assert ints(h, "".join(src) + "L\n") == model


@pytest.mark.parametrize("n", [3, 9, 130, 260])
def test_dict_inserts_at_the_front_and_deletes(h, n):
    """Keys in falling order: every insert opens slot 0 and moves all the
    entries (mem_copy_up, past a page from 129 entries on)."""
    src = ("D=[:]\nFOR I=%d TO 1 STEP -1: D[I]=I*7\n" % n
           + "DEL D[1]\nDEL D[%d]\n" % n
           + "S=0\nFOR K IN D.KEYS(): S=S+K*1000+D[K]\nPRINT LEN(D),S,D[2],D[%d]\n" % (n - 1))
    keys = range(2, n)
    want = sum(k * 1000 + k * 7 for k in keys)
    assert out(h, src, max_steps=60_000_000) == ["%d %d 14 %d" % (len(keys), want, (n - 1) * 7)]


@pytest.mark.parametrize("size", [0, 1, 2, 3, 254, 255, 256, 257, 258, 511, 512, 513, 700])
@pytest.mark.parametrize("gap", [1, 2, 200])
def test_mem_copy_up(h, size, gap):
    """W3 bytes from (W2) to (GC_DEST), the destination above the source and
    overlapping it; the bytes around are left alone."""
    m = h.mpu.memory
    base = h.scratch + 0x123
    for i in range(size + gap + 8):
        m[base - 4 + i] = (i * 7 + 3) & 0xFF
    want = bytearray(m[base - 4:base + size + gap + 4])
    want[4 + gap:4 + gap + size] = want[4:4 + size]
    h.write_word(W2, base)
    h.write_word(GC_DEST, base + gap)
    h.write_word(W3, size)
    h.call("mem_copy_up")
    assert bytes(m[base - 4:base + size + gap + 4]) == bytes(want)
    assert h.read_word(W2) == base - 0x100 and h.read_word(GC_DEST) == base + gap - 0x100
    assert h.read_word(W3) == size


# --- slots that are not initialised --------------------------------------------

def test_allocator_leaves_the_register_file_alone(h):
    for label, a in (("_array_alloc_init", 5), ("list_new", 0), ("dict_alloc", 0)):
        set_regs(h)
        before = regs(h)
        h.call(label, a=a, x=TYPE_LIST)
        assert regs(h) == before, label
    lst = h.read_word(RV)
    assert h.mpu.memory[lst + H_TYPE] == TYPE_DICT and h.read_word(h.read_word(lst + H_PTR)) == 0


def test_seq_new_sets_length_and_destination(h):
    for type_, want_len in ((TYPE_STR, 10), (TYPE_LIST, 5), (TYPE_TUPLE, 5)):
        h.write_word(ALLOC_SIZE, 10)                        # payload bytes
        h.call("seq_new", x=type_)
        obj = h.read_word(h.read_word(RV) + H_PTR)
        assert h.mpu.memory[h.read_word(RV) + H_TYPE] == type_
        assert h.read_word(obj + O_LEN) == want_len
        assert h.read_word(GC_DEST) == obj + O_HEADER
        assert h.read_word(h.read_word(RV) + H_SIZE) == 12


def test_garbage_past_o_len_is_never_read(h):
    """The heap above the live data is dirtied with bytes that look like
    handles; containers allocated there keep them in their unused capacity
    (and, for a moment, in their slots). Collections, compaction, growth,
    rendering and a comparison never look at them."""
    src = (
        'J=""\nFOR I=1 TO 6: J=J+"\\xFF\\xEE\\xDD\\xCC\\xBB\\xAA\\x99\\x88"*40\n'   # 1.9 KB of junk, dead at once
        'J=0\nX=MEM()\n'                                                  # compacted: the junk is above NEXT_DATA
        'A=[]\nB=[:]\nC=(1,2,3)\nE=[7]*3\nG=E[1:2]\nH=E+[8]\nK=["Q":C]\n'
        'A.APPEND(5)\nB["Z"]=A\nX=MEM()\n'
        'FOR I=1 TO 300: Y=[I,I]\n'                                        # the periodic mark + sweep
        'X=MEM()\nA.APPEND(6)\nB["Y"]=2\n'
        'PRINT A,B,C\nPRINT E,G,H,K,A==[5,6]\n'
    )
    assert out(h, src, max_steps=80_000_000) == [
        "[5,6] ['Y':2,'Z':[5,6]] (1,2,3)", "[7,7,7] [7] [7,7,7,8] ['Q':(1,2,3)] TRUE"]


# --- slice, +, *, IN: one allocator, no frame -----------------------------------

_OPERANDS = 'S="ABCDEF"\nL=[1,2,3,4]\nT=(1,2,3)\nN=3\nX=0\n'


@pytest.mark.parametrize("expr", [
    "S+S", "L+L", "T+T", "S[1:4]", "L[1:3]", "T[:2]", "S*N", "L*N", "T*N", "N*L", "N IN L", "9 IN T", "[:]",
])
def test_sequence_operations_build_no_frame(h, built, expr):
    """Against a statement that binds the same name to one of the operands:
    the operation adds no frame of its own."""
    a = _count(_fresh(built), _OPERANDS + "X=N\n", ["preamble"])
    b = _count(_fresh(built), _OPERANDS + "X=%s\n" % expr, ["preamble"])
    assert b == a


@pytest.mark.parametrize("expr", ["S+S", "L+L", "T+T", "S*N", "L*N", "T*N", "L[1:3]", "S[1:]", "T[:2]"])
def test_sequence_operations_allocate_one_object(h, built, expr):
    """(`alloc` is the data allocator: a slice bound left out is a static,
    the others here are names.)"""
    a = _count(_fresh(built), _OPERANDS + "X=N\n", ["alloc"])
    b = _count(_fresh(built), _OPERANDS + "X=%s\n" % expr, ["alloc"])
    assert b["alloc"] - a["alloc"] == 1


@pytest.mark.parametrize("expr, want", [
    ('"AB"*0', ""), ('"AB"*1', "AB"), ('"AB"*3', "ABABAB"), ('"AB"*-2', ""), ('"AB"*TRUE', "AB"),
    ('"AB"*FALSE', ""), ('3*"AB"', "ABABAB"), ('""*5', ""), ('""*40000', ""), ('""*65535', ""),
    ('"X"*255', "X" * 255), ('"X"*256', "X" * 256), ('"XY"*128', "XY" * 128), ('"XYZ"*100', "XYZ" * 100),
    ('("A"*300)*2', "A" * 600),
])
def test_repeat_strings(h, expr, want):
    """Length, both ends, and every byte counted."""
    src = ('S=%s\nN=0\nFOR C IN S: N=N+ORD(C)\nPRINT LEN(S),N,"<"+S[:3]+S[-3:]+">"\n' % expr)
    assert out(h, src, max_steps=60_000_000) == [
        "%d %d <%s>" % (len(want), sum(map(ord, want)), want[:3] + want[-3:])]


def test_repeat_strings_against_a_loop(h):
    """The same strings built by concatenation: `*` and `+` agree, past a page."""
    src = ('A=""\nFOR I=1 TO 300: A=A+"XYZ"\n'
           'B="XYZ"*300\nPRINT LEN(A),LEN(B),A==B,B[897:],("XYZ"*100)*3==A\n')
    assert out(h, src, max_steps=60_000_000) == ["900 900 TRUE XYZ TRUE"]


@pytest.mark.parametrize("n, k", [(0, 5), (1, 0), (1, 1), (1, 300), (2, 128), (3, 85), (3, 86), (130, 2), (257, 1), (5, -3)])
def test_repeat_lists_and_tuples(h, n, k):
    model = list(range(n)) * k
    src = "L=[]\nFOR I=0 TO %d: L.APPEND(I)\n" % (n - 1)
    assert ints(h, src + "L*%d\n" % k) == model
    lst = run_src(h, src + "T=(1,)+(2,)\n(T*%d)+T*0\n" % max(k, 0), max_steps=60_000_000)
    assert h.mpu.memory[lst + H_TYPE] == TYPE_TUPLE
    assert [read_int(h, x) for x in read_list(h, lst)] == [1, 2] * max(k, 0)


@pytest.mark.parametrize("src, code", [
    ('X="A"*65536\n', ERR_OOM), ('X=""*65536\n', ERR_OOM), ('X="AB"*40000\n', ERR_OOM),
    ("X=[1]*40000\n", ERR_OOM), ("X=[1,2]*32768\n", ERR_OOM), ('X="A"*"B"\n', ERR_TYPE),
    ("X=[1]*[2]\n", ERR_TYPE), ('X="A"*NONE\n', ERR_TYPE), ("X=[1]+(2,)\n", ERR_TYPE),
("X=(1,)+2\n", ERR_TYPE), ('X="ABC"[TRUE:]\n', ERR_TYPE),
    ('X="ABC"["1":2]\n', ERR_TYPE), ("X=[1,2][TRUE]\n", ERR_TYPE), ("X=[:][1:2]\n", ERR_TYPE),
])
def test_sequence_errors(h, src, code):
    assert err(h, src) == code


def test_repeat_cost_does_not_grow_with_an_idle_count(h, built):
    """`"" * n`: nothing to copy. The multiplication is a multiplication
    (it was n additions), so n = 30000 costs what n = 3 does, give or take
    the shift-add rounds."""
    def cycles(n):
        hh = _fresh(built)
        run_src(hh, 'S=""\nX=0\n')
        t = hh.mpu.processorCycles
        run_src(hh, 'S=""\nX=S*%d\n' % n)
        return hh.mpu.processorCycles - t
    assert cycles(30000) - cycles(3) < 3000


def test_array_repeat_f_is_the_framed_entry(h):
    """SYS_ARRAY_REPEAT: a plugin keeps its registers; the two operands go."""
    a = place_list(h, h.scratch + 0x80, [h.make_int(4), h.make_int(5)])
    n = h.make_int(3)
    rsp = h.rsp
    h.rs_push(a); h.rs_push(n)
    set_regs(h)
    before = regs(h)
    h.call("array_repeat_f")
    assert regs(h) == before and h.rsp == rsp
    assert [read_int(h, x) for x in read_list(h, h.read_word(RV))] == [4, 5] * 3


@pytest.mark.parametrize("a, b", [
    ("", ""), ("A", ""), ("", "B"), ("AB", "CD"), ("A" * 255, "B"), ("A" * 256, "B" * 256), ("A" * 300, "B" * 300),
])
def test_merge_strings(h, a, b):
    src = 'A="A"*%d\nB="B"*%d\nS=A+B\nPRINT LEN(S),S[:%d]==A,S[%d:]==B\n' % (len(a), len(b), len(a), len(a))
    if len(a) == 2:
        src = 'A="AB"\nB="CD"\nS=A+B\nPRINT LEN(S),S[:2]==A,S[2:]==B\n'
    assert out(h, src, max_steps=40_000_000) == ["%d TRUE TRUE" % (len(a) + len(b))]


@pytest.mark.parametrize("n, m", [(0, 0), (0, 3), (3, 0), (2, 2), (127, 2), (128, 128), (200, 100)])
def test_merge_lists_and_itself(h, n, m):
    src = ("A=[]\nFOR I=0 TO %d: A.APPEND(I)\nB=[]\nFOR I=0 TO %d: B.APPEND(100+I)\n" % (n - 1, m - 1))
    assert ints(h, src + "A+B\n") == list(range(n)) + [100 + i for i in range(m)]
    assert ints(h, src + "A+A\n") == list(range(n)) * 2


@pytest.mark.parametrize("n, a, b", [
    (0, 0, 0), (5, 1, 3), (5, -2, 5), (5, 3, 1), (5, 0, 99), (300, 0, 300), (300, 127, 129), (300, 128, 257),
    (300, 255, 256), (300, 256, 300), (300, -44, -1),
])
def test_slice_lists(h, n, a, b):
    src = "L=[]\nFOR I=0 TO %d: L.APPEND(I)\n" % (n - 1)
    assert ints(h, src + "L[%d:%d]\n" % (a, b)) == list(range(n))[a:b]


@pytest.mark.parametrize("items, needle, want", [
    ("[]", "1", "FALSE"), ("[1]", "1", "TRUE"), ("[1,2,3]", "3", "TRUE"), ("[1,2,3]", "4", "FALSE"),
    ("(1,2,3)", "2", "TRUE"), ('["A","BC"]', '"BC"', "TRUE"), ('["A","BC"]', '"B"', "FALSE"),
    ("[[1],[2,3]]", "[2,3]", "TRUE"), ("[[1],[2,3]]", "[2]", "FALSE"), ("[NONE,TRUE]", "NONE", "TRUE"),
    ("[1,2]*200", "2", "TRUE"), ("[1,2]*200", "3", "FALSE"),
])
def test_find(h, items, needle, want):
    rsp = h.rsp
    assert out(h, "C=%s\nN=%s\nPRINT N IN C,N NOT IN C\n" % (items, needle), max_steps=40_000_000) == [
        "%s %s" % (want, "FALSE" if want == "TRUE" else "TRUE")]
    assert h.rsp == rsp


def test_find_takes_its_operands_off_rs(h):
    kids = [h.make_int(i) for i in (4, 5, 6)]
    lst = place_list(h, h.scratch + 0x80, kids)
    for value, want in ((5, 1), (6, 1), (7, 0)):
        rsp = h.rsp
        h.rs_push(h.make_int(value)); h.rs_push(lst)
        h.call("array_find")
        assert h.mpu.a == want and h.rsp == rsp


# --- element access: straight from the handle -----------------------------------

@pytest.mark.parametrize("n, index", [(1, 0), (3, 2), (130, 126), (130, 127), (130, 128), (300, 255), (300, 256), (300, 299)])
def test_element_access_reads_no_length_and_keeps_w2(h, n, index):
    """array_at_w / array_set_leaf_w find the slot from H_PTR alone: W2 is the
    caller's, and O_LEN is not looked at (unchecked leaves — a slot of the
    capacity past it is as good)."""
    kids = [h.make_int(i) for i in range(n)]
    lst = place_list(h, h.scratch + 0x80, kids, capacity=n)
    obj = h.read_word(lst + H_PTR)
    h.write_word(obj + O_LEN, 0)                          # nothing "in use"
    new = h.make_int(777)
    h.write_word(W0, lst)
    h.write_word(W2, 0xBEEF)
    h.call("array_at_w", a=index & 0xFF, x=index >> 8)
    assert (h.mpu.a | h.mpu.x << 8) == kids[index]
    assert h.read_word(W3) + O_HEADER == obj + O_HEADER + 2 * index
    h.write_word(W0, lst); h.write_word(W1, new)
    h.call("array_set_leaf_w", a=index & 0xFF, x=index >> 8)
    assert h.read_word(obj + O_HEADER + 2 * index) == new
    assert h.read_word(W2) == 0xBEEF and h.read_word(W0) == lst and h.read_word(W1) == new
    assert h.read_word(obj + O_LEN) == 0
    others = [h.read_word(obj + O_HEADER + 2 * i) for i in range(n) if i != index]
    assert others == [k for i, k in enumerate(kids) if i != index]


def test_element_access_costs_half(h):
    """About 80 cycles a read: it was about 160 with the deref."""
    lst = place_list(h, h.scratch + 0x80, [h.make_int(i) for i in range(5)])
    h.write_word(W0, lst)
    t = h.mpu.processorCycles
    h.call("array_at_w", a=3)
    assert h.mpu.processorCycles - t < 90


# --- dict_alloc ----------------------------------------------------------------

def test_dict_alloc_builds_no_frame(h, built):
    a = _count(_fresh(built), "X=0\nX=1\n", ["preamble"])
    b = _count(_fresh(built), "X=0\nX=[:]\n", ["preamble"])
    assert a == b


def test_a_call_builds_one_frame_less(h, built):
    """A function call's scope is a dict: no frame for it — and none for its
    `^` link since the dict round (dict_ins_x). The call's own is left."""
    one = _count(_fresh(built), 'F="RETURN 1"\nX=F()\n', ["preamble"])
    two = _count(_fresh(built), 'F="RETURN 1"\nX=F()\nX=F()\n', ["preamble"])
    assert two["preamble"] - one["preamble"] == 1
