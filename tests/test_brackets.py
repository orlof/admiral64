"""The bracket round (2026-12): one pair of brackets for lists and dicts.

  - a dict literal is `[k: v, ...]`, the empty one `[:]`; the `:` after the
    first item is what makes a `[` a dict. `<k: v>` is gone.
  - `<` `>` `<<` `>>` are operators wherever they stand — inside a dict
    literal too
  - a dict is rendered `['A':1]`, an empty one `[:]`
  - either end of a slice may be left out: `L[2:]`, `L[:2]`, `L[:]`
  - a block that is skipped is skipped by its logical lines: brackets are
    followed across line ends, as they are when the block runs
  - an expression that is skipped (`0 AND ...`, a later arm's condition) goes
    by the lexer's own bracket count

Each test runs a short Admiral program through parser_eval and reads what it
printed or the error it raised.
"""

import pytest

from conftest import run_src
from test_names import _count, _fresh
from test_regressions import err, out

ERR_LEX, ERR_TYPE, ERR_NAME, ERR_SYNTAX = 0x04, 0x05, 0x0B, 0x0D


# --- dict literals --------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("PRINT [:], [], [ : ], [ ]\n", ["[:] [] [:] []"]),
    ("PRINT [1:2], [1:2,], [1 : 2 , ], [1], [1,]\n", ["[1:2] [1:2] [1:2] [1] [1]"]),
    ('PRINT ["A":1,"B":[2,3],"C":["X":[:]]]\n', ["['A':1,'B':[2,3],'C':['X':[:]]]"]),
    ("PRINT [3:1,1:1,2:1], [1:2,1:3], LEN([1:2,1:3])\n", ["[1:1,2:1,3:1] [1:3] 1"]),
    ("PRINT [1:2][1], [1,2][1], [[1:2]][0][1], [1:[2]][1][0]\n", ["2 2 2 2"]),
    ("PRINT [(1,2):3][(1,2)], [[1,2]:3], [[1:2]:3]\n", ["3 [[1,2]:3] [[1:2]:3]"]),
    ('K="A"\nV=[1]\nD=[K: V, K+"B": V+V, LEN(K): [K: V]]\nPRINT D\n', ["[1:['A':[1]],'A':[1],'AB':[1,1]]"]),
    ('PRINT ["A":1].A, ["F":"RETURN 7"].F(), LEN([1:[2:[3:[:]]]])\n', ["1 7 1"]),
    ("PRINT [1:2,3:4,5:6,7:8,9:10].KEYS()\n", ["[1,3,5,7,9]"]),        # past DICT_CAP0
    ("D=[1:2]\nPRINT D[1],LEN(D),TYPE(D)==TYPE([:]),TYPE(D)==TYPE([])\n", ["2 1 TRUE FALSE"]),
    ("PRINT 1 IN [1:2], [1:2]==[1:2], [1:2]==[1:3], [:]==[], LEN([:]), BOOL([:])\n",
     ["TRUE TRUE FALSE FALSE 0 FALSE"]),
    ("FOR K,V IN [1:2,3:4]: PRINT K,V\n", ["1 2", "3 4"]),
    ('F="RETURN [A: [A, A]]"\nPRINT F(A=3)\n', ["[3:[3,3]]"]),
    ("D=[\n 1: 2,\n 3: [4,\n5],\n]\nE=[\n:\n]\nL=[\n]\nPRINT D,E,L\n", ["[1:2,3:[4,5]] [:] []"]),
])
def test_dict_literal(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, want", [
    ("PRINT [1<2: 3>2, 4>>1: 1<<3]\n", ["[TRUE:TRUE,2:8]"]),
    ("PRINT [1: 2>1, 2: 1>=2, 3: 5>>1>1, 4: 1<2 AND 2<3]\n", ["[1:TRUE,2:FALSE,3:TRUE,4:TRUE]"]),
    ("A=5\nPRINT [A>3: A<3], [A: A]>[A: 4], [1:2] < [1:3]\n", ["[TRUE:FALSE] TRUE TRUE"]),
    ("PRINT 1 << 2, 8 >> 1, 1 < 2, 2 > 1\n", ["4 4 TRUE TRUE"]),
])
def test_angle_brackets_are_operators_inside_a_dict_literal(h, src, want):
    """They used to end the literal (`<k: v>`), so a comparison or a shift in
    a key or value needed brackets of its own."""
    assert out(h, src) == want


@pytest.mark.parametrize("src", [
    "PRINT [1:2, 3]\n", "PRINT [1, 2:3]\n", "PRINT [1,2,3:4]\n",       # a list or a dict, not both
    "PRINT [1:]\n", "PRINT [:1]\n", "PRINT [1:2:3]\n", "PRINT [1:2,3:]\n",
    "PRINT [:,]\n", "PRINT [,]\n", "PRINT [,1:2]\n", "PRINT [1:2,,]\n",
    "PRINT [1:2 3:4]\n", "PRINT [1 2]\n", "PRINT [1:2;3:4]\n", "PRINT [1=2]\n",
    "PRINT [1:2\n", "PRINT [:\n", "PRINT [1:2)\n", "PRINT (1:2)\n",
])
def test_dict_literal_syntax_errors(h, src):
    assert err(h, src) == ERR_SYNTAX


@pytest.mark.parametrize("src", ['D=<"A": 1>\n', "D=<>\n", "PRINT <1:2>\n", "PRINT < 1\n", "X = <\n",
                                 "X=[<1:2>]\n", "X=1 OR <1:2>\n"])
def test_the_angle_bracket_literal_is_gone(h, src):
    """`<` has no meaning where a value starts."""
    assert err(h, src) == ERR_SYNTAX


def test_a_name_error_in_a_literal_is_a_name_error(h):
    assert err(h, 'X=["A": NOSUCH]\n') == ERR_NAME
    assert err(h, "X=[NOSUCH: 1]\n") == ERR_NAME
    assert err(h, "X=[A=1: 2]\n") == ERR_NAME          # no assignment in an item: A is read


def test_a_literal_allocates_its_container_once(built):
    """Nothing is allocated before the first item has shown which container
    it is: no list is thrown away for a dict."""
    def allocs(stmt):
        return _count(_fresh(built), "A=1\nB=2\n" + stmt + "\n", ["alloc"])["alloc"]
    base = allocs("X=A")
    assert allocs("X=[]") == base + 1
    assert allocs("X=[:]") == base + 1
    assert allocs("X=[A,B]") == base + 1             # the list
    assert allocs("X=[A:B]") == base + 1             # the dict: an entry is
                                                     # two of its slots
    assert allocs("X=[A:B,B:A]") == base + 1


# --- rendering ------------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("PRINT ([:],[],(),(1,))\n", ["([:],[],(),(1,))"]),
    ("PRINT STR([:]), REPR([\"A\":\"B\"]), STR([1:[:]]), LEN(STR([:]))\n", ["[:] ['A':'B'] [1:[:]] 3"]),
    ('D=["A":1]\nD["D"]=D\nPRINT D\n', ["['A':1,'D':[...]]"]),           # a cycle
    ("D=[1:2]\nDEL D[1]\nPRINT D, [D], [D:D]\n", ["[:] [[:]] [[:]:[:]]"]),
    ("D=[:]\nD[1]=2\nPRINT D\n", ["[1:2]"]),
])
def test_dict_rendering(h, src, want):
    assert out(h, src) == want


def test_the_empty_mark_goes_by_the_whole_count(h):
    """256 entries: the low byte of the count is 0, the dict is not empty.
    257 items: the low byte is 1, the tuple is no `(x,)`."""
    assert out(h, "D=[:]\nFOR I=0 TO 255: D[I]=I\nS=STR(D)\nPRINT LEN(D),S[-9:],S[:5]\n",
               max_steps=60_000_000) == ["256 ,255:255] [0:0,"]
    assert out(h, "T=(1,)*257\nS=STR(T)\nPRINT LEN(T),S[-4:]\n")[-1] == "257 1,1)"


# --- open slices ----------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("L=[1,2,3,4,5]\nPRINT L[:2],L[2:],L[:],L[-2:],L[:-2]\n", ["[1,2] [3,4,5] [1,2,3,4,5] [4,5] [1,2,3]"]),
    ('S="HELLO"\nPRINT S[:2],S[2:],S[:],S[-2:],S[:-2]\n', ["HE LLO HELLO LO HEL"]),
    ("T=(1,2,3)\nPRINT T[1:],T[:1],T[:]\n", ["(2,3) (1,) (1,2,3)"]),
    ("L=[1,2,3]\nPRINT L[5:], L[:5], L[-5:], L[:-5], L[3:], L[:0]\n", ["[] [1,2,3] [1,2,3] [] [] []"]),
    ("L=[1,2,3]\nI=1\nPRINT L[I:], L[:I], L[I-1:], L[:I+1], L[-I:], L[:-I]\n", ["[2,3] [1] [1,2,3] [1,2] [3] [1,2]"]),
    ('PRINT "ABC"[1:], "ABC"[:1], LEN(""[:]), (1,2,3)[1:], [1,2,3][:2]\n', ["BC A 0 (2,3) [1,2]"]),
    ("L=[1,2,3]\nPRINT L[1:][0], L[:2][1], L[:][2], L[:][1:][0]\n", ["2 2 3 2"]),
    ('F="RETURN A[1:]"\nPRINT F(A="XYZ"), F(A=[1,2])\n', ["YZ [2]"]),
    ("L=[1,2,3]\nPRINT L[\n:\n], L[1\n:\n]\n", ["[1,2,3] [2,3]"]),
    ("L=[[1,2],[3,4]]\nPRINT L[1][:1], [1,2,3][1:], [5:6][5]\n", ["[3] [2,3] 6"]),
    ("L=[1,2,3]\nM=L[:]\nM[0]=9\nPRINT M==L, M IS L, L, M\n", ["FALSE FALSE [1,2,3] [9,2,3]"]),   # a copy
])
def test_open_slices(h, src, want):
    assert out(h, src) == want


def test_open_slices_past_a_page(h):
    assert out(h, 'S="A"*300\nPRINT LEN(S[:]),LEN(S[10:]),LEN(S[:-10]),LEN(S[290:]),LEN(S[:290]),'
                  'LEN(S[300:]),LEN(S[999:])\n') == ["300 290 290 10 290 0 0"]
    assert out(h, "L=[7]*300\nPRINT LEN(L[:]),LEN(L[256:]),LEN(L[:256]),L[299:]\n")[-1] == "300 44 256 [7]"


@pytest.mark.parametrize("src, code", [
    ("L=[1,2,3]\nPRINT L[]\n", ERR_SYNTAX),
    ("L=[1,2,3]\nPRINT L[::2]\n", ERR_SYNTAX),          # no step
    ("L=[1,2,3]\nPRINT L[1:2:]\n", ERR_SYNTAX),
    ("L=[1,2,3]\nPRINT L[:,]\n", ERR_SYNTAX),
    ("L=[1,2,3]\nPRINT L[:\n", ERR_SYNTAX),
    ("L=[1,2,3]\nPRINT L[:NONE]\n", ERR_TYPE),          # an end is left out, not NONE
    ("L=[1,2,3]\nPRINT L[NONE:]\n", ERR_TYPE),
    ("L=[1,2,3]\nPRINT L[1:NONE]\n", ERR_TYPE),
    ('L=[1,2,3]\nPRINT L["A":]\n', ERR_TYPE),
    ("D=[1:2]\nPRINT D[:]\n", ERR_TYPE),                # a dict has no order to cut
    ("D=[1:2]\nPRINT D[1:]\n", ERR_TYPE),
    ("PRINT 5[:]\n", ERR_TYPE),
    ("L=[1,2,3]\nL[1:]=5\n", ERR_TYPE),                 # a slice is no target
    ("L=[1,2,3]\nDEL L[:1]\n", ERR_TYPE),
])
def test_open_slice_errors(h, src, code):
    assert err(h, src) == code


def test_an_open_end_allocates_no_bound(h, built):
    """The missing end is a static INT: `L[1:]` makes the slice and nothing
    else, where `L[1:3]` also makes its `3`."""
    setup = "L=[1,2,3]\nI=1\n"
    base = _count(_fresh(built), setup + "X=I\n", ["alloc"])["alloc"]
    assert _count(_fresh(built), setup + "X=L[I:]\n", ["alloc"])["alloc"] == base + 1
    assert _count(_fresh(built), setup + "X=L[:I]\n", ["alloc"])["alloc"] == base + 1
    assert _count(_fresh(built), setup + "X=L[:]\n", ["alloc"])["alloc"] == base + 1


# --- a block that is skipped ----------------------------------------------------

@pytest.mark.parametrize("src, want", [
    # Continuation lines shallower than the block: they belong to the
    # statement, as they do when the block runs.
    ("IF 0:\n X = [1,\n2]\n Y = (3,\n4)\nPRINT 7\n", ["7"]),
    ("IF 0:\n D = [1:\n 2]\nPRINT 7\n", ["7"]),
    ("IF 0:\n F(1,\n2)[\n3]\n PRINT 6\nPRINT 7\n", ["7"]),
    ("IF 0:\n X=(1,\n\n\n2)\n Y=1\nPRINT 7\n", ["7"]),                  # empty lines inside
    ("IF 0:\n X=[[1,\n(2,\n3)],\n4]\n PRINT 6\nPRINT 7\n", ["7"]),      # nested
    ("IF 0: X=[1,\n2]; PRINT 5\nPRINT 7\n", ["7"]),                    # an inline body
    ("IF 0: X=[1,\n2]\nELSE: PRINT 5\nPRINT 7\n", ["5", "7"]),
    ("IF 0:\n PRINT 1\nELIF 0:\n X=[1,\n2,\n3]\n PRINT 2\nELSE:\n PRINT 3\nPRINT 7\n", ["3", "7"]),
    ("IF 0:\n IF 1:\n  X=(1,\n2)\n ELSE:\n  Y=[\n1]\n PRINT 2\nPRINT 7\n", ["7"]),
    ("WHILE 0:\n X=[1,\n2]\nPRINT 7\n", ["7"]),
    ("FOR I IN []:\n X=[1,\n2]\nPRINT 7\n", ["7"]),
    ("FOR I=1 TO 0:\n X=[1,\n2]\nPRINT 7\n", ["7"]),
    ("I=0\nWHILE 1:\n I+=1\n IF I>2: BREAK\n X=[I,\nI]\nPRINT I,X\n", ["3 [2,2]"]),   # skipped after BREAK
    ("IF 0:\n X=[1,\r2]\r Y=1\rPRINT 7\r", ["7"]),                     # CR line ends
    ("IF 0:\n X=[1,\n2]", []),                                         # the source ends in the block
    ('F="IF A:\\N RETURN [1,\\N2]\\NRETURN (3,\\N4)"\nPRINT F(A=1),F(A=0)\n', ["[1,2] (3,4)"]),
    # What looks like a bracket but is not one.
    ('IF 0:\n S="(["\n T=\'[\' # ([\n U="\\"("\nPRINT 7\n', ["7"]),
    ('IF 0:\n S="\\\\"\n T="]"\nPRINT 7\n', ["7"]),                     # "\\" ends at its quote
    ('IF 0:\n S="A\\"]B"; T=\'\\\'(\'\nPRINT 7\n', ["7"]),
    ("IF 0:\n X=1 # [\n Y=2 # (\nPRINT 7\n", ["7"]),
    ("IF 0:\n X=[1, # one (\n 2] # two\n Y=1\nPRINT 7\n", ["7"]),       # a comment inside brackets
    ('IF 0:\n X=["]", \'[\',\n "(" ]\n Y=1\nPRINT 7\n', ["7"]),
    ('IF 0:\n X="IT\'S ("\n Y=\'SAY "[\'\nPRINT 7\n', ["7"]),            # the other quote inside
    ('IF 0:\n X="ABC\nPRINT 7\n', ["7"]),                               # not closed: ends with its line
    # Only LF and CR end a line: a control char in a string (a colour, RVS ON)
    # is a char — and so is one outside, which only running the block reports.
    ('IF 0:\n S="A\x12B"; PRINT 5\n PRINT 6\nPRINT 7\n', ["7"]),
    ('IF 0:\n S="\x05[\x1c"\n T=1\nPRINT 7\n', ["7"]),
    ("IF 0:\n X=1 \x01PRINT 5\n Y=(\x09)\nPRINT 7\n", ["7"]),
])
def test_a_skipped_block_follows_brackets(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", [
    "IF 0:\n X=[1,\n2\nPRINT 7\n",            # never closed: it would swallow the rest
    "IF 0:\n X=(1,\n",
    "IF 0:\n X=1)\nPRINT 7\n",                # a closer that opens nothing
    "WHILE 0:\n X=1]\n",
])
def test_a_skipped_block_with_unbalanced_brackets_is_an_error(h, src):
    assert err(h, src) == ERR_LEX


def test_a_block_runs_and_skips_to_the_same_place(built):
    """The same text taken and not taken: the statement after it is found
    either way, whatever the continuation lines' indentation."""
    body = " X = [1,\n2,\n         3]\n Y = LEN((4,\n5,\n  6))\n PRINT X, Y\n"
    assert out(_fresh(built), "IF 1:\n" + body + "PRINT 9\n") == ["[1,2,3] 3", "9"]
    assert out(_fresh(built), "IF 0:\n" + body + "PRINT 9\n") == ["9"]


def test_skipping_a_block_costs_about_a_char_loop(h, built):
    """The skip is still text, not tokens: its cost per char is bounded."""
    def cycles(lines):
        hh = _fresh(built)
        src = "IF 0:\n" + "  X = [A, B] + C(1, 2)\n" * lines + "PRINT 1\n"
        c0 = hh.mpu.processorCycles
        run_src(hh, src, max_steps=4_000_000)
        return hh.mpu.processorCycles - c0
    per_char = (cycles(40) - cycles(20)) / (20 * len("  X = [A, B] + C(1, 2)\n"))
    assert per_char < 80


# --- an expression that is skipped ----------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("X=0 AND F([1,2],(3,[4:5]))[0]\nPRINT X\n", ["0"]),
    ("X=1 OR G(1\n,2)[\n3]\nPRINT X\n", ["1"]),
    ("X=0 AND L[1:][:2]\nPRINT X\n", ["0"]),
    ("X=1 OR [:]\nY=1 OR []\nZ=0 AND [1:[2:(3,)]]\nPRINT X,Y,Z\n", ["1 1 0"]),
    ("X=1 OR ((((1))))+[[[2]]][0]\nPRINT X\n", ["1"]),
    ("L=[0 AND (1,2), 1 OR [3], 0 AND [4:5]]\nPRINT L\n", ["[0,1,0]"]),      # inside a bracket
    ("PRINT (0 AND F(1)[2]) OR 5, [1 OR Q[(1)]:2]\n", ["5 [1:2]"]),
    ("A=1\nIF A: PRINT 1\nELIF [1:2][Q(3,[4])]: PRINT 2\nELIF (X,Y)[0]: PRINT 3\nELSE: PRINT 4\nPRINT 5\n",
     ["1", "5"]),
    ("I=0\nWHILE [1:2][1] < (3) AND I<[5][0]:\n I+=1\n IF I==2: BREAK\nPRINT I\n", ["2"]),
])
def test_a_skipped_expression_follows_brackets(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", ["X=1 OR (\nPRINT X\n", "X=0 AND F(1,[2\n", "IF 1: PASS\nELIF L[1:\nPRINT 1\n"])
def test_a_skipped_expression_that_never_closes_is_an_error(h, src):
    """It used to end the skip at the end of the source without a word: the
    rest of the program had been taken for the inside of the bracket."""
    assert err(h, src) == ERR_SYNTAX
