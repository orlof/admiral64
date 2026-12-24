"""The builtins round (2026-12): the counting loop `FOR T = A TO B STEP S`
(which replaced RANGE), the FOR target's frameless binding, val_eq's frameless front, the shared helpers of
builtins.asm, the one renderer behind STR / REPR / PRINT, the string methods
on one substring search, and the frameless small builtins.

Each test runs a short Admiral program through parser_eval and reads what it
printed, or the error it raised; a few count frames (entries of `preamble`).
"""

import pytest

from test_names import _count, _fresh
from test_regressions import err, out

ERR_OOM, ERR_TYPE, ERR_ARITY, ERR_NAME, ERR_INDEX, ERR_SYNTAX = 0x01, 0x05, 0x06, 0x0B, 0x0C, 0x0D


# --- FOR T = A TO B [STEP S] ----------------------------------------------------

def nums(n, name="L"):
    """Admiral source that builds the list 0 .. n-1 (what RANGE(n) was)."""
    return "%s=[]\nFOR Q=0 TO %d: %s.APPEND(Q)\n" % (name, n - 1, name)


@pytest.mark.parametrize("src, want", [
    # The end is in; a start past it runs nothing; the default step is 1.
    ("FOR T=1 TO 10: PRINT T,\n", ["12345678910"]),
    ("FOR T=0 TO 0: PRINT T,\n", ["0"]),
    ("FOR T=5 TO 4: PRINT T,\nPRINT \"-\"\n", ["-"]),
    ("FOR T=-2 TO 2: PRINT T,\n", ["-2-1012"]),
    ("FOR T=0 TO 9 STEP 3: PRINT T,\n", ["0369"]),
    ("FOR T=0 TO 8 STEP 3: PRINT T,\n", ["036"]),              # the end is not hit
    ("FOR T=10 TO 1 STEP -3: PRINT T,\n", ["10741"]),
    ("FOR T=5 TO 1 STEP -1: PRINT T,\n", ["54321"]),
    ("FOR T=0 TO 5 STEP -1: PRINT T,\nPRINT \"-\"\n", ["-"]),    # the wrong way: nothing
    ("FOR T=5 TO 0 STEP 1: PRINT T,\nPRINT \"-\"\n", ["-"]),
    ("FOR T=3 TO -3 STEP -2: PRINT T,\n", ["31-1-3"]),
    ("FOR T=70000 TO 70002: PRINT T\n", ["70000", "70001", "70002"]),
    ("FOR T=-70000 TO -70002 STEP -1: PRINT T\n", ["-70000", "-70001", "-70002"]),
    ("FOR T=0 TO 99999 STEP 40000: PRINT T\n", ["0", "40000", "80000"]),
    ("FOR T=2147480000 TO 2147480999 STEP 500: PRINT T\n", ["2147480000", "2147480500"]),
    ("FOR T=-2147480000 TO -2147480999 STEP -500: PRINT T\n", ["-2147480000", "-2147480500"]),
    ("S=0\nFOR I=1 TO 100:\n S+=I\nPRINT S\n", ["5050"]),
    # After the loop the target is the first value past the end; a loop that
    # never ran leaves the start in it.
    ("FOR T=1 TO 10 STEP 3: PASS\nPRINT T\n", ["13"]),
    ("FOR T=10 TO 1 STEP -4: PASS\nPRINT T\n", ["-2"]),
    ("FOR T=5 TO 4: PASS\nPRINT T\n", ["5"]),
    # START, END and STEP are expressions, evaluated once: the body changes
    # neither the end nor the step.
    ("N=3\nK=2\nFOR T=N-3 TO N*2 STEP K:\n N=0\n K=5\n PRINT T,\n", ["0246"]),
    ("A=[1,5]\nFOR T=A[0] TO LEN(\"ABCD\"): PRINT T,\n", ["1234"]),
    # START is assigned before END is parsed.
    ("T=9\nFOR T=1 TO T+2: PRINT T,\n", ["123"]),
    # The target is the counter: the body may move it.
    ("FOR T=1 TO 20:\n PRINT T,\n T+=4\n", ["161116"]),
    ("FOR T=1 TO 5:\n PRINT T,\n IF T==3: T=99\nPRINT\nPRINT T\n", ["123", "100"]),
    ("FOR T=0 TO 6 STEP 0:\n PRINT T,\n T+=2\n", ["0246"]),     # a step of 0 does not move
    ("N=0\nFOR T=1 TO 9:\n IF T==5: T=0; N+=1\n IF N==2: BREAK\nPRINT T,N\n", ["0 2"]),
    # Any single target; nested loops; a body on the header's line.
    ("O=[\"A\":0]\nFOR O.A=1 TO 3: PRINT O.A,\nPRINT\nPRINT O.A\n", ["123", "4"]),
    ("L=[0,0]\nFOR L[1]=7 TO 9: PASS\nPRINT L\n", ["[0,10]"]),
    ("L=[0,0]\nFOR L[-1]=1 TO 2: PRINT L,\n", ["[0,1][0,2]"]),
    ("FOR I=0 TO 2:\n FOR J=I TO 2: PRINT I*10+J,\n PRINT\n", ["012", "1112", "22"]),
    ("FOR I=1 TO 2: FOR J=1 TO 2: PRINT I,J\n", ["1 1", "1 2", "2 1", "2 2"]),
    ("FOR I=1 TO 3: X=I; PRINT X*2,\n", ["246"]),
    # BREAK, CONTINUE (the step still runs), RETURN.
    ("FOR T=1 TO 9:\n IF T==3: CONTINUE\n IF T==6: BREAK\n PRINT T,\nPRINT\nPRINT T\n", ["1245", "6"]),
    ('F="FOR I=1 TO 9:\\n IF I==N: RETURN I*2\\nRETURN -1"\nPRINT F(N=4),F(N=20)\n', ["8 -1"]),
    # In a function the counter is a local; a global of the same name is kept.
    ('I=77\nF="FOR I=1 TO 3: PASS\\nRETURN I"\nPRINT F(),I\n', ["4 77"]),
    # A BOOL counts as 1 / 0; TO and STEP are attribute names like any keyword.
    ("FOR T=0 TO TRUE: PRINT T,\n", ["01"]),
    ("O=[\"TO\":2,\"STEP\":5]\nFOR T=O.TO TO O.STEP STEP O.TO: PRINT T,\n", ["24"]),
    # The sum wraps at 32 bits, like every INT: past the top the counter is
    # below the end again. (The body leaves; nothing else would.)
    ("N=0\nFOR T=2147483646 TO 2147483647:\n N+=1\n IF N==4: BREAK\nPRINT N,T\n", ["4 -2147483647"]),
    # The other FOR is what it was.
    ("FOR I IN [1,2]: PRINT I,\nPRINT\nFOR K,V IN [1:2]: PRINT K,V\n", ["12", "1 2"]),
])
def test_for_to(h, src, want):
    assert out(h, src, max_steps=40_000_000) == want


@pytest.mark.parametrize("src, code", [
    ("FOR T=1.5 TO 3: PASS\n", ERR_TYPE),            # INTs only
    ("FOR T=1 TO 3.0: PASS\n", ERR_TYPE),
    ("FOR T=1 TO 3 STEP 0.5: PASS\n", ERR_TYPE),
    ('FOR T="A" TO 3: PASS\n', ERR_TYPE),
    ('FOR T=1 TO "A": PASS\n', ERR_TYPE),
    ("FOR T=1 TO 3 STEP NONE: PASS\n", ERR_TYPE),
    ("FOR T=1 TO [3]: PASS\n", ERR_TYPE),
    ('FOR T=1 TO 3:\n T="A"\n', ERR_TYPE),           # the step finds no number
    ("FOR A,B=1 TO 2: PASS\n", ERR_TYPE),            # one target
    ("FOR T=1 TO 3:\n DEL T\n", ERR_NAME),
    ("FOR T=1 TO X: PASS\n", ERR_NAME),
    ("FOR T=1: PASS\n", ERR_SYNTAX),                 # no TO
    ("FOR T=1 TO 3\n PASS\n", ERR_SYNTAX),           # no colon
    ("FOR T=1 TO 3 STEP: PASS\n", ERR_SYNTAX),
    ("FOR T=1 TO 3 STEP 1 STEP 1: PASS\n", ERR_SYNTAX),
    ("FOR T TO 3: PASS\n", ERR_SYNTAX),
    ("FOR 1=1 TO 3: PASS\n", ERR_TYPE),              # not a target
    ("TO=1\n", ERR_SYNTAX),                          # reserved words now
    ("X=STEP\n", ERR_SYNTAX),
    ("X=1 TO 2\n", ERR_SYNTAX),
    ("X=RANGE(3)\n", ERR_NAME),                      # gone: an unbound name
])
def test_for_to_errors(hfp, src, code):
    assert err(hfp, src) == code


def test_for_to_builds_no_frame_per_iteration(h, built):
    """A bound name as the counter: reading it, the sum, the store and the
    test are all frameless — 40 iterations build the frames of 4."""
    n4 = _count(_fresh(built), "X=0\nT=0\nFOR T=1 TO 4: X=T\n", ["preamble"])
    n40 = _count(_fresh(built), "X=0\nT=0\nFOR T=1 TO 40: X=T\n", ["preamble"])
    assert n40 == n4


def test_for_to_keeps_no_list(h, built):
    """Nothing but the counter's INT is allocated per iteration: no data
    block at all (an INT is a handle)."""
    n10 = _count(_fresh(built), "T=0\nFOR T=1 TO 10: PASS\n", ["alloc"])
    n500 = _count(_fresh(built), "T=0\nFOR T=1 TO 500: PASS\n", ["alloc"])
    assert n500 == n10


def test_for_to_leaves_the_stacks_as_it_found_them(h):
    from conftest import RSP_ZP
    before = h.read_word(RSP_ZP)
    out(h, "FOR I=1 TO 3:\n FOR J=3 TO 1 STEP -1:\n  IF J==2: CONTINUE\n  IF I==3: BREAK\nPRINT I,J\n")
    assert h.read_word(RSP_ZP) == before


def test_for_to_survives_collections(h):
    """Every iteration allocates an INT; the periodic mark + sweep (every
    256th allocation) runs several times, with target, end and step on RS."""
    assert out(h, nums(700) + "S=0\nFOR I IN L:\n S+=I\nPRINT S,LEN(L)\n"
                  "S=0\nFOR I=1 TO 2000: S+=I\nPRINT S,I\n",
               max_steps=90_000_000) == ["244650 700", "2001000 2001"]


# --- FOR: the target's binding --------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("S=0\nFOR I IN [1,2,3]:\n S+=I\nPRINT S,I\n", ["6 3"]),
    ("I=99\nFOR I IN [1,2]:\n PASS\nPRINT I\n", ["2"]),
    # A function's loop variable is its own: the root's name is not touched.
    ('I=99\nF="FOR I IN [1,2]:\\n PASS\\nRETURN I"\nPRINT F(),I\n', ["2 99"]),
    ("FOR A,B IN [(1,2),(3,4)]:\n PRINT A+B\n", ["3", "7"]),
    ('O=["A":0]\nFOR O.A IN [5,6]:\n PASS\nPRINT O.A\n', ["6"]),
    ("L=[0]\nFOR L[0] IN [5,6]:\n PASS\nPRINT L\n", ["[6]"]),
    ('S=""\nFOR C IN "ABC":\n S=C+S\nPRINT S\n', ["CBA"]),
    ("N=0\nFOR I IN [1,2,3]:\n DEL I\n N+=1\nPRINT N\n", ["3"]),   # unbound again each time
    ("FOR I IN [1,2,3]:\n I=I*10\nPRINT I\n", ["30"]),
    ("T=0\nFOR I IN [1,2]:\n FOR J IN [10,20]:\n  T+=I*J\nPRINT T,I,J\n", ["90 2 20"]),
])
def test_for_target(h, src, want):
    assert out(h, src) == want


def test_for_binds_a_bound_name_without_a_frame(h, built):
    """From the second iteration on the loop variable is bound: its value goes
    into the entry's pair (assign_x), with no dict_set and no frame."""
    src = 'N=0\nFOR C IN "%s":\n N+=1\n'
    short = _count(_fresh(built), src % "AB", ["dict_set", "preamble"])
    long = _count(_fresh(built), src % "ABCDEFGHIJKLMNOP", ["dict_set", "preamble"])
    assert long == short


# --- val_eq: the frameless front -------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("PRINT 3 IN [1,2,3],4 IN [1,2,3],0 IN []\n", ["TRUE FALSE FALSE"]),
    ("PRINT 70000 IN [70000],-1 IN [255],256 IN [0],65536 IN [0],-1 IN [-1]\n",
     ["TRUE FALSE FALSE FALSE TRUE"]),
    ("PRINT 16777216 IN [0],1 IN [16777217],-2147483647-1 IN [0]\n", ["FALSE FALSE FALSE"]),
    ("L=[1]\nPRINT L IN [L],[1] IN [[1]],[1]==[1],[1,2]==[1,3],(1,2)==(1,2)\n",
     ["TRUE TRUE TRUE FALSE TRUE"]),
    ('PRINT "B" IN ["A","B"],"C" IN ["A","B"],1 IN ["1"],"1" IN [1]\n', ["TRUE FALSE FALSE FALSE"]),
    ("PRINT NONE IN [0,NONE],NONE IN [0],TRUE IN [0,1],FALSE IN [1]\n", ["TRUE FALSE TRUE FALSE"]),
    ("PRINT 2 NOT IN [1,2],5 NOT IN [1,2]\n", ["FALSE TRUE"]),
])
def test_membership(h, src, want):
    assert out(h, src) == want


def test_membership_numbers_across_types(hfp):
    assert out(hfp, "PRINT 1.0 IN [1],1 IN [1.0],1.5 IN [1,2],2 IN [TRUE,2.0]\n") == ["TRUE TRUE FALSE TRUE"]


def test_membership_of_ints_builds_no_frame_per_element(h, built):
    short = _count(_fresh(built), "L=[5]*4\nX=9 IN L\n", ["preamble"])
    long = _count(_fresh(built), "L=[5]*60\nX=99 IN L\n", ["preamble"])
    assert long == short


# --- shared helpers of builtins.asm ----------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("PRINT HEX(255),HEX(TRUE),HEX(FALSE),HEX(-1),HEX(4096)\n", ["0XFF 0X01 0X00 -0X01 0X1000"]),
    ("PRINT INT(TRUE),INT(FALSE),INT(7),INT(\"-12\")\n", ["1 0 7 -12"]),
    ("CURSOR(100,100)\nC=CURSOR()\nCURSOR(0,0)\nPRINT C\n", ["(39,24)"]),
    ("CURSOR(7,0)\nC=CURSOR()\nCURSOR(0,0)\nPRINT C\n", ["(7,0)"]),
    ('D=["B":2,"A":1]\nPRINT D.KEYS(),D.VALUES()\n', ["['A','B'] [1,2]"]),
    ("D=[:]\nPRINT D.KEYS(),D.VALUES()\n", ["[] []"]),
    ('P=["X":1]\nO=P.CREATE()\nPRINT O.X,LEN(O),O["^"]==P\n', ["1 1 TRUE"]),
    ('C=CODE("ABC")\nPRINT LEN(C),TYPE(C)==TYPE(CODE(""))\n', ["6 TRUE"]),
    ('EXEC("Q=5")\nPRINT Q\n', ["5"]),
])
def test_builtins_after_the_cleanup(h, src, want):
    assert out(h, src) == want


def test_wset_wget(h):
    rows = out(h, 'WSET(3,2,"A")\nX=WGET(3,2)\nCURSOR(0,0)\n'
                  'PRINT X,WGET(40,0),WGET(0,25),WSET(40,0,"A"),WSET(0,25,"A"),WSET(0,0,"AB")\n')
    assert rows == ["A NONE NONE NONE NONE NONE", "   A"]


@pytest.mark.parametrize("src, code", [
    ('X=HEX("A")\n', ERR_TYPE),
    ("X=HEX([1])\n", ERR_TYPE),
    ("CURSOR(1)\n", ERR_ARITY),
    ('CURSOR("A",1)\n', ERR_TYPE),
    ('WSET("A",1,"B")\n', ERR_TYPE),
    ("X=WGET(1,NONE)\n", ERR_TYPE),
    ('X=LOAD("")\n', ERR_TYPE),
    ("X=LOAD(5)\n", ERR_TYPE),
    ('X=LOAD("ABCDEFGHIJKLMNOPQ")\n', ERR_TYPE),     # 17 characters
    ('X=LOAD("A"*257)\n', ERR_TYPE),                 # the length's high byte counts
    ('SAVE("",1)\n', ERR_TYPE),
    ("SAVE(1,1)\n", ERR_TYPE),
    ('RM("")\n', ERR_TYPE),
    ("RM([])\n", ERR_TYPE),
    ("X=CODE(5)\n", ERR_TYPE),
    ("EXEC(5)\n", ERR_TYPE),
    ("X=INPUT(5)\n", ERR_TYPE),
])
def test_builtin_argument_errors(h, src, code):
    assert err(h, src) == code


def test_rnd_int_stays_in_range(hfp):
    assert out(hfp, "OK=1\nFOR I=0 TO 59:\n R=RND(10)\n IF R<0 OR R>9:\n  OK=0\n"
                    " R=RND(-5,5)\n IF R<-5 OR R>4:\n  OK=0\nPRINT OK\n",
               max_steps=40_000_000) == ["1"]


# --- the renderer: STR / REPR / PRINT / HEX ---------------------------------------

@pytest.mark.parametrize("src, want", [
    ("PRINT [],(),[:]\n", ["[] () [:]"]),
    ("PRINT (1,),(1,2),[(1,)],((),)\n", ["(1,) (1,2) [(1,)] ((),)"]),
    ('PRINT [1,"A",[2,"B"],("C",),NONE,TRUE,FALSE]\n', ["[1,'A',[2,'B'],('C',),NONE,TRUE,FALSE]"]),
    ('D=["A":[1,(2,)],"B":[:],3:"X"]\nPRINT D\n', ["[3:'X','A':[1,(2,)],'B':[:]]"]),
    ('PRINT STR("AB"),REPR("AB"),STR(""),REPR("")\n', ["AB 'AB'  ''"]),
    ('S="AB"\nPRINT ID(STR(S))==ID(S),ID(REPR(S))==ID(S)\n', ["TRUE FALSE"]),
    ("PRINT STR(0),STR(-1),STR(7),STR(10),STR(255),STR(256),STR(65535),STR(65536)\n",
     ["0 -1 7 10 255 256 65535 65536"]),
    ("PRINT 1000000,16777215,16777216\nPRINT 2147483647,-2147483647-1\n",
     ["1000000 16777215 16777216", "2147483647 -2147483648"]),
    ("PRINT 100,1000,10000,100000,-100000,99999,4294967295\n",
     ["100 1000 10000 100000 -100000 99999 -1"]),
    ('PRINT "A"+1,1+"A","A"+[1,"B"],(1,2)+"A","A"+NONE,TRUE+"A"\n',
     ["A1 1A A[1,'B'] (1,2)A ANONE TRUEA"]),
    (nums(100) + "PRINT LEN(STR(L)),LEN(REPR(L))\n", ["291 291"]),
    ("PRINT HEX(0),HEX(15),HEX(16),HEX(65535)\nPRINT HEX(65536),HEX(16777216),HEX(-255),HEX(-256)\n",
     ["0X00 0X0F 0X10 0XFFFF", "0X010000 0X01000000 -0XFF -0X0100"]),
    ("PRINT HEX(2147483647),HEX(-2147483647-1),HEX(43981)\n",
     ["0X7FFFFFFF -0X80000000 0XABCD"]),
    ("PRINT TYPE(STR(1))==TYPE(\"\"),TYPE(HEX(1))==TYPE(\"\"),LEN(HEX(-2147483647))\n", ["TRUE TRUE 11"]),
])
def test_render(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, want", [
    ("PRINT [1.5,-2.25],(0.5,),[1.5:2.5],STR(1.5)+\"!\",REPR(-0.5)\n",
     ["[1.5,-2.25] (.5,) [1.5:2.5] 1.5! -.5"]),
    # A FLOAT in a text too long for one run is formatted twice: the same both times.
    ("L=[1.25]*12\nS=STR(L)\nPRINT LEN(S),S[0:11],S[-5:99]\n", ["61 [1.25,1.25, 1.25]"]),
    # A whole-number FLOAT shows its type: "3.0", never "3" (an exponent says it already).
    ("PRINT 3.0,-3.0,0.0,6/2.0,2.0*4,FLOAT(7)\nPRINT 1E10,-1E10,2.5E-5\n", ["3.0 -3.0 0.0 3.0 8.0 7.0", "1E+10 -1E+10 2.5E-05"]),
    ("PRINT STR(3.0),REPR(3.0),LEN(STR(3.0)),STR(3.0)==STR(3),[1,1.0],[2.0:3.0]\n", ["3.0 3.0 3 FALSE [1,1.0] [2.0:3.0]"]),
    ("PRINT 123456789.0,1234567890.0,100.0,\"X\"+STR(10.0)\n", ["123456789.0 1.23456789E+09 100.0 X10.0"]),
    # The text reads back as the same FLOAT, and INT() still drops the fraction.
    ("X=FLOAT(STR(3.0))\nPRINT X,TYPE(X)==TYPE(1.5),X==3,INT(3.0),INT(-3.0)\n", ["3.0 TRUE TRUE 3 -3"]),
    ("L=[2.0]*20\nS=STR(L)\nPRINT LEN(S),S[0:9],S[-5:99]\n", ["81 [2.0,2.0, ,2.0]"]),
])
def test_render_floats(hfp, src, want):
    assert out(hfp, src) == want


@pytest.mark.parametrize("n", [3, 29, 30, 31, 32, 33, 34, 63, 64, 65, 255, 256, 257, 700])
def test_str_at_every_length(h, n):
    """A text of up to 32 bytes is finished in one run (out of OUT_BUF), a
    longer one is written again into the string: the same result either way,
    at the boundary and across a page."""
    src = 'S=REPR("A"*%d)\nPRINT LEN(S),S[0],S[-1],S[1:-1]=="A"*%d,S[-2]\n' % (n - 2, n - 2)
    assert out(h, src) == ["%d ' ' TRUE A" % n]              # REPR adds the two quotes


def test_str_of_a_long_list_is_exact(h):
    want = "[" + ",".join(str(i) for i in range(0, 600, 7)) + "]"
    rows = out(h, "L=[]\nFOR Q=0 TO 599 STEP 7: L.APPEND(Q)\nS=STR(L)\nPRINT LEN(S)\nPRINT S[0:38]\nPRINT S[-38:999]\n")
    assert rows == [str(len(want)), want[:38], want[-38:]]


@pytest.mark.parametrize("src, want", [
    ("L=[1]\nL.APPEND(L)\nPRINT L\nPRINT L\nS=STR(L)\nPRINT S,LEN(L)\n",
     ["[1,[...]]", "[1,[...]]", "[1,[...]] 2"]),
    ('D=["A":1]\nD["D"]=D\nT=(D,D)\nPRINT T\nPRINT STR(D)\n',
     ["(['A':1,'D':[...]],['A':1,'D':[...]])", "['A':1,'D':[...]]"]),
    # A long cyclic text: both runs meet the cycle at the same place.
    (nums(20) + "L.APPEND(L)\nS=STR(L)\nPRINT LEN(S),S[-8:99]\n", ["57 9,[...]]"]),
    ("T=([],)\nT[0].APPEND(T)\nPRINT T\n", ["([(...)],)"]),
])
def test_render_cycles(h, src, want):
    assert out(h, src) == want


def test_render_nested_past_the_stack_is_cut_not_an_error(h):
    """Each level of nesting takes 6 bytes of HW stack; when there is no room
    for another the inner container is written as [...], and nothing stays
    marked as being rendered."""
    rows = out(h, "L=[]\nFOR I=0 TO 59:\n L=[L]\nS=STR(L)\nPRINT LEN(S)<122,S[0:3]\n"
                  "PRINT \"...\" IN S\nPRINT S==STR(L)\nM=L[0][0]\nN=0\n"
                  "WHILE LEN(M):\n M=M[0]\n N+=1\nPRINT N\n", max_steps=20_000_000)
    assert rows == ["TRUE [[[", "TRUE", "TRUE", "58"]


def test_render_nested_within_the_stack_is_whole(h):
    assert out(h, "L=[]\nFOR I=0 TO 11:\n L=[L]\nPRINT L\n") == ["[" * 13 + "]" * 13]


def test_print_of_a_container_allocates_nothing(h, built):
    a = _count(_fresh(built), nums(40) + "D=[1:L]\nPASS\n", ["alloc"])
    b = _count(_fresh(built), nums(40) + "D=[1:L]\nPRINT D\n", ["alloc"])
    assert b == a


def test_str_of_a_container_is_one_allocation_and_no_frames_per_item(h, built):
    a = _count(_fresh(built), nums(40) + "S=L\n", ["alloc", "preamble"])
    b = _count(_fresh(built), nums(40) + "S=STR(L)\n", ["alloc", "preamble"])
    assert b["alloc"] == a["alloc"] + 1
    assert b["preamble"] <= a["preamble"] + 1          # STR's own frame


def test_str_survives_collections(h):
    """out_str may collect before the second run: the value is rooted on RS
    and every item is fetched through its handle again."""
    assert out(h, nums(30) + "N=0\nFOR I=0 TO 399:\n S=STR(L)\n N+=LEN(S)\nPRINT N,S[-4:99]\n",
               max_steps=60_000_000) == ["32400 ,29]"]


# --- the string methods: one search (str_scan), strings built by str_build --------

@pytest.mark.parametrize("src, want", [
    # FIND
    ('S="HELLO WORLD"\nPRINT S.FIND("O"),S.FIND("O",5),S.FIND("O",5,7),S.FIND("O",5,8)\n', ["4 7 -1 7"]),
    ('S="HELLO"\nPRINT S.FIND("HELLO"),S.FIND("HELLOX"),S.FIND("LO"),S.FIND("L",-2),S.FIND("H",-99)\n',
     ["0 -1 3 3 0"]),
    ('S="HELLO"\nPRINT S.FIND(""),S.FIND("",2),S.FIND("",99),S.FIND("",4,2),S.FIND("L",4,2)\n',
     ["0 2 5 2 -1"]),
    ('S="ABAB"\nPRINT S.FIND("B",0,-1),S.FIND("B",2,-1),S.FIND("AB",1),S.FIND("B",99),"".FIND("A")\n',
     ["1 -1 2 -1 -1"]),
    ('S="AAB"\nPRINT S.FIND("AB"),"AAAB".FIND("AAB"),"ABCABD".FIND("ABD")\n', ["1 1 3"]),   # a false start
    # IN
    ('PRINT "LL" IN "HELLO","LO" IN "HELLO","OH" IN "HELLO","" IN "HELLO","" IN "","A" IN ""\n',
     ["TRUE TRUE FALSE TRUE TRUE FALSE"]),
    ('PRINT "HELLO" IN "HELLO","HELLOO" IN "HELLO","X" NOT IN "HELLO"\n', ["TRUE FALSE TRUE"]),
    # STARTSWITH / ENDSWITH
    ('S="HELLO"\nPRINT S.STARTSWITH("HE"),S.STARTSWITH("EL"),S.STARTSWITH(""),S.STARTSWITH(S),S.STARTSWITH(S+"!")\n',
     ["TRUE FALSE TRUE TRUE FALSE"]),
    ('S="HELLO"\nPRINT S.ENDSWITH("LO"),S.ENDSWITH("LL"),S.ENDSWITH(""),S.ENDSWITH(S),S.ENDSWITH("!"+S)\n',
     ["TRUE FALSE TRUE TRUE FALSE"]),
    ('PRINT "".STARTSWITH(""),"".ENDSWITH(""),"".STARTSWITH("A"),"".ENDSWITH("A")\n', ["TRUE TRUE FALSE FALSE"]),
    # SPLIT
    ('PRINT "A,B,C".SPLIT(","),"A,,B".SPLIT(",")\nPRINT ",A,".SPLIT(","),"".SPLIT(","),"ABC".SPLIT(",")\n',
     ["['A','B','C'] ['A','','B']", "['','A',''] [''] ['ABC']"]),
    ('PRINT "A<>B<>C".SPLIT("<>"),"AAAA".SPLIT("AA"),"ABAB".SPLIT("ABAB"),"AB".SPLIT("ABC")\n',
     ["['A','B','C'] ['','',''] ['',''] ['AB']"]),
    ('PRINT " A  BC   D ".SPLIT(),"".SPLIT(),"   ".SPLIT()\nPRINT "AB".SPLIT(),"A\\rB C".SPLIT()\n',          # space and return ($0D)
     ["['A','BC','D'] [] []", "['AB'] ['A','B','C']"]),
    # ... and "\n" ($0A), the line end of a text written with the escape
    ('PRINT "A\\nB".SPLIT(),"\\nA \\n\\r B\\n".SPLIT(),"\\n\\n".SPLIT(),LEN("A\\nB".SPLIT(" "))\n',
     ["['A','B'] ['A','B'] [] 1"]),
    # REPLACE
    ('PRINT "A-B-C".REPLACE("-","+"),"A-B".REPLACE("-",""),"A-B".REPLACE("-","<->"),"ABC".REPLACE("X","Y")\n',
     ["A+B+C AB A<->B ABC"]),
    ('PRINT "AAAA".REPLACE("AA","B"),"AAA".REPLACE("AA","B"),"ABAB".REPLACE("AB","ABAB"),"".REPLACE("A","B")\n',
     ["BB BA ABABABAB"]),
    ('PRINT "ABC".REPLACE("ABC",""),LEN("ABC".REPLACE("ABC","")),"ABC".REPLACE("C","ABC"),"XAX".REPLACE("X","")\n',
     [" 0 ABABC A"]),
    # JOIN
    ('PRINT ",".JOIN(["A","B","C"]),"".JOIN(["A","B"]),", ".JOIN(("X","Y")),"-".JOIN([]),"-".JOIN(["A"])\n',
     ["A,B,C AB X, Y  A"]),
    ('PRINT "-".JOIN("A,B,C".SPLIT(",")),LEN("-".JOIN([])),"AB".JOIN(["","",""]),"+".JOIN(["",""])\n',
     ["A-B-C 0 ABAB +"]),
    # UPPER / LOWER / ISALPHA / ISDIGIT
    # (the letters are PETSCII's: $41-$5A unshifted, $C1-$DA shifted — test_charset.py)
    ('PRINT "A\\xC2C1".UPPER()=="\\xC1\\xC2\\xC31","".UPPER(),LEN("".LOWER()),"A\\xC21".LOWER()\n',
     ["TRUE  0 AB1"]),
    ('PRINT "ABC".ISALPHA(),"AB1".ISALPHA(),"".ISALPHA(),"\\xC1B\\xDA".ISALPHA(),"A B".ISALPHA()\n',
     ["TRUE FALSE FALSE TRUE FALSE"]),
    ('PRINT "123".ISDIGIT(),"12A".ISDIGIT(),"".ISDIGIT(),"0".ISDIGIT(),"1.5".ISDIGIT()\n',
     ["TRUE FALSE FALSE TRUE FALSE"]),
])
def test_string_methods(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, want", [
    # A needle longer than a page, and a match across a page boundary.
    ('N="AB"*150\nS="X"*10+N+"Y"\nPRINT S.FIND(N),N IN S,N+"A" IN S,S.STARTSWITH("X"*10+N),S.ENDSWITH(N+"Y")\n',
     ["10 TRUE FALSE TRUE TRUE"]),
    ('N="AB"*150\nS="X"*300+N\nPRINT S.FIND(N),LEN(S.REPLACE(N,"!")),LEN(S.SPLIT(N)),S.SPLIT(N)[1]==""\n',
     ["300 301 2 TRUE"]),
    ('S="A"*250+"NEEDLE"+"B"*250\nPRINT S.FIND("NEEDLE"),S.FIND("NEEDLE",251),S.FIND("B",-1),LEN(S)\n',
     ["250 -1 505 506"]),
    # The result is longer than the 32 bytes the first run keeps: written again.
    ('S="AB"*40\nT=S.REPLACE("B","XYZ")\nPRINT LEN(T),T[0:8],T[-4:999],T.FIND("B")\n', ["160 AXYZAXYZ AXYZ -1"]),
    ('S="A-"*200\nT=S.REPLACE("-","")\nPRINT LEN(T),T=="A"*200\n', ["200 TRUE"]),
    ('L=["AB"]*100\nS="+".JOIN(L)\nPRINT LEN(S),S[0:6],S[-5:999],LEN(S.SPLIT("+"))\n', ["299 AB+AB+ AB+AB 100"]),
    ('S=("A\\xC2"*100).UPPER()\nPRINT LEN(S),S=="\\xC1\\xC2"*100,S.LOWER()=="AB"*100\n', ["200 TRUE TRUE"]),
    ('S="A"*255+"1"\nPRINT S.ISALPHA(),("A"*256).ISALPHA(),("1"*256).ISDIGIT(),("1"*256+"A").ISDIGIT()\n',
     ["FALSE TRUE TRUE FALSE"]),
    ('S=" ".JOIN(["W"]*120)\nL=S.SPLIT()\nPRINT LEN(S),LEN(L),L[0],L[119]\n', ["239 120 W W"]),
    ('S="A,"*130\nL=S.SPLIT(",")\nPRINT LEN(L),L[0],L[129],L[130]==""\n', ["131 A A TRUE"]),
])
def test_string_methods_past_a_page(h, src, want):
    assert out(h, src, max_steps=40_000_000) == want


@pytest.mark.parametrize("src, code", [
    ('X="A".FIND(1)\n', ERR_TYPE),
    ('X="A".FIND("A","0")\n', ERR_TYPE),
    ('X="A".FIND("A",0,NONE)\n', ERR_TYPE),
    ('X="A".FIND()\n', ERR_ARITY),
    ('X=1 IN "A"\n', ERR_TYPE),
    ('X="A".STARTSWITH(1)\n', ERR_TYPE),
    ('X="A".ENDSWITH(["A"])\n', ERR_TYPE),
    ('X="A".SPLIT("")\n', ERR_TYPE),
    ('X="A".SPLIT(1)\n', ERR_TYPE),
    ('X="A".REPLACE("","B")\n', ERR_TYPE),
    ('X="A".REPLACE("A",1)\n', ERR_TYPE),
    ('X="A".REPLACE(1,"A")\n', ERR_TYPE),
    ('X="A".REPLACE("A")\n', ERR_ARITY),
    ('X=",".JOIN("AB")\n', ERR_TYPE),
    ('X=",".JOIN(5)\n', ERR_TYPE),
    ('X=",".JOIN(["A",1])\n', ERR_TYPE),
    ('X=",".JOIN(["A"]*40+[1])\n', ERR_TYPE),         # found on the first run
    ('X=",".JOIN()\n', ERR_ARITY),
])
def test_string_method_errors(h, src, code):
    assert err(h, src) == code


def test_string_builders_are_one_allocation(h, built):
    """REPLACE, JOIN and UPPER write through out_char into a string allocated
    once, at its size: no part strings, however many pieces."""
    base = 'S="A-"*60\nA="-"\nB="+"\nL=S.SPLIT(A)\n'
    a = _count(_fresh(built), base + "T=S\n", ["alloc"])
    for stmt in ("T=S.REPLACE(A,B)\n", "T=B.JOIN(L)\n", "T=S.LOWER()\n"):
        b = _count(_fresh(built), base + stmt, ["alloc"])
        assert b["alloc"] == a["alloc"] + 1, stmt


def test_string_builders_survive_collections(h):
    assert out(h, 'S="AB-"*30\nN=0\nFOR I=0 TO 149:\n T=S.REPLACE("-","+-+")\n'
                  ' U="".JOIN(T.SPLIT("+"))\n N+=LEN(T)+LEN(U)\nPRINT N,U==S\n',
               max_steps=120_000_000) == ["36000 TRUE"]


# --- the frameless small builtins --------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ('PRINT LEN("ABC"),LEN(""),LEN([1,2]),LEN(()),LEN([1:2]),LEN("A"*300),LEN([0]*70)\n',
     ["3 0 2 0 1 300 70"]),
    ('PRINT ORD("A"),ORD("\\xFF"),ORD("\\0"),CHR(65),CHR(255)=="\\xFF",LEN(CHR(0)),CHR(TRUE)=="\\x01"\n',
     ["65 255 0 A TRUE 1 TRUE"]),
    ("PRINT TYPE(1)==TYPE(2),TYPE(1)==TYPE(\"\"),TYPE([])==TYPE(()),TYPE(NONE)==TYPE(NONE)\n",
     ["TRUE FALSE FALSE TRUE"]),
    ("L=[1]\nM=L\nPRINT ID(L)==ID(M),ID(L)==ID([1]),ID(L)>0,ID(NONE)==ID(NONE)\n", ["TRUE FALSE TRUE TRUE"]),
    ('PRINT BOOL(0),BOOL(5),BOOL(""),BOOL("A")\nPRINT BOOL([]),BOOL([0]),BOOL(NONE),BOOL([:])\n',
     ["FALSE TRUE FALSE TRUE", "FALSE TRUE FALSE FALSE"]),
    ("PRINT ABS(5),ABS(-5),ABS(0),ABS(TRUE),ABS(-70000),ABS(2147483647),ABS(-2147483647)\n",
     ["5 5 0 TRUE 70000 2147483647 2147483647"]),
    ('PRINT CMP(1,2),CMP(2,1),CMP(2,2),CMP("A","B"),CMP("B","A"),CMP([1],[1]),CMP(-1,1)+1\n',
     ["-1 1 0 -1 1 0 0"]),
    ('PRINT INT(7),INT(-7),INT(TRUE),INT(FALSE),INT("42"),INT("-42"),INT("0"),INT("2147483647")\n',
     ["7 -7 1 0 42 -42 0 2147483647"]),
    ("POKE(49152,200)\nPOKE(49153,TRUE)\nPRINT PEEK(49152),PEEK(49153),POKE(49152,513),PEEK(49152)\n",
     ["200 1 NONE 1"]),
    ("L=[1,2,3]\nPRINT L.POP(),L.POP(),L,L.APPEND(9),L,LEN(L)\n", ["3 2 [1] NONE [1,9] 2"]),
    ("L=[]\nFOR I=0 TO 299:\n L.APPEND(I)\nN=0\nWHILE LEN(L):\n N+=L.POP()\nPRINT N,L\n", ["44850 []"]),
    ("G=GLOBALS()\nX=5\nPRINT G[\"X\"],LOCALS()[\"X\"],MEM()>1000,TYPE(MEM())==TYPE(1)\n", ["5 5 TRUE TRUE"]),
    ('F="RETURN LOCALS()[\\"A\\"]+LEN(GLOBALS())*0"\nPRINT F(A=7)\n', ["7"]),
    ('PRINT STR(12)+REPR("A")+STR("B")+STR([1]),LEN(STR(NONE))\n', ["12'A'B[1] 4"]),
    # A builtin's argument is itself a call, a method on a call's result, ...
    ('PRINT LEN(STR(ABS(-12345))),ORD(CHR(ORD("Z"))),ABS(CMP(1,2)),LEN([LEN("AB"),LEN("C")])\n',
     ["5 90 1 2"]),
    ('PRINT [1,2,3].POP(),"A,B".SPLIT(",").POP(),LEN([0,1,2].POP()*"AB")\n', ["3 B 4"]),
])
def test_small_builtins(h, src, want):
    assert out(h, src, max_steps=40_000_000) == want


def test_small_builtins_floats(hfp):
    assert out(hfp, 'PRINT ABS(-1.5),ABS(1.5),INT(2.9),INT(-2.9),FLOAT(2),FLOAT("1.5"),FLOAT(TRUE)\n'
                    "PRINT FLOAT(2.5),BOOL(0.0),BOOL(0.5),LEN(STR(1.5)),CMP(1,1.5),CMP(2.0,2)\n") == \
        ["1.5 1.5 2 -2 2.0 1.5 1.0", "2.5 FALSE TRUE 3 -1 0"]


@pytest.mark.parametrize("src, code", [
    ("X=LEN()\n", ERR_ARITY), ("X=LEN(1,2)\n", ERR_ARITY), ("X=LEN(5)\n", ERR_TYPE), ("X=LEN(NONE)\n", ERR_TYPE),
    ("X=ORD()\n", ERR_ARITY), ('X=ORD("AB")\n', ERR_TYPE), ('X=ORD("")\n', ERR_TYPE), ("X=ORD(65)\n", ERR_TYPE),
    ('X=ORD("A"*257)\n', ERR_TYPE),
    ("X=CHR()\n", ERR_ARITY), ('X=CHR("A")\n', ERR_TYPE),
    ("X=TYPE()\n", ERR_ARITY), ("X=TYPE(1,2)\n", ERR_ARITY), ("X=ID()\n", ERR_ARITY),
    ("X=BOOL()\n", ERR_ARITY), ("X=BOOL(1,2)\n", ERR_ARITY),
    ("X=ABS()\n", ERR_ARITY), ('X=ABS("A")\n', ERR_TYPE), ("X=ABS([1])\n", ERR_TYPE),
    ("X=CMP(1)\n", ERR_ARITY), ("X=CMP(1,2,3)\n", ERR_ARITY),
    ("X=INT()\n", ERR_ARITY), ('X=INT("")\n', ERR_TYPE), ('X=INT("-")\n', ERR_TYPE), ('X=INT("1X")\n', ERR_TYPE),
    ("X=INT([1])\n", ERR_TYPE), ("X=INT(NONE)\n", ERR_TYPE), ('X=INT("1"*300)\n', ERR_TYPE),
    ("X=FLOAT()\n", ERR_ARITY), ("X=FLOAT([1])\n", ERR_TYPE), ("X=FLOAT(NONE)\n", ERR_TYPE),
    ("X=STR()\n", ERR_ARITY), ("X=STR(1,2)\n", ERR_ARITY), ("X=REPR()\n", ERR_ARITY),
    ("X=PEEK()\n", ERR_ARITY), ("X=PEEK(1,2)\n", ERR_ARITY), ('X=PEEK("A")\n', ERR_TYPE),
    ("POKE(1)\n", ERR_ARITY), ("POKE(1,2,3)\n", ERR_ARITY), ('POKE(49152,"A")\n', ERR_TYPE),
    ('POKE("A",1)\n', ERR_TYPE),
    ("X=GLOBALS(1)\n", ERR_ARITY), ("X=LOCALS(1)\n", ERR_ARITY), ("X=MEM(1)\n", ERR_ARITY),
    ("X=KEY(1)\n", ERR_ARITY), ("X=GETC(1)\n", ERR_ARITY),
    ("L=[]\nL.APPEND()\n", ERR_ARITY), ("L=[]\nL.APPEND(1,2)\n", ERR_ARITY),
    ("L=[1]\nX=L.POP(0)\n", ERR_ARITY), ("L=[]\nX=L.POP()\n", ERR_INDEX),
])
def test_small_builtin_errors(h, src, code):
    assert err(h, src) == code


@pytest.mark.parametrize("call", [
    'LEN("ABC")', 'ORD("A")', "CHR(65)", "TYPE(1)", "ID(1)", "BOOL(1)", "ABS(-3)", "CMP(1,2)",
    "PEEK(49152)", "POKE(49152,1)", "GLOBALS()", "LOCALS()", "INT(5)", 'INT("12")',
    "STR(5)", 'STR("A")', 'REPR("A")',
])
def test_small_builtins_build_no_frame(h, built, call):
    base = "L=[1,2,3]\nX=0\n"
    a = _count(_fresh(built), base, ["preamble"])
    b = _count(_fresh(built), base + "X=%s\n" % call, ["preamble"])
    assert b == a, call


def test_pop_and_append_build_no_frame(h, built):
    a = _count(_fresh(built), "L=[1,2,3]\nX=L\n", ["preamble"])
    b = _count(_fresh(built), "L=[1,2,3]\nX=L.POP()\n", ["preamble"])
    c = _count(_fresh(built), "L=[1,2,3]\nX=L.APPEND(4)\n", ["preamble"])
    assert b == a
    assert c == a                                      # room in the list: no frame


def test_key_and_getc(h):
    """KEY() and GETC() take no frame of their own; they read through
    kbd_getin / kbd_getchar as before."""
    from test_keyboard import _stub_getin_always
    _stub_getin_always(h, 0x41)
    assert out(h, "PRINT KEY(),GETC(),LEN(KEY())\n") == ["A A 1"]
    _stub_getin_always(h, 0x00)
    assert out(h, "CURSOR(0,0)\nPRINT KEY(),TYPE(KEY())==TYPE(NONE)\n")[0] == "NONE TRUE"
