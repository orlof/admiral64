"""The assign round (2026-12): assign.asm — `eval`, `assign`, the lazy targets.

  - nothing in assign.asm builds a frame: `eval` (a lazy name, `o.a`, `c[i]`,
    a lazy tuple), `assign` (every kind of target, a pattern inside a pattern)
    and alloc_ref / alloc_sub run in their caller's register file, keep B7
    and leave W0 = the value (`assign`, sub_write)
  - `eval_top` forces a LED's left operand where it lies on RS
  - a lazy object never becomes a value: a name bound through `assign` (a
    tuple item, a FOR target) gets a TYPE_STR key of its own — the TYPE_NAME
    used to be the key, and `GLOBALS().KEYS()` handed it out as a "value"
    that every read took for the variable itself
  - a pattern and its value are compared by their whole lengths
    (`A,B=[0]*258` passed: the low bytes were equal)
  - a string is no target: `"X" = 1` used to bind X

Most tests run a short Admiral program through parser_eval; a few call a
routine directly or count entries of a label.
"""

import pytest

from conftest import B7, ERROR_CODE_ZP, RV, TYPE_DICT, TYPE_STR, W0
from test_assign import TYPE_NAME, place_name
from test_dict import dict_keys_in_order
from test_int_add import H_FLAGS, H_PTR, H_TYPE, O_HEADER, O_LEN
from test_names import FSP_ZP, RSP_ZP, _count, _fresh
from test_regressions import err, out
from test_str import place_str
from test_tuple import place_tuple, read_tuple_slot

ERR_TYPE, ERR_ARITY, ERR_NAME, ERR_INDEX = 0x05, 0x06, 0x0B, 0x0C
FLAG_LAZY = 0x20
CURRENT_SCOPE = 0x42


# --- a lazy name is never a dict key ----------------------------------------------

@pytest.mark.parametrize("src, want", [
    # the keys of names bound through `assign` are strings like any other
    ("B,C=2,3\nK=GLOBALS().KEYS()\nPRINT K\nPRINT K[0],K[1]\n", ["['B','C']", "B C"]),
    ('B,C=2,3\nK=GLOBALS().KEYS()\nPRINT K[0]=="B",LEN(K[1]),K[0]+"!",TYPE(K[0])==TYPE("")\n',
     ["TRUE 1 B! TRUE"]),
    ("B,C=2,3\nFOR N IN GLOBALS().KEYS(): PRINT N\n", ["B", "C"]),
    ("A=1\nB,C=2,3\nPRINT GLOBALS()\n", ["['A':1,'B':2,'C':3]"]),
    ("FOR X IN [41,42]: PASS\nL=GLOBALS().KEYS()\nPRINT L[0],X\n", ["X 42"]),
    ("K=0\nV=0\nFOR X IN [41,42]: PASS\nFOR K,V IN GLOBALS(): PRINT K,V\n", ["K 0", "V 0", "X 42"]),
    ('B,C=2,3\nD=GLOBALS()\nPRINT "B" IN D,D["C"],D.VALUES()[0]\n', ["TRUE 3 2"]),
    # ... in a function's scope too
    ('F="P,Q=1,2\\nRETURN LOCALS().KEYS()"\nK=F()\nPRINT LEN(K),K[0],K[1]\n', ["3 P Q"]),
])
def test_names_bound_through_assign_have_string_keys(h, src, want):
    assert out(h, src) == want


def test_no_lazy_object_is_left_in_the_scope(h):
    """Every key of the scope is a TYPE_STR, whatever bound the name — and it
    is not the TYPE_NAME the target was (a FOR target is used again)."""
    scope = h.alloc_dict()
    h.write_word(CURRENT_SCOPE, scope)
    h.rs_push(scope)
    name = place_name(h, h.scratch + 0x300, list(b"NAME"))
    h.rs_push(name)
    for n in (5, 6):
        value = h.make_int(n)
        h.rs_push(name); h.rs_push(value)
        h.call("assign")
        keys = dict_keys_in_order(h, scope)
        assert len(keys) == 1 and keys[0] != name
        assert h.mpu.memory[keys[0] + H_TYPE] == TYPE_STR
        blk = h.read_word(keys[0] + H_PTR)
        assert h.read_word(blk + O_LEN) == 4
        assert bytes(h.read_bytes(blk + O_HEADER, 4)) == b"NAME"
        assert h.mpu.memory[name + H_TYPE] == TYPE_NAME      # the target is as it was


def test_for_target_is_bound_once_and_reused(h, built):
    """The key string is made at the first binding only: from the second turn
    on the loop allocates nothing for its target."""
    src = "L=[0]*%d\nFOR X IN L: PASS\n"
    a = _count(_fresh(built), src % 2, ["alloc", "preamble", "str_part"])
    b = _count(_fresh(built), src % 40, ["alloc", "preamble", "str_part"])
    assert a == b and a["str_part"] == 1


def test_a_scope_with_assigned_names_can_be_saved(hd):
    """SAVE has no record for a lazy type: a scope with a TYPE_NAME key could
    not be written."""
    assert out(hd, 'B,C=2,3\nFOR X IN [7]: PASS\nSAVE("G",GLOBALS())\nD=LOAD("G")\n'
                   'PRINT D["B"],D["C"],D["X"]\n') == ["2 3 7"]


# --- a string is no target ----------------------------------------------------------

@pytest.mark.parametrize("src", [
    '"X"=5\n',
    '"A","B"=1,2\n',
    'FOR "X" IN [1,2]: PASS\n',
    'S="X"\n(S+"Y")=1\n',
    '"X"+=1\n',
    "5=1\n",
    "NONE=1\n",
    "[1]=[2]\n",
])
def test_a_value_is_no_target(h, src):
    assert err(h, src) == ERR_TYPE


# --- a pattern's length -------------------------------------------------------------

@pytest.mark.parametrize("src", [
    "A,B=[0]*258\n",                 # 258 & 255 == 2
    "A,B=[0]*514\n",
    "A,B=(0,)*258\n",
    "()=[0]*256\n",
    "A,B=[0]*3\n",
    "A,B=[0]\n",
    "A,B=[]\n",
    "A,(B,C)=1,(2,3,4)\n",
    "(A,)=[]\n",
])
def test_pattern_length_mismatch(h, src):
    assert err(h, src) == ERR_ARITY


@pytest.mark.parametrize("src, want", [
    ("A,B=[7,8]\nPRINT A,B\n", ["7 8"]),
    ("A,B=(7,8)\nPRINT A,B\n", ["7 8"]),
    ("()=[]\nPRINT 1\n", ["1"]),
    ("(A,)=[5]\nPRINT A\n", ["5"]),
    ("A,(B,C)=1,(2,3)\nPRINT A,B,C\n", ["1 2 3"]),
    ("A,(B,(C,D)),E=1,[2,(3,4)],5\nPRINT A,B,C,D,E\n", ["1 2 3 4 5"]),
    ("L=[0,0]\nO=[:]\nA,L[1],O.X,O[\"Y\"]=1,2,3,4\nPRINT A,L,O\n", ["1 [0,2] ['X':3,'Y':4]"]),
    ("A=1\nB=2\nA,B=B,A\nPRINT A,B\n", ["2 1"]),
    ("L=[1,2,3]\nL[0],L[2]=L[2],L[0]\nPRINT L\n", ["[3,2,1]"]),
])
def test_patterns(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", [
    'A,B="XY"\n',                    # a string is not unpacked
    "A,B=[1:2]\n",                   # nor a dict
    "A,B=5\n",
])
def test_a_pattern_takes_a_list_or_a_tuple(h, src):
    assert err(h, src) == ERR_TYPE


def test_a_pattern_of_many_targets(h):
    """Past 127 targets: the old loop doubled the index in a byte."""
    n = 200
    names = ",\n".join("V%d" % i for i in range(n))
    src = "L=[]\nFOR I=0 TO %d: L.APPEND(I*3)\n(%s)=L\nPRINT V0,V1,V127,V128,V129,V199\n" % (n - 1, names)
    assert out(h, src) == ["0 3 381 384 387 597"]
    assert err(h, "L=[0]*%d\n(%s)=L\n" % (n + 256, names)) == ERR_ARITY


# --- an assignment as a value, every kind of target -----------------------------------

@pytest.mark.parametrize("src, want", [
    ("X=A,B=1,2\nPRINT X,A,B\n", ["(1,2) 1 2"]),
    ("L=[0]\nX=L[0]=7\nPRINT X,L\n", ["7 [7]"]),
    ("L=[0]\nX=L[0]+=7\nPRINT X,L\n", ["7 [7]"]),
    ("L=[1,2]\nX=L[-1]+=5\nPRINT X,L\n", ["7 [1,7]"]),
    ("O=[:]\nX=O.A=3\nPRINT X,O\n", ["3 ['A':3]"]),
    ('O=["A":1]\nX=O.A+=3\nPRINT X,O\n', ["4 ['A':4]"]),
    ('D=["K":1]\nX=D["K"]*=6\nPRINT X,D\n', ["6 ['K':6]"]),
    ('D=[:]\nX=D["N"]=2\nPRINT X,D\n', ["2 ['N':2]"]),
    ("A=B=C=4\nPRINT A,B,C\n", ["4 4 4"]),
    ("L=[1]\nL[0]+=1\nL[0]+=1\nPRINT L\n", ["[3]"]),
])
def test_assignment_values(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, code", [
    ("T=(1,2)\nT[0]=5\n", ERR_TYPE),
    ("T=(1,2)\nT[0]+=5\n", ERR_TYPE),
    ('S="AB"\nS[0]="X"\n', ERR_TYPE),
    ('S="AB"\nS[0]+="X"\n', ERR_TYPE),
    ("L=[1]\nL.X+=1\n", ERR_TYPE),
    ("L=[1]\nL[1]+=1\n", ERR_INDEX),
    ("L=[1]\nA,L[1]=1,2\n", ERR_INDEX),
    ('L=[1]\nL["A"]+=1\n', ERR_TYPE),
    ("X+=1\n", ERR_NAME),
    ("A,B=B,A\n", ERR_NAME),
])
def test_assignment_errors(h, src, code):
    assert err(h, src) == code


# --- lazy values ------------------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("A=1\nB=2\nT=A,B\nPRINT T\n", ["(1,2)"]),
    ("A=1\nB=2\nPRINT (A,B)[1],(A,B)+(B,A),LEN((A,B,A))\n", ["2 (1,2,2,1) 3"]),
    ("A=1\nB=2\nT=(A,(B,(A,B))),B\nPRINT T\n", ["((1,(2,(1,2))),2)"]),
    ("L=[5,6]\nO=[\"V\":7]\nT=L[1],O.V,L[-2],O.W\nPRINT T\n", ["(6,7,5,NONE)"]),
    ('S="HEY"\nT=S[0],S[-1]\nPRINT T\n', ["('H','Y')"]),
    ('A=1\nB=2\nF="RETURN A,B"\nPRINT F()\n', ["(1,2)"]),
    ("A=1\nB=2\nFOR X IN A,B: PRINT X\n", ["1", "2"]),
    ("A=1\nPRINT (A)+1,(A)*(A),(A) IS A,(A,) IS (A,)\n", ["2 1 TRUE FALSE"]),
    ("L=[3]\nPRINT (L)[0],(L).POP()\n", ["3 3"]),
    ('F="RETURN 5"\nPRINT (F)()\n', ["5"]),
])
def test_lazy_values(h, src, want):
    assert out(h, src) == want


def test_a_long_lazy_tuple(h):
    """Past 127 items (the index is a byte, not a doubled one)."""
    src = "A=7\nB=8\nT=%s,B\nPRINT LEN(T),T[0],T[199],T[200]\n" % ",".join(["A"] * 200)
    assert out(h, src) == ["201 7 7 8"]


def test_lazy_tuple_error_leaves_the_stacks_to_the_handler(h):
    assert err(h, "A=1\nT=A,NOPE\n") == ERR_NAME
    assert err(h, "L=[1]\nT=L[0],L[5]\n") == ERR_INDEX


# --- no frames ------------------------------------------------------------------------

@pytest.mark.parametrize("setup, stmt", [
    ("L=[1,2,3,4]\n", "L[2]+=1\n"),
    ('D=["A":1,"B":2]\n', 'D["A"]+=1\n'),
    ('O=["V":1,"W":2]\n', "O.V+=1\n"),
    ("A=1\nB=2\n", "A,B=B,A\n"),
    ("A=1\nB=2\nT=0\n", "T=A,B\n"),
    ("T=(1,2)\nA=0\nB=0\n", "A,B=T\n"),
    ("L=[1,2]\nA=0\n", "A,L[0]=L[1],A\n"),
    ("A=1\nB=2\nC=0\nD=0\n", "(A,B),(C,D)=(C,D),(A,B)\n"),
    ("L=[1,2]\nX=0\n", "X=L[0]=L[1]\n"),
])
def test_statements_build_no_frame(built, setup, stmt):
    one = _count(_fresh(built), setup + stmt, ["preamble"])
    five = _count(_fresh(built), setup + stmt * 5, ["preamble"])
    assert five["preamble"] == one["preamble"]


def test_for_with_a_subscript_target_builds_no_frame(built):
    src = "L=[0]\nM=[0]*%d\nFOR L[0] IN M: PASS\n"
    assert _count(_fresh(built), src % 2, ["preamble"]) == _count(_fresh(built), src % 30, ["preamble"])


@pytest.mark.parametrize("setup, stmt, allocs", [
    ("L=[1,2,3,4]\n", "L[2]+=1\n", 1),            # the TYPE_SUB
    ('O=["V":1,"W":2]\n', "O.V+=1\n", 2),         # the name, the TYPE_REF
    ("A=1\nB=2\n", "A,B=B,A\n", 6),               # four lazy names, two tuples
    ("L=[1,2,3,4]\nX=0\n", "L[2]=X\n", 0),
])
def test_allocations_of_a_statement(built, setup, stmt, allocs):
    """Data blocks (`alloc`; an INT result is a handle only)."""
    one = _count(_fresh(built), setup + stmt, ["alloc"])
    five = _count(_fresh(built), setup + stmt * 5, ["alloc"])
    assert five["alloc"] - one["alloc"] == 4 * allocs


# --- eval, eval_top, assign: the routines -------------------------------------------------

def _regs(h):
    return list(h.mpu.memory[0x10:0x20])


def _mark(h):
    for i in range(0x10, 0x20):
        h.mpu.memory[i] = 0xA0 + i
    fsp = h.read_word(FSP_ZP)
    h.write_bytes(fsp - 22, [0x5A] * 22)       # where a frame would go
    return fsp


def _scope_with(h, name: bytes, value: int) -> int:
    scope = h.alloc_dict()
    h.write_word(CURRENT_SCOPE, scope)
    h.rs_push(scope)
    target = place_name(h, h.scratch + 0x380, list(name))
    h.rs_push(target); h.rs_push(value)
    h.call("assign")
    return target


def test_eval_top_leaves_a_value_where_it_is(h):
    v = h.make_int(1234)
    h.rs_push(v)
    fsp = _mark(h)
    want, rsp = _regs(h), h.read_word(RSP_ZP)
    h.call("eval_top")
    assert h.read_word(RV) == v and h.read_word(h.read_word(RSP_ZP)) == v
    assert h.read_word(RSP_ZP) == rsp and h.read_word(FSP_ZP) == fsp
    assert _regs(h) == want
    assert h.read_bytes(fsp - 22, 22) == [0x5A] * 22


@pytest.mark.parametrize("entry", ["eval", "eval_top", "eval_rv"])
def test_eval_of_a_lazy_name(h, entry):
    """No frame, B7 kept; `eval` takes the operand off RS, `eval_top` puts the
    value in its place, `eval_rv` leaves RS alone."""
    value = h.make_int(99)
    name = _scope_with(h, b"VAR", value)
    fsp = _mark(h)
    rsp = h.read_word(RSP_ZP)
    if entry == "eval_rv":
        h.write_word(RV, name)
    else:
        h.rs_push(name)
    h.call(entry)
    assert h.read_word(RV) == value
    assert h.mpu.memory[B7] == 0xA0 + B7
    assert h.read_word(FSP_ZP) == fsp and h.read_bytes(fsp - 22, 22) == [0x5A] * 22
    if entry == "eval_top":
        assert h.read_word(RSP_ZP) == rsp - 2 and h.read_word(rsp - 2) == value
    else:
        assert h.read_word(RSP_ZP) == rsp


def test_eval_forces_a_lazy_tuple_in_place(h):
    """The items become values, FLAG_LAZY goes, the tuple is the result; a
    tuple inside it is forced too. No frame, B7 kept."""
    value = h.make_int(42)
    name = _scope_with(h, b"VAR", value)
    seven = h.make_int(7)
    inner = place_tuple(h, h.scratch + 0x40, [name, seven])
    outer = place_tuple(h, h.scratch + 0x80, [seven, name, inner])
    for t in (inner, outer):
        h.mpu.memory[t + H_FLAGS] |= FLAG_LAZY
    fsp = _mark(h)
    rsp = h.read_word(RSP_ZP)
    h.rs_push(outer)
    h.call("eval", max_steps=400_000)
    assert h.read_word(RV) == outer and h.read_word(RSP_ZP) == rsp
    assert [read_tuple_slot(h, outer, i) for i in range(3)] == [seven, value, inner]
    assert [read_tuple_slot(h, inner, i) for i in range(2)] == [value, seven]
    assert h.mpu.memory[outer + H_FLAGS] & FLAG_LAZY == 0
    assert h.mpu.memory[inner + H_FLAGS] & FLAG_LAZY == 0
    assert h.mpu.memory[B7] == 0xA0 + B7
    assert h.read_word(FSP_ZP) == fsp and h.read_bytes(fsp - 22, 22) == [0x5A] * 22


def test_a_forced_tuple_is_a_value(h):
    """Without FLAG_LAZY a tuple goes straight back: nothing is read through
    its items, whatever they are."""
    name = place_name(h, h.scratch + 0x300, list(b"UNBOUND"))
    t = place_tuple(h, h.scratch + 0x40, [name])
    h.rs_push(t)
    want = _regs(h)
    h.call("eval")
    assert h.read_word(RV) == t and _regs(h) == want
    assert read_tuple_slot(h, t, 0) == name


def test_assign_through_a_pattern_keeps_b7_and_returns_the_value(h):
    scope = h.alloc_dict()
    h.write_word(CURRENT_SCOPE, scope)
    h.rs_push(scope)
    na = place_name(h, h.scratch + 0x300, [0x41])
    nb = place_name(h, h.scratch + 0x340, [0x42])
    nc = place_name(h, h.scratch + 0x380, [0x43])
    inner = place_tuple(h, h.scratch + 0x40, [nb, nc])
    target = place_tuple(h, h.scratch + 0x80, [na, inner])
    v = [h.make_int(n) for n in (1, 2, 3)]
    for x in v:
        h.rs_push(x)                           # roots
    value = place_tuple(h, h.scratch + 0x100, [v[0], place_tuple(h, h.scratch + 0xC0, [v[1], v[2]])])
    fsp = _mark(h)
    rsp = h.read_word(RSP_ZP)
    h.rs_push(target); h.rs_push(value)
    h.call("assign", max_steps=400_000)
    assert h.read_word(RSP_ZP) == rsp
    assert h.read_word(W0) == value
    assert h.mpu.memory[B7] == 0xA0 + B7
    assert h.read_word(FSP_ZP) == fsp and h.read_bytes(fsp - 22, 22) == [0x5A] * 22
    assert len(dict_keys_in_order(h, scope)) == 3


@pytest.mark.parametrize("kind", ["list", "dict"])
def test_sub_write_returns_the_value_in_w0(h, kind):
    if kind == "list":
        c = h.alloc_list(3)
        key = h.make_int(-1)
    else:
        c = h.alloc_dict()
        key = place_str(h, h.scratch + 0x300, [0x4B])
    h.rs_push(c)
    value = h.make_int(555)
    h.mpu.memory[B7] = 0xB7
    rsp = h.read_word(RSP_ZP)
    h.rs_push(c); h.rs_push(key); h.rs_push(value)
    h.call("sub_write")
    assert h.read_word(W0) == value and h.mpu.memory[B7] == 0xB7
    assert h.read_word(RSP_ZP) == rsp
    blk = h.read_word(c + H_PTR)
    slot = O_HEADER + 4 if kind == "list" else O_HEADER + 2
    assert h.read_word(blk + slot) == value


def test_alloc_ref_and_sub_build_no_frame(h):
    c = h.alloc_list(1)
    h.rs_push(c)
    idx = h.make_int(0)
    for entry in ("alloc_sub", "alloc_ref"):
        fsp = _mark(h)
        rsp = h.read_word(RSP_ZP)
        h.rs_push(c); h.rs_push(idx)
        h.call(entry)
        assert h.read_word(RSP_ZP) == rsp and h.read_word(FSP_ZP) == fsp
        assert h.read_bytes(fsp - 22, 22) == [0x5A] * 22
        assert h.mpu.memory[B7] == 0xA0 + B7
        obj = h.read_word(RV)
        assert [read_tuple_slot(h, obj, 0), read_tuple_slot(h, obj, 1)] == [c, idx]


# --- under a collection at every allocation ------------------------------------------------

def _out_collecting(h, src, max_steps=40_000_000):
    """Run src with a full gc_collect before every data-block allocation (any
    of them may collect and compact); return the screen rows."""
    from conftest import screen_rows
    from test_regressions import _text
    m = h.mpu
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    sentinel = 0xFFFE
    m.memory[0x100 + m.sp] = 0xFF; m.sp -= 1
    m.memory[0x100 + m.sp] = 0xFE; m.sp -= 1
    m.pc = h.sym["parser_eval"]
    alloc, hits = h.sym["alloc"], 0
    for _ in range(max_steps):
        if m.pc == sentinel + 1:
            assert hits > 10
            return [t for t in map(_text, screen_rows(h)) if t]
        assert m.pc != h.sym["error_handler"], "panic $%02X" % m.memory[ERROR_CODE_ZP]
        if m.pc == alloc:
            hits += 1
            saved = (m.pc, m.a, m.x, m.y, m.p, list(m.memory[0x10:0x20]))
            h.call("gc_collect", max_steps=2_000_000)
            m.pc, m.a, m.x, m.y, m.p = saved[:5]
            m.memory[0x10:0x20] = saved[5]     # alloc keeps the W/B file
        m.step()
    raise TimeoutError


@pytest.mark.parametrize("src, want", [
    # new names through a pattern and a FOR target, in a function whose source
    # is a heap object with garbage below it
    ('G="Z"*300\nF="AA,BB=1,2\\nFOR CC IN [3,4]: PASS\\nDD,(EE,FF)=BB,(AA,CC)\\n'
     'RETURN AA,BB,CC,DD,EE,FF,LEN(LOCALS())"\nG=0\nPRINT F()\n', ["(1,2,4,2,1,4,7)"]),
    # a lazy tuple whose items allocate while it is walked
    ('G="Z"*300\nS="HEY"\nL=[5,6]\nG=0\nT=S[0],L[1],S[2],(S[1],L[0])\nPRINT T\n',
     ["('H',6,'Y',('E',5))"]),
    # lazy targets across the RHS's allocations
    ('G="Z"*300\nL=["A","B"]\nO=["V":"X"]\nD=["K":"P"]\nG=0\nL[0]+="1"\nO.V+="2"\nD["K"]+="3"\n'
     'L[1],O.W,D["N"]=L[0]+"!",O.V*2,[D["K"]]\nPRINT L,O\nPRINT D\n',
     ["['A1','A1!'] ['V':'X2','W':'X2X2']", "['K':'P3','N':['P3']]"]),
    ('G="Z"*300\nA="P"\nB="Q"\nG=0\nA,B=B+A,A+B\nX=Y=A,B\nPRINT A,B,X,Y\n',
     ["QP PQ ('QP','PQ') ('QP','PQ')"]),
])
def test_under_a_collection_at_every_allocation(h, src, want):
    assert _out_collecting(h, src) == want
