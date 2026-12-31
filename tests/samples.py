"""Runs the sample programs of the disk with load("name")() and compares the output with CPython.
The programs and admiral.prg are read from the disk image build/admiral.d64. Also prints the times."""
import concurrent.futures as cf, math, pathlib, re, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makedisk, run

NAMES = ["crunch", "fibo", "mandelbrot", "neuron", "nrl", "sieve"]
DIR = run.build.ROOT / "samples"


def hamurabi(prg):
    """One game with fixed random numbers and answers. Lines of the output on the C64 and in CPython."""
    text = (DIR / "hamurabi.py").read_text().replace("random()", "rnd()").replace("input(w)", "inp(w)").replace("  cls()\n", "").replace("  def reign():", "  def reign():\n    global p, s, a, y")
    text = """z = [1, 0]
def rnd():
  z[0] = (z[0] * 137 + 31) % 1009
  return z[0] / 1009
def inp(w):
  z[1] += 1
  if z[1] % 7 == 0: q = 99999         # too much: asked again
  elif z[1] % 11 == 0: q = "x"
  elif "BUY" in w: q = s // y // 9 if z[1] % 3 == 0 else 0
  elif "SELL" in w: q = 20
  elif "PEOPLE" in w: q = min(20 * p, s)
  else: q = min(a, 10 * p - 1, 2 * s)
  print(w + str(q))
  return str(q)
""" + text
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "s.py"; p.write_text(text); got = run.run(p, prg=prg, cycles=1_000_000_000)
    return [x.strip() for x in got if x.strip()], [x.strip() for x in run.cpython(text).split("\n") if x.strip()]


def lines(rows):
    """Lines for comparison: without the time measured by neuron."""
    return [re.sub(r"^time [\d.]+ s$", "time", x.strip()) for x in rows if x.strip()]


def go(name, prg, data):
    """Lines of the output and the time in seconds (including reading from the disk and compiling)."""
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "s.py"; p.write_text(f"print(ticks())\nload('{name}')()\nprint(ticks())\n")
        got = run.run(p, prg=prg, cycles=1_000_000_000, files={name: data})
    return got[1:-1], (int(got[-1]) - int(got[0])) % 65536 / 60


def main(prg):
    with tempfile.TemporaryDirectory() as t:
        t = pathlib.Path(t); d64 = makedisk.make(out=t / "p.d64")
        for n in NAMES: run.sh(run.VICE / "c1541", d64, "-read", f"{n},s", t / n)
        for n, f in (("loader", "loader"), ("admiral", "loader.admiral")): run.sh(run.VICE / "c1541", d64, "-read", n, t / f)       # boot loader and system
        data = {n: (t / n).read_bytes() for n in NAMES}
        scr, _ = run.interactive('load("fibo")()\n', {"fibo": (DIR / "fibo.py").read_text()}, prg=t / "loader")
    with cf.ThreadPoolExecutor(3) as ex: res = dict(zip(NAMES, ex.map(lambda n: go(n, prg, data[n]), NAMES)))
    bad = [] if "fibo (16) = 987" in scr else [("admiral.prg of the disk", scr)]
    for n, (got, _) in res.items():
        if lines(got) != lines(run.cpython((DIR / f"{n}.py").read_text(), {"exp": math.exp, "ticks": lambda: 0}).split("\n")): bad.append((n, got))
    got, want = hamurabi(prg)
    if got != want or "IN YEAR 11," not in " ".join(got): bad.append(("hamurabi", got[-6:], want[-6:]))
    return not bad, ", ".join(f"{n} {t:.0f} s" for n, (_, t) in res.items()) + f", wrong: {bad}"
