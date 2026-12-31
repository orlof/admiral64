"""Five sample programs of the disk in BASIC V2, Integer BASIC and Admiral, without and with the fast math module.
V2 and Admiral are run in the emulator with the screen on, times without loading; the time of Admiral is the median. Integer BASIC is int from the
6502BIOS repository: the cycles of its 6502 build (Applets/Int/Docs/Int.md) are converted to seconds, it is not run on a C64."""
import concurrent.futures as cf, pathlib, statistics, sys, tempfile
B = pathlib.Path(__file__).parent; sys.path.insert(0, str(B.parent / "tools"))
import makedisk, run

NAMES = ["sieve", "mandelbrot", "fibo", "nrl", "neuron"]
# neuron is missing: int has no floats and no exp function
INT = {"sieve": 352_799_083, "mandelbrot": 127_543_411, "fibo": 7_655_163, "nrl": 13_541_899}
# Cycles per second left for a program: 985248, of which the VIC and the Kernal interrupt take about 7 %. Measured with V2 programs whose pure
# cycles are known: nrl 37616177 / 40.9 s and fibo 55338912 / 60.4 s.
FREE = 917_000
SHIFTS = range(0, 256, 37)      # bytes in the heap before the program: the time depends on whether a loop falls on a page boundary
SAME = {"mandelbrot": ("range(-49, 29, 2)", "range(-49, 30)")}     # 79 columns as in the others, on the disk every other one
END = 'T=TI:OPEN2,8,2,"OUT,S,W":PRINT#2,T:PRINT#2,%s:CLOSE2:POKE55295,0:END'
# (program, variable of the result, correct result). TI$ is reset so that the measurement does not make a new variable before the program.
BAS = {
    "sieve": ('''3 SIZE=8191
4 DIM FLAGS%(8191)
5 PRINT "10 ITERATIONS"
6 FOR ITER=1 TO 10
7 COUNT=0
8 FOR I=1 TO SIZE
9 FLAGS%(I)=1
10 NEXT I
11 FOR I=1 TO SIZE
12 IF FLAGS%(I)=0 THEN 20
13 PRIME=I+I+1
14 K=I+PRIME
15 IF K>SIZE THEN 19
16 FLAGS%(K)=0
17 K=K+PRIME
18 GOTO 15
19 COUNT=COUNT+1
20 NEXT I
21 NEXT ITER
22 PRINT
23 PRINT COUNT;" PRIMES"
''', "COUNT", "1899"),
    "mandelbrot": ('''150 Z$=".,'~=+:;*%&$OXB#"
160 F=50
170 FOR Y=-12 TO 12
180 FOR X=-49 TO 29
190 C=INT((X*229-(X<0)*99)/100)
200 D=INT((Y*416-(Y<0)*99)/100)
210 A=C
220 B=D
230 I=0
240 Q=INT((B-(B<0)*49)/F)
250 S=B-Q*F
260 T=A*A-B*B:T=INT((T-(T<0)*49)/F)+C
270 U=A*S:B=2*(A*Q+INT((U-(U<0)*49)/F))+D
280 A=T
290 P=INT((A-(A<0)*49)/F)
300 Q=INT((B-(B<0)*49)/F)
310 IF P*P+Q*Q>=5 THEN 360
320 I=I+1
330 IF I<16 THEN 240
340 PRINT " ";
350 GOTO 370
360 PRINT MID$(Z$,I+1,1);
370 NEXT X
380 PRINT
390 NEXT Y
''', "Y", "13"),
    "fibo": ('''150 DIM S(16)
160 DIM T(16)
170 P=0
180 N=16
190 GOSUB 300
200 PRINT "FIBO (16) = ";R
210 GOTO 900
300 IF N>1 THEN 330
310 R=N
320 RETURN
330 P=P+1
340 S(P)=N
350 N=N-1
360 GOSUB 300
370 T(P)=R
380 N=S(P)-2
390 GOSUB 300
400 R=T(P)+R
410 P=P-1
420 RETURN
''', "R", "987"),
    "nrl": ('''10 FOR I=1 TO 10
20 S=0
30 FOR J=1 TO 1000
40 S=S+J
50 NEXT J
60 PRINT ".";
70 NEXT I
80 PRINT S
''', "S", "500500"),
    "neuron": ('''10 PRINT "C64-NEURON"
20 DIM X1(3),X2(3),Y(3)
30 X1(2)=1:X1(3)=1:X2(1)=1:X2(3)=1:Y(3)=1
40 W1=0:W2=0:B=0
50 PRINT "TRAINING"
60 FOR E=0 TO 99
70 IF E-INT(E/10)*10=0 THEN PRINT "ROUND";E
80 FOR I=0 TO 3
90 P=1/(1+EXP(-(X1(I)*W1+X2(I)*W2+B)))
100 D=(Y(I)-P)*0.5
110 W1=W1+D*X1(I)
120 W2=W2+D*X2(I)
130 B=B+D
140 NEXT I
150 NEXT E
160 PRINT "AND-GATE SIMULATION"
170 FOR I=0 TO 3
180 P=1/(1+EXP(-(X1(I)*W1+X2(I)*W2+B)))
190 PRINT X1(I);X2(I);INT(P*100+0.5);"%"
200 NEXT I
''', "INT(P*100+.5)", "89"),
}


def basic(name):
    """(seconds, lines of the screen)"""
    src, var, want = BAS[name]; scr = []
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / f"{name}.bas"; p.write_text(f'1 TI$="000000"\n{src}900 {END % var}\n'.lower())
        t, got = run.run(p, cycles=6_000_000_000, after=lambda f: scr.extend(run.screen(f.parent)))
    assert got == want, (name, got)
    return int(t) / 60, scr


def admiral(name, prg, files, qmath, shift):
    keys = f"zz = bytearray({shift})\n" + ('q = load("qmath")()\n' if qmath else "") + f'p = load("{name}")\ncls(); z = ticks(); p(); print((ticks() - z & 65535) / 60, "sec")\n'
    scr, _ = run.interactive(keys, files, cycles=900_000_000, prg=prg)
    return next(float(x.split()[0]) for x in scr if x.strip().endswith(" sec")), scr


def main():
    with tempfile.TemporaryDirectory() as t, cf.ThreadPoolExecutor(6) as ex:
        t = pathlib.Path(t); d64 = makedisk.make(out=t / "p.d64")
        for n, f in (("loader", "loader"), ("admiral", "loader.admiral"), ("qmath,s", "qmath")): run.sh(run.VICE / "c1541", d64, "-read", n, t / f)
        files = {"qmath": (t / "qmath").read_bytes()}
        for n in NAMES:
            s = (run.ROOT / f"samples/{n}.py").read_text(); a, b = SAME.get(n, ("", "")); assert a in s
            files[n] = s.replace(a, b) if a else s
        v2 = {n: ex.submit(basic, n) for n in NAMES}
        ad = {(n, q): [ex.submit(admiral, n, t / "loader", files, q, k) for k in SHIFTS] for n in NAMES for q in (False, True)}
        secs = {k: sorted(f.result()[0] for f in v) for k, v in ad.items()}
        rows = [(n, v2[n].result()[0], INT[n] / FREE if n in INT else None, *(statistics.median(secs[n, q]) for q in (False, True))) for n in NAMES]
        if "-v" in sys.argv:
            for n in NAMES: print(*[x for f in (v2[n], ad[n, False][0], ad[n, True][0]) for x in f.result()[1] if x.strip()], sep="\n")
    print(f"{'seconds':12}{'BASIC V2':>10}{'Int BASIC':>11}{'Admiral':>10}{'+ qmath':>10}")
    for n, *v in rows: print(f"{n:12}{v[0]:10.1f}{"-" if v[1] is None else f"{v[1]:.1f}":>11}{v[2]:10.1f}{v[3]:10.1f}   range " + ", ".join(f"{secs[n, q][0]:.1f}-{secs[n, q][-1]:.1f}" for q in (False, True)))


if __name__ == "__main__": main()
