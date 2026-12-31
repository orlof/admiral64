"""random(): the same sequence as in the model, distribution, and dependence of the seed on the moment of startup."""
import pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

N = 6000
SRC = f"""d = [0] * 64
a = 0
m, k, s = 1, 0, 0
print([random() for i in range(8)])
for i in range({N}):
  r = random()
  if r < m: m = r
  if r > k: k = r
  s += r
  b = int(r * 8)
  d[a * 8 + b] += 1
  a = b
print(d)
print([m, k, s / {N}])
"""


def main():
    with tempfile.TemporaryDirectory() as t:
        p = pathlib.Path(t) / "rnd.py"; p.write_text(SRC); got = run.run(p, cycles=2_000_000_000)
    first, d, (lo, hi, mean) = map(eval, got); bad = []

    def model(a, b):
        x, c, out = 0, 3, []
        for _ in first:
            v = 0
            for k in range(4):
                x = x + 1 & 255; a ^= c ^ x; b = b + a & 255; c = (c + (b >> 1 | b << 7 & 128) & 255) ^ a; v |= c << 8 * k
            out.append(v / 2**32)
        return out
    seed = next(((a, b) for a in range(256) for b in range(256) if all(abs(u - v) < 1e-8 for u, v in zip(model(a, b), first))), None)
    if not seed: bad.append(("sequence", first))
    e = N / 64; chi = sum((x - e) ** 2 / e for x in d)
    if not (25 < chi < 115 and 0 <= lo < .003 and .997 < hi < 1 and abs(mean - .5) < .015): bad.append((chi, lo, hi, mean))
    return not bad, f"seed {seed}, chi2 of pairs {chi:.0f} (expected 63), {lo:.5f}-{hi:.5f}, mean {mean:.4f}, wrong: {bad}"
