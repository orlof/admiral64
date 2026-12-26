"""Names, scopes and string-keyed dict lookup.

A name that is only read is looked up straight from the source text
(nud_name -> scope_find -> dict_chain -> dict_find -> str_cmp): no string is
allocated for it and no V4' frame is built. `NAME = expr` and `NAME op= expr`
are done by nud_name as well, from the same bytes: a bound name is updated in
its pair, with no name object. Only a name that may be another kind of target
(a tuple item, the end of an unforced expression) is a lazy TYPE_NAME object.
These tests pin all of that, the order of dict keys, the frameless paths of
eval / assign, and the two HW-stack limits (HW_STACK_MIN, HW_SPILL).
"""

import random

import pytest

from conftest import ERR_NAME, ERR_TYPE, ERROR_CODE_ZP, FSP_ZP, RSP_ZP, RV, screen_rows
from test_regressions import _text, err, out
from test_str import place_str

W2, W3 = 0x14, 0x16
B0, B2 = 0x18, 0x1A
LEX_SRC_HANDLE = 0x35
NEXT_DATA = 0x22


# --- str_cmp -------------------------------------------------------------------

def _str_cmp(h, a: bytes, b: bytes) -> int:
    pa, pb = h.scratch + 0x100, h.scratch + 0x900
    h.write_bytes(pa, a)
    h.write_bytes(pb, b)
    h.write_word(W2, pa); h.write_word(B0, len(a))
    h.write_word(W3, pb); h.write_word(B2, len(b))
    h.call("str_cmp")
    assert h.read_word(B0) == len(a) and h.read_word(B2) == len(b)
    flags_z = bool(h.mpu.p & 0x02)
    flags_n = bool(h.mpu.p & 0x80)
    assert flags_z == (h.mpu.a == 0) and flags_n == (h.mpu.a >= 0x80)
    return {0xFF: -1, 0: 0, 1: 1}[h.mpu.a]


def _cmp(a: bytes, b: bytes) -> int:
    return (a > b) - (a < b)


@pytest.mark.parametrize("a, b", [
    (b"", b""), (b"", b"A"), (b"A", b""), (b"A", b"A"), (b"A", b"B"), (b"B", b"A"),
    (b"AB", b"A"), (b"A", b"AB"), (b"AB", b"AC"), (b"\x7f", b"\x80"), (b"\xff", b"\x00\x00"),
    (b"X" * 255, b"X" * 255), (b"X" * 255, b"X" * 256), (b"X" * 256, b"X" * 256),
    (b"X" * 256 + b"A", b"X" * 256 + b"B"), (b"X" * 600, b"X" * 599 + b"Y"),
    (b"X" * 600, b"X" * 600), (b"X" * 700, b"X" * 513), (b"X" * 512, b"X" * 512 + b"\x00"),
])
def test_str_cmp(h, a, b):
    """Unsigned bytes; on a common prefix the shorter string is the smaller.
    16-bit lengths: the page loop and the tail loop agree with Python."""
    assert _str_cmp(h, a, b) == _cmp(a, b)


def test_str_cmp_random(h):
    r = random.Random(7)
    for _ in range(300):
        n = r.choice([0, 1, 2, 3, 8, 255, 256, 257, 300])
        a = bytes(r.choice(b"AB\x00\xff") for _ in range(n))
        b = bytearray(a[:r.randint(0, n)] + bytes(r.choice(b"AB\x00\xff") for _ in range(r.randint(0, 3))))
        if b and r.random() < 0.5:
            b[r.randrange(len(b))] ^= 1
        b = bytes(b)
        assert _str_cmp(h, a, b) == _cmp(a, b), (a, b)


# --- dict order and lookup --------------------------------------------------

def test_string_keys_sort_by_bytes_then_length(h):
    assert out(h, 'D=[:]\nD["AB"]=1\nD["B"]=2\nD["A"]=3\nD["ABC"]=4\nD[""]=5\nD["AA"]=6\n'
                  'PRINT D.KEYS()\nPRINT D["A"],D["AB"],D["ABC"],D[""],D["AA"],D["B"],D["C"]\n') == \
        ["['','A','AA','AB','ABC','B']", "3 1 4 5 6 2 NONE"]


def test_int_and_string_keys_in_one_dict(h):
    """Type tags order keys of different types (ints before strings); a string
    key is found among int keys and an int key among strings."""
    assert out(h, 'D=[:]\nD["B"]=1\nD[2]=2\nD["A"]=3\nD[1]=4\nD[30]=5\n'
                  'PRINT D.KEYS()\nPRINT D[1],D[2],D[30],D["A"],D["B"],D[3],D["C"]\n') == \
        ["[1,2,30,'A','B']", "4 2 5 3 1 NONE NONE"]


def test_string_keys_longer_than_a_page(h):
    k1, k2, k3 = "K" * 300, "K" * 299 + "L", "K" * 301
    assert out(h, f'D=[:]\nD["{k1}"]=1\nD["{k2}"]=2\nD["{k3}"]=3\nD["K"]=4\n'
                  f'PRINT D["{k1}"],D["{k2}"],D["{k3}"],D["K"],LEN(D)\n'
                  f'D["{k1}"]=9\nPRINT D["{k1}"],LEN(D)\n') == ["1 2 3 4 4", "9 4"]


def test_many_keys_binary_search(h):
    """More than 255 entries: the 16-bit lo / hi / mid of dict_find."""
    assert out(h, 'D=[:]\nFOR I=0 TO 299:\n    D["K"+STR(I)]=I\n'
                  'S=0\nFOR I=0 TO 299:\n    S=S+D["K"+STR(I)]\n'
                  'PRINT S,LEN(D),D["K299"],D["K0"],D["K300"]\n', max_steps=60_000_000) == \
        ["44850 300 299 0 NONE"]


def test_update_keeps_one_entry(h):
    assert out(h, 'D=["A":1]\nD["A"]=2\nD["A"]=3\nD.A=4\nPRINT D,LEN(D)\n') == ["['A':4] 1"]


def test_name_and_string_keys_are_the_same_key(h):
    """A scope's keys are names; a subscript on GLOBALS() uses strings. Both
    spellings reach the same entry, either way round."""
    assert out(h, 'X=1\nPRINT GLOBALS()["X"]\nGLOBALS()["X"]=2\nPRINT X\n'
                  'GLOBALS()["Y"]=5\nY=Y+1\nPRINT Y,GLOBALS()["Y"]\n') == ["1", "2", "6 6"]


def test_prototype_chain(h):
    """`O.A` reads along the `^` chain; `O["A"]` is the dict's own entry, as
    `IN`, KEYS and LEN see it."""
    assert out(h, 'A=["V":1,"W":2]\nB=["^":A,"W":3]\nC=["^":B]\n'
                  'PRINT C.V,C.W,C.Z,C["V"],B.V,A.Z,B["W"],"V" IN C\n') == ["1 3 NONE NONE 1 NONE 3 FALSE"]


def test_lazy_attribute_reads_the_prototype_chain(h):
    """A lazy `O.A` (a tuple item, the target of `op=`) is read like a plain
    one; a lazy `O["A"]` like a plain subscript."""
    assert out(h, 'P=["X":1]\nO=["^":P]\nT=O.X,O["X"]\nO.X+=1\nPRINT T,O.X,P.X\n') == ["(1,NONE) 2 1"]


@pytest.mark.parametrize("src, want", [
    # "_" is an ordinary key and an ordinary name: no link
    ('P=["X":1]\nO=["_":P]\nPRINT O.X,O._.X\n', ["NONE 1"]),
    # ... so what the shell binds to `_` is not a prototype of the globals
    ('D=["S":42]\nG=GLOBALS()\nG["_"]=D\nPRINT G.S,G["S"],"S" IN G,_.S\n', ["NONE NONE FALSE 42"]),
    # CREATE links with "^"; the link is an entry like any other
    ('P=["X":1]\nO=P.CREATE()\nPRINT O.X,O["^"] IS P,O.KEYS()==["^"],"_" IN O\n', ["1 TRUE TRUE FALSE"]),
    # a call's scope is linked to the globals the same way: its attributes
    # read like its names
    ('K=7\nF="X=1\\NL=LOCALS()\\NRETURN L.X+L.K"\nPRINT F()\n', ["8"]),
    # only a dict is a link
    ('O=["^":5,"A":1]\nPRINT O.A,O.B\n', ["1 NONE"]),
])
def test_the_link_key_is_the_caret(h, src, want):
    """An object's prototype and a scope's parent are the same link, "^" —
    no identifier, so no assignment to a name can make one."""
    assert out(h, src) == want


# --- reading names ---------------------------------------------------------------

def test_scope_chain(h):
    """A call's scope, then the root scope through "^"; locals shadow."""
    assert out(h, 'K=10\nF="RETURN X+K"\nG="K=1\\NRETURN X+K"\nH="RETURN F(X=X)+G(X=X)"\n'
                  'PRINT F(X=1),G(X=1),H(X=5),K\n') == ["11 2 21 10"]


@pytest.mark.parametrize("src", [
    "PRINT Q\n", "Q\n", "X=Q\n", "X=Q+1\n", "X=1+Q\n", "PRINT LEN(Q)\n", "Q(1)\n",
    "X=(Q)\n", "X=(1,Q)\n", "X=[Q]\n", "IF Q:\n    X=1\n", "Q+=1\n", "X=Q[0]\n", "X=Q.A\n",
    'F="RETURN Q"\nX=F()\n', "PRINT LEN\n", "X=LEN\n", "X=1\nDEL X\nPRINT X\n",
])
def test_unbound_name_is_err_name(h, src):
    assert err(h, src) == ERR_NAME


def test_a_builtin_is_called_before_a_variable_of_the_same_name(h):
    """Builtins are not values: a variable can carry a builtin's name and is
    read as a variable, but a call still reaches the builtin."""
    assert out(h, 'LEN=5\nPRINT LEN+1,LEN("AB"),LEN\n') == ["6 2 5"]
    # A builtin is a name before `(`, never a value: a parenthesised callee is
    # read like any operand.
    assert err(h, 'LEN=5\n(LEN)("ABC")\n') == ERR_TYPE
    assert err(h, '(LEN)("ABC")\n') == ERR_NAME


def test_calling_a_value(h):
    assert out(h, 'F="RETURN X*2"\nG=F\nPRINT F(X=2),G(X=3),(F)(X=4)\n') == ["4 6 8"]
    assert err(h, "F=5\nF(1)\n") == ERR_TYPE


def test_names_as_targets(h):
    """The lazy half: `=`, augmented assignment, tuple items and patterns."""
    assert out(h, 'A,B=1,2\nA,B=B,A\n(C,D)=(3,4)\n(E,(F,G))=(5,(6,7))\n(H)=8\n'
                  'A+=10\nT=A,B\nU=(C,D)\nPRINT A,B,C,D,E,F,G,H,T,U\n') == \
        ["12 1 3 4 5 6 7 8 (12,1) (3,4)"]


def test_names_of_256_characters_and_more(h):
    n = "V" * 300
    assert out(h, f'{n}=7\n{n}+=1\nF="RETURN {n}*2"\nPRINT {n},F(),GLOBALS()["{n}"]\n') == ["8 16 8"]
    assert err(h, f"PRINT {n}W\n") == ERR_NAME


# --- what a read costs: no allocation, no frame -------------------------------------

def _count(h, src, labels, max_steps=4_000_000):
    """Run src; count the entries into each of `labels`."""
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    addr = {h.sym[n]: n for n in labels}
    n = dict.fromkeys(labels, 0)
    sentinel = 0xFFFE
    m = h.mpu
    m.memory[0x100 + m.sp] = 0xFF; m.sp -= 1
    m.memory[0x100 + m.sp] = 0xFE; m.sp -= 1
    m.pc = h.sym["parser_eval"]
    for _ in range(max_steps):
        if m.pc == sentinel + 1:
            return n
        assert m.pc != h.sym["error_handler"], "panic $%02X" % m.memory[ERROR_CODE_ZP]
        if m.pc in addr:
            n[addr[m.pc]] += 1
        m.step()
    raise TimeoutError


def test_reading_a_name_allocates_nothing(h, built):
    """Statements that only read names add no allocation at all — not a name
    string, not a pair — and never read through a lazy TYPE_NAME."""
    base = "A=1\nB=2\nL=[A,B]\n"
    reads = "A\nB\nL\nA\nB\nL\n"
    n0 = _count(h, base, ["alloc"])
    from conftest import Harness, _boot, _load_prg, _load_symbols
    from py65.devices.mpu6502 import MPU
    mpu = MPU(); mpu.sp = 0xFF
    _load_prg(mpu, built[0])
    h2 = Harness(mpu=mpu, sym=_load_symbols(built[1])); _boot(h2)
    n1 = _count(h2, base + reads, ["alloc", "_ev_name"])
    assert n1["alloc"] == n0["alloc"]
    assert n1["_ev_name"] == 0


def _fresh(built):
    from conftest import Harness, _boot, _load_prg, _load_symbols
    from py65.devices.mpu6502 import MPU
    mpu = MPU(); mpu.sp = 0xFF
    _load_prg(mpu, built[0])
    hh = Harness(mpu=mpu, sym=_load_symbols(built[1])); _boot(hh); return hh


def test_assigning_to_a_bound_name_allocates_nothing(h, built):
    """`NAME = expr` is done by nud_name from the name's bytes in the source:
    an update writes the value into the entry's pair object. No name object,
    no pair, no insert."""
    n1 = _count(_fresh(built), "X=1\n", ["alloc", "dict_ins_x"])
    n4 = _count(_fresh(built), "X=1\nX=2\nX=3\nX=4\n", ["alloc", "dict_ins_x"])
    assert n4["alloc"] == n1["alloc"]
    assert n4["dict_ins_x"] == n1["dict_ins_x"] == 1     # the first binding only


def test_augmented_assignment_to_a_bound_name_allocates_nothing(h, built):
    n1 = _count(_fresh(built), "X=1\n", ["alloc", "dict_ins_x"])
    n4 = _count(_fresh(built), "X=1\nX+=2\nX*=3\nX-=4\n", ["alloc", "dict_ins_x"])
    assert n4["alloc"] == n1["alloc"]
    assert n4["dict_ins_x"] == 1


@pytest.mark.parametrize("src, want", [
    ("X=1\nX=X+1\nX=X+1\nPRINT X\n", "3"),
    ("X=5\nX+=2\nX*=3\nX-=1\nPRINT X\n", "20"),
    ("X=7\nX//=2\nX<<=4\nX!=1\nPRINT X\n", "49"),
    ("S=\"A\"\nS+=\"B\"\nS+=S\nPRINT S\n", "ABAB"),
    ("A=B=3\nPRINT A,B\n", "3 3"),                    # chained: A = (B = 3)
    ("A=B=C=[1]\nPRINT A IS C,B\n", "TRUE [1]"),
    ("B=1\nA=B+=2\nPRINT A,B\n", "3 3"),
    ("X=1,2\nPRINT X\n", "(1,2)"),
    ("LONGERNAME=1\nLONGERNAME+=LONGERNAME\nPRINT LONGERNAME\n", "2"),
    # the value is looked up in every scope, the store goes to the current one
    ("K=10\nF=\"K+=1\\NRETURN K\"\nPRINT F(),K\n", "11 10"),
    ("K=10\nF=\"K=K+5\\NK=K+5\\NRETURN K\"\nPRINT F(),K\n", "20 10"),
    # the RHS runs code that rebinds, calls and collects before the store
    ("F=\"RETURN N*2\"\nX=1\nX=F(N=X)+F(N=X)\nPRINT X\n", "4"),
    ("G=\"GLOBALS()[\\\"X\\\"]=50\\NRETURN 1\"\nX=0\nX+=G()\nPRINT X\n", "1"),
])
def test_direct_name_assignment(h, src, want):
    assert out(h, src) == [want]


def test_assignment_survives_a_collection_in_the_rhs(h):
    """The name's place is kept as a distance from LEX_END, which the gc hook
    rebases: a compaction during the RHS must not lose it."""
    src = "I=0\nACC=0\nWHILE I<300:\n ACC=ACC+LEN(STR(I)+\"X\")\n I+=1\nPRINT ACC,I\n"
    assert out(h, src, max_steps=40_000_000) == [
        "%d 300" % sum(len(str(i)) + 1 for i in range(300))]


@pytest.mark.parametrize("src, code", [
    ("X+=1\n", 0x0B),            # ERR_NAME: no value to start from
    ("1+X=2\n", None),           # not a target here: an error, as before
    ("X=1\n1+X+=2\n", None),
])
def test_assignment_errors(h, src, code):
    got = err(h, src)
    if code is not None:
        assert got == code


# --- the HW stack: nesting and recursion ---------------------------------------

def _run_sp(h, src, max_steps=40_000_000):
    """Run src; return (error code or 0, lowest S seen, screen rows)."""
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    m = h.mpu
    m.memory[0x100 + m.sp] = 0xFF; m.sp -= 1
    m.memory[0x100 + m.sp] = 0xFE; m.sp -= 1
    m.pc = h.sym["parser_eval"]
    low, code = m.sp, 0
    for _ in range(max_steps):
        if m.pc == 0xFFFF:
            break
        if m.pc == h.sym["error_handler"]:
            code = m.memory[ERROR_CODE_ZP]
            break
        m.step()
        low = min(low, m.sp)
    else:
        raise TimeoutError
    return code, low, [t for t in map(_text, screen_rows(h)) if t]


REC = [
    'F="IF N>0:\\N RETURN F(N=N-1)+1\\NRETURN 0"\nPRINT F(N=%d)\n',
    'F="IF N>0:\\N X=F(N=N-1)+1\\N RETURN X\\NRETURN 0"\nPRINT F(N=%d)\n',
    'F="IF N>0:\\N X=0\\N X+=(1+F(N=N-1))\\N RETURN X\\NRETURN 0"\nPRINT F(N=%d)\n',
]


@pytest.mark.parametrize("prog", REC)
def test_recursion_is_bounded_by_fs_not_by_the_hw_stack(h, prog):
    """The expression handlers nest on the HW stack. A call moves a stack
    that is past HW_SPILL to FS for the time of the body, so ten levels of
    recursion work whatever the statement looks like and S stays high."""
    code, low, rows = _run_sp(h, prog % 10)
    assert code == 0 and rows == ["10"]
    assert low >= 0x80


@pytest.mark.parametrize("prog", REC)
def test_runaway_recursion_ends_in_err_stack(h, prog):
    code, low, rows = _run_sp(h, prog % 200)
    assert code == 0x0A                      # ERR_STACK, from the FS guard
    assert low >= 0x80                       # the HW stack never got near full


def test_deep_expression_nesting_ends_in_err_stack(h):
    """Nesting inside one expression is the HW stack's alone: expr_a stops it
    at HW_STACK_MIN instead of letting S wrap."""
    ok = "PRINT " + "(" * 12 + "1" + ")" * 12 + "\n"
    code, low, rows = _run_sp(h, ok)
    assert code == 0 and rows == ["1"]
    deep = "PRINT " + "(" * 60 + "1" + ")" * 60 + "\n"
    h2_code, low, _ = _run_sp(h, deep)
    assert h2_code == 0x0A
    assert low >= 0x30


def test_eval_of_a_value_builds_no_frame(h):
    """eval hands a value straight back: RS popped, no FS frame, the caller's
    W/B file untouched."""
    v = h.make_int(1234)
    for i in range(0x10, 0x20):
        h.mpu.memory[i] = 0xA0 + i
    want = list(h.mpu.memory[0x10:0x20])
    fsp, rsp = h.read_word(FSP_ZP), h.read_word(RSP_ZP)
    h.write_bytes(fsp - 22, [0x5A] * 22)       # where a frame would go
    h.rs_push(v)
    h.call("eval")
    assert h.read_word(RV) == v
    assert h.read_word(RSP_ZP) == rsp and h.read_word(FSP_ZP) == fsp
    assert list(h.mpu.memory[0x10:0x20]) == want
    assert h.read_bytes(fsp - 22, 22) == [0x5A] * 22


def test_assign_to_a_name_builds_no_frame(h):
    """assign runs in its caller's register file: no FS frame, B7 kept (an
    rbp, a counter), W0 = the value — for a new name and for a bound one."""
    scope = h.alloc_dict()
    h.write_word(0x42, scope)                  # CURRENT_SCOPE
    h.rs_push(scope)
    name = place_str(h, h.scratch, list(b"NAME"))
    h.mpu.memory[name + 6] = 0x2C              # H_TYPE = TYPE_NAME
    from test_dict import call_dict_get
    for n in (77, 78):
        value = h.make_int(n)
        h.mpu.memory[0x1F] = 0xB7              # B7
        fsp, rsp = h.read_word(FSP_ZP), h.read_word(RSP_ZP)
        h.write_bytes(fsp - 22, [0x5A] * 22)   # where a frame would go
        h.rs_push(name); h.rs_push(value)
        h.call("assign")
        assert h.mpu.memory[0x1F] == 0xB7
        assert h.read_word(0x10) == value      # W0
        assert h.read_word(RSP_ZP) == rsp and h.read_word(FSP_ZP) == fsp
        assert h.read_bytes(fsp - 22, 22) == [0x5A] * 22
        assert call_dict_get(h, scope, name) == value


# --- the lazy name and a compaction ---------------------------------------------

def test_lazy_name_survives_a_compaction(h):
    """nud_name reads the token after a name before it decides, and only then
    allocates the lazy TYPE_NAME. If that allocation compacts the heap and the
    source moves, the name must still be copied from the right place.

    Here the source is a function body in the heap with garbage below it, and a
    full gc_collect is run at every one of nud_name's allocations."""
    src = ('G="Z"*300\n'
           'F="AA=1\\NBB=AA+1\\NCCC,DDDD=BB,AA\\NAA+=40\\NRETURN AA+BB+CCC+DDDD"\n'
           'G=0\n'
           'PRINT F()\n')
    lazy = h.sym["_span_str_box"]         # (_nn_lazy: always an object)
    str_alloc = h.sym["str_alloc"]
    m = h.mpu
    site = next(a for a in range(lazy, lazy + 60)
                if m.memory[a] == 0x20 and m.memory[a + 1] | m.memory[a + 2] << 8 == str_alloc)
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    sentinel = 0xFFFE
    m.memory[0x100 + m.sp] = 0xFF; m.sp -= 1
    m.memory[0x100 + m.sp] = 0xFE; m.sp -= 1
    m.pc = h.sym["parser_eval"]
    moved = hits = 0
    for _ in range(6_000_000):
        if m.pc == sentinel + 1:
            break
        assert m.pc != h.sym["error_handler"], "panic $%02X" % m.memory[ERROR_CODE_ZP]
        if m.pc == site:
            hits += 1
            src_handle = h.read_word(LEX_SRC_HANDLE)
            old = h.read_word(src_handle)
            n = h.read_word(old) + 2
            saved = (m.pc, m.a, m.x, m.y, m.p, list(m.memory[0x10:0x20]))
            h.call("gc_collect", max_steps=2_000_000)
            m.pc, m.a, m.x, m.y, m.p = saved[:5]
            m.memory[0x10:0x20] = saved[5]     # alloc is V4': W/B come back
            new = h.read_word(src_handle)
            if new != old:
                moved += 1
                # whatever of the old copy now lies in free space is junk
                top = h.read_word(NEXT_DATA)
                for a in range(max(old, top), old + n):
                    m.memory[a] = 0xEE
        m.step()
    else:
        raise TimeoutError
    assert hits >= 4 and moved >= 1
    assert [t for t in map(_text, screen_rows(h)) if t] == ["46"]


# --- the static name tables: keywords, builtins, methods ---------------------------
#
# tools/build_tst.py generates all three in one format — records bucketed by
# first letter — and name_scan (builtins.asm) walks a bucket for the lexer
# (keywords), builtin_lookup (builtins) and method_lookup (the method tables,
# one bucket of whole names each). Every entry of the generator's lists is
# looked up here, with the near misses around it.

import re
import sys
from pathlib import Path

_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(_ROOT / "tools"))
import build_tst  # noqa: E402
from test_lexer import TK_NAME, _drive, _place_source  # noqa: E402

NAME_TAB = 0x55
_TK = {m.group(1): int(m.group(2), 16)
       for m in re.finditer(r"^\.const (TK_\w+)\s*=\s*\$([0-9A-Fa-f]+)", (_ROOT / "src/defs.asm").read_text(), re.M)}
_KEYWORDS = dict(build_tst.KEYWORDS)
_BUILTINS = dict(build_tst.BUILTINS)


def _near(name: str, taken) -> list[str]:
    """Names one step away from `name` that are in none of the tables."""
    cand = {name[:-1], name + "S", name + name[-1], name[1:], "Z" + name[1:], name[0] + "Z" + name[2:],
            name[:-1] + "Z", "_" + name, name[0] + "_" + name[1:], name + "1"}
    return sorted(c for c in cand if c and c not in taken)


def _regs(h):
    return bytes(h.mpu.memory[0x10:0x20])


def _set_regs(h):
    for i in range(16):
        h.mpu.memory[0x10 + i] = 0xA0 + i


@pytest.mark.parametrize("kw", sorted(_KEYWORDS))
def test_every_keyword_and_its_near_misses(h, kw):
    assert _drive(h, kw)[0] == (_TK[_KEYWORDS[kw]], kw.encode())
    for text in _near(kw, _KEYWORDS):
        assert _drive(h, text)[0] == (TK_NAME, text.encode()), text
    # The letters of the language are $41-$5A: a lower-case spelling is neither
    # the keyword nor a name.
    _place_source(h, kw.lower())
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == 0x04


@pytest.mark.parametrize("text", ["I", "W", "IFS", "INT", "INPUT", "ORD", "FORMAT", "RANGE", "TOTAL", "COUNT",
                                  "G", "GO", "HELLO", "X1", "_IF", "__", "ZZ", "A" * 255, "W" * 300, "IF" * 128])
def test_names_that_share_a_keywords_first_letter_or_none(h, text):
    assert _drive(h, text)[0] == (TK_NAME, text.encode())


def test_the_keyword_lookup_keeps_the_register_file(h):
    """lexer_next promises its callers W0..W3 / B0..B7: the keyword scan works
    in NAME_TAB and patched operands."""
    for text in ["WHILE", "WHILST", "TOTAL", "IN", "IMPORT", "IMPORTS", "ELSE", "ELSA", "Q", "GLOBALS"]:
        _set_regs(h)
        before = _regs(h)
        _drive(h, text + " " + text)
        assert _regs(h) == before, text


def _builtin_lookup(h, name: bytes):
    """builtin_lookup on a name placed in scratch: the impl address, or None."""
    p = h.scratch + 0x200
    h.write_bytes(p, name + b"\x00")
    _set_regs(h)
    h.write_word(W2, p)
    before = _regs(h)
    h.call("builtin_lookup", x=len(name) & 0xFF)
    hit = h.mpu.a
    assert bool(h.mpu.p & 0x02) == (hit == 0) and hit in (0, 1)
    after = _regs(h)
    assert h.mpu.x == len(name) & 0xFF
    assert after[:6] == before[:6] and after[8:] == before[8:], "only W3 may change"
    if not hit:
        return None
    return h.read_word(W3)


@pytest.mark.parametrize("name", sorted(_BUILTINS))
def test_every_builtin_and_its_near_misses(h, name):
    assert _builtin_lookup(h, name.encode()) == h.sym[_BUILTINS[name]]
    for text in _near(name, _BUILTINS):
        assert _builtin_lookup(h, text.encode()) is None, text


@pytest.mark.parametrize("name", [b"", b"A", b"S", b"Z", b"ZED", b"_", b"_LEN", b"1EN", b"@BS", b"[EN", b"len",
                                  b"U", b"UPDATE", b"L" * 255, b"S" * 200, b"\x00", b"\xC1BS"])
def test_names_that_are_no_builtin(h, name):
    assert _builtin_lookup(h, name) is None


def _method_lookup(h, table: str, name: bytes):
    """method_lookup the way led_dot calls it: the name one byte early, one longer."""
    p = h.scratch + 0x200
    h.write_bytes(p, b"\x00" + name + b"\x00")
    h.write_word(NAME_TAB, h.sym[table])
    h.write_word(W2, p)                         # = the name's bytes - 1
    h.call("method_lookup", x=(len(name) + 1) & 0xFF)
    return h.read_word(W3) if h.mpu.a else None


@pytest.mark.parametrize("table", sorted(build_tst.METHODS))
def test_every_method_in_its_own_table_only(h, table):
    own = dict(build_tst.METHODS[table])
    for name, label in own.items():
        assert _method_lookup(h, table, name.encode()) == h.sym[label]
        for text in _near(name, own):
            assert _method_lookup(h, table, text.encode()) is None, text
    for other, methods in build_tst.METHODS.items():
        for name, _ in methods:
            if name not in own:
                assert _method_lookup(h, table, name.encode()) is None, name
    for name in [b"", b"A", b"X" * 254, b"X" * 255]:
        assert _method_lookup(h, table, name) is None


@pytest.mark.parametrize("src, want", [
    ('LENS="RETURN 7"\nLEX="RETURN 8"\nLE="RETURN 9"\nPRINT LENS(),LEX(),LE(),LEN("AB")\n', ["7 8 9 2"]),
    ('S="RETURN 1"\nSQ="RETURN 2"\nSQRS="RETURN 3"\nSTRS="RETURN 4"\nPRINT S(),SQ(),SQRS(),STRS(),STR(5)\n',
     ["1 2 3 4 5"]),
    ('_F="RETURN 1"\nZAP="RETURN 2"\nUPDATE="RETURN 3"\nF9="RETURN 4"\nPRINT _F(),ZAP(),UPDATE(),F9()\n', ["1 2 3 4"]),
    ('IFS=1\nINS=2\nORB=3\nNOTE=4\nELSEWHERE=5\nPRINTER=6\nI=7\nWHILES=8\nPRINT IFS,INS,ORB,NOTE,ELSEWHERE,PRINTER,I,WHILES\n',
     ["1 2 3 4 5 6 7 8"]),
    ('L=[3]\nL.APPEND(4)\nL.INSERT(0,2)\nD=["K":1]\nPRINT L.POP(),L,"AB".UPPER().LOWER(),"A,B".SPLIT(","),D.KEYS()\n',
     ["4 [2,3] AB ['A','B'] ['K']"]),
    # a method of the type comes before the dict's own entry of that name,
    # as a builtin does before a variable; reading the entry is not a call
    ('O=["FIND":"R 5","KEYS":"R 6"]\nPRINT O.KEYS(),O.KEYS,O.VALUES()\nO.FIND="RETURN 5"\nPRINT O.FIND()\n',
     ["['FIND','KEYS'] R 6 ['R 5','R 6']", "5"]),
])
def test_names_next_to_table_entries(h, src, want):
    """Variables and functions named like — but not as — a keyword or a builtin,
    and methods through the dot."""
    assert out(h, src) == want


@pytest.mark.parametrize("src", [
    'X="A".APPEND(1)\n', 'X="A".KEYS()\n', "X=[1].UPPER()\n", "X=[1].KEYS()\n", "X=[1].APPEN(1)\n",
    "X=[1].APPENDS(1)\n", 'X=["A":1].POP()\n', 'X=["A":1].KEY()\n', "X=(1,2).POP()\n", "X=5 .POP()\n",
    'X="A".' + "U" * 255 + "()\n", 'X="A".' + "U" * 300 + "()\n",
])
def test_a_method_the_type_does_not_have_is_err_type(h, src):
    assert err(h, src) == ERR_TYPE
