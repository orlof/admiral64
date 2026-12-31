"""Garbage collection under stress: a build in which every allocation collects and leaves garbage, so code and data
move in the middle of a run. The results must be the same as in the normal build."""
import concurrent.futures as cf, pathlib, sys, tempfile
T = pathlib.Path(__file__).parent
sys.path.insert(0, str(T.parent / "tools"))
import run

ALLOC = """heap(0x6400)
def f(n):
  if n == 0: return [n]
  x = str(n) + 'abc'
  y = f(n - 1)
  if n == 4: heap(0x4000)
  if n == 2: heap(0x6400)
  y.append(x)
  return y
print(f(7))
big = [str(i) * 20 for i in range(200)]
heap(0x6400)
print(f(6), big[0], big[199])
"for i in range(3):\\n  heap(0x6400)\\n  print(big[i * 60][:3], f(5)[5])\\n  heap(0x4000)"()
try:
  heap(0x6400)
  t = 'q' * 300
  raise ValueError(t)
except ValueError as e: print(len(str(e)))
print(sum([len(s) for s in big]))
heap(0x6400)
poke(0x4000, bytearray([i & 255 for i in range(600)]))
x = [peek(0x4000 + i * 50, 0x4100 + i * 50) for i in range(5)]
poke(0x4000, x[4])
print([sum(y) for y in x], peek(0x4000, 0x4003), list(x[4]) == list(peek(0x4000, 0x4100)))
heap(0x4000)
"""


def main(names, convert):
    prg = run.build.build(test=True, stress=True)[0]; norm = run.build.build(test=True)[0]
    src = {n: convert((T / n).read_text()) for n in names} | {"alloc": ALLOC}
    # the big loops of gc.py would be too slow under stress
    if "gc.py" in src: src["gc.py"] = src["gc.py"].replace("6000", "60").replace("1500", "40").replace("3000", "50").replace("2999", "49")
    def go(a):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d) / "s.py"; p.write_text(src[a[0]])
            try: return run.run(p, prg=a[1], cycles=40_000_000_000)
            except Exception as e: return [repr(e)[:300]]
    jobs = [(n, p) for n in src for p in (prg, norm)]
    with cf.ThreadPoolExecutor(4) as ex: res = dict(zip(jobs, ex.map(go, jobs)))
    bad = [(n, [(a, b) for a, b in zip(res[n, prg] + [""] * 99, res[n, norm]) if a != b][:3]) for n in src if res[n, prg] != res[n, norm]]
    return not bad, f"{len(src)} programs, wrong: {bad}"
