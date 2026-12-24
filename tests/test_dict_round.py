"""The dict rounds (2026-12): dict.asm.

The first round — the search and the stores:
  - the key order is val_cmp's for every pair of types: a string key is found
    among FLOAT and BOOL keys (dict_find's string path went by the raw type
    tag, and those two are numbered above TYPE_STR though they sort below it)
  - `dict_set` is a framed shell around `dict_set_x`, which has no frame,
    keeps B7 and leaves W0 = the value; the hot callers take the frameless
    one: a call's keyword arguments, a dict literal, `c[k] = v`
  - `dict_ins_x` inserts at a place the caller already has: a new name is
    searched for once (nud_name, `o.a = v`), a call scope's `^` link not at all
  - a miss is a flag: there is no MISSING object, no `dict_get`
  - a prototype / scope chain that leads back into itself is ERR_STACK, not
    a loop nothing can break

The second — the flat layout (the last section):
  - an entry is two slots of the dict's own block, key then value; O_LEN
    counts slots, so the collector, val_cmp and SAVE / LOAD see a plain array
  - an insert allocates nothing while there is room, and is the array's own
    insert with two slots (`_ains_n`); `DEL` takes both out in one move
    (`array_del_n`)
  - `FOR K, V IN D` binds the two straight from the slots — no tuple, no
    frame; any other target gets a fresh (key, value) tuple
  - LEN, KEYS / VALUES and the renderer count entries, not slots

Most tests run a short Admiral program through parser_eval; a few call a
routine directly or count entries of a label.
"""

import random

import pytest

from conftest import B7, ERROR_CODE_ZP, RV, TYPE_TUPLE, W0, W1, run_src
from test_array_round import ints, regs, set_regs
from test_dict import call_dict_get, call_dict_set, dict_keys_in_order, read_dict_entry
from test_int_add import H_PTR, H_SIZE, H_TYPE, O_HEADER, O_LEN
from test_list import place_list, read_list
from test_names import _count, _fresh
from test_regressions import err, out
from test_str import place_str

ERR_STACK, ERR_NAME, ERR_ARITY, ERR_INDEX = 0x0A, 0x0B, 0x06, 0x0C


def call_count(h, label, labels, a=0, x=0, max_steps=200_000):
    """Call a routine with A / X; count the entries into each of `labels`."""
    m = h.mpu
    m.memory[0x100 + m.sp] = 0xFF; m.sp -= 1
    m.memory[0x100 + m.sp] = 0xFE; m.sp -= 1
    m.a, m.x = a, x
    m.pc = h.sym[label]
    addr = {h.sym[n]: n for n in labels}
    n = dict.fromkeys(labels, 0)
    for _ in range(max_steps):
        if m.pc == 0xFFFF:
            return n
        assert m.pc != h.sym["error_handler"], "panic $%02X" % m.memory[ERROR_CODE_ZP]
        if m.pc in addr:
            n[addr[m.pc]] += 1
        m.step()
    raise TimeoutError


def str_keys(h, d):
    from test_str import read_str
    return [bytes(read_str(h, k)) for k in dict_keys_in_order(h, d)]


def strs(h, base, words):
    return [place_str(h, base + 0x40 * i, list(w)) for i, w in enumerate(words)]


# --- 1. the key order: numbers, whatever their tag, before the strings ---------

@pytest.mark.parametrize("src, want", [
    # FLOAT keys added after a string: the string was searched for above them.
    ('D=["X":1]\nD[1.5]=2\nD[2.5]=3\nPRINT D.KEYS()\nPRINT D["X"],D[1.5],D[2.5]\n'
     'D["X"]=9\nPRINT D.KEYS(),LEN(D)\n',
     ["[1.5,2.5,'X']", "1 2 3", "[1.5,2.5,'X'] 3"]),
    # BOOL keys.
    ('D=["X":1]\nD[TRUE]=2\nD[FALSE]=3\nPRINT D.KEYS()\nPRINT D["X"],D[TRUE],D[FALSE]\n'
     'D["X"]=9\nPRINT D.KEYS(),LEN(D)\n',
     ["[FALSE,TRUE,'X']", "1 2 3", "[FALSE,TRUE,'X'] 3"]),
    # A string inserted into a dict of FLOATs goes after them.
    ('D=[1.5:1]\nD["X"]=2\nD["Y"]=3\nPRINT D.KEYS()\nPRINT D[1.5],D["X"],D["Y"]\n',
     ["[1.5,'X','Y']", "1 2 3"]),
    # Every class at once: numbers, strings, NONE, a tuple.
    ('D=[NONE:1,(1,2):2,"S":3,4:4,0.5:5,TRUE:6]\nPRINT D.KEYS()\n'
     'PRINT D[NONE],D[(1,2)],D["S"],D[4],D[0.5],D[TRUE]\n',
     ["[.5,TRUE,4,'S',NONE,(1,2)]", "1 2 3 4 5 6"]),
    # `IN` and DEL go by the same search.
    ('D=[2.5:1,TRUE:2,"A":3,"B":4]\nPRINT "A" IN D,"B" IN D,"C" IN D\nDEL D["A"]\nPRINT D.KEYS()\n',
     ["TRUE TRUE FALSE", "[TRUE,2.5,'B']"]),
])
def test_string_keys_among_float_and_bool_keys(hfp, src, want):
    assert out(hfp, src) == want


def test_a_name_is_found_in_a_scope_with_numeric_keys(hfp):
    """A scope is a dict like any other: a number bound into it through
    GLOBALS() does not hide the names."""
    assert out(hfp, 'X=1\nY=2\nG=GLOBALS()\nG[1.5]=3\nG[TRUE]=4\nG[2.5]=5\nPRINT X,Y,G[1.5]\nX=7\nPRINT X,LEN(G)\n') == \
        ["1 2 3", "7 6"]


@pytest.mark.parametrize("seed", range(8))
def test_mixed_keys_against_a_model(hfp, seed):
    """Keys of every numeric type and strings, in a random order, some of them
    twice: every key reads back its last value and no key is there twice.
    Numbers are one key per value (1, 1.0 and TRUE), as val_cmp has it."""
    r = random.Random(seed)
    pool = ["0", "1", "2", "3", "-2", "7", "TRUE", "FALSE", "0.5", "1.5", "2.5", "-3.5", "1.0", "3.0",
            '"A"', '"B"', '"AB"', '""', '"Z"', '"1"', '"TRUE"']
    value = {"TRUE": 1.0, "FALSE": 0.0}
    model, lines = {}, ["D=[:]"]
    for i in range(30):
        k = r.choice(pool)
        norm = k if k.startswith('"') else value.get(k, None)
        if norm is None:
            norm = float(k)
        model[norm] = (k, i)
        lines.append("D[%s]=%d" % (k, i))
    reads = [k for k, _ in model.values()]
    lines.append("[LEN(D)," + ",".join("D[%s]" % k for k in reads) + "]")
    got = ints(hfp, "\n".join(lines))
    assert got == [len(model)] + [i for _, i in model.values()]


# --- 2. dict_set: the framed shell and the frameless body -----------------------

def test_dict_set_keeps_the_register_file(h):
    """The V4' entry — a plugin's (SYS_DICT_SET), assign's: W0..W3 / B0..B7
    come back from an insert, an insert that grows the dict, and an update."""
    d = h.alloc_dict()
    h.rs_push(d)                                          # a root
    keys = strs(h, h.scratch, [b"K%d" % i for i in range(6)])
    for i, k in enumerate(keys):                          # the fifth grows it
        set_regs(h)
        want = regs(h)
        call_dict_set(h, d, k, h.sym["INT_%d" % (i & 1)])
        assert regs(h) == want
    set_regs(h)
    want = regs(h)
    call_dict_set(h, d, keys[2], h.sym["TRUE"])            # an update
    assert regs(h) == want
    assert call_dict_get(h, d, keys[2]) == h.sym["TRUE"]
    assert str_keys(h, d) == [b"K%d" % i for i in range(6)]


@pytest.mark.parametrize("update", [False, True])
def test_dict_set_x_has_no_frame_keeps_b7_and_returns_the_value(h, update):
    d = h.alloc_dict()
    h.rs_push(d)
    a, b, c = strs(h, h.scratch, [b"A", b"B", b"C"])
    call_dict_set(h, d, a, h.sym["INT_0"])
    call_dict_set(h, d, c, h.sym["INT_0"])
    key, value = (a if update else b), h.sym["INT_1"]
    rsp = h.rsp
    h.rs_push(d); h.rs_push(key); h.rs_push(value)
    h.mpu.memory[B7] = 0x5A
    n = call_count(h, "dict_set_x", ["preamble", "alloc"])
    assert n == {"preamble": 0, "alloc": 0}               # an entry is two slots of the dict
    assert h.rsp == rsp                                    # the three are off RS
    assert h.mpu.memory[B7] == 0x5A
    assert h.read_word(W0) == value
    assert call_dict_get(h, d, key) == value
    assert str_keys(h, d) == ([b"A", b"C"] if update else [b"A", b"B", b"C"])


def test_dict_set_x_through_a_growth(h):
    """A full dict grows inside the insert (heap_realloc's own frame): B7 and
    the value still come back, and the entries stay in order."""
    d = h.alloc_dict()
    h.rs_push(d)
    words = [b"M", b"C", b"X", b"A", b"T", b"B", b"Z", b"K", b"D"]
    for i, k in enumerate(strs(h, h.scratch, words)):
        v = h.make_int(i)
        rsp = h.rsp
        h.rs_push(d); h.rs_push(k); h.rs_push(v)
        h.mpu.memory[B7] = 0x80 + i
        call_count(h, "dict_set_x", [])
        assert h.rsp == rsp and h.mpu.memory[B7] == 0x80 + i and h.read_word(W0) == v
    assert str_keys(h, d) == sorted(words)
    assert h.read_word(h.read_word(d + H_PTR) + O_LEN) == 2 * len(words)


# --- 3. dict_ins_x: the insert at an index the caller has -------------------------

@pytest.mark.parametrize("new", [b"A", b"C", b"E", b"G", b"I"])
def test_dict_ins_x_inserts_where_the_search_missed(h, new):
    """dict_search's miss leaves the place in RV — the entry's byte offset in
    the payload, 4 an entry; dict_ins_x takes it in A:X and searches no more."""
    d = h.alloc_dict()
    h.rs_push(d)
    have = [b"B", b"D", b"F", b"H"]                        # a full dict: it grows
    for k in strs(h, h.scratch, have):
        call_dict_set(h, d, k, h.sym["INT_0"])
    key = place_str(h, h.scratch + 0x400, list(new))
    h.write_word(W0, d); h.write_word(W1, key)
    h.call("dict_search")
    assert h.mpu.a == 0
    offset = h.read_word(RV)
    index = sorted(have + [new]).index(new)
    assert offset == 4 * index
    rsp = h.rsp
    h.rs_push(d); h.rs_push(key); h.rs_push(h.sym["INT_1"])
    h.mpu.memory[B7] = 0x33
    n = call_count(h, "dict_ins_x", ["dict_find", "dict_search", "preamble_3_0"] if "preamble_3_0" in h.sym
                   else ["dict_find", "dict_search"], a=offset & 0xFF, x=offset >> 8)
    assert not any(n.values())
    assert h.rsp == rsp and h.mpu.memory[B7] == 0x33 and h.read_word(W0) == h.sym["INT_1"]
    assert str_keys(h, d) == sorted(have + [new])
    assert call_dict_get(h, d, key) == h.sym["INT_1"]
    assert read_dict_entry(h, d, index) == (key, h.sym["INT_1"])


def test_a_new_name_is_searched_for_once(h, built):
    """`NAME = expr` for a name that is not bound: nud_name's own dict_find,
    then the insert at the index it missed at — no dict_search, no frame."""
    labels = ["dict_find", "dict_search", "dict_ins_x", "dict_set", "preamble"]
    one = _count(_fresh(built), "M=1\n", labels)
    two = _count(_fresh(built), "M=1\nC=2\n", labels)
    assert {k: two[k] - one[k] for k in labels} == \
        {"dict_find": 1, "dict_search": 0, "dict_ins_x": 1, "dict_set": 0, "preamble": 0}


def test_a_new_attribute_is_searched_for_once(h, built):
    labels = ["dict_find", "dict_search", "dict_ins_x", "dict_set", "preamble"]
    base = "O=[:]\nV=5\n"
    one = _count(_fresh(built), base + "O.M=V\n", labels)
    two = _count(_fresh(built), base + "O.M=V\nO.C=V\n", labels)
    d = {k: two[k] - one[k] for k in labels}
    # (the reads of O and V are dict_finds too: three a statement)
    assert d == {"dict_find": 3, "dict_search": 0, "dict_ins_x": 1, "dict_set": 0, "preamble": 0}


def test_names_bound_in_any_order_land_in_order(h):
    """The index waits on the HW stack while the name's string is allocated
    (which may collect): 26 names, shuffled, each at its place."""
    names = [chr(65 + i) for i in range(26)]
    random.Random(3).shuffle(names)
    src = "".join("%s=%d\n" % (n, ord(n)) for n in names) + "[" + ",".join(sorted(names)) + "]"
    assert ints(h, src) == list(range(65, 91))


def test_new_locals_in_a_call_under_collections(h):
    """New names in a fresh scope, call after call: the pairs and the name
    strings are garbage at once, so the collector runs between the search
    and the insert often enough."""
    src = ('F="M=N\\nA=M+1\\nZ=A+1\\nC=Z+1\\nB=C+A\\nRETURN A+B+C+M+Z"\n'
           'T=0\nFOR I=0 TO 80:\n    T=T+F(N=I)\n[T]')
    want = sum((i + 1) + (i + 3 + i + 1) + (i + 3) + i + (i + 2) for i in range(81))
    assert ints(h, src) == [want]


# --- the hot callers build no frame ------------------------------------------------

def test_a_call_scope_link_needs_no_search(h, built):
    """scope_push_child puts `^` at index 0 of the empty scope: one frame a
    call (its own), and no search for the link."""
    labels = ["preamble", "dict_search", "dict_ins_x"]
    one = _count(_fresh(built), 'F="RETURN 1"\nX=F()\n', labels)
    two = _count(_fresh(built), 'F="RETURN 1"\nX=F()\nX=F()\n', labels)
    assert {k: two[k] - one[k] for k in labels} == {"preamble": 1, "dict_search": 0, "dict_ins_x": 1}


def test_keyword_arguments_are_bound_without_frames(h, built):
    labels = ["preamble", "dict_search", "dict_ins_x", "dict_set"]
    src = 'F="RETURN A+B+C"\nX=F(A=1,B=2,C=3)\n'
    one = _count(_fresh(built), src, labels)
    two = _count(_fresh(built), src + "X=F(A=1,B=2,C=3)\n", labels)
    # the call's frame; a search and an insert per argument, the link's insert
    assert {k: two[k] - one[k] for k in labels} == \
        {"preamble": 1, "dict_search": 3, "dict_ins_x": 4, "dict_set": 0}


@pytest.mark.parametrize("src, want", [
    ('F="RETURN A*1000+B*100+C*10+D"\nPRINT F(D=4,B=2,A=1,C=3)\n', ["1234"]),
    ('F="RETURN A+B+C+D+E+G+H+I+J+K"\nPRINT F(K=1,J=2,I=3,H=4,G=5,E=6,D=7,C=8,B=9,A=10)\n', ["55"]),
    ('F="RETURN 7"\nPRINT F()\n', ["7"]),
    # ME is bound after the arguments, by the same frameless path.
    ('O=["V":100,"F":"RETURN ME.V+A+B"]\nPRINT O.F(A=2,B=3)\n', ["105"]),
    # An argument given twice: they are bound last to first, so the second
    # binding is an update of the entry (dict_set_x's hit) and the first
    # given is the one left — as it was with the framed dict_set.
    ('F="RETURN A"\nPRINT F(A=1,A=2)\n', ["1"]),
    # Arguments are evaluated in the caller's scope, bound in the callee's.
    ('A=5\nF="A=A+1\\nRETURN A"\nPRINT F(A=A*2),A\n', ["11 5"]),
])
def test_keyword_arguments(h, src, want):
    assert out(h, src) == want


def test_a_dict_literal_builds_no_frame(h, built):
    one = _count(_fresh(built), "D=[:]\n", ["preamble", "dict_set"])
    many = _count(_fresh(built), 'D=["M":1,"C":2,"X":3,"A":4,"T":5,"B":6]\n', ["preamble", "dict_set"])
    # (six entries: the dict grows once, in heap_realloc's frame)
    assert many["preamble"] - one["preamble"] == 1 and many["dict_set"] == 0
    assert out(h, 'D=["M":1,"C":2,"X":3,"A":4,"T":5,"B":6]\nPRINT D.KEYS(),D["T"]\n') == \
        ["['A','B','C','M','T','X'] 5"]


def test_storing_a_new_key_builds_no_frame(h, built):
    base = 'D=[:]\nV=5\n'
    labels = ["preamble", "dict_set"]
    n0 = _count(_fresh(built), base, labels)
    n3 = _count(_fresh(built), base + 'D["B"]=V\nD["A"]=V\nD["B"]=V\n', labels)
    assert n3 == n0


@pytest.mark.parametrize("src, want", [
    # The assignment's value is the value stored (W0 from the insert).
    ("A=B=7\nPRINT A,B\n", ["7 7"]),
    ("O=[:]\nP=O.X=5\nPRINT P,O.X\n", ["5 5"]),
    ('D=[:]\nP=D["K"]=6\nPRINT P,D["K"]\n', ["6 6"]),
    ('D=["K":1]\nP=D["K"]=6\nPRINT P,D\n', ["6 ['K':6]"]),
    # ... and NONE where the assignment is a statement of its own.
    ("X=1\nPRINT X\n", ["1"]),
    # The first binding through `assign` keeps the caller's registers (the
    # framed dict_set): tuple targets, a FOR target.
    ("A,B,C=1,2,3\nPRINT A,B,C\n", ["1 2 3"]),
    ("FOR K,V IN [\"A\":1,\"B\":2]: PRINT K,V\n", ["A 1", "B 2"]),
])
def test_assignments_through_the_new_paths(h, src, want):
    assert out(h, src) == want


# --- 4. a miss is a flag ---------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ('D=["A":NONE]\nPRINT D["A"],D["B"],"A" IN D,"B" IN D\n', ["NONE NONE TRUE FALSE"]),
    ('P=["A":1]\nO=P.CREATE()\nPRINT O.A,O.B\nO.A=NONE\nPRINT O.A,O["A"],O["B"]\n', ["1 NONE", "NONE NONE NONE"]),
    ('X=NONE\nF="RETURN X"\nPRINT F()\n', ["NONE"]),
])
def test_none_values_and_absent_keys(h, src, want):
    assert out(h, src) == want


# --- 5. a chain that leads back into itself -----------------------------------------

@pytest.mark.parametrize("src", [
    'O=[:]\nO["^"]=O\nPRINT O.X\n',                        # its own prototype
    'A=[:]\nB=["^":A]\nA["^"]=B\nPRINT B.X\n',             # a ring of two
    'O=[:]\nO["^"]=O\nO.F()\n',                            # a method that is not there
    'F="L=LOCALS()\\nL[CHR(94)]=L\\nRETURN NOSUCH"\nF()\n',  # a scope
])
def test_a_cyclic_chain_is_err_stack(h, src):
    assert err(h, src, max_steps=3_000_000) == ERR_STACK


def test_a_hit_before_the_cycle_is_a_hit(h):
    assert out(h, 'O=["A":1]\nO["^"]=O\nPRINT O.A\nA=["P":2]\nB=["^":A,"Q":3]\nA["^"]=B\nPRINT B.P,A.Q\n') == \
        ["1", "2 3"]


def test_the_chain_limit(h):
    """255 links are followed, the 256th is the error; a miss at the end of
    a long chain is still a miss."""
    src = 'P=["V":7]\nFOR I=1 TO %d:\n    P=P.CREATE()\n'
    assert out(h, src % 255 + "PRINT P.V,P.W\n", max_steps=60_000_000) == ["7 NONE"]
    assert err(h, src % 256 + "PRINT P.V\n", max_steps=60_000_000) == ERR_STACK


def test_an_unbound_name_is_still_err_name(h):
    assert err(h, 'F="RETURN NOSUCH"\nF()\n') == ERR_NAME


# =============================================================================
# The flat layout
# =============================================================================

def slots(h, d):
    obj = h.read_word(d + H_PTR)
    return [h.read_word(obj + O_HEADER + 2 * i) for i in range(h.read_word(obj + O_LEN))]


def test_an_entry_is_two_slots_of_the_dict(h):
    """key, value, key, value … in key order; O_LEN counts the slots."""
    d = h.alloc_dict()
    h.rs_push(d)
    keys = strs(h, h.scratch, [b"C", b"A", b"B"])
    vals = [h.make_int(i) for i in range(3)]
    for k, v in zip(keys, vals):
        call_dict_set(h, d, k, v)
    c, a, b = keys
    assert slots(h, d) == [a, vals[1], b, vals[2], c, vals[0]]
    call_dict_set(h, d, b, h.sym["TRUE"])                  # an update: in place
    assert slots(h, d) == [a, vals[1], b, h.sym["TRUE"], c, vals[0]]


def test_a_new_dict_has_room_for_four_entries_a_scope_for_eight(h):
    d = h.alloc_dict()
    assert h.read_word(d + H_SIZE) == O_HEADER + 4 * 4
    assert slots(h, d) == []
    h.call("dict_alloc_a", a=8)
    assert h.read_word(h.read_word(RV) + H_SIZE) == O_HEADER + 4 * 8


def test_an_insert_with_room_allocates_nothing(h, built):
    """No pair object: four entries go into a new dict with no allocation
    and no frame; the fifth grows the block (heap_realloc), once."""
    base = "D=[:]\nA=1\nB=2\nC=3\nE=4\nG=5\n"
    labels = ["alloc", "preamble", "heap_realloc"]
    n0 = _count(_fresh(built), base, labels)
    n4 = _count(_fresh(built), base + "D[C]=A\nD[A]=B\nD[E]=C\nD[B]=E\n", labels)
    assert n4 == n0
    n5 = _count(_fresh(built), base + "D[C]=A\nD[A]=B\nD[E]=C\nD[B]=E\nD[G]=G\n", labels)
    assert n5["heap_realloc"] - n0["heap_realloc"] == 1 and n5["alloc"] == n0["alloc"]


@pytest.mark.parametrize("seed", range(6))
def test_inserts_updates_and_deletes_against_a_model(h, seed):
    """A mixed run on one dict: fronts, middles, ends, growth, a payload past
    a page (4 bytes an entry move at a time)."""
    r = random.Random(seed)
    model, src = {}, ["D=[:]"]
    for i in range(260):
        k = r.randrange(0, 110)
        if k in model and r.random() < 0.4:
            del model[k]
            src.append("DEL D[%d]" % k)
        else:
            model[k] = i
            src.append("D[%d]=%d" % (k, i))
    src.append("[LEN(D)]+D.KEYS()+D.VALUES()")
    keys = sorted(model)
    assert ints(h, "\n".join(src)) == [len(model)] + keys + [model[k] for k in keys]


def test_string_keys_against_a_model(h):
    r = random.Random(11)
    words = ["".join(r.choice("ABCD") for _ in range(r.randint(0, 5))) for _ in range(160)]
    model, src = {}, ["D=[:]"]
    for i, w in enumerate(words):
        model[w] = i
        src.append('D["%s"]=%d' % (w, i))
    keys = sorted(model, key=lambda w: w.encode())
    src.append("PRINT LEN(D)")
    src.append("D.VALUES()")
    assert ints(h, "\n".join(src)) == [model[k] for k in keys]
    assert len(model) > 64                                 # past a page of slots


# --- DEL: both slots in one move ------------------------------------------------

def _del_n(h, lst, index, n):
    h.rs_push(lst)
    h.write_word(RV, index)                                # the index: a plain word in RV
    set_regs(h)
    want = regs(h)
    h.call("array_del_n", a=n)
    assert regs(h) == want                                 # V4'


@pytest.mark.parametrize("n", [1, 2])
@pytest.mark.parametrize("size", [2, 5, 6, 200])
def test_array_del_n(h, n, size):
    """n slots from an index on, at the front, in the middle, at the end,
    across a page; fewer than n slots left: nothing."""
    for index in (0, 1, size // 2, size - n, size - n + 1, size, 0x7FFF):
        kids = [0x4000 + 2 * i for i in range(size)]       # (never dereferenced)
        lst = place_list(h, h.scratch + 0x80, kids, capacity=size)
        _del_n(h, lst, index, n)
        model = list(kids)
        if 0 <= index and index + n <= size:
            del model[index:index + n]
        assert read_list(h, lst) == model, (index, n)


def test_list_del_still_takes_one_slot(h):
    kids = [0x4000 + 2 * i for i in range(5)]
    lst = place_list(h, h.scratch + 0x80, kids)
    h.rs_push(lst)
    h.write_word(RV, 1)
    h.call("list_del")                                     # SYS_LIST_DEL: a plugin's
    assert read_list(h, lst) == kids[:1] + kids[2:]


def test_del_of_an_entry_is_one_move(h, built):
    base = 'D=["A":1,"B":2,"C":3]\n'
    labels = ["mem_copy_down", "array_del_n"]
    n0 = _count(_fresh(built), base, labels)
    n1 = _count(_fresh(built), base + 'DEL D["A"]\n', labels)
    assert {k: n1[k] - n0[k] for k in labels} == {"mem_copy_down": 1, "array_del_n": 1}


@pytest.mark.parametrize("src, want", [
    ('D=["A":1,"B":2,"C":3]\nDEL D["B"]\nPRINT D,LEN(D)\nDEL D["A"]\nDEL D["C"]\nPRINT D,LEN(D)\n',
     ["['A':1,'C':3] 2", "[:] 0"]),
    ('O=["A":1,"B":2]\nDEL O.A\nPRINT O\n', ["['B':2]"]),
    ('X=1\nY=2\nDEL X\nPRINT Y\n', ["2"]),
])
def test_del(h, src, want):
    assert out(h, src) == want


def test_del_of_an_absent_key_is_err_index(h):
    assert err(h, 'D=["A":1]\nDEL D["B"]\n') == ERR_INDEX


# --- FOR over a dict ----------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ('D=["B":2,"A":1]\nFOR K,V IN D: PRINT K,V\n', ["A 1", "B 2"]),
    ('D=["B":2,"A":1]\nFOR (K,V) IN D: PRINT K,V\n', ["A 1", "B 2"]),
    ('D=["B":2,"A":1]\nFOR P IN D: PRINT P,LEN(P),P[0],P[1],TYPE(P)==TYPE((1,))\n',
     ["('A',1) 2 A 1 TRUE", "('B',2) 2 B 2 TRUE"]),
    ('FOR K,V IN [:]: PRINT 1\nPRINT 9\n', ["9"]),
    # Any target will do for either half.
    ('D=["A":1,"B":2]\nO=[:]\nFOR O.K,O.V IN D: PRINT O.K\nPRINT O\n', ["A", "B", "['K':'B','V':2]"]),
    ('D=["A":1,"B":2]\nL=[0,0]\nFOR L[0],L[1] IN D: PRINT L\n', ["['A',1]", "['B',2]"]),
    ('D=[(1,2):3,(4,5):6]\nFOR (A,B),V IN D: PRINT A,B,V\n', ["1 2 3", "4 5 6"]),
    # The targets keep their last values; BREAK and CONTINUE.
    ('D=["A":1,"B":2,"C":3]\nFOR K,V IN D:\n    IF K=="B": BREAK\nPRINT K,V\n', ["B 2"]),
    ('D=["A":1,"B":2,"C":3]\nS=0\nFOR K,V IN D:\n    IF K=="B": CONTINUE\n    S=S+V\nPRINT S\n', ["4"]),
    # RETURN from inside the loop (the index waits on the HW stack).
    ('F="FOR K,V IN D:\\n    IF V==2: RETURN K\\nRETURN 0"\nPRINT F(D=["A":1,"B":2,"C":3])\n', ["B"]),
    # The dict changes under the loop: it goes by position, and ends. (An
    # entry put in front of the current one moves that one under the index
    # again; one put behind it is met.)
    ('D=["B":1]\nN=0\nFOR K,V IN D:\n    N=N+1\n    IF N<4: D["A"+K]=N\nPRINT N,LEN(D)\n', ["2 2"]),
    ('D=["B":1]\nN=0\nFOR K,V IN D:\n    N=N+1\n    IF N<4: D[K+"C"]=N\nPRINT N,LEN(D)\n', ["4 4"]),
    ('D=["A":1,"B":2,"C":3]\nFOR K,V IN D: DEL D[K]\nPRINT D\n', ["['B':2]"]),
    # Nested loops over one dict.
    ('D=["A":1,"B":2]\nS=0\nFOR K,V IN D:\n    FOR L,W IN D: S=S+V*W\nPRINT S\n', ["9"]),
])
def test_for_over_a_dict(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", [
    'FOR K,V,W IN ["A":1]: PRINT K\n',                     # three targets for (key, value)
    'FOR (K,) IN ["A":1]: PRINT K\n',
])
def test_for_over_a_dict_wrong_target_count(h, src):
    assert err(h, src) == ERR_ARITY


def test_for_k_v_builds_no_tuple_and_no_frame(h, built):
    """The two targets are bound straight from the entry's slots: from the
    second entry on (the names are bound by then) an iteration allocates
    nothing and builds no frame. The one tuple is the target `K, V` itself."""
    src = 'D=["A":1,"B":2%s]\nFOR K,V IN D: PASS\n'
    labels = ["preamble", "tuple_from_rs", "dict_set"]
    two = _count(_fresh(built), src % "", labels)
    six = _count(_fresh(built), src % ',"C":3,"E":4,"G":5,"H":6', labels)
    assert six["tuple_from_rs"] == two["tuple_from_rs"] == 1
    assert six["preamble"] - two["preamble"] == 1          # the literal grows once
    for lit in ('D=["A":1,"B":2]\n', 'D=["A":1,"B":2,"C":3,"E":4,"G":5,"H":6]\n'):
        a = _count(_fresh(built), lit, ["alloc"])
        b = _count(_fresh(built), lit + 'FOR K,V IN D: PASS\n', ["alloc"])
        assert b["alloc"] - a["alloc"] == 5                # the target tuple, the lazy
                                                           # names K and V and their
                                                           # keys in the scope: once a
                                                           # loop


def test_for_p_gets_a_fresh_tuple_each_time(h, built):
    """Not an object of the dict: a later store into the dict does not reach
    the tuples a loop handed out, and no two of them are one object."""
    assert out(h, 'D=["A":1,"B":2]\nL=[]\nFOR P IN D: L.APPEND(P)\nD["A"]=9\nD["B"]=8\n'
                  'PRINT L,L[0] IS L[1]\nPRINT D\n') == ["[('A',1),('B',2)] FALSE", "['A':9,'B':8]"]
    src = 'D=["A":1,"B":2%s]\nFOR P IN D: PASS\n'
    two = _count(_fresh(built), src % "", ["tuple_from_rs"])
    five = _count(_fresh(built), src % ',"C":3,"E":4,"G":5', ["tuple_from_rs"])
    assert (two["tuple_from_rs"], five["tuple_from_rs"]) == (2, 5)


# --- what counts entries ----------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ('D=["A":1,"B":2,"C":3]\nPRINT LEN(D),LEN([:]),LEN(["K":[:]]),BOOL(D),BOOL([:])\n', ["3 0 1 TRUE FALSE"]),
    ('D=["B":2,"A":1]\nPRINT D.KEYS(),D.VALUES(),[:].KEYS(),[:].VALUES()\n', ["['A','B'] [1,2] [] []"]),
    ('D=["B":[1,["X":(2,)]],"A":[:]]\nPRINT D\nPRINT STR(D)==REPR(D),LEN(STR(D))\n',
     ["['A':[:],'B':[1,['X':(2,)]]]", "TRUE 28"]),
    ('D=["A":1]\nD["S"]=D\nPRINT D\n', ["['A':1,'S':[...]]"]),
    ('PRINT [1:2],[1:2,3:4],[[1:2]],([:],)\n', ["[1:2] [1:2,3:4] [[1:2]] ([:],)"]),
    # Equality and order go slot by slot — key, value, key … — which is the
    # order of the (key, value) pairs.
    ('A=["X":1,"Y":2]\nB=["Y":2,"X":1]\nC=["X":1,"Y":3]\nE=["X":1]\n'
     'PRINT A==B,A==C,A==E,CMP(A,C),CMP(C,A),CMP(E,A),CMP(A,E),A<C\n', ["TRUE FALSE FALSE -1 1 -1 1 TRUE"]),
    ('N=[["A":1]:5]\nPRINT N[["A":1]],["A":1] IN N,["A":2] IN N\n', ["5 TRUE FALSE"]),
])
def test_entries_not_slots(h, src, want):
    assert out(h, src) == want


def test_keys_and_values_of_a_large_dict(h):
    src = "D=[:]\nFOR I=0 TO 299: D[I]=I*2\n[LEN(D),LEN(D.KEYS()),LEN(D.VALUES())]+D.KEYS()+D.VALUES()"
    assert ints(h, src, ) == [300, 300, 300] + list(range(300)) + [2 * i for i in range(300)]


def test_entries_survive_collections(h):
    """The collector walks the slots like a list's; a full collection with
    compaction (MEM) in the middle moves the block."""
    src = ('G=[]\nD=[:]\nFOR I=0 TO 59:\n    G.APPEND("X"*20)\n    D["K"+STR(I)]="V"+STR(I)\n'
           'G=0\nM=MEM()\nN=0\nFOR K,V IN D:\n    IF "V"+K[1:]==V: N=N+1\n[N,LEN(D)]')
    assert ints(h, src) == [60, 60]


# --- SAVE / LOAD ---------------------------------------------------------------------------

def test_a_dict_comes_back_from_disk(hd):
    assert out(hd, 'D=["B":[1,2],"A":["X":NONE],3:TRUE,"S":"T"]\nSAVE("F",D)\nE=LOAD("F")\n'
                   'PRINT E["B"],E["A"],E[3],E["S"]\nPRINT E==D,E IS D,LEN(E),E["A"].X IS NONE,E[3] IS TRUE\n'
                   'E["C"]=5\nDEL E["B"]\nPRINT E.KEYS(),E["C"]\n') == \
        ["[1,2] ['X':NONE] TRUE T", "TRUE FALSE 4 TRUE TRUE", "[3,'A','C','S'] 5"]


def test_an_empty_dict_and_a_dict_in_itself_come_back(hd):
    assert out(hd, 'D=["E":[:]]\nD["ME"]=D\nSAVE("F",D)\nE=LOAD("F")\n'
                   'PRINT E,LEN(E.E),E.ME IS E\nE.E["N"]=1\nPRINT E.E\n') == \
        ["['E':[:],'ME':[...]] 0 TRUE", "['N':1]"]
