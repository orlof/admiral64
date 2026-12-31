"""Machine code calls: raw code, library header, relocation, arguments and errors."""
import pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

# code assembled at $5000: total(a, b) calls its own routine and counts the calls in its own variable
#  +0 jsr sub(+16) / lda n(+26) ... built as bytes, and the relocation table by hand
TOTAL = [0x20, 0x15, 0x50,          # 5  jsr $5015 (offset 16)
         0xEE, 0x1F, 0x50,          # 8  inc $501f (offset 26)
         0xAC, 0x1F, 0x50,          # 11 ldy $501f
         0x38, 0x60,                # 14 sec / rts    -> low byte the sum, high byte the number of calls
         0xAD, 0x1F, 0x50,          # 16 (offset 11) lda $501f
         0x18, 0x60,                # 19 clc / rts
         0xBD, 0x08, 0x09,          # 21 (offset 16) lda lo,x
         0x18, 0x7D, 0x09, 0x09,    # 24 clc / adc lo+1,x
         0xEA, 0x60, 0xEA,          # 28 nop / rts / nop
         0x00]                      # 31 (offset 26) counter
FIX = [6, 3, 3, 5, 0]
LIB = [2, 0, 0x50, 5 + len(TOTAL), 0] + TOTAL + FIX

PROG = f"""def eat():
  x = []
  for i in range(150): x.append([i])
  return len(x)
b = bytearray([169, 42, 160, 1, 56, 96])
print(b(), len(b))
b = bytearray([24, 96])
print(b())
b(1, 2, 3)
b = bytearray([160, 0, 56, 96])
print(b(), b(1, 2, 3), b(1.5, 'a', b, None))
twice = bytearray([189, 8, 9, 24, 125, 8, 9, 160, 0, 56, 96])
print(twice(21), twice(21.9), twice(True))
etc = ['twice': twice, 'x': 1, 'mid': (twice, 3)]
print(etc.twice(5), etc['twice'](6))
typeof = bytearray([189, 11, 8, 160, 0, 56, 96])
print(typeof(1), typeof(1, 2, 3, 4), typeof(1, 2, 3, 'x'))
c = bytearray({LIB})
h = ['total': (c, 0), 'n': (c, 11), 'own': eat]
def f(h):
  t = []
  for i in range(8):
    eat()
    t.append(h.total(i, 100))
  return t
print(f(h))
total = h.total
print(total(1, 2), c(3, 4), h.n())
save('mclib', h)
g = load('mclib')
del c
eat()
print(g.total(1, 1), h.total(1, 1), g.total[0][31], h.total[0][31], h.own)
""".replace(", 'own': eat", "").replace(", h.own)", ")") + """
eat()
print(g.total(5, 5), h.total(5, 5))
def chk(k):
  try:
    print(k(1, 2))
  except Exception as e: print(e)
chk((g, 0))
chk((g,))
chk((h.total[0], 'a'))
chk((h.total[0], -1))
chk(5)
chk('string')
chk([1])
chk(bytearray([169, 43, 76, 25, 16]))
chk(bytearray([160, 1, 32, 22, 16, 160, 0, 56, 96]))
chk(bytearray([160, 2, 32, 22, 16, 160, 0, 56, 96]))
def r(n):
  if n: return r(n - 1)
  return twice(4)
print(r(50))
try: print(bytearray([1, 256]))
except ValueError: print('ValueError')
try: print(bytearray(['a']))
except TypeError: print('TypeError')
print(bytearray((1, 2)), bytearray(bytearray([3, 4])), bytearray([]), bytearray([i for i in range(300)][44:])[-1] if 0 else 1)
twice(1) + 1
print(h.nokey(1))
"""
WANT = ["298 6", "None", "0 3 4", "42 42 2", "10 12", "33 0 48",
        "[%s]" % ", ".join(str(256 * (i + 1) + 100 + i) for i in range(8)),
        "2307 2567 None", "2818 2818 11 11", "3082 3082"]
WANT2 = ["TypeError", "TypeError", "TypeError", "TypeError", "TypeError", "TypeError", "TypeError", "ValueError", "ValueError", "1", "8",
         "ValueError", "TypeError", "<bytearray: 2> <bytearray: 2> <bytearray: 0> 1", "KeyError: nokey"]


def main():
    bad = []
    for s in (False, True):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d) / "mc.py"; p.write_text(PROG.replace("range(150)", "range(9)") if s else PROG)
            try: got = run.run(p, prg=run.build.build(test=True, stress=s)[0], cycles=20_000_000_000)
            except Exception as e: got = [str(e)[:200]]
        w = WANT + WANT2
        bad += [("stress" if s else "", i, x, y) for i, (x, y) in enumerate(zip(got + [""] * len(w), w)) if x != y][:8]
        if len(got) != len(w): bad.append(("lines", len(got), got[-3:]))
    return not bad, f"{len(WANT + WANT2)} lines, wrong (got, expected): {bad}"
