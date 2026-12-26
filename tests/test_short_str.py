"""Short strings: a string of 0..2 characters $01-$7F is the value word
(c1 << 9) | (c2 << 2) | 1 — no handle, no allocation. No character is 0, so
"" is $0001 and the words are ordered as the strings are.

  - the makers pick the form by the contents, whatever makes the string
  - the readers take either form (a TYPE_STR handle may hold a short text)
  - order and equality against a model, in val_cmp, val_eq and as dict keys
  - the ring the derefs unpack into (SS_BUF): eight results live at a time
  - every operation, method and builtin on strings of 0..3 characters
  - a source of 0..2 characters (EXEC, a function body)
  - the collector at every allocation; SAVE / LOAD
"""

from __future__ import annotations

import itertools
import random

import pytest

from conftest import (NEXT_HANDLE_ZP, RV, TYPE_STR, W0, W1, W2, W3,
                      is_short, short, short_bytes, small)
from test_disk import _saved
from test_names import _count, _fresh
from test_regressions import err, out
from test_small_ints import GC_COUNTER, _out_collecting
from test_str import place_str, read_str
from test_val_cmp import run_cmp
from test_val_eq import run_val_eq

ERR_TYPE, ERR_INDEX = 0x05, 0x0C

TEXTS = [b"", b"\x01", b"\x01\x01", b" ", b"0", b"9", b"A", b"AA", b"AB", b"A\x7f", b"B", b"BA",
         b"Z", b"ZZ", b"_", b"^", b"\x7f", b"\x7f\x7f",
         # and what stays a handle
         b"\x00", b"A\x00", b"\x00A", b"\x80", b"A\x80", b"\xff", b"\xffA",
         b"AAA", b"ABC", b"AB\x00", b"ZZZ", b"A" * 300]


def _box(h, data, k=0):
    """A handle, whatever the contents."""
    return place_str(h, h.scratch + 0x40 * k, list(data))


def _forms(h, data, k=0):
    h.mpu.memory[GC_COUNTER] = 0xFF
    return [_box(h, data, k)] + ([short(data)] if is_short(data) else [])


# --- the word --------------------------------------------------------------------

def test_the_words_are_odd_distinct_and_in_order():
    texts = [bytes(t) for n in range(3) for t in itertools.product(range(1, 128, 7), repeat=n)]
    words = [short(t) for t in texts]
    assert len(set(words)) == len(words) and all(w & 3 == 1 for w in words)
    assert [short_bytes(w) for w in words] == texts
    assert sorted(texts) == [short_bytes(w) for w in sorted(words)]


@pytest.mark.parametrize("data", TEXTS)
def test_type_deref_and_truth_of_either_form(h, data):
    for w in _forms(h, data):
        for reg, name in ((W0, "w0_type"), (W1, "w1_type"), (RV, "rv_type")):
            h.write_word(reg, w)
            h.call(name)
            assert h.mpu.a == TYPE_STR
        for src, dst, name in ((W0, W2, "deref_W0_to_W2"), (W1, W3, "deref_W1_to_W3")):
            h.write_word(src, w)
            h.call(name)
            if w & 1:
                assert h.read_bytes(h.read_word(dst), len(data)) == list(data)
        h.write_word(W0, w)
        h.call("val_truthy")
        assert bool(h.mpu.a) == bool(data)


def test_the_ring_holds_eight_results(h):
    got = []
    for i in range(8):
        h.write_word(W0, short(bytes([0x41 + i, 0x51 + i])))
        h.call("deref_W0_to_W2")
        got.append(h.read_word(W2))
    assert len(set(got)) == 8
    for i, p in enumerate(got):
        assert h.read_bytes(p, 2) == [0x41 + i, 0x51 + i]
    assert min(got) >= 0x02E0 and max(got) + 2 <= 0x300


# --- order ------------------------------------------------------------------------

def test_cmp_and_eq_on_every_pair_of_forms(h):
    for a in TEXTS:
        for b in TEXTS:
            for wa in _forms(h, a, 0):
                for wb in _forms(h, b, 6):
                    assert run_cmp(h, wa, wb) == (a > b) - (a < b), (a, b)
                    assert run_val_eq(h, wa, wb) == (a == b), (a, b)


def test_a_short_string_is_no_number(h):
    for s in (b"", b"A", b"AB"):
        for n in (small(0), small(1), small(-1), h.make_int(70000)):
            assert run_cmp(h, n, short(s)) == -1 and run_cmp(h, short(s), n) == 1
            assert run_val_eq(h, n, short(s)) == 0
    assert out(h, 'PRINT 0=="",""==FALSE,"1"==1,5<"",[""]==[0]\n') == ["FALSE FALSE FALSE TRUE FALSE"]


def _search(h, d, key):
    h.write_word(W0, d); h.write_word(W1, key)
    h.call("dict_search", max_steps=400_000)
    return h.mpu.a


def test_dict_keys_of_either_form_against_a_model(h):
    """Keys stored and searched as words and as handles are one order."""
    rnd = random.Random(5)
    texts = [t for t in TEXTS if len(t) < 100]
    for _ in range(12):
        h.mpu.memory[GC_COUNTER] = 0xFF
        d = h.alloc_dict()
        h.rs_push(d)
        model = {}
        for i in range(14):
            t = rnd.choice(texts)
            model[t] = i
            h.rs_push(d); h.rs_push(rnd.choice(_forms(h, t, i))); h.rs_push(small(i))
            h.call("dict_set", max_steps=400_000)
        obj = h.read_word(d)
        n = h.read_word(obj)
        words = [h.read_word(obj + 2 + 2 * i) for i in range(n)]
        assert [bytes(read_str(h, w)) for w in words[::2]] == sorted(model)
        assert [h.int_of(w) for w in words[1::2]] == [model[t] for t in sorted(model)]
        for t in texts:
            for w in _forms(h, t, 30):
                assert _search(h, d, w) == (t in model), t
        h.rs_pop()


# --- everything that makes a string gives the normal form ----------------------------

@pytest.mark.parametrize("expr, want", [
    ('"AB"', "AB"), ('""', ""), ('"A"+"B"', "AB"), ('""+""', ""), ('"A"+""', "A"),
    ('"ABC"[0]', "A"), ('"ABC"[1:]', "BC"), ('"ABC"[1:1]', ""), ('"AB"[-1]', "B"), ('"AB"[:]', "AB"),
    ('"A"*2', "AA"), ('"A"*0', ""), ('"ABC"*0', ""), ("CHR(65)", "A"), ("STR(7)", "7"),
    ("STR(42)", "42"), ("STR(-1)", "-1"), ('STR("AB")', "AB"), ("REPR(5)", "5"), ('REPR("")', "''"),
    ('"AB".UPPER().LOWER()', "AB"), ('"ABAB".REPLACE("AB","")', ""), ('"AXB".REPLACE("X","")', "AB"),
    ('"".JOIN(["A","B"])', "AB"), ('"".JOIN([])', ""), ('"A,BC".SPLIT(",")[0]', "A"),
    ('"A,BC".SPLIT(",")[1]', "BC"), ('"A BC".SPLIT()[1]', "BC"), ('",".SPLIT(",")[0]', ""),
    ('["AB":1].KEYS()[0]', "AB"), ('"A"+STR(1)', "A1"), ('"A"+1', "A1"), ('1+"A"', "1A"),
])
def test_every_producer_normalises(h, expr, want):
    assert out(h, 'X=%s\nPRINT X IS "%s", X=="%s", LEN(X), "<"+X+">"\n' % (expr, want, want)) == [
        "TRUE TRUE %d <%s>" % (len(want), want)]


@pytest.mark.parametrize("src, want", [
    ('S="AB"\nPRINT S,S[0],S[1],S[-2],S[0:1],S*3,S+S,S+S[0]\n', ["AB A B A A ABABAB ABAB ABA"]),
    ('PRINT "A" IN "AB","AB" IN "AB","" IN "","ABC" IN "AB","B" IN "ABC","" IN "A"\n',
     ["TRUE TRUE TRUE FALSE TRUE TRUE"]),
    ('PRINT "AB".FIND("B"),"AB".FIND("C"),"HELLO".FIND("LL"),"AB".FIND("ABC")\n', ["1 -1 2 -1"]),
    ('PRINT "AB".STARTSWITH("A"),"AB".ENDSWITH("B"),"AB".ENDSWITH("AB"),"A".STARTSWITH("AB")\n',
     ["TRUE TRUE TRUE FALSE"]),
    ('N=""\nFOR C IN "AB": N=C+N\nPRINT N\nFOR C IN "": PRINT "X"\nFOR C IN "HEY": N+=C\nPRINT N\n',
     ["BA", "BAHEY"]),
    ('PRINT ORD("A"),INT("42"),INT("7")+1,LEN(""),LEN("A"),BOOL(""),BOOL("0"),NOT ""\n',
     ["65 42 8 0 1 FALSE TRUE TRUE"]),
    ('PRINT ["","A","AB","ABC"],("A",),["A":"B"]\nPRINT REPR("A"),STR("A")\n',
     ["['','A','AB','ABC'] ('A',) ['A':'B']", "'A' A"]),
    ('PRINT "A"<"AB","AB"<"B",""<"A","AB"<"ABC","B">"ABC","AB"<="AB",CMP("A","B")\n',
     ["TRUE TRUE TRUE TRUE TRUE TRUE -1"]),
    ('PRINT "A-B-C-D-E-F-G-H-I-J-K-L".REPLACE("-","")\nPRINT "ABABABABABABABABABAB".REPLACE("B","XY")\n',
     ["ABCDEFGHIJKL", "AXYAXYAXYAXYAXYAXYAXYAXYAXYAXY"]),
    ('PRINT "-".JOIN(["A","B","C","D","E","F","G","H","I","J","K"]),"AB".JOIN(["X","Y"])\n',
     ["A-B-C-D-E-F-G-H-I-J-K XABY"]),
    ('O=[:]\nO.A=1\nO.AB=2\nO.ABC=3\nPRINT O.A,O["AB"],O["ABC"],"A" IN O,"B" IN O,O\nDEL O.AB\nPRINT O.KEYS()\n',
     ["1 2 3 TRUE FALSE ['A':1,'AB':2,'ABC':3]", "['A','ABC']"]),
    ('PRINT TYPE("A")==TYPE("ABC"),"A" IS "A","ABC"[0:2] IS "AB","A" IS NOT "B",ID("")\n',
     ["TRUE TRUE TRUE TRUE 1"]),
    ('P=["N":1]\nQ=P.CREATE()\nPRINT Q.N,Q["^"] IS P\nF="ME.V=X"\nQ.F=F\nQ.F(X=5)\nPRINT Q.V\n',
     ["1 TRUE", "5"]),
])
def test_short_strings_as_values(h, src, want):
    assert out(h, src, max_steps=20_000_000) == want


@pytest.mark.parametrize("src, want", [
    ('X=5\nPRINT EXEC("X"),EXEC("7"),EXEC("42"),EXEC("")\n', ["5 7 42 NONE"]),
    ('F="7"\nG="X"\nE=""\nPRINT F(),G(X=3),E()\nPRINT F()+F()\n', ["7 3 NONE", "14"]),
    ('F="G()"\nGLOBALS()["G"]="9"\nPRINT F()\n', ["9"]),
])
def test_a_source_of_two_characters(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("stmt", [
    "X.A=1\n", "PRINT X.A\n", "X[0]=1\n", "DEL X[0]\n", "PRINT X-1\n", "PRINT -X\n", "PRINT 1<<X\n",
    "PRINT X*X\n", "A,B=X\n", "FOR I=X TO 3: PASS\n", "PRINT [1,2][X]\n", "PRINT ABS(X)\n",
    "PRINT CHR(X)\n", "SLEEP(X)\n", "PRINT PEEK(X)\n", "PRINT X.KEYS()\n", "X.APPEND(1)\n",
])
def test_a_short_string_where_something_else_is_needed(hfp, stmt):
    for text in ("A", "ABC"):                           # the word fails as the handle does
        assert err(hfp, 'X="%s"\n%s' % (text, stmt)) == ERR_TYPE


def test_an_index_past_a_short_string(h):
    assert err(h, 'PRINT "A"[1]\n') == ERR_INDEX
    assert err(h, 'PRINT ""[0]\n') == ERR_INDEX


# --- no allocation, the collector ------------------------------------------------------

def test_a_list_of_short_strings_is_its_slots(h):
    before = h.read_word(NEXT_HANDLE_ZP)
    assert out(h, 'L=[0]*300\nFOR I=0 TO 299: L[I]=CHR(65+I%26)+CHR(48+I%10)\nPRINT L[0],L[299]\n',
               max_steps=60_000_000) == ["A0 N9"]
    assert (before - h.read_word(NEXT_HANDLE_ZP)) // 8 < 40


def test_short_results_allocate_nothing(built):
    base = 'S="HELLO"\nX=""\nD=["A":1]\n'
    more = 'X=S[1]\nX=X+"B"\nX=S[1:3]\nX=CHR(65)\nX="AB"\nX=D["A"]\nD["A"]=X\nX="A"==S[0]\n'
    labels = ["_handle_take", "alloc"]
    assert _count(_fresh(built), base + more, labels) == _count(_fresh(built), base + more * 2, labels) \
        == _count(_fresh(built), base, labels)


@pytest.mark.parametrize("src, want", [
    ('G="Z"*300\nL=["A","AB","ABC",""]\nD=["K":"V","KEY":"W","":"E"]\nG=0\nL.APPEND(L[0]+L[1])\n'
     'L.APPEND(L[2][1:])\nPRINT L,D\nPRINT "-".JOIN(L)\nPRINT "ABC"+"D","X"*9,"Y"*9,"Z"*9\n',
     ["['A','AB','ABC','','AAB','BC'] ['':'E','", "K':'V','KEY':'W']", "A-AB-ABC--AAB-BC", "ABCD XXXXXXXXX YYYYYYYYY ZZZZZZZZZ"]),
    ('G="Z"*300\nF="AB=X+Y\\NRETURN AB+Q"\nQ="!"\nG=0\nPRINT F(X="A",Y="B"),F(X="",Y="CDE")\n'
     'PRINT EXEC("Q")\nPRINT "A,B,CDE".SPLIT(","),"AXBXC".REPLACE("X","YYY")\n',
     ["AB! CDE!", "!", "['A','B','CDE'] AYYYBYYYC"]),
])
def test_under_a_collection_at_every_allocation(h, src, want):
    assert _out_collecting(h, src) == want


# --- SAVE / LOAD --------------------------------------------------------------------------

@pytest.mark.parametrize("value", [
    '"A"', '""', '"AB"', '"ABC"', '["","A","AB","ABC","A","ABC"]', '["A":"B","KEY":["C":1]]',
    '("A",0,NONE,"",TRUE)', 'CHR(0)', 'CHR(200)+"A"',
])
def test_save_load_round_trip(hd, value):
    assert out(hd, 'L=%s\nSAVE("T",L)\nM=LOAD("T")\nPRINT M==L,REPR(M)==REPR(L),TYPE(M)==TYPE(L)\n' % value,
               max_steps=20_000_000) == ["TRUE TRUE TRUE"]


def test_a_record_with_a_short_text_is_still_read(hd):
    """The packers and older disks write every string as a record."""
    hd.kernal_mock.files[b"T"] = bytes([0, 0, 1, 2, 0]) + b"AB\x00"
    hd.kernal_mock.files[b"U"] = bytes([0, 0, 1, 1, 0]) + b"7\x00"
    rec = _saved(hd, 'SAVE("FILE", "ABC")')
    assert rec[:3] == bytes([0, 0, rec[2]])
    for f in (b"T", b"U"):
        d = bytearray(hd.kernal_mock.files[f]); d[2] = rec[2]; hd.kernal_mock.files[f] = bytes(d)
    assert out(hd, 'CLS\nM=LOAD("T")\nD=[M:1]\nPRINT M=="AB",D["AB"],M+"C",M[1],LEN(M),"AB" IN D\n'
                   'F=LOAD("U")\nPRINT F()\n') == ["TRUE 1 ABC B 2 TRUE", "7"]
