#!/usr/bin/env python3
"""Admiral against C64 BASIC V2, cycle for cycle (py65).

Each benchmark is the same algorithm written twice: as an Admiral program and
as a BASIC V2 program. Both run in the same simulator — Admiral through
`parser_eval` on the built kernel (as tools/profile.py does), BASIC on the real
BASIC + KERNAL ROM images, initialised like a cold start and entered at RUN —
and the cycles of each are counted from the first statement to the end of the
program.

    .venv/bin/python3 tools/bench_basic.py            # the five samples + the small ones
    .venv/bin/python3 tools/bench_basic.py sieve sum  # only these
    .venv/bin/python3 tools/bench_basic.py --set micro
    .venv/bin/python3 tools/bench_basic.py --show     # + what each printed
    .venv/bin/python3 tools/bench_basic.py --list     # the sources
    .venv/bin/python3 tools/bench_basic.py --screen   # with the text screen's cost

Two sets. `samples` are the five regular benchmarks of the 6502BIOS repository
as its Integer BASIC `int` runs them (Applets/Int/Samples/*.int: the Byte
sieve, Fibo(16), the integer Mandelbrot, Noel's loop test, the Interface Age
cruncher), translated statement by statement; `micro` are one-feature loops
that say where the time goes. The samples take some minutes: -j runs them in
parallel. `--build DIR` measures another build (admiral.prg + admiral.vs): a
branch's worktree, a kept copy.

`sievev` is the sieve with the two flag values in variables. On a kernel where
every integer is an object the plain sieve makes one for each `FLAGS[I]=1` it
stores — 8191 live integers do not fit the heap (`?ERR 01`) — while `sievev`
stores the same two objects throughout.

What is counted: the interpreter. Text output is taken at the door (Admiral's
`screen_put_char`, the KERNAL's CHROUT) and compared — both must print the
same, and a sample what the listing says — but the screen code itself does not
run unless --screen asks for it; `int`'s published figures leave the console
out the same way. No interrupt runs on either side and no VIC steals cycles: on
the machine each loses a few percent more to its IRQ and the bad lines.
Checked under VICE (x64sc, `trace store` on a POKEd byte, 2026-12-26): the
BASIC sieve of 500 flags took 7.2 % more cycles than counted here, Admiral's
empty loop of 10 000 rounds, typed at the shell, 3.3 % more.
"""
import argparse
import os
import sys
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))

from py65.devices.mpu6502 import MPU  # noqa: E402
from conftest import (Harness, _load_prg, _load_symbols, _boot,  # noqa: E402
                      load_basic_rom, load_kernal_rom, NEXT_HANDLE_ZP)
from test_str import place_str  # noqa: E402

# The small ones. name: (what it measures, Admiral source, BASIC source, needs the ROMs on the Admiral side)
BENCH = {
    "empty": ("an empty counting loop, 1000 rounds",
              "FOR I=1 TO 1000: PASS\n",
              "10 FOR I=1 TO 1000:NEXT\n", False),
    "sum": ("S=S+I, 500 rounds",
            "S=0\nFOR I=1 TO 500:\n    S=S+I\nPRINT S\n",
            "10 S=0:FOR I=1 TO 500:S=S+I:NEXT:PRINT S\n", False),
    "while": ("a counter and a comparison, 500 rounds",
              "I=0\nWHILE I<500:\n    I=I+1\nPRINT I\n",
              "10 I=0\n20 I=I+1:IF I<500 THEN 20\n30 PRINT I\n", False),
    "nested": ("two loops, 30 x 30",
               "C=0\nFOR I=1 TO 30:\n    FOR J=1 TO 30:\n        C=C+1\nPRINT C\n",
               "10 C=0:FOR I=1 TO 30:FOR J=1 TO 30:C=C+1:NEXT:NEXT:PRINT C\n", False),
    "expr": ("twelve variables in two expressions, 120 rounds",
             "A=1\nB=2\nC=3\nD=4\nE=5\nG=6\nH=7\nK=8\nM=9\nP=10\nQ=11\nR=12\nT=0\n"
             "FOR I=1 TO 120:\n    T=T+A*B+C-D+E*G-H+K\n    R=M+P*Q\nPRINT T,R\n",
             "10 A=1:B=2:C=3:D=4:E=5:G=6:H=7:K=8:M=9:P=10:Q=11:R=12:T=0\n"
             "20 FOR I=1 TO 120\n30 T=T+A*B+C-D+E*G-H+K\n40 R=M+P*Q\n50 NEXT:PRINT T;R\n", False),
    "if": ("IF / ELSE on a remainder, 300 rounds",
           "S=0\nFOR I=0 TO 299:\n    IF I%3==0:\n        S=S+I*2\n    ELSE:\n        S=S-1\nPRINT S\n",
           "10 S=0:FOR I=0 TO 299\n20 IF I-INT(I/3)*3=0 THEN S=S+I*2:GOTO 40\n30 S=S-1\n40 NEXT:PRINT S\n",
           False),
    "call": ("a subroutine without arguments, 200 calls",
             'F="RETURN 1"\nT=0\nFOR I=1 TO 200:\n    T=T+F()\nPRINT T\n',
             "10 T=0:FOR I=1 TO 200:GOSUB 100:NEXT:PRINT T:END\n100 T=T+1:RETURN\n", False),
    "fn": ("a function of one argument, 200 calls",
           'F="RETURN X*2+1"\nT=0\nFOR I=1 TO 200:\n    T=T+F(X=I)\nPRINT T\n',
           "10 DEF FNA(X)=X*2+1\n20 T=0:FOR I=1 TO 200:T=T+FNA(I):NEXT:PRINT T\n", False),
    "sieve500": ("the Byte sieve over 500 flags, once",
              "N=500\nF=[1]*(N+1)\nC=0\nFOR I=0 TO N:\n    IF F[I]==1:\n        P=I+I+3\n        K=I+P\n"
              "        WHILE K<=N:\n            F[K]=0\n            K=K+P\n        C=C+1\nPRINT C\n",
              "10 N=500:DIM F(N):C=0\n20 FOR I=0 TO N:F(I)=1:NEXT\n30 FOR I=0 TO N\n40 IF F(I)=0 THEN 90\n"
              "50 P=I+I+3:K=I+P\n60 IF K>N THEN 80\n70 F(K)=0:K=K+P:GOTO 60\n80 C=C+1\n90 NEXT:PRINT C\n",
              False),
    "array": ("read and write list elements, 300 rounds",
              "L=[0]*20\nS=0\nFOR I=0 TO 299:\n    J=I%20\n    L[J]=L[J]+I\n    S=S+L[J]\nPRINT S\n",
              "10 DIM L(19):S=0:FOR I=0 TO 299\n20 J=I-INT(I/20)*20\n30 L(J)=L(J)+I:S=S+L(J)\n40 NEXT:PRINT S\n",
              False),
    "concat": ("a string grown a character at a time, 60 rounds",
               'A=""\nFOR I=1 TO 60:\n    A=A+"X"\nPRINT LEN(A)\n',
               '10 A$="":FOR I=1 TO 60:A$=A$+"X":NEXT:PRINT LEN(A$)\n', False),
    "chars": ("the characters of a string compared one by one, 5 x 40",
              'S="THE QUICK BROWN FOX JUMPS OVER A LAZY DOG"\nC=0\nFOR N=1 TO 5:\n'
              '    FOR I=0 TO LEN(S)-1:\n        IF S[I]=="O":\n            C=C+1\nPRINT C\n',
              '10 S$="THE QUICK BROWN FOX JUMPS OVER A LAZY DOG":C=0\n20 FOR N=1 TO 5:FOR I=1 TO LEN(S$)\n'
              '30 IF MID$(S$,I,1)="O" THEN C=C+1\n40 NEXT:NEXT:PRINT C\n', False),
    "float": ("float arithmetic with a square root, 100 rounds",
              "S=0.0\nFOR I=1 TO 100:\n    S=S+SQRT(I)*1.5\nPRINT S\n",
              "10 S=0:FOR I=1 TO 100:S=S+SQR(I)*1.5:NEXT:PRINT S\n", True),
}


def _trunc(a, b):
    q = abs(a) // abs(b)
    return q if (a < 0) == (b < 0) else -q


def _mandel():
    z, f, out = ".,'~=+:;*%&$OXB#", 50, ""
    for y in range(-12, 13):
        for x in range(-49, 30):
            c = _trunc(x * 229, 100)
            d = _trunc(y * 416, 100)
            a, b, i = c, d, 0
            while True:
                q = _trunc(b, f)
                s = b - q * f
                t = _trunc(a * a - b * b, f) + c
                b = 2 * (a * q + _trunc(a * s, f)) + d
                a = t
                if _trunc(a, f) ** 2 + _trunc(b, f) ** 2 >= 5:
                    out += z[i]
                    break
                i += 1
                if i == 16:
                    break
    return out


_PRIMES = [n for n in range(1, 1000) if all(n % k for k in range(2, n))]

# The five regular benchmarks. name: (what, Admiral, BASIC V2, what it must
# print without its blanks, the cycles of `int` (6502 build) and of the Apple
# II's Integer BASIC on the same listing — Applets/Int/Docs/Int.md, 2026-12).
#
# Changed from the .int listing only where the language says so. BASIC V2: an
# integer array for the sieve's flags (8191 floats do not fit), INT() around a
# quotient. Admiral: blocks for the GOTOs; Fibo as the recursive function it
# has (the listing's own stack of N and R is BASIC's way of having one).
# Neither has a division that truncates — Admiral's floors, INT() floors — and
# the Mandelbrot needs one for its picture: `(V + (V<0)*49) / 50` in both.
# `nrlsum` is Noel's own listing, a plain sum: `int` splits it in thousands
# and units because its numbers end at 32767.
SAMPLES = {
    "sieve": ("the Byte sieve: 8191 flags, 10 iterations",
              "SIZE=8191\nFLAGS=[1]*8192\nPRINT \"10 ITERATIONS\"\nFOR ITER=1 TO 10:\n    COUNT=0\n"
              "    FOR I=1 TO SIZE:\n        FLAGS[I]=1\n    FOR I=1 TO SIZE:\n        IF FLAGS[I]<>0:\n"
              "            PRIME=I+I+1\n            K=I+PRIME\n            WHILE K<=SIZE:\n"
              "                FLAGS[K]=0\n                K=K+PRIME\n            COUNT=COUNT+1\n"
              "PRINT\nPRINT COUNT,\" PRIMES\"\n",
              "3 SIZE=8191\n4 DIM FLAGS%(8191)\n5 PRINT \"10 ITERATIONS\"\n6 FOR ITER=1 TO 10\n7 COUNT=0\n"
              "8 FOR I=1 TO SIZE\n9 FLAGS%(I)=1\n10 NEXT I\n11 FOR I=1 TO SIZE\n12 IF FLAGS%(I)=0 THEN 20\n"
              "13 PRIME=I+I+1\n14 K=I+PRIME\n15 IF K>SIZE THEN 19\n16 FLAGS%(K)=0\n17 K=K+PRIME\n18 GOTO 15\n"
              "19 COUNT=COUNT+1\n20 NEXT I\n21 NEXT ITER\n22 PRINT\n23 PRINT COUNT;\" PRIMES\"\n24 END\n",
              "10ITERATIONS1899PRIMES", 352_799_083, 2_634_771_990),
    "sievev": ("the Byte sieve with the two flag values in variables (one object each)",
              "SIZE=8191\nON=1\nOFF=0\nFLAGS=[ON]*8192\nPRINT \"10 ITERATIONS\"\nFOR ITER=1 TO 10:\n    COUNT=0\n"
              "    FOR I=1 TO SIZE:\n        FLAGS[I]=ON\n    FOR I=1 TO SIZE:\n        IF FLAGS[I]<>0:\n"
              "            PRIME=I+I+1\n            K=I+PRIME\n            WHILE K<=SIZE:\n"
              "                FLAGS[K]=OFF\n                K=K+PRIME\n            COUNT=COUNT+1\n"
              "PRINT\nPRINT COUNT,\" PRIMES\"\n",
              "3 SIZE=8191\n4 DIM FLAGS%(8191)\n5 PRINT \"10 ITERATIONS\"\n6 FOR ITER=1 TO 10\n7 COUNT=0\n"
              "8 FOR I=1 TO SIZE\n9 FLAGS%(I)=1\n10 NEXT I\n11 FOR I=1 TO SIZE\n12 IF FLAGS%(I)=0 THEN 20\n"
              "13 PRIME=I+I+1\n14 K=I+PRIME\n15 IF K>SIZE THEN 19\n16 FLAGS%(K)=0\n17 K=K+PRIME\n18 GOTO 15\n"
              "19 COUNT=COUNT+1\n20 NEXT I\n21 NEXT ITER\n22 PRINT\n23 PRINT COUNT;\" PRIMES\"\n24 END\n",
              "10ITERATIONS1899PRIMES", 352_799_083, 2_634_771_990),
    "fibo": ("Fibo(16) by recursion, 3193 calls",
             "FIBO=\"IF N<2: RETURN N\\NRETURN FIBO(N=N-1)+FIBO(N=N-2)\"\nPRINT \"FIBO (16) =\",FIBO(N=16)\n",
             "150 DIM S(16)\n160 DIM T(16)\n170 P=0\n180 N=16\n190 GOSUB 300\n200 PRINT \"FIBO (16) = \";R\n210 END\n"
             "300 IF N>1 THEN 330\n310 R=N\n320 RETURN\n330 P=P+1\n340 S(P)=N\n350 N=N-1\n360 GOSUB 300\n"
             "370 T(P)=R\n380 N=S(P)-2\n390 GOSUB 300\n400 R=T(P)+R\n410 P=P-1\n420 RETURN\n",
             "FIBO(16)=987", 7_655_163, 39_709_693),
    "mandel": ("the integer Mandelbrot, 79 x 25, 13 396 steps",
               "Z=\".,'~=+:;*%&$OXB#\"\nF=50\nFOR Y=-12 TO 12:\n    FOR X=-49 TO 29:\n"
               "        C=(X*229+(X<0)*99)/100\n        D=(Y*416+(Y<0)*99)/100\n        A=C\n        B=D\n        I=0\n"
               "        WHILE I<16:\n            Q=(B+(B<0)*49)/F\n            S=B-Q*F\n            T=A*A-B*B\n"
               "            T=(T+(T<0)*49)/F+C\n            U=A*S\n            B=2*(A*Q+(U+(U<0)*49)/F)+D\n"
               "            A=T\n            P=(A+(A<0)*49)/F\n            Q=(B+(B<0)*49)/F\n"
               "            IF P*P+Q*Q>=5: BREAK\n            I=I+1\n"
               "        IF I<16:\n            PRINT Z[I],\n        ELSE:\n            PRINT \" \",\n    PRINT\n",
               "150 Z$=\".,'~=+:;*%&$OXB#\"\n160 F=50\n170 FOR Y=-12 TO 12\n180 FOR X=-49 TO 29\n"
               "190 C=INT((X*229-(X<0)*99)/100)\n200 D=INT((Y*416-(Y<0)*99)/100)\n210 A=C\n220 B=D\n230 I=0\n"
               "240 Q=INT((B-(B<0)*49)/F)\n250 S=B-Q*F\n260 T=A*A-B*B:T=INT((T-(T<0)*49)/F)+C\n"
               "270 U=A*S:B=2*(A*Q+INT((U-(U<0)*49)/F))+D\n280 A=T\n290 P=INT((A-(A<0)*49)/F)\n"
               "300 Q=INT((B-(B<0)*49)/F)\n310 IF P*P+Q*Q>=5 THEN 360\n320 I=I+1\n330 IF I<16 THEN 240\n"
               "340 PRINT \" \";\n350 GOTO 370\n360 PRINT MID$(Z$,I+1,1);\n370 NEXT X\n380 PRINT\n390 NEXT Y\n400 END\n",
               _mandel(), 127_543_411, 709_307_603),
    "nrl": ("Noel's loop test as `int` has it: thousands and units",
            "FOR I=1 TO 10:\n    H=0\n    L=0\n    FOR J=1 TO 1000:\n        L=L+J\n        IF L>=1000:\n"
            "            H=H+1\n            L=L-1000\n    PRINT \".\",\nPRINT H,\nIF L<100: PRINT \"0\",\n"
            "IF L<10: PRINT \"0\",\nPRINT L\n",
            "10 FOR I=1 TO 10\n20 H=0\n25 L=0\n30 FOR J=1 TO 1000\n40 L=L+J\n42 IF L<1000 THEN 50\n44 H=H+1\n"
            "46 L=L-1000\n50 NEXT J\n60 PRINT \".\";\n70 NEXT I\n80 PRINT H;\n82 IF L<100 THEN PRINT \"0\";\n"
            "84 IF L<10 THEN PRINT \"0\";\n86 PRINT L\n90 END\n",
            "." * 10 + "500500", 13_541_899, 73_218_270),
    "nrlsum": ("Noel's loop test as he wrote it: ten sums of 1..1000",
               "FOR I=1 TO 10:\n    S=0\n    FOR J=1 TO 1000:\n        S=S+J\n    PRINT \".\",\nPRINT S\n",
               "10 FOR I=1 TO 10\n20 S=0\n30 FOR J=1 TO 1000\n40 S=S+J\n50 NEXT J\n60 PRINT \".\";\n70 NEXT I\n"
               "80 PRINT S\n",
               "." * 10 + "500500", None, None),
    "crunch": ("the Interface Age cruncher: N to 1000, 60 195 trials",
               "PRINT \"STARTING:\"\nFOR N=1 TO 1000:\n    P=1\n    FOR K=2 TO 500:\n        L=N/K\n"
               "        IF L==0: BREAK\n        IF L==1: CONTINUE\n        IF N>L*K: CONTINUE\n"
               "        IF N==L*K:\n            P=0\n            BREAK\n    IF P==1: PRINT N,\" \",\n"
               "PRINT\nPRINT \"FINISHED.\"\n",
               "130 PRINT \"STARTING:\"\n140 FOR N=1 TO 1000\n150 FOR K=2 TO 500\n160 L=INT(N/K)\n"
               "180 IF L=0 THEN 230\n190 IF L=1 THEN 220\n200 IF N>L*K THEN 220\n210 IF N=L*K THEN 240\n"
               "220 NEXT K\n230 PRINT N;\" \";\n240 NEXT N\n250 PRINT\n260 PRINT \"FINISHED.\"\n270 END\n",
               "STARTING:" + "".join(map(str, _PRIMES)) + "FINISHED.", 144_327_412, 642_293_048),
}

SCREEN = 0x0400
LIMIT = 2_000_000_000       # instructions


def shown(out) -> str:
    """The captured output for a reader: line ends as ` / `."""
    return " / ".join("".join(chr(c) if 32 <= c < 127 else "" for c in line).strip()
                      for line in bytes(out).split(b"\r")).strip(" /")


def solid(out) -> str:
    """What was printed without blanks and control codes: what is compared."""
    return "".join(chr(c) for c in out if 32 < c < 127)


# --------------------------------------------------------------- Admiral

def run_admiral(build: Path, src: str, roms: bool, screen: bool):
    mpu = MPU()
    mpu.sp = 0xFF
    _load_prg(mpu, build / "admiral.prg")
    h = Harness(mpu=mpu, sym=_load_symbols(build / "admiral.vs"))
    if roms:                    # conftest's `hfp`: the heap between the two ROM images
        load_basic_rom(mpu)
        load_kernal_rom(mpu)
        _boot(h, heap_base=0xC000)
        h.write_word(NEXT_HANDLE_ZP, 0xE000)
        h.handle_top = 0xE000
    else:
        _boot(h)
    m = mpu.memory
    for i in range(1000):
        m[SCREEN + i] = 0x20
    h.rs_push(place_str(h, h.scratch, list(src.encode("ascii"))))
    m[0x100 + mpu.sp] = 0xFF
    mpu.sp -= 1
    m[0x100 + mpu.sp] = 0xFE
    mpu.sp -= 1
    mpu.pc = h.sym["parser_eval"]
    err = h.sym["error_handler"]
    put = h.sym["screen_put_char"]      # every byte of text to the screen passes here, in A
    if not screen:
        m[put] = 0x60                   # rts
    out = bytearray()
    c0 = mpu.processorCycles
    step = mpu.step
    for _ in range(LIMIT):
        pc = mpu.pc
        if pc == put:
            out.append(mpu.a)
        elif pc == 0xFFFF:
            break
        elif pc == err:
            return None, "?ERR %02X" % m[0x27]
        step()
    else:
        return None, "did not finish"
    return mpu.processorCycles - c0, out


# --------------------------------------------------------------- BASIC V2

def basic_keywords(m):
    """The ROM's own keyword table ($A09E): the last letter has bit 7 set."""
    out, a, word = [], 0xA09E, ""
    while m[a]:
        word += chr(m[a] & 0x7F)
        if m[a] & 0x80:
            out.append(word)
            word = ""
        a += 1
    return out


def basic_crunch(text: str, kws) -> bytes:
    """One line's text as the ROM's CRUNCH ($A579) would store it."""
    out, i, quote, literal = bytearray(), 0, False, None
    while i < len(text):
        ch = text[i]
        if quote or literal is not None and ch != literal:
            out.append(ord(ch))
            quote ^= ch == '"'
            i += 1
            continue
        literal = None
        if ch == '"':
            quote = True
        elif ch == "?":
            out.append(0x99)
            i += 1
            continue
        elif ch not in " 0123456789:;":
            for t, kw in enumerate(kws):
                if text.startswith(kw, i):
                    out.append(0x80 + t)
                    i += len(kw)
                    if kw == "REM":
                        literal = "\0"      # to the end of the line
                    elif kw == "DATA":
                        literal = ":"
                    break
            else:
                out.append(ord(ch))
                i += 1
            continue
        out.append(ord(ch))
        i += 1
    return bytes(out)


def basic_image(src: str, kws, base=0x0801) -> bytes:
    img = bytearray()
    for line in src.strip().split("\n"):
        num, text = line.split(" ", 1)
        body = basic_crunch(text, kws) + b"\0"
        nxt = base + len(img) + 4 + len(body)
        img += bytes([nxt & 0xFF, nxt >> 8, int(num) & 0xFF, int(num) >> 8]) + body
    return bytes(img) + b"\0\0"


TRAP = 0xC0F0
READY = 0xA474              # the direct-mode loop: the program has ended
ERROR = 0xA437              # X = the error number
CHROUT = 0xFFD2             # A = the byte


def _stub(mpu, addrs, jump=None):
    m, a = mpu.memory, 0xC000
    for t in addrs:
        m[a:a + 3] = [0x20, t & 0xFF, t >> 8]
        a += 3
    t = jump or TRAP
    m[a:a + 3] = [0x4C, t & 0xFF, t >> 8]
    mpu.pc = 0xC000


def run_basic(src: str, screen: bool):
    mpu = MPU()
    mpu.sp = 0xFF
    m = mpu.memory
    load_basic_rom(mpu)
    load_kernal_rom(mpu)
    kws = basic_keywords(m)
    # What RAMTAS ($FD50) leaves behind (its memory test would walk into the
    # ROM images here): the limits of BASIC's memory, the screen's page.
    m[0x0281], m[0x0282] = 0x00, 0x08
    m[0x0283], m[0x0284] = 0x00, 0xA0
    m[0x0288] = 0x04
    m[0x02A6] = 1               # PAL
    # IOINIT, RESTOR (the $0314 vectors), the screen editor (CINT without its
    # wait for the raster), then BASIC's cold start: vectors, zero page, banner + NEW.
    _stub(mpu, [0xFDA3, 0xFD15, 0xE518, 0xE453, 0xE3BF, 0xE422])
    step = mpu.step
    for _ in range(2_000_000):
        if mpu.pc == TRAP:
            break
        step()
    else:
        raise SystemExit("BASIC did not start")
    img = basic_image(src, kws)
    m[0x0801:0x0801 + len(img)] = list(img)
    end = 0x0801 + len(img)
    m[0x2D], m[0x2E] = end & 0xFF, end >> 8         # VARTAB
    for i in range(1000):
        m[SCREEN + i] = 0x20
    _stub(mpu, [0xA659], jump=0xA7AE)               # RUN: CLR + the text pointer, then NEWSTT
    if not screen:
        m[0xC0F8], m[0xC0F9] = 0x18, 0x60           # CHROUT's vector to clc / rts (carry = an I/O error)
        m[0x0326], m[0x0327] = 0xF8, 0xC0
    out = bytearray()
    c0 = mpu.processorCycles
    for _ in range(LIMIT):
        pc = mpu.pc
        if pc == CHROUT:
            out.append(mpu.a)
        elif pc == READY:
            break
        elif pc == ERROR:
            return None, "?ERROR %d IN %d" % (mpu.x, m[0x39] | m[0x3A] << 8)
        step()
    else:
        return None, "did not finish"
    return mpu.processorCycles - c0, out


# --------------------------------------------------------------- report

def one(job):
    name, build, screen = job
    if name in SAMPLES:
        what, adm, bas, want, c_int, c_apple = SAMPLES[name]
        roms = False
    else:
        what, adm, bas, roms = BENCH[name]
        want = c_int = c_apple = None
    ca, ta = run_admiral(Path(build), adm, roms, screen)
    cb, tb = run_basic(bas, screen)
    return name, what, ca, ta, cb, tb, want, c_int, c_apple


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("names", nargs="*", help="benchmarks to run (default: both sets)")
    ap.add_argument("--set", choices=["samples", "micro"], help="one of the two sets")
    ap.add_argument("--build", default=str(ROOT / "build"), help="directory with admiral.prg + admiral.vs")
    ap.add_argument("--show", action="store_true", help="print what each program wrote")
    ap.add_argument("--list", action="store_true", help="print the sources and exit")
    ap.add_argument("--screen", action="store_true", help="let the text screen's code run too")
    ap.add_argument("-j", type=int, default=os.cpu_count() or 1, help="processes (default: all cores)")
    a = ap.parse_args()
    names = a.names or [n for n in list(SAMPLES) + list(BENCH)
                        if a.set is None or (n in SAMPLES) == (a.set == "samples")]
    for n in names:
        if n not in SAMPLES and n not in BENCH:
            raise SystemExit("no benchmark named %s" % n)
    if a.list:
        for n in names:
            e = SAMPLES.get(n) or BENCH[n]
            print("== %s: %s\n-- Admiral\n%s-- BASIC V2\n%s" % (n, e[0], e[1], e[2]))
        return
    jobs = [(n, a.build, a.screen) for n in names]
    with ProcessPoolExecutor(max(1, min(a.j, len(jobs)))) as ex:
        res = list(ex.map(one, jobs))
    print("%-7s %13s %13s %7s %13s %7s  %s" % ("bench", "Admiral", "BASIC V2", "A / V2", "int", "A / int", "what"))
    bad = 0
    for name, what, ca, ta, cb, tb, want, c_int, _ in res:
        if ca is None or cb is None:
            print("%-7s %13s %13s  %s" % (name, ca if ca else ta, cb if cb else tb, what))
            bad += 1
            continue
        note = ""
        if solid(ta) != solid(tb):
            note = "  ** the two printed different things"
        elif want is not None and solid(ta) != want:
            note = "  ** not the listing's output"
        bad += bool(note)
        print("%-7s %13s %13s %6.2fx %13s %7s  %s%s" % (
            name, format(ca, ","), format(cb, ","), ca / cb,
            format(c_int, ",") if c_int else "", "%.1fx" % (ca / c_int) if c_int else "", what, note))
        if a.show or note:
            print("        Admiral: %s\n        BASIC:   %s" % (shown(ta)[:400], shown(tb)[:400]))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
