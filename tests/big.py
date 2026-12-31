"""Big programs: load(...)() compiles one block at a time and frees the text it has read."""
import concurrent.futures as cf, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

BODY = "".join(f"    c = c + b * {i}\n    if c > {i * 9}: c = c - a\n    print('item', c, end='')\n" for i in range(9))
FUN = "".join(f"def f{i}(a, b):\n    c = a\n{BODY}    return c\n\n" for i in range(100))
LIN = "".join(f"x = {i} + 1\n" for i in range(6000))


def cut(t, kb, sep): return t[:t.rindex(sep, 0, kb * 1024)]


CASES = {"statements 30 kB": ("load('big')()\nprint(x)\n", cut(LIN, 30, "x"), ["2448"]),
         "functions 28 kB": ("load('big')()\n", cut(FUN, 28, "def ") + "print('loaded')\n", ["loaded"]),
         "from a variable 14 kB": ("t = load('big')\nt()\nt()\nprint(x, len(t))\n", cut(LIN, 14, "x"), [f"1188 {len(cut(LIN, 14, 'x'))}"]),
         "replaced functions": ("for i in range(300): \"def f(a):\\n  return [a, 'some long constant text', 1.5]\"()\nprint(f(1))\n", "", ["[1, 'some long constant text', 1.5]"])}


def go(prg, src, text):
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "big.py"; p.write_text(src)
        return run.run(p, prg=prg, files={"big": text}, cycles=3_000_000_000)


def main(prg):
    with cf.ThreadPoolExecutor(3) as ex: got = dict(zip(CASES, ex.map(lambda c: go(prg, *c[:2]), CASES.values())))
    bad = {k: g[-2:] for k, g in got.items() if g != CASES[k][2]}
    return not bad, f"{', '.join(CASES)}, wrong: {bad}"
