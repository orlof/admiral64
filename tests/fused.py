"""Fused opcodes (src/fast*.asm, src/peep.asm) and their versions in the fast math module: random programs on the C64 and in CPython.
The same program is run twice: with the fast math module loaded and without it.
python3 tests/fused.py [SEED] runs one seed."""
import concurrent.futures as cf, math, pathlib, random, sys, tempfile
sys.path[:0] = [str(pathlib.Path(__file__).parent.parent / "tools"), str(pathlib.Path(__file__).parent)]
import makelib, run

INTS = [0, 1, 2, 3, 7, 10, 99, 127, 128, 129, 255, 256, 257, 1000, 4096, 32767, 32768, 40000, 65534, 65535, 65536, 70000]
NUMS = INTS + [-n for n in INTS[1:]] + [0.5, 1.5, -2.25, 100000.0, 0.0]
SMALL = [0, 1, 2, 5, 127, 128, 129, 255, 256, 65535, -1, -2, -128, -129, 65536, 0.5]
VARS = "abcd"
CMP = ["<", ">", "<=", ">=", "==", "!="]


def expr(r, n):
    """Nested expression with small integers: arithmetic, comparisons, conditional expressions and elements."""
    if n == 0 or r.random() < .15: return r.choice([*VARS, *VARS, str(r.choice(SMALL[:9])), str(-r.randrange(1, 130))])
    a, b, t = expr(r, n - 1), expr(r, n - 1), r.randrange(12)
    if t < 6: return f"({a} {r.choice('+-+-*')} {r.choice([b, str(r.choice(SMALL[:9]))])})"
    if t < 8: return f"({a} {r.choice(CMP)} {b})"
    if t == 8: return f"({a} if {b} {r.choice(CMP)} {expr(r, n - 1)} else {expr(r, n - 1)})"
    if t == 9: return f"(({a} {r.choice(CMP)} {b}) {r.choice(['and', 'or'])} {expr(r, n - 1)})"
    if t == 10: return f"[{a}, {b}][{r.choice([0, 1, -1])}]"
    return f"(-{a} {r.choice('+-')} {b})"


def cond(r):
    """Condition that may have arithmetic on both sides. Without parentheses, because then the last opcode is the arithmetic one."""
    e = lambda: r.choice([expr(r, 0), f"{expr(r, 0)} {r.choice('+-*')} {expr(r, 0)}", expr(r, 2)])
    return f"{r.choice(['', '', 'not '])}{e()} {r.choice(CMP)} {e()}"


def block(r, seq):
    """One test: new values for the variables, an expression or a loop and the result. seq = names of the bytearray and the list."""
    v = lambda: r.choice(VARS)
    k = lambda: repr(r.choice(SMALL))
    o = lambda: r.choice([v, v, k])()
    a, b = v(), v(); s = f"a = {r.choice(NUMS)!r}\nb = {r.choice(NUMS)!r}\nc = {r.choice(INTS)}\nd = {r.choice(NUMS)!r}\n"
    if r.random() < .3: s += "c += 1\n" * r.randrange(1, 4)                 # different positions relative to the page
    t = r.randrange(14)
    if t == 0: s += f"x = {o()} {r.choice('+-*')} {o()}\nprint(x)\n"
    elif t == 1: s += f"x = {a} {r.choice('+-*')} {o()} {r.choice('+-')} {k()}\nprint(x)\n"
    elif t == 2: s += f"{a} {r.choice('+-*')}= {o()}\nprint({a})\n"
    elif t == 3:
        q = o(); s += f"if {q} != 0:\n  x = {a} {r.choice(['//', '%', '/'])} {q}\n  print(x)\n"
    elif t == 4: s += f"x = 0\nif {o()} {r.choice(CMP)} {o()}: x = 1\nelse: x = 2\nprint(x, {a} {r.choice(CMP)} {o()})\n"
    elif t == 5: s += f"x = 0\nif {a} {r.choice(CMP)} {o()} {r.choice(['and', 'or'])} not {b} {r.choice(CMP)} {k()}: x = 1\nprint(x, -{a}, -{b} + 1)\n"
    elif t == 6:
        n = r.choice([250, 65530, -5, 0, 65300]); m = r.choice([1, 2, 3]); e = n + r.randrange(20)
        s += f"x = 0\nc = {n}\nwhile c {r.choice(['<', '<=', '!='])} {n + 6 * m}:\n  c += {m}\n  if c == {e}: {r.choice(['continue', 'break', 'pass'])}\n  x += c\nprint(x, c)\n"
    elif t == 7:
        n = r.choice([0, 253, 65530, -4, 65533]); m = r.choice([1, 1, 2, 5, -1, -3, 300])
        e = min(65535, n + m * r.randrange(0, 8))         # range handles only 17-bit numbers
        s += f"x = 0\nfor c in range({n}, {e}, {m}):\n  if c == {n + 2 * m}: {r.choice(['continue', 'break', 'pass'])}\n  x += c\nprint(x, c)\n"
    elif t in (8, 9):
        q = r.choice(seq); i = r.choice([0, 1, 9, 299, 300, -1, -300, -301, 65535]); w = r.choice([0, 1, 200, 255]); s += f"c = {i}\nd = {w}\ntry:\n"
        s += r.choice([f"  {q}[c] = d\n  print({q}[c], {q}[{i}])\n", f"  {q}[c] = {w}\n  x = {q}[c] + 1\n  print(x)\n", f"  d += {q}[c]\n  print(d)\n", f"  if {q}[c]: print(1)\n  else: print(2)\n", f"  {q}[c] += 1\n  print({q}[c])\n"])
        s += "except IndexError: print('index')\nexcept ValueError: print('value')\n"
    elif t > 10:
        s = "".join(f"{x} = {r.choice([0, 1, 2, 3, 7, 10, 99, 127, 128, 200, -1, -5, -128])}\n" for x in VARS)
        if t == 11: s += f"x = 0\nif {cond(r)}: x = 1\nelif {cond(r)} {r.choice(['and', 'or'])} {cond(r)}: x = 2\nprint(x, 5 if {cond(r)} else 6, {cond(r)})\n"
        elif t == 12: s += f"x = 0\nwhile x < {r.choice(VARS)} {r.choice('+-')} {r.randrange(1, 9)}:\n  x += {r.choice([1, 3])}\n  if {cond(r)}: break\n  if x > c + 9: break\nprint(x)\n"
        else: s += f"x = {expr(r, 3)}\nprint(x + 0)\nprint({expr(r, 2)} + 0)\n"
    else: s += f"x = p({a}, {o()})\nprint(x)\nq({b})\nprint(x + 1 if x == {a} else x)\n"
    return s if max(map(len, s.splitlines())) < 180 else block(r, seq)     # the maximum line length is 190


def program(seed):
    """Blocks alternately at top level (globals) and in a function body (locals)."""
    r = random.Random(seed); out = ["g = bytearray(300)\nh = [i for i in range(300)]\ndef p(a, b):\n  if a == b: return a\n  return b - a\ndef q(a): a + 1\n"]
    for i in range(24):
        n = r.randrange(1, 5); body = "".join(block(r, "gh" if i % 2 else "uw") for _ in range(n))
        if i % 2: out.append("if 1:\n" + "".join(f"  {l}\n" for l in body.splitlines()))
        else: out.append(f"def f(u, w):\n" + "".join(f"  {l}\n" for l in body.splitlines()) + "f(g, h)\n")
    return "".join(out)


def close(g, w):
    """The C64 prints floats with nine digits, and the last one can be off by one. Integers are exactly the same."""
    g, w = g.split(), w.split(); num = lambda x: x.lstrip("-")[:1].isdigit() and ("." in x or "e" in x)
    return len(g) == len(w) and all(a == b or num(a) and num(b) and math.isclose(float(a), float(b), rel_tol=1.1e-8) for a, b in zip(g, w))


def one(job):
    import test
    seed, qmath = job; text = program(seed); prg = run.build.build(test=True)[0]; want = run.cpython(text, test.FAST).split("\n")[:-1]
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / f"fused{seed}.py"; p.write_text(("qmath = load('qmath')()\n" if qmath else "") + text + "print(peek(4053) > 47)\n"); got = run.run(p, prg=prg, cycles=1_500_000_000, files={"qmath": makelib.files(prg)["qmath"]})
    bad = [(seed, qmath, i + 1, w, g) for i, (g, w) in enumerate(zip(got + [""] * len(want), want)) if not test.same(g, w) and not close(g, w)]
    if got[len(want):] != [str(qmath)]: bad.append((seed, qmath, "end", got[len(want):][:3]))
    return len(want), bad


def main(seeds=range(6)):
    jobs = [(s, b) for s in seeds for b in (True, False)]
    with cf.ThreadPoolExecutor(6) as ex: res = list(ex.map(one, jobs))
    bad = [b for _, x in res for b in x]
    return not bad, f"{len(jobs)} programs, {sum(n for n, _ in res)} lines, wrong: {bad[:6]}"


if __name__ == "__main__": print(main([int(x) for x in sys.argv[1:]] or range(6)))
