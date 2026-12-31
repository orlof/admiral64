"""Speed comparison: the same work in BASIC V2 and in the VM on an emulated PAL C64."""
import concurrent.futures as cf, math, pathlib, sys
B = pathlib.Path(__file__).parent; sys.path.insert(0, str(B.parent / "tools"))
import run
run.build.build(test=True)
NAMES = ["empty for loop", "counter + condition", "primes", "screen fill (poke)",
         "subroutine call", "s=(s*7+i)%1000", "float x*1.01+0.5", "sin()"]
with cf.ThreadPoolExecutor(2) as ex: py, bas = ex.map(run.run, [B / "b.py", B / "b.bas"])
n = len(NAMES)
assert len(py) == len(bas) == n + 5, (py, bas)
assert all(math.isclose(float(a), float(b), rel_tol=1e-6) for a, b in zip(py[n:], bas[n:])), (py[n:], bas[n:])
print(f"{'':24}{'BASIC':>8}{'VM':>8}{'ratio':>8}")
for m, a, b in zip(NAMES, bas, py): print(f"{m:24}{int(a)/60:7.2f}s{int(b)/60:7.2f}s{int(a)/int(b):7.1f}x")
