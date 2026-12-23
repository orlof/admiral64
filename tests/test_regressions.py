"""Regression tests for the bugs found in the 2026-12 architecture review.

Each test runs a short Admiral program through parser_eval and reads what it
printed (or the error it raised). They are grouped by the area the fix is in.
"""

import pytest

from conftest import ERROR_CODE_ZP, mem, run_src, screen_rows

ERR_OOM, ERR_LEX, ERR_TYPE, ERR_INDEX = 0x01, 0x04, 0x05, 0x0C


def _text(row: bytes) -> str:
    """One screen row (screen codes) as ASCII."""
    out = []
    for c in row:
        if 1 <= c <= 26:
            out.append(chr(c + 64))
        elif c == 27:
            out.append("[")
        elif c == 29:
            out.append("]")
        elif 32 <= c < 64:
            out.append(chr(c))
        elif c == 0:
            out.append(" ")              # never-written cell (py65 RAM is 0)
        else:
            out.append("?")
    return "".join(out).rstrip()


def out(h, src, max_steps=15_000_000):
    """Run src; return the non-empty screen rows it left behind."""
    run_src(h, src, max_steps=max_steps)
    return [t for t in map(_text, screen_rows(h)) if t]


def err(h, src, max_steps=15_000_000):
    """Run src, which must panic; return the error code."""
    from test_str import place_str
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.call("parser_eval", max_steps=max_steps, expect_panic=True)
    return h.mpu.memory[ERROR_CODE_ZP]


# --- subscripts: type and bounds ----------------------------------------------

@pytest.mark.parametrize("src", [
    "L=[1,2,3]\nPRINT L[3]\n",           # one past the end
    "L=[1,2,3]\nPRINT L[10]\n",
    "L=[1,2,3]\nPRINT L[-4]\n",          # below -len
    "L=[1,2,3]\nL[50]=7\n",              # used to write outside the payload
    "L=[1,2,3]\nL[3]=7\n",
    "L=[1,2,3]\nL[-4]=7\n",
    "T=(1,2)\nPRINT T[2]\n",
    'S="ABC"\nPRINT S[3]\n',
    'S="ABC"\nPRINT S[100]\n',
    "L=[1,2,3]\nDEL L[3]\n",
    "L=[1,2,3]\nPRINT L[70000]\n",        # > 16 bits must not wrap to L[4464]
    "L=[1,2,3]\nPRINT L[65536]\n",        # low word 0: used to read L[0]
])
def test_subscript_out_of_range_is_err_index(h, src):
    assert err(h, src) == ERR_INDEX


@pytest.mark.parametrize("src", [
    'S="ABC"\nPRINT S["A"]\n',           # index must be an INT
    'L=[1,2,3]\nPRINT L["A"]\n',
    "L=[1,2,3]\nPRINT L[1.0]\n",
    "L=[1,2,3]\nL.X=5\n",                # attribute write on a list
    "L=[1,2,3]\nPRINT L.X\n",
    "X=5\nPRINT X[0]\n",
])
def test_subscript_type_errors(hfp, src):
    assert err(hfp, src) == ERR_TYPE


def test_subscripts_in_range_still_work(h):
    assert out(h, 'L=[1,2,3]\nL[-1]=9\nL[0]=7\nPRINT L[0],\nPRINT L[2],\n'
                  'PRINT L[-3],\nS="ABC"\nPRINT S[-1],\nPRINT S[0],\n'
                  'T=(4,5)\nPRINT T[-2],\nPRINT T[1]\n') == ["797CA45"]


def test_list_index_above_255(h):
    """list_set used to drop the high byte of the index: L[256]=7 wrote L[0]."""
    assert out(h, "L=[0]*300\nL[256]=7\nL[299]=8\nPRINT L[0],\nPRINT L[256],\n"
                  "PRINT L[299]\n") == ["078"]


def test_attribute_is_dict_key(h):
    assert out(h, 'D=<>\nD.X=5\nPRINT D["X"],\nD["Y"]=6\nPRINT D.Y\n') == ["56"]


# --- float ROM calls must not touch console state ----------------------------

@pytest.mark.parametrize("src", ["X=2.0**0.1\n", "X=SQRT(2.0)\n", "X=3.7**2.5\n"])
def test_float_rom_scratch_misses_console_state(hfp, src):
    """FPWRT parks its exponent at $4E-$52; CON_ON used to live at $50."""
    m = hfp.mpu.memory
    from conftest import CON_ON_ZP, CON_VIS_ZP
    m[CON_ON_ZP] = 2
    m[CON_VIS_ZP] = 2
    m[hfp.sym["t_out"] + 0] = 0          # task 0 keeps printing on console 0
    run_src(hfp, src)
    assert (m[CON_VIS_ZP], m[CON_ON_ZP]) == (2, 2)


# --- 16-bit lengths: KEYS / VALUES / slices ------------------------------------

@pytest.mark.parametrize("n", [5, 127, 128, 130, 300])
def test_dict_keys_values_any_size(h, n):
    """KEYS()/VALUES() used to allocate the list with an 8-bit length: 128
    entries and up wrote past the allocation."""
    assert out(h, f"D=<>\nFOR I IN RANGE({n}):\n D[I]=I+1\n"
                  "K=D.KEYS()\nV=D.VALUES()\n"
                  f"PRINT LEN(K),\nPRINT K[{n - 1}],\nPRINT V[{n - 1}],\nPRINT V[0]\n",
               max_steps=60_000_000) == [f"{n}{n - 1}{n}1"]


def test_slice_16_bit(h):
    """Slices used 8-bit arithmetic: LEN(S[0:100]) of a 300-char string was
    44 and S[130:133] returned S[74:77]."""
    assert out(h, 'S="0123456789"*30\nPRINT LEN(S[0:100]),\nPRINT S[130:133],\n'
                  "PRINT LEN(S[10:290]),\nPRINT S[297:400],\nPRINT LEN(S[-290:-10])\n"
               ) == ["100012280789280"]


def test_slice_list_16_bit(h):
    assert out(h, "L=[0]*300\nL[200]=5\nL[299]=6\nM=L[150:300]\n"
                  "PRINT LEN(M),\nPRINT M[50],\nPRINT M[-1],\nPRINT LEN(L[290:1000])\n"
               ) == ["1505610"]


def test_slice_rules(h):
    assert out(h, 'S="ABCDEF"\nPRINT S[1:3],\nPRINT S[-2:6],\nPRINT S[4:2],\n'
                  'PRINT S[0:-4],\nPRINT S[-100:2],\nPRINT LEN(S[3:3])\n'
                  'T=(1,2,3)\nPRINT T[1:3]\nL=[1,2,3]\nPRINT L[0:2]\n'
               ) == ["BCEFABAB0", "(2,3)", "[1,2]"]


@pytest.mark.parametrize("src", [
    "X=2049\nPRINT X[0:2]\n",            # used to build a list of garbage handles
    "X=NONE\nPRINT X[0:2]\n",
    'S="ABC"\nPRINT S["A":2]\n',
])
def test_slice_type_errors(h, src):
    assert err(h, src) == ERR_TYPE


# --- dict literals: `<` `>` as brackets vs. comparisons -------------------------

@pytest.mark.parametrize("src, want", [
    ('D=<"A": (1<2)>\nPRINT D["A"]\n', "TRUE"),          # the documented way
    ('D=<"A": [1<2, 3>>1]>\nPRINT D["A"]\n', "[TRUE,1]"),
    ('D=<"A": LEN("AB")<3>\nPRINT D\n', None),             # bare `<` still ends
    ('F="RETURN 1 < 2"\nD=<"A": F()>\nPRINT D["A"]\n', "TRUE"),
    ('F="RETURN X > 1"\nD=<"A": F(X=2), "B": F(X=0)>\n'
     'PRINT D["A"],\nPRINT D["B"]\n', "TRUEFALSE"),
    ('D=<"A": <"B": (2>1)>>\nPRINT D\n', "<'A':<'B':TRUE>>"),
    ('D=<1: <2: <3: 4>>>\nPRINT D\n', "<1:<2:<3:4>>>"),
    ('D=<"A": 1 OR 2, "B": <>>\nPRINT D\n', "<'A':1,'B':<>>"),
])
def test_dict_literal_comparisons(h, src, want):
    if want is None:
        assert err(h, src) == 0x0D           # ERR_SYNTAX
    else:
        assert out(h, src) == [want]


def test_error_in_dict_literal_leaves_comparisons_working(h):
    """An error inside `<...>` used to leave the `<` `>` binding powers
    patched to 0 for the rest of the session."""
    assert err(h, 'X=<"A": NOSUCH>\n') == 0x0B
    assert out(h, "PRINT 1<2,\nPRINT 3>4,\nPRINT 1<<4,\nPRINT 256>>4\n") \
        == ["TRUEFALSE1616"]


@pytest.mark.parametrize("src, want", [
    ('X=5 OR <"A":1>\nPRINT X\n', "5"),                    # skipped dict literal
    ('X=0 AND <"A":(1>2), "B":<>>\nPRINT X\n', "0"),
    ('X=0 OR <"A":1>\nPRINT X\n', "<'A':1>"),
    ('X=1 OR <"A":<"B":2>>\nPRINT X\nPRINT 7\n', "1|7"),
])
def test_short_circuit_skips_dict_literal(h, src, want):
    assert out(h, src) == want.split("|")


# --- IF / ELIF: untaken conditions are not evaluated ---------------------------

def test_elif_condition_not_evaluated_after_taken_branch(h):
    assert out(h, 'X=1\nIF X==1:\n PRINT "A"\nELIF NOSUCH>2:\n PRINT "B"\n'
                  'ELIF X+"S":\n PRINT "C"\nELSE:\n PRINT "D"\nPRINT "E"\n'
               ) == ["A", "E"]


def test_elif_side_effects_only_until_taken(h):
    assert out(h, 'N=[0]\nF="N[0]=N[0]+1\\nRETURN V"\n'
                  'IF F(V=0):\n PRINT "A"\nELIF F(V=1):\n PRINT "B"\n'
                  'ELIF F(V=1):\n PRINT "C"\nPRINT N[0]\n') == ["B", "2"]


def test_break_in_if_arm_survives_skipped_elif(h):
    assert out(h, 'FOR I IN RANGE(5):\n IF I==2:\n  BREAK\n ELIF <"A":1>:\n'
                  '  PRINT "X",\n ELSE:\n  PRINT I,\nPRINT "DONE"\n'
               ) == ["XXDONE"]


# --- SAVE / LOAD: 16-bit everywhere, singletons, damaged streams ---------------

ERR_DISK = 0x07


@pytest.mark.parametrize("n", [127, 128, 300])
def test_save_load_long_list(hd, n):
    """A list of 128+ elements used to load back empty (8-bit SIZE/2)."""
    assert out(hd, f'L=[0]*{n}\nL[{n - 1}]=7\nL[1]="X"\nSAVE("T",L)\nM=LOAD("T")\n'
                   f"PRINT LEN(M),\nPRINT M[{n - 1}],\nPRINT M[1],\nPRINT M[0]\n",
               max_steps=80_000_000) == [f"{n}7X0"]


def test_save_load_many_objects(hd):
    """More than 255 objects: the work list and the id-map were walked with
    8-bit indices (and the id-map with index*2 in Y: 128 was the real limit)."""
    assert out(hd, 'D=<>\nFOR I IN RANGE(150):\n D[I]=[I,STR(I)]\n'
                   'SAVE("T",D)\nE=LOAD("T")\n'
                   'PRINT LEN(E),\nPRINT E[149],\nPRINT E[0],\nPRINT E[77][1]\n',
               max_steps=400_000_000) == ["150[149,'149'][0,'0']77"]


def test_load_restores_singletons(hd):
    """Loaded NONE / TRUE / FALSE are the singletons again, so IS works."""
    assert out(hd, 'SAVE("T",[NONE,TRUE,FALSE,<"K":NONE>,(TRUE,)])\nM=LOAD("T")\n'
                   "PRINT M[0] IS NONE,\nPRINT M[1] IS TRUE,\nPRINT M[2] IS FALSE,\n"
                   'PRINT M[3]["K"] IS NONE,\nPRINT M[4][0] IS TRUE\n'
                   'SAVE("U",NONE)\nPRINT LOAD("U") IS NONE,\n'
                   'SAVE("U",FALSE)\nPRINT LOAD("U") IS FALSE\n'
               ) == ["TRUETRUETRUETRUETRUE", "TRUETRUE"]


def test_save_load_shared_and_cyclic(hd):
    assert out(hd, 'A=[1,2]\nL=[A,A]\nL.APPEND(L)\nSAVE("T",L)\nM=LOAD("T")\n'
                   "PRINT M[0] IS M[1],\nPRINT M[2] IS M,\nPRINT M[0]\n"
               ) == ["TRUETRUE[1,2]"]


def _saved(hd, src):
    run_src(hd, src)
    return hd.kernal_mock.files[b"T"]


@pytest.mark.parametrize("cut", [1, 2, 4, 7, -1, -2, -3])
def test_load_truncated_stream_is_disk_error(hd, cut):
    """A stream cut short used to be read on as $0D bytes until the heap ran
    out (or, cut to one byte, returned the handle $0000)."""
    data = _saved(hd, 'SAVE("T",[1,"ABC",(2,3)])\n')
    hd.kernal_mock.files[b"T"] = data[:cut]
    assert err(hd, 'X=LOAD("T")\n') == ERR_DISK


def test_load_unknown_type_is_disk_error(hd):
    data = bytearray(_saved(hd, 'SAVE("T",[1,2])\n'))
    data[2] = 0x2B                       # TYPE_SUB: never written by SAVE
    hd.kernal_mock.files[b"T"] = bytes(data)
    assert err(hd, 'X=LOAD("T")\n') == ERR_DISK


# --- scheduler -----------------------------------------------------------------

def test_exiting_task_is_not_rerun_while_everyone_else_sleeps(h):
    """task_exit used to switch to "the next runnable task or ts_cur": with
    the only other task asleep it re-entered the dead task from its stale
    stack image, over and over, until the heap ran out."""
    from test_str import place_str
    m = h.mpu
    src = 'SPAWN("CURSOR(0,7)\\nPRINT \\"Z\\"")\nSLEEP(50)\nPRINT "M"\n'
    h.rs_push(place_str(h, h.scratch, list(src.encode("ascii"))))
    sentinel = 0xFFFE
    for b in (sentinel >> 8, sentinel & 0xFF):
        m.memory[0x0100 + m.sp] = b
        m.sp = (m.sp - 1) & 0xFF
    m.pc = h.sym["parser_eval"]
    boots = 0
    for i in range(3_000_000):
        if m.pc == sentinel + 1:
            break
        assert m.pc != h.sym["error_handler"], f"panic ${m.memory[ERROR_CODE_ZP]:02X}"
        if m.pc == h.sym["task_bootstrap"]:
            boots += 1
        if i == 600_000:                 # no IRQ in py65: end the SLEEP by hand
            assert boots == 1 and m.memory[h.sym["t_state"] + 1] == 0
            m.memory[h.sym["t_wake_lo"]] = 0
            m.memory[h.sym["t_wake_hi"]] = 0
        m.step()
    else:
        raise AssertionError("did not finish")
    assert boots == 1
    assert [t for t in map(_text, screen_rows(h)) if t] == ["M", "Z"]


# --- operand and argument types -------------------------------------------------

ERR_OVERFLOW, ERR_DIV_ZERO = 0x03, 0x02


@pytest.mark.parametrize("src, want", [
    ("PRINT 1+TRUE,\nPRINT TRUE+TRUE,\nPRINT 5-FALSE,\nPRINT 3*TRUE\n", "2253"),
    ("PRINT -TRUE,\nPRINT ~FALSE,\nPRINT TRUE<<3,\nPRINT 6&TRUE\n", "-1-180"),
    ("PRINT 1.5+TRUE,\nPRINT FLOAT(TRUE),\nPRINT INT(TRUE)\n", "2.51.01"),
    ('PRINT [1]*TRUE,\nPRINT "A"*TRUE,\nPRINT [1]*FALSE\n', "[1]A[]"),
    ("PRINT ABS(-3),\nPRINT CHR(65),\nPRINT CHR(TRUE+64)\n", "3AA"),
])
def test_bool_counts_as_0_or_1(hfp, src, want):
    """A BOOL operand used to be read as an inline INT: its handle's pointer
    bytes became the value (1+TRUE was 207954)."""
    assert out(hfp, src) == [want]


@pytest.mark.parametrize("src", [
    'PRINT 1-"A"\n', "PRINT ~NONE\n", "PRINT -[1]\n", 'PRINT 1<<"A"\n',
    'PRINT "ABC".STARTSWITH(5)\n', 'PRINT "ABC".ENDSWITH([1])\n',
    'PRINT "ABC".FIND(5)\n', 'PRINT "ABC".FIND("B","A")\n',
    'PRINT "ABC".REPLACE("B",5)\n', 'PRINT "ABC".REPLACE(5,"X")\n',
    'PRINT "A,B".SPLIT(5)\n',
    'L=[1]\nL.INSERT("X",5)\n',
    "T=(1,2)\nT.APPEND(3)\n", "T=(1,2)\nT.INSERT(0,3)\n", "T=(1,2)\nX=T.POP()\n",
    'X=5\nX.UPPER()\n', 'X="A"\nX.APPEND(1)\n', "L=[1]\nL.KEYS()\n",
    'PRINT PEEK("AB")\n', 'POKE("AB",1)\n', "POKE(1024,[1])\n", "PRINT PEEK(NONE)\n",
    'CURSOR("A","B")\n', 'PRINT CHR("A")\n',
    'PRINT INT("12X")\n', 'PRINT INT("")\n', 'PRINT INT("-")\n', 'PRINT INT("1.5")\n',
    "FOR I IN 2049:\n PRINT I\n", "FOR I IN NONE:\n PRINT I\n", "FOR I IN 1.5:\n PRINT I\n",
])
def test_wrong_type_is_err_type(hfp, src):
    assert err(hfp, src) == ERR_TYPE


def test_tuple_is_immutable(h):
    assert err(h, "T=(1,2)\nT.APPEND(3)\n") == ERR_TYPE
    assert out(h, "T=(1,2)\nPRINT T,\nPRINT LEN(T)\n") == ["(1,2)2"]


def test_right_types_still_work(hfp):
    assert out(hfp, 'PRINT "ABC".STARTSWITH("AB"),\nPRINT "ABC".FIND("C"),\n'
                    'PRINT "ABC".FIND("C",1,3),\nPRINT "ABC".REPLACE("B","XY"),\n'
                    'PRINT "A,B".SPLIT(","),\nL=[1,3]\nL.INSERT(1,2)\nPRINT L,\n'
                    'PRINT L.POP(),\nPRINT INT("-120"),\nPRINT INT("007")\n'
                    'POKE(1064,1)\nPRINT PEEK(1064)\n'
                    "FOR C IN \"AB\":\n PRINT C,\nFOR X IN (1,2):\n PRINT X,\n"
                    "FOR K IN <3:4>:\n PRINT K\n"
                ) == ["TRUE22AXYC['A','B'][1,2,3]3-1207", "1", "AB12(3,4)"]


@pytest.mark.parametrize("src, code", [
    ("X=[]\nY=X.POP()\n", ERR_INDEX),
    ("PRINT CHR(300)\n", ERR_OVERFLOW),
    ("PRINT CHR(-1)\n", ERR_OVERFLOW),
])
def test_range_errors(h, src, code):
    assert err(h, src) == code


# --- BASIC ROM errors are Admiral errors ----------------------------------------

@pytest.mark.parametrize("src, code", [
    ("X=LOG(-3)\n", ERR_OVERFLOW),       # ?ILLEGAL QUANTITY
    ("X=SQRT(-3)\n", ERR_OVERFLOW),
    ("X=LOG(0)\n", ERR_OVERFLOW),
    ("X=EXP(1000)\n", ERR_OVERFLOW),     # ?OVERFLOW
    ("X=1.0E30*1.0E30\n", ERR_OVERFLOW),
    ("X=1.0/0.0\n", ERR_DIV_ZERO),
])
def test_rom_float_error_is_a_panic(hfp, src, code):
    """The ROM reports FP errors through ($0300); unhooked, that is BASIC's
    own handler — the READY prompt, with Admiral's memory still in place."""
    assert err(hfp, src, max_steps=3_000_000) == code
    # Zero page was put back (the ROM scribbles over the allocator's cells
    # at $22-$2A): allocation and float maths go on working.
    assert out(hfp, "L=[1,2,3]\nL.APPEND(2.0*4)\nPRINT L\n") == ["[1,2,3,8.0]"]


def test_float_literal_exponent_digits(hfp):
    """"1E30" used to lex as 1E3 followed by a stray 0."""
    assert out(hfp, "PRINT 1E10,\nPRINT 2.5E+3,\nPRINT 1.0E-10\n"
                    "PRINT 1E30\n") == ["1E+102500.01E-10", "1E+30"]


# --- assorted ------------------------------------------------------------------

def test_replace_result_longer_than_64k_is_oom(h):
    """The 16-bit result length wrapped: a short allocation, then ~9 KB
    written through it."""
    assert err(h, 'S="A"*300\nT=S.REPLACE("A","B"*250)\n') == ERR_OOM
    assert out(h, 'S="A"*300\nT=S.REPLACE("A","BC")\nPRINT LEN(T)\n') == ["600"]


def test_render_flag_cleared_after_panic(h):
    """A panic while printing a container left its cycle-guard flag set and
    the container printed as "..." ever after."""
    H_FLAGS, FLAG_RENDERING = 7, 0x10
    rows = out(h, 'L=[1,2]\nPRINT ID(L)\n')
    handle = int(rows[0])
    m = h.mpu.memory
    m[handle + H_FLAGS] |= FLAG_RENDERING
    h.call("render_unflag_all")
    assert m[handle + H_FLAGS] & FLAG_RENDERING == 0


def test_runstop_at_idle_prompt_breaks_the_wait(h):
    """The latched request used to sit there and break the next command."""
    from conftest import CON_VIS_ZP
    m = h.mpu.memory
    m[CON_VIS_ZP] = 0
    m[h.sym["t_brk"]] = 1                # what the IRQ latches for RUN/STOP
    h.call("kbd_getchar", expect_panic=True)
    assert m[ERROR_CODE_ZP] == 0x08


def test_del_missing_key_is_err_index(h):
    assert err(h, "D=<1:2>\nDEL D[5]\n") == ERR_INDEX
    assert out(h, "D=<1:2,3:4>\nDEL D[1]\nPRINT D\nX=7\nDEL X\nPRINT LEN(LOCALS())\n"
               ) == ["<3:4>", "1"]


@pytest.mark.parametrize("calls,expected", [
    ("L.INSERT(-1,9)", "[1,2,9,3]"),
    ("L.INSERT(-3,9)", "[9,1,2,3]"),
    ("L.INSERT(-99,9)\nL.INSERT(-70000,8)", "[8,9,1,2,3]"),
    ("L.INSERT(99,9)\nL.INSERT(70000,8)\nL.INSERT(1,7)", "[1,7,2,3,9,8]"),
])
def test_insert_index_clips_like_python(h, calls, expected):
    """A negative index used to be read as a huge unsigned one: an append."""
    assert out(h, "L=[1,2,3]\n" + calls + "\nPRINT L\n") == [expected]


@pytest.mark.parametrize("src", ['X=FLOAT("AB")\n', 'X=FLOAT("1.5X")\n',
                                 'X=FLOAT("")\n'])
def test_float_of_non_numeric_text_is_err_type(hfp, src):
    """FIN's VAL semantics leaked through: FLOAT("AB") was 0."""
    assert err(hfp, src) == ERR_TYPE


def test_float_of_text(hfp):
    assert out(hfp, 'PRINT FLOAT("2.5"),\nPRINT FLOAT("-2.5E2"),\n'
                    'PRINT FLOAT(" 7"),\nPRINT 1.+.5\n') == ["2.5-250.07.01.5"]


def test_spawn_that_runs_out_of_memory_keeps_its_block(h):
    """SPAWN took the block first and allocated the channel and the scope
    after: an ERR_OOM in between lost the block for good."""
    from test_str import place_str
    m = h.mpu.memory
    NEXT_HANDLE = 0x20
    src = place_str(h, h.scratch, list(b'T=SPAWN("X=1")'))
    h.rs_push(src)
    h.mpu.pc = h.sym["parser_eval"]
    stop = h.sym["_bsp_have_blk"]
    for _ in range(3_000_000):
        if h.mpu.pc == stop:
            break
        h.mpu.step()
    else:
        raise TimeoutError("SPAWN never got its block")
    carved = h.read_word(NEXT_HANDLE)
    assert h.read_word(h.sym["tb_free"]) == carved      # still on the list
    # ... the channel allocation fails here: the panic abandons the SPAWN.
    h.mpu.pc = h.sym["panic_oom"]
    panic = h.sym["error_handler"]
    for _ in range(1000):
        if h.mpu.pc == panic:
            break
        h.mpu.step()
    assert h.read_word(h.sym["tb_free"]) == carved
    # The next SPAWN uses that block instead of carving another one.
    assert out(h, 'T=SPAWN("X=1")\nPRINT RECV(T)\n') == ["NONE"]
    assert h.read_word(NEXT_HANDLE) <= carved
    assert carved - h.read_word(NEXT_HANDLE) < 0x400    # handles only, no block


# --- lexer rewrite: block skip, loop snapshots ---------------------------------

@pytest.mark.parametrize("src,want", [
    # untaken arms are skipped as text: nested blocks, comments, strings
    ('X=5\nIF X<3:\n    PRINT "A"\n    IF X:\n        PRINT "B"\n  # odd comment\n'
     'ELIF X==5:\n    PRINT "C"\nELSE:\n    PRINT "D"\n    PRINT "E"\nPRINT "F"\n', ["C", "F"]),
    # the first taken arm ends the chain: later arms are skipped too
    ('IF 1:\n    PRINT "A"\nELIF 1:\n    PRINT "B"\nELSE:\n    PRINT "C"\nPRINT "D"\n', ["A", "D"]),
    # a skipped block that closes two levels at once
    ('FOR I IN RANGE(2):\n    IF I==9:\n        PRINT "NO"\nPRINT "END"\n', ["END"]),
    # ... and one that runs to the end of the source, with and without a line end
    ('IF 1:\n    PRINT "A"\n    IF 0:\n        PRINT "B"\n', ["A"]),
    ('IF 1:\n    PRINT "A"\n    IF 0:\n        PRINT "B" ', ["A"]),
    # inline suites are skipped token by token
    ('IF 0: PRINT "A"\nELSE: PRINT "B"\nPRINT "C"\n', ["B", "C"]),
    # a loop that never runs skips its body
    ('WHILE 0:\n    PRINT "A"\n    IF 1:\n        PRINT "B"\nPRINT "C"\n', ["C"]),
])
def test_skipped_suites(h, src, want):
    assert out(h, src) == want


def test_skipped_block_is_not_lexed(h):
    """A block that is skipped is measured, not tokenized: text in it that
    could not be lexed is not an error until the block is run."""
    src = 'X=0\nIF X:\n    PRINT "A" $ ?\n    "open\nPRINT "OK"\n'
    assert out(h, src) == ["OK"]
    assert err(h, src.replace("X=0", "X=1")) == ERR_LEX


@pytest.mark.parametrize("src,want", [
    # WHILE and FOR return to one snapshot kept for the whole loop: nested
    # loops, CONTINUE and BREAK each leave the frame stack balanced
    ('N=0\nI=0\nWHILE I<4:\n    I+=1\n    IF I==2:\n        CONTINUE\n    J=0\n'
     '    WHILE J<3:\n        J+=1\n        IF J==2:\n            BREAK\n        N+=10\n    N+=1\nPRINT N, I\n',
     ["33 4"]),
    ('S=0\nFOR A IN RANGE(4):\n    FOR B IN RANGE(3):\n        IF B==1:\n            CONTINUE\n'
     '        S+=A*B\n    IF A==2:\n        BREAK\nPRINT S\n', ["6"]),
    # a function body with a loop that returns from inside it
    ('F="FOR K IN RANGE(9):\\n    IF K==N:\\n        RETURN K*2\\nRETURN -1"\n'
     'PRINT F(N=3), F(N=20)\n', ["6 -1"]),
])
def test_loop_snapshots(h, src, want):
    fsp = h.read_word(0x02)
    assert out(h, src) == want
    assert h.read_word(0x02) == fsp
