#!/usr/bin/env python3
"""Cycle profiler for the Admiral64 kernel (py65).

Runs a fixed set of small benchmark programs through `parser_eval` on the
built kernel and reports, per program: total cycles, the number of V4' frames
built (entries of `preamble`) and their share of the run time, GC runs, and
the handle slots carved.

    .venv/bin/python3 tools/profile.py                 # the summary table
    .venv/bin/python3 tools/profile.py loop vars       # only these programs
    .venv/bin/python3 tools/profile.py --frames        # + who builds the frames
    .venv/bin/python3 tools/profile.py --routines      # + inclusive cycles per routine
    .venv/bin/python3 tools/profile.py --save base.json
    .venv/bin/python3 tools/profile.py --compare base.json
    .venv/bin/python3 tools/profile.py --build DIR     # another build (prg + vs)

`make profile` runs the summary. A frame costs FRAME_CYCLES (preamble +
postamble); the share printed is frames * FRAME_CYCLES / total.
"""
import argparse
import bisect
import collections
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))

from py65.devices.mpu6502 import MPU  # noqa: E402
from conftest import Harness, _load_prg, _load_symbols, _boot  # noqa: E402
from test_str import place_str  # noqa: E402

FRAME_CYCLES = 680          # measured 2026-12: preamble 366 + postamble 316 (one RS arg)

PROGS = {
    "loop": 'S=0\nFOR I=0 TO 149:\n    IF I%3==0:\n        S=S+I*2\n    ELSE:\n        S=S-1\nPRINT S\n',
    "vars": 'A=1\nB=2\nC=3\nD=4\nE=5\nG=6\nH=7\nK=8\nM=9\nP=10\nQ=11\nR=12\nT=0\nI=0\nWHILE I<120:\n    T=T+A*B+C-D+E*G-H+K\n    R=M+P*Q\n    I=I+1\nPRINT T,R\n',
    "func": 'K=3\nB=7\nF="Y=X*K+B\\nRETURN Y-K"\nG="RETURN F(X=N)+F(X=N+1)"\nT=0\nFOR I=0 TO 39:\n    T=T+G(N=I)\nPRINT T\n',
    "attr": 'O=["V":1,"W":2,"N":0]\nS=0\nI=0\nWHILE I<100:\n    S=S+O.V+O.W\n    O.N=I\n    I+=1\nPRINT S,O.N\n',
    "sub": 'L=[1,2,3,4]\nD=["A":1,"B":2]\nS=0\nI=0\nWHILE I<100:\n    S=S+L[1]+D["A"]\n    L[2]=I\n    I+=1\nPRINT S,L\n',
    "call0": 'F="RETURN 1"\nT=0\nI=0\nWHILE I<100:\n    T=T+F()\n    I+=1\nPRINT T\n',
    "call2": 'F="RETURN X+Y"\nT=0\nI=0\nWHILE I<100:\n    T=T+F(X=I,Y=1)\n    I+=1\nPRINT T\n',
    # Names of several letters, a builtin and a user function: what the keyword
    # scan and the builtin table cost (the programs above use one-letter names).
    "names": 'TOTAL=0\nCOUNT=0\nLIMIT=100\nTEXT="HELLO"\nADDER="RETURN LEFT+RIGHT"\nWHILE COUNT<LIMIT:\n'
             '    IF COUNT%3==0:\n        TOTAL=ADDER(LEFT=TOTAL,RIGHT=LEN(TEXT))\n'
             '    ELSE:\n        TOTAL=TOTAL+ORD(TEXT[0])-COUNT\n    COUNT=COUNT+1\nPRINT TOTAL\n',
    # The builtins themselves: what the programs above hardly touch.
    # The counting loop, and FOR over a list: the target's binding.
    "count": 'X=0\nFOR I=0 TO 199:\n    X=I\nFOR J=10 TO 2 STEP -2:\n    X=X+J\nL=[0]*200\nFOR K IN L:\n    X=K\nPRINT X\n',
    # STR / PRINT of containers.
    "render": 'L=[]\nFOR I=0 TO 39: L.APPEND(I)\nD=["A":1,"B":[1,2],"C":(3,"X")]\nI=0\nWHILE I<4:\n    S=STR(L)\n    T=STR(D)\n    I+=1\n'
              'PRINT L\nPRINT D,LEN(S),LEN(T)\n',
    # The lazy targets (assign.asm): `op=` on an element and an attribute,
    # a pattern, a comma tuple as a value.
    "target": 'L=[1,2,3,4]\nO=["V":1]\nA=1\nB=2\nI=0\nWHILE I<60:\n    L[2]+=I\n    O.V+=1\n'
              '    A,B=B,A+B\n    T=A,L[0]\n    I+=1\nPRINT L[2],O.V,T\n',
    # Membership: a list of numbers, a list of strings, a dict, a string.
    "member": 'L=[]\nFOR I=0 TO 39: L.APPEND(I)\nW=["AB","CD","EF","GH"]\nD=["A":1,"B":2]\nN=0\nI=0\nWHILE I<40:\n'
              '    IF I IN L:\n        N+=1\n    IF "GH" IN W:\n        N+=1\n    IF "B" IN D:\n        N+=1\n'
              '    IF "LL" IN "HELLO":\n        N+=1\n    I+=1\nPRINT N\n',
    # Calls of the small builtins and the list methods.
    "bcall": 'L=[]\nS="HELLO"\nN=0\nI=0\nWHILE I<60:\n    N=N+LEN(S)+ORD("A")+ABS(I)\n    C=CHR(65)\n'
             '    POKE(1024,PEEK(1025))\n    L.APPEND(I)\n    I+=1\nWHILE LEN(L)>0:\n    N=N+L.POP()\nPRINT N,TYPE(C)\n',
    # The string methods.
    "strm": 'S="ALPHA,BETA,GAMMA,DELTA"\nN=0\nI=0\nWHILE I<20:\n    P=S.SPLIT(",")\n    N=N+LEN(P)+S.FIND("GAMMA")\n'
            '    R=S.REPLACE(",","; ")\n    IF S.STARTSWITH("ALPHA") AND S.ENDSWITH("DELTA"):\n        N+=1\n'
            '    N=N+LEN(R)+LEN("A B  C".SPLIT())\n    I+=1\nPRINT N\n',
}

# Routines whose inclusive cycles --routines reports (those that exist).
ROUTINES = [
    "expression", "expr_inner", "nud_int", "nud_name", "int_parse_dec", "alloc", "alloc_inline_int",
    "int_enter2", "int_add", "int_mul", "val_cmp", "led_plus", "led_star", "led_lt", "led_eq",
    "led_assign", "led_augass", "led_dot", "led_lbrack", "led_lparen", "alloc_ref", "alloc_sub",
    "eval_top", "_nn_lazy", "assign", "sub_write", "dict_set", "scope_find", "scope_push_child",
    "heap_realloc", "lexer_get_token_as_string", "lexer_save", "lexer_restore", "lexer_init",
    "stmt_expression", "stmt_if", "stmt_while", "stmt_for", "stmt_return", "parser_suite",
    "gc_mark", "gc_sweep",
]


def boot(build: Path) -> Harness:
    mpu = MPU()
    mpu.sp = 0xFF
    _load_prg(mpu, build / "admiral.prg")
    h = Harness(mpu=mpu, sym=_load_symbols(build / "admiral.vs"))
    _boot(h)
    return h


def run(build: Path, name: str, want_frames: bool, want_routines: bool) -> dict:
    h = boot(build)
    sym, mpu = h.sym, h.mpu
    m = mpu.memory
    h.rs_push(place_str(h, h.scratch, list(PROGS[name].encode("ascii"))))
    m[0x100 + mpu.sp] = 0xFF
    mpu.sp -= 1
    m[0x100 + mpu.sp] = 0xFE
    mpu.sp -= 1
    mpu.pc = sym["parser_eval"]

    pre = sym["preamble"]
    gcm = sym["gc_mark"]
    err = sym["error_handler"]
    # (ARGC is an operand cell inside _preamble_call, not a routine.)
    glob = sorted((a, n) for n, a in sym.items()
                  if 0x0801 <= a < 0x8000 and not n.startswith("_") and n != "ARGC")
    ga = [a for a, _ in glob]
    watch = {sym[n]: n for n in ROUTINES if n in sym} if want_routines else {}
    who = collections.Counter()
    incl = collections.Counter()
    calls = collections.Counter()
    active = {}
    frames = gcs = 0
    c0 = mpu.processorCycles
    step = mpu.step
    for _ in range(60_000_000):
        pc = mpu.pc
        if pc == 0xFFFF:
            break
        if pc == pre:
            frames += 1
            if want_frames:
                sp = mpu.sp
                owner = "?"
                for _k in range(3):
                    ret = m[0x101 + sp] | m[0x102 + sp] << 8
                    owner = glob[bisect.bisect_right(ga, ret) - 1][1]
                    if not owner.startswith("preamble"):
                        break
                    sp += 2
                who[owner] += 1
        elif pc == gcm:
            gcs += 1
        elif pc == err:
            raise SystemExit("%s: panic $%02X" % (name, m[0x27]))
        if watch:
            n = watch.get(pc)
            if n and n not in active:
                active[n] = (mpu.sp, mpu.processorCycles)
                calls[n] += 1
            step()
            if active:
                for n in list(active):
                    sp0, cy0 = active[n]
                    if mpu.sp > sp0:
                        incl[n] += mpu.processorCycles - cy0
                        del active[n]
        else:
            step()
    else:
        raise SystemExit("%s: did not finish" % name)
    total = mpu.processorCycles - c0
    nh = sym.get("NEXT_HANDLE", 0x20)
    return {
        "cycles": total,
        "frames": frames,
        "gc": gcs,
        "handles": (h.handle_top - (m[nh] | m[nh + 1] << 8)) // 8,
        "who": dict(who.most_common(16)),
        "incl": {n: [incl[n], calls[n]] for n in ROUTINES if calls[n]},
    }


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("progs", nargs="*", help="programs to run (default: all)")
    ap.add_argument("--build", default=str(ROOT / "build"), help="directory with admiral.prg + admiral.vs")
    ap.add_argument("--frames", action="store_true", help="list the routines that build the frames")
    ap.add_argument("--routines", action="store_true", help="inclusive cycles of the watched routines")
    ap.add_argument("--save", help="write the results as JSON")
    ap.add_argument("--compare", help="JSON from an earlier --save: print the change against it")
    a = ap.parse_args()

    build = Path(a.build)
    prg = (build / "admiral.prg").read_bytes()
    top = (prg[0] | prg[1] << 8) + len(prg) - 2
    base = json.loads(Path(a.compare).read_text()) if a.compare else None
    res = {"_prg": len(prg)}
    # The heap's floor is the first byte above the kernel (HEAP_BASE_DEFAULT =
    # kernel_end, admiral.asm): no page rounding, a byte saved is a byte of heap.
    print("kernel %d bytes, heap from $%04X" % (len(prg), top))
    if base:
        print("against %s: kernel %+d bytes" % (a.compare, len(prg) - base["_prg"]))
    print("%-6s %11s %7s %7s %3s %5s%s" % ("prog", "cycles", "frames", "frame%", "gc", "hndl",
                                         "   d-cycles    d%  d-frames" if base else ""))
    for name in a.progs or list(PROGS):
        r = run(build, name, a.frames, a.routines)
        res[name] = r
        line = "%-6s %11d %7d %6.1f%% %3d %5d" % (
            name, r["cycles"], r["frames"], 100.0 * FRAME_CYCLES * r["frames"] / r["cycles"], r["gc"], r["handles"])
        if base and name in base:
            b = base[name]
            line += " %+10d %+5.1f%% %+8d" % (
                r["cycles"] - b["cycles"], 100.0 * (r["cycles"] - b["cycles"]) / b["cycles"], r["frames"] - b["frames"])
        print(line)
        if a.frames:
            print("       frames by: " + ", ".join("%s %d" % kv for kv in r["who"].items()))
        if a.routines:
            for n, (cy, k) in r["incl"].items():
                print("       %-26s %9d %5.1f%%  calls %5d  avg %6.0f" % (n, cy, 100.0 * cy / r["cycles"], k, cy / k))
        sys.stdout.flush()
    if a.save:
        Path(a.save).write_text(json.dumps(res, indent=1))


if __name__ == "__main__":
    main()
