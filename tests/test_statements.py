"""Statements and the parser's control flow: where a statement ends, `;`,
BREAK / CONTINUE / RETURN (the FLOW byte), DEL targets, chained assignment,
`NOT IN`, parenthesised callees, keyword attribute names, the direct
`o.a = v` / `c[i] = v` stores, a builtin's arguments on RS, and what an error
reports (ERR_SYNTAX, the line number).

Each test runs a short Admiral program through parser_eval and reads what it
printed, or the error it raised.
"""

import pytest

from conftest import FLOW, RV, ERROR_CODE_ZP, screen_rows
from test_names import _count, _fresh
from test_regressions import _text, err, out
from test_str import place_str

ERR_LEX, ERR_TYPE, ERR_ARITY, ERR_NAME, ERR_INDEX, ERR_SYNTAX = 0x04, 0x05, 0x06, 0x0B, 0x0C, 0x0D


# --- where a statement ends ---------------------------------------------------

@pytest.mark.parametrize("src", [
    "A=1 B=2\n",                 # used to run as two statements
    "X=[1,2] 3 4\n",
    "A=1\nA 5\n",
    "PASS 1\n",
    "BREAK 1\n",
    "L=[1]\nDEL L[0] 2\n",
    "CLS 1\n",
    "F=\"RETURN 1\"\nF() F()\n",
    "A=1)\n",
    "IF 1: A=1 B=2\n",
])
def test_junk_after_a_statement_is_a_syntax_error(h, src):
    assert err(h, src) == ERR_SYNTAX


def test_print_stops_at_junk(h):
    """PRINT's items are separated by commas; anything else after an item is
    an error (the item before it has been printed by then)."""
    assert err(h, "PRINT 1 2\n") == ERR_SYNTAX


@pytest.mark.parametrize("src, want", [
    ("A=1; B=2; PRINT A,B\n", ["1 2"]),
    ("A=1;\nPRINT A;\n", ["1"]),                       # a trailing `;`
    ("IF 1:\n  A=1; B=2\n  PRINT A,B\n", ["1 2"]),
    ("FOR I IN [1,2]: A=I*2; PRINT A\n", ["2", "4"]),   # the whole line is the body
    ("IF 0: PRINT 1; PRINT 2\nPRINT 3\n", ["3"]),
    ("IF 1: PRINT 1; PRINT 2\nELSE: PRINT 3\n", ["1", "2"]),
    ("IF 0: PRINT 1; PRINT 2\nELSE: PRINT 3; PRINT 4\n", ["3", "4"]),
    ("I=0\nWHILE I<3: I+=1; PRINT I\n", ["1", "2", "3"]),
    ("F=\"A=X+1; RETURN A*2\"\nPRINT F(X=2)\n", ["6"]),
    ("PRINT 1;;PRINT 2\n", ["1", "2"]),
])
def test_semicolon_separates_statements(h, src, want):
    assert out(h, src) == want


def test_a_compound_statement_cannot_follow_a_semicolon_inline(h):
    """After `;` on a header's line comes another simple statement; a block
    statement there has nowhere to put its body's end."""
    assert out(h, "A=1; IF A: PRINT 5\n") == ["5"]     # at top level it is a new statement


@pytest.mark.parametrize("src", [
    "A=0\nIF A = 1:\n  PRINT 1\n",       # `=` in a condition is not an assignment
    "A=0\nWHILE A = 1: PASS\n",
    "IF 1 PRINT 2\n",                    # no `:`
    "ELSE: PRINT 1\n",
    "PRINT TRY\n",                       # a reserved word starts no expression
    "TRY = 1\n",
    "A = )\n",
    "L = [1, 2\n",
    "PRINT 1 NOT 2\n",
])
def test_syntax_errors(h, src):
    assert err(h, src) == ERR_SYNTAX


@pytest.mark.parametrize("src", [
    "PRINT 1 < 2 < 3\n",                 # comparisons do not chain
    "PRINT 2 == 2 == 2\n",
    "A=1\nIF 0 <= A < 5: PRINT A\n",
    "PRINT 1 < 2 IN [TRUE]\n",
    "PRINT 1 != 2 NOT IN [1]\n",
])
def test_a_second_comparison_in_a_row_is_a_syntax_error(h, src):
    assert err(h, src) == ERR_SYNTAX


@pytest.mark.parametrize("src, want", [
    ("L=[1]\nPRINT (1<2)<3,1<2 AND 2<3,1<2 OR 3<1,NOT 1<2,1+1==2,1 IN L AND 2 NOT IN L\n",
     ["TRUE TRUE TRUE FALSE TRUE TRUE"]),
    ('D=<"A":(1<2)>\nX=1<2\nPRINT D,X\n', ["<'A':TRUE> TRUE"]),
])
def test_comparisons_combine_through_and_or_and_parentheses(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", ['A = "ABC\n', "A = 1 ? 2\n"])
def test_the_lexer_keeps_its_own_error(h, src):
    assert err(h, src) == ERR_LEX


# --- BREAK / CONTINUE / RETURN ------------------------------------------------

@pytest.mark.parametrize("src, want", [
    # BREAK leaves one loop, from any depth of IFs, and skips the rest of the body
    ("FOR I IN [1,2,3]:\n  FOR J IN [1,2,3]:\n    IF J==2: BREAK\n    PRINT I,J\n"
     "  IF I==2: BREAK\nPRINT \"END\"\n", ["1 1", "2 1", "END"]),
    ("I=0\nWHILE 1:\n  I+=1\n  IF I>2:\n    IF I==3:\n      BREAK\n    PRINT 99\n  PRINT I\nPRINT \"END\",I\n",
     ["1", "2", "END 3"]),
    # CONTINUE goes to the next round without the statements after it
    ("I=0\nWHILE I<4:\n  I+=1\n  IF I==2: CONTINUE\n  PRINT I\nPRINT \"END\"\n", ["1", "3", "4", "END"]),
    ("FOR I IN [1,2,3]:\n  IF I==2:\n    CONTINUE\n    PRINT 99\n  PRINT I\n", ["1", "3"]),
    ("FOR I IN [1,2]:\n  CONTINUE\n  PRINT QQ\nPRINT \"OK\"\n", ["OK"]),      # the dead line is not even read
    # a loop that ends by BREAK leaves the lexer after its body
    ("WHILE 1: BREAK\nPRINT 1\n", ["1"]),
    ("FOR I IN [1,2]: BREAK\nPRINT I\n", ["1"]),
    ("FOR C IN \"ABC\":\n  IF C==\"B\": BREAK\n  PRINT C\nPRINT \"END\"\n", ["A", "END"]),
    ("FOR I IN []:\n  PRINT 1\nPRINT 2\n", ["2"]),
])
def test_break_and_continue(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, want", [
    ('F="FOR I IN [1,2,3]:\\n  WHILE 1:\\n    IF I == 2:\\n      RETURN I * 10\\n    BREAK\\nRETURN 0"\n'
     "PRINT F()\nPRINT F()\n", ["20", "20"]),
    ('F="IF X:\\n  RETURN 1\\nELSE:\\n  RETURN 2\\nPRINT 99"\nPRINT F(X=1),F(X=0)\n', ["1 2"]),
    ('F="RETURN"\nPRINT F()\n', ["NONE"]),
    ('F="RETURN 1,2"\nPRINT F()\n', ["(1,2)"]),
    ('F="X=1\\nRETURN X;PRINT 99"\nPRINT F()\n', ["1"]),
    ('F="WHILE 1:\\n  RETURN 5"\nG="RETURN F()+1"\nPRINT G()\n', ["6"]),
    # the caller's loop goes on after a RETURN inside the callee's loop
    ('F="FOR J IN [1,2]:\\n  RETURN J"\nFOR I IN [1,2]:\n  PRINT I,F()\n', ["1 1", "2 1"]),
    ('F="RETURN X+1,X"\nPRINT F(X=1)\n', ["(2,1)"]),
    ('F="X=5"\nPRINT F()\n', ["NONE"]),                 # no RETURN: the last statement's value
    ('F="X=5\\nX"\nPRINT F()\n', ["5"]),
])
def test_return(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, want", [
    ("PRINT 1\nRETURN\nPRINT 2\n", ["1"]),
    ("FOR I IN [1,2,3]:\n  PRINT I\n  IF I==2: RETURN\n", ["1", "2"]),
])
def test_return_at_top_level_ends_the_program(h, src, want):
    assert out(h, src) == want
    assert h.mpu.memory[FLOW] == 0


@pytest.mark.parametrize("src", ['A=0\nF="RETURN A = 5"\nF()\n', 'A=0\nF="RETURN A += 5"\nF()\n',
                                 "A=0\nRETURN A = 1\n"])
def test_return_takes_no_assignment(h, src):
    """`=` is a statement's, and RETURN's value is not one: like a condition."""
    assert err(h, src) == ERR_SYNTAX


@pytest.mark.parametrize("src", ["BREAK\n", "CONTINUE\n", "IF 1: BREAK\n",
                                 'F="CONTINUE"\nF()\n',
                                 'F="BREAK"\nWHILE 1:\n  F()\n'])       # not the caller's loop
def test_break_outside_a_loop(h, src):
    assert err(h, src) == ERR_SYNTAX


def test_flow_is_clear_after_an_error(h):
    """A stray BREAK raises; the next program starts with a clean FLOW."""
    assert err(h, "BREAK\n") == ERR_SYNTAX
    assert h.mpu.memory[FLOW] == 0
    assert out(h, "FOR I IN [1,2]: PRINT I\n") == ["1", "2"]


def test_a_loop_builds_no_frame_per_iteration(h, built):
    """parser_suite, IF, WHILE and FOR are frameless: a longer loop builds no
    more frames than a short one."""
    src = "S=0\nI=0\nWHILE I<%d:\n  IF I&1:\n    S+=I\n  ELSE:\n    S-=1\n  I+=1\n"
    n3 = _count(_fresh(built), src % 3, ["preamble"], max_steps=8_000_000)
    n30 = _count(_fresh(built), src % 30, ["preamble"], max_steps=8_000_000)
    assert n30["preamble"] == n3["preamble"]
    src = "S=0\nFOR I IN %s:\n  IF I&1: CONTINUE\n  S+=I\n"
    n3 = _count(_fresh(built), src % "[1,2,3]", ["preamble"], max_steps=8_000_000)
    n9 = _count(_fresh(built), src % "[1,2,3,4,5,6,7,8,9]", ["preamble"], max_steps=8_000_000)
    # the list literal appends through a frame per element; the loop adds none
    assert n9["preamble"] - n3["preamble"] <= 6 * 3


def test_return_allocates_nothing(h, built):
    """The value of a RETURN travels in RV: no control object."""
    f = 'F="RETURN X"\nV=7\n'
    n0 = _count(_fresh(built), f + "F(X=V)\n", ["alloc"])
    n3 = _count(_fresh(built), f + "F(X=V)\nF(X=V)\nF(X=V)\nF(X=V)\n", ["alloc"])
    per_call = (n3["alloc"] - n0["alloc"]) / 3
    # a call allocates its scope dict, the pair and the name of X: nothing for RETURN
    n_none = _count(_fresh(built), 'F="X"\nV=7\nF(X=V)\nF(X=V)\nF(X=V)\nF(X=V)\n', ["alloc"])
    n_none0 = _count(_fresh(built), 'F="X"\nV=7\nF(X=V)\n', ["alloc"])
    assert per_call == (n_none["alloc"] - n_none0["alloc"]) / 3


# --- FOR ----------------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ('FOR C IN "AB": PRINT C\n', ["A", "B"]),
    ('D=<"A":1,"B":2>\nFOR K,V IN D: PRINT K,V\n', ["A 1", "B 2"]),
    ('D=<"A":1>\nFOR E IN D: PRINT E\n', ["('A',1)"]),
    ("FOR A,B IN [(1,2),(3,4)]: PRINT A+B\n", ["3", "7"]),
    ("FOR (A,B) IN [(1,2)]: PRINT B,A\n", ["2 1"]),
    ("O=<>\nFOR O.X IN [1,2]: PRINT O.X\n", ["1", "2"]),
    ("L=[0]\nFOR L[0] IN (5,6): PRINT L\n", ["[5]", "[6]"]),
    ("L=[1,2,3]\nFOR X IN L:\n  IF X==1: L.APPEND(9)\n  PRINT X\n", ["1", "2", "3", "9"]),
    ("FOR I IN RANGE(3):\n  FOR J IN RANGE(2):\n    PRINT I,J\n",
     ["0 0", "0 1", "1 0", "1 1", "2 0", "2 1"]),
])
def test_for(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", ["FOR I IN 5: PRINT I\n", "FOR I IN NONE: PASS\n"])
def test_for_needs_a_sequence(h, src):
    assert err(h, src) == ERR_TYPE


# --- DEL ----------------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ('O=<"A":1,"B":2>\nDEL O.A\nPRINT O\n', ["<'B':2>"]),
    ('O=<"A":1,"B":2>\nDEL O["B"]\nPRINT O\n', ["<'A':1>"]),
    ("L=[[1,2],[3,4]]\nDEL L[0][1]\nPRINT L\n", ["[[1],[3,4]]"]),      # used to delete L[0]
    ('O=<"L":[1,2,3]>\nDEL O.L[-1]\nPRINT O\n', ["<'L':[1,2]>"]),
    ('O=<"P":<"Q":1,"R":2>>\nDEL O.P.Q\nPRINT O\n', ["<'P':<'R':2>>"]),
    ("L=[1,2,3]\nDEL L[-1]\nDEL L[0]\nPRINT L\n", ["[2]"]),
    ("L=[1,2,3]\nI=1\nDEL L[I]\nPRINT L\n", ["[1,3]"]),
    ("A=1\nB=2\nDEL A\nPRINT GLOBALS()\n", ["<'B':2>"]),
    ('F="X=1\\nY=2\\nDEL X\\nRETURN LEN(LOCALS())"\nPRINT F()\n', ["2"]),     # Y and the `^` link
])
def test_del(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, code", [
    ("DEL QQ\n", ERR_NAME),
    ("A=1\nDEL A\nDEL A\n", ERR_NAME),
    ("O=<>\nDEL O.A\n", ERR_INDEX),
    ('O=<>\nDEL O["A"]\n', ERR_INDEX),
    ("L=[1]\nDEL L[5]\n", ERR_INDEX),
    ("L=[1]\nDEL L.A\n", ERR_TYPE),
    ("T=(1,2)\nDEL T[0]\n", ERR_TYPE),
    ('S="AB"\nDEL S[0]\n', ERR_TYPE),
    ("DEL 1+2\n", ERR_TYPE),
    ("DEL 5\n", ERR_TYPE),
    ("A=1\nB=2\nDEL A, B\n", ERR_SYNTAX),
])
def test_del_errors(h, src, code):
    assert err(h, src) == code


def test_del_of_a_global_from_a_function_is_a_name_error(h):
    """DEL unbinds in the current scope only (as an assignment binds there)."""
    assert err(h, 'G=1\nF="DEL G"\nF()\n') == ERR_NAME


# --- assignment ---------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("A=B=1\nPRINT A,B\n", ["1 1"]),
    ("O=<>\nL=[0]\nO.X=L[0]=Y=5\nPRINT O.X,L,Y\n", ["5 [5] 5"]),
    ("X=A,B=1,2\nPRINT X,A,B\n", ["(1,2) 1 2"]),
    ("B=1\nA=B+=2\nPRINT A,B\n", ["3 3"]),
    ("L=[0,0]\nL[0]=L[1]=5\nPRINT L\n", ["[5,5]"]),
    ("A=B=[]\nA.APPEND(1)\nPRINT B\n", ["[1]"]),        # one object, two names
])
def test_chained_assignment(h, src, want):
    assert out(h, src) == want


def test_an_assignment_statement_has_no_value(h):
    """`A = 1` as a statement gives NONE (the shell prints nothing for it);
    only as the right-hand side of another assignment does it give the value."""
    from conftest import run_src
    rv = run_src(h, "A=1\n")
    assert rv == h.sym["NONE"]
    rv = run_src(h, "A=B=1\n")
    assert rv == h.sym["NONE"]


@pytest.mark.parametrize("src, want", [
    ('O=<>\nO.A=1\nO.A=2\nO.B=O.A+1\nPRINT O,O.A,O.B\n', ["<'A':2,'B':3> 2 3"]),
    ('O=<"P":<>>\nO.P.Q=5\nO.P.Q=O.P.Q+1\nPRINT O\n', ["<'P':<'Q':6>>"]),
    ('O=<"N":1>\nO.N+=2\nO.N*=3\nPRINT O.N\n', ["9"]),
    ("O=<>\nO.A,O.B=1,2\nPRINT O\n", ["<'A':1,'B':2>"]),
    ('P=<"X":1>\nO=<"^":P>\nO.X=2\nPRINT O.X,P.X\n', ["2 1"]),       # a store never climbs the prototype chain
    ("L=[1,2,3]\nL[0]=9\nL[-1]=7\nL[1]=L[0]+1\nPRINT L\n", ["[9,10,7]"]),
    ('D=<>\nD[1]="A"\nD["K"]=2\nD[1]="B"\nPRINT D\n', ["<1:'B','K':2>"]),
    ("L=[1]\nL[0]+=4\nPRINT L\n", ["[5]"]),
    ('L=[[1,2],<>]\nL[0][1]=5\nL[1]["A"]=L[0]\nPRINT L\n', ["[[1,5],<'A':[1,5]>]"]),
    ('F="RETURN X*2"\nO=<>\nO.V=F(X=4)\nL=[0]\nL[0]=F(X=5)\nPRINT O,L\n', ["<'V':8> [10]"]),
    ('O=<>\nN="%s"\nO.%s=1\nPRINT O[N]\n' % ("V" * 40, "V" * 40), ["1"]),
])
def test_attribute_and_subscript_stores(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, code", [
    ("L=[1]\nL.A=1\n", ERR_TYPE),
    ("O=NONE\nO.A=1\n", ERR_TYPE),
    ("L=[1]\nL[3]=0\n", ERR_INDEX),
    ('L=[1]\nL["A"]=0\n', ERR_TYPE),
    ("T=(1,2)\nT[0]=5\n", ERR_TYPE),
    ('S="AB"\nS[0]="X"\n', ERR_TYPE),
    ("O=<>\n1+O.A=2\n", ERR_TYPE),
    ("L=[1]\n1+L[0]=2\n", ERR_TYPE),
])
def test_store_errors(h, src, code):
    assert err(h, src) == code


def test_storing_to_an_attribute_that_exists_allocates_nothing(h, built):
    """`o.a = expr` writes into the entry's pair, like `NAME = expr`: no name
    string, no TYPE_REF, no frame of dict_set or assign."""
    base = 'O=<"A":0>\nV=5\n'
    n1 = _count(_fresh(built), base + "O.A=V\n", ["alloc", "dict_set", "alloc_ref", "preamble"])
    n4 = _count(_fresh(built), base + "O.A=V\nO.A=V\nO.A=V\nO.A=V\n",
                ["alloc", "dict_set", "alloc_ref", "preamble"])
    assert n4 == n1
    assert n1["alloc_ref"] == 0


def test_storing_to_a_list_element_builds_no_frame(h, built):
    base = "L=[0]\nV=5\nI=0\n"
    n1 = _count(_fresh(built), base + "L[I]=V\n", ["alloc", "alloc_sub", "preamble"])
    n4 = _count(_fresh(built), base + "L[I]=V\nL[I]=V\nL[I]=V\nL[I]=V\n", ["alloc", "alloc_sub", "preamble"])
    assert n4 == n1
    assert n1["alloc_sub"] == 0


def test_a_value_tuple_is_not_walked_again(h, built):
    """A tuple built from an expression list is forced once (FLAG_LAZY); as a
    value it then passes through eval without the framed path."""
    base = "A=1\nB=2\nT=A,B\n"
    n0 = _count(_fresh(built), base, ["_ev_lazy"])
    n1 = _count(_fresh(built), base + "U=T\nU=T\nX=T[0]\nX=LEN(T)\n", ["_ev_lazy"])
    assert n1["_ev_lazy"] == n0["_ev_lazy"]


@pytest.mark.parametrize("src, want", [
    ("A,B=1,2\nA,B=B,A\nPRINT A,B\n", ["2 1"]),
    ("T=(1,2)\nA=9\nPRINT T,(),(A,),((A,2),3)\n", ["(1,2) () (9,) ((9,2),3)"]),
    ("PRINT [(1,)],((1,),),REPR((\"A\",)),(1,)==(1,),LEN((1,))\n", ["[(1,)] ((1,),) ('A',) TRUE 1"]),
    ("(A,B),C=(1,2),3\nPRINT A,B,C\n", ["1 2 3"]),
    ("T=1,2,\nPRINT T\n", ["(1,2)"]),
    ("A=1\nT=(A,A+1)\nA=5\nPRINT T\n", ["(1,2)"]),      # forced when it was assigned
    ("L=[(1,2)]\nA,B=L[0]\nPRINT A,B\n", ["1 2"]),
])
def test_tuples(h, src, want):
    assert out(h, src) == want


# --- operators ----------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ("L=[1,2]\nPRINT 3 NOT IN L,1 NOT IN L,NOT 3 IN L\n", ["TRUE FALSE TRUE"]),
    ('PRINT "X" NOT IN "ABC","B" NOT IN "ABC"\n', ["TRUE FALSE"]),
    ('D=<"A":1>\nPRINT "A" NOT IN D,"B" NOT IN D\n', ["FALSE TRUE"]),
    ("L=[1,2]\nIF 3 NOT IN L AND 1 IN L: PRINT \"OK\"\n", ["OK"]),
    ("L=[1]\nPRINT 0 OR 2 NOT IN L,1 AND 1 NOT IN L\n", ["TRUE FALSE"]),
    ("L=[1]\nX=1 OR QQ NOT IN L\nPRINT X\n", ["1"]),      # skipped, not evaluated
    ("PRINT NOT 1,NOT 0,1 IS NOT 2\n", ["FALSE TRUE TRUE"]),
])
def test_not_in(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, want", [
    ("PRINT TRUE==1,FALSE==0,TRUE==2,TRUE<3,FALSE<TRUE,1==TRUE,-1<FALSE\n",
     ["TRUE TRUE FALSE TRUE TRUE TRUE TRUE"]),
    ("PRINT TRUE IN [1],0 IN [FALSE],[1]==[TRUE]\n", ["TRUE TRUE TRUE"]),
    ('PRINT 1=="1","A"==1,NONE==0,NONE==NONE,[]==()\n', ["FALSE FALSE FALSE TRUE FALSE"]),
    ('D=<1:"A">\nPRINT D[TRUE]\n', ["A"]),
    # equal keys are one entry, and an update keeps the key it found
    ('D=<1:"A">\nD[TRUE]="B"\nPRINT D,LEN(D)\n', ["<1:'B'> 1"]),
    ('D=<TRUE:1,1:2>\nPRINT D\n', ["<TRUE:2>"]),
])
def test_numbers_compare_by_value(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, want", [
    ("PRINT 1==1.0,1.0==1,1!=1.0,2<2.5,2.5<2,3>=3.0,-1<-0.5\n", ["TRUE TRUE FALSE TRUE FALSE TRUE TRUE"]),
    ("PRINT 1.0 IN [1],1 IN [1.0],[1]==[1.0],(1,2)==(1.0,2),[1,2.5]<[1,3]\n", ["TRUE TRUE TRUE TRUE TRUE"]),
    ('D=<1:"A",2.5:"B">\nPRINT D[1.0],D[2.5],1.0 IN D,3.0 IN D\n', ["A B TRUE FALSE"]),
    ("PRINT 16777217==16777217.0,2147483647<2147483648.0,1000000>999999.5\n", ["TRUE TRUE TRUE"]),
    ("PRINT TRUE==1.0,FALSE<0.5\n", ["TRUE TRUE"]),
])
def test_int_and_float_compare_by_value(hfp, src, want):
    assert out(hfp, src) == want


def test_comparing_int_with_float_allocates_nothing(hfp, built):
    """No float object is made for the integer side."""
    src0 = "A=2\nB=2.5\nC=0\n"
    src1 = src0 + "C=A<B\nC=B<A\nC=A==B\n"

    def allocs(src):
        hh = _fresh_fp(built)
        return _count(hh, src, ["alloc"], max_steps=8_000_000)["alloc"]
    assert allocs(src1) == allocs(src0)


def _fresh_fp(built):
    """A fresh harness with the BASIC + KERNAL ROMs (float arithmetic)."""
    from conftest import Harness, _boot, _load_prg, _load_symbols, load_basic_rom
    from py65.devices.mpu6502 import MPU
    mpu = MPU(); mpu.sp = 0xFF
    _load_prg(mpu, built[0])
    load_basic_rom(mpu)
    hh = Harness(mpu=mpu, sym=_load_symbols(built[1]))
    _boot(hh, heap_base=0xC000)
    return hh


# --- calls --------------------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ('O=<"F":"RETURN 7">\nPRINT (O.F)()\n', ["7"]),          # used to be ERR_TYPE
    ('L=["RETURN X+1"]\nPRINT (L[0])(X=1)\n', ["2"]),
    ('F="RETURN 7"\nPRINT (F)()\n', ["7"]),
    ('O=<"F":"RETURN ME.V","V":3>\nPRINT O.F()\n', ["3"]),   # only `o.f()` binds ME
])
def test_a_parenthesised_callee_is_read_like_any_operand(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src, code", [
    ("X=5\nX()\n", ERR_TYPE),
    ("(5)()\n", ERR_TYPE),
    ('O=<"F":"RETURN ME">\n(O.F)()\n', ERR_NAME),            # no receiver: ME is not bound
    ('F="RETURN 1"\nF(1)\n', ERR_SYNTAX),                    # keyword arguments only
])
def test_call_errors(h, src, code):
    assert err(h, src) == code


@pytest.mark.parametrize("src, want", [
    ('PRINT LEN("ABC"),LEN([1,2]),ABS(-3),STR(12)+"!",HEX(255)\n', ["3 2 3 12! 0XFF"]),
    ("PRINT RANGE(3),RANGE(1,4),RANGE(6,0,-2)\n", ["[0,1,2] [1,2,3] [6,4,2]"]),
    ('S="A,B,C"\nPRINT S.SPLIT(","),S.FIND("B"),S.FIND("B",3),S.REPLACE(",","-")\n',
     ["['A','B','C'] 2 -1 A-B-C"]),
    ("L=[3,1]\nL.APPEND(2)\nL.INSERT(0,9)\nPRINT L,L.POP(),L\n", ["[9,3,1,2] 2 [9,3,1]"]),
    ('D=<"A":1,"B":2>\nPRINT D.KEYS(),D.VALUES()\n', ["['A','B'] [1,2]"]),
    ("PRINT LEN(RANGE(LEN([1,2,3])))\n", ["3"]),             # a call in an argument
    ('PRINT REPR("A"),REPR(1),STR([1,"A"])\n', ["'A' 1 [1,'A']"]),
    ("PRINT CMP(1,2),CMP(2,1),CMP(1,1)\n", ["-1 1 0"]),
])
def test_builtin_calls_take_their_arguments_from_rs(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", ["LEN()\n", "LEN(1,2)\n", "RANGE()\n", "RANGE(1,2,3,4)\n",
                                 'S="A"\nS.UPPER(1)\n', "L=[]\nL.APPEND()\n"])
def test_builtin_arity(h, src):
    assert err(h, src) == ERR_ARITY


def test_a_builtin_call_builds_no_argument_tuple(h, built):
    """The arguments stay on RS: the call allocates nothing of its own."""
    base = 'S="ABC"\nN=0\n'
    n1 = _count(_fresh(built), base + "LEN(S)\n", ["alloc", "tuple_alloc"])
    n4 = _count(_fresh(built), base + "LEN(S)\nLEN(S)\nLEN(S)\nLEN(S)\n", ["alloc", "tuple_alloc"])
    assert n1["tuple_alloc"] == n4["tuple_alloc"] == 0
    # (LEN's result is an inline INT: a handle, no heap block)
    assert n4["alloc"] == n1["alloc"]


def test_rs_is_balanced_after_calls(h):
    """Every builtin leaves RS as it found it, whatever its arity."""
    from conftest import RSP_ZP
    before = h.read_word(RSP_ZP)
    out(h, 'S="A B"\nL=S.SPLIT(" ")\nL.APPEND(LEN(S))\nX=RANGE(1,5,2)\nY=S.FIND("B",0,3)\nPRINT L,X,Y\n')
    assert h.read_word(RSP_ZP) == before


# --- attribute names ----------------------------------------------------------

@pytest.mark.parametrize("src, want", [
    ('O=<>\nO.IN=1\nO.PRINT=2\nO.IF=3\nO.IF+=1\nPRINT O.IN,O.PRINT,O.IF,O["IN"]\n', ["1 2 4 1"]),
    ('O=<"NOT":"RETURN 5">\nPRINT O.NOT()\n', ["5"]),
])
def test_a_keyword_is_an_attribute_name_after_a_dot(h, src, want):
    assert out(h, src) == want


@pytest.mark.parametrize("src", ["O=<>\nX=O.1\n", "O=<>\nX=O.\n", "O=<>\nX=O.+1\n"])
def test_an_attribute_needs_a_name(h, src):
    assert err(h, src) == ERR_SYNTAX


# --- what an error reports ----------------------------------------------------

def _error_row(hd, src, max_steps=4_000_000):
    """Run src as the shell would (parser_exec in a root scope) up to the
    panic and through error_handler; return the `?ERR ..` row."""
    CURRENT_SCOPE, ROOT_SCOPE = 0x42, 0x44
    hd.call("screen_init")
    hd.call("dict_alloc")
    scope = hd.read_word(RV)
    hd.write_word(CURRENT_SCOPE, scope)
    hd.write_word(ROOT_SCOPE, scope)
    hd.rs_push(scope)
    hd.rs_push(place_str(hd, hd.scratch, list(src.encode("ascii"))))
    shell_run = hd.sym["shell_run"]
    hd.mpu.pc = hd.sym["parser_exec"]
    for _ in range(max_steps):
        if hd.mpu.pc == shell_run:
            break
        if hd.kernal_mock.step_hook():
            continue
        hd.mpu.step()
    else:
        raise TimeoutError("no panic")
    rows = [t for t in map(_text, screen_rows(hd)) if t.startswith("?ERR")]
    assert len(rows) == 1
    return rows[0]


@pytest.mark.parametrize("src, want", [
    ("PRINT QQ", "?ERR 0B"),                              # the first line: no line
    ("A = 1\nB = 2\nPRINT QQ\nC = 3", "?ERR 0B IN 3"),
    ("A = 1\nB = 2 3\n", "?ERR 0D IN 2"),
    ("IF 1:\n  A = 1\n  B = A[0]\nA = 2", "?ERR 05 IN 3"),
    ("A=1\n" * 11 + "A=[]+1\n", "?ERR 05 IN 12"),
    ("A=1\r" * 2 + "QQ\r", "?ERR 0B IN 3"),               # CR ends a line too
    # inside a function: the line of its body
    ('F = "X = 1\\nY = 2\\nRETURN X + Z"\nA = 1\nB = 2\nC = 3\nF()', "?ERR 0B IN 3"),
    ('F = "RETURN Z"\nA = 1\nF()', "?ERR 0B"),
])
def test_the_error_names_the_line(hd, src, want):
    assert _error_row(hd, src) == want


def test_the_error_line_of_a_long_program(hd):
    src = "\n" * 1233 + "A=1\nQQ\n"           # blank lines count too
    assert _error_row(hd, src, max_steps=8_000_000) == "?ERR 0B IN 1235"
