"""save and load: object graphs, also in another session and with the stress build."""
import concurrent.futures as cf, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

VALUES = ["[1:2, 'hey':[1, 2, 3]]", "5", "-70000", "-5", "2.5", "True", "None", "''", "'string'", "[]", "()", "[:]", "bytearray(5)", "(1, (2.5, 'a'), [None, False])",
         "[[1, [2, [3, [4, [5]]]]], 'x' * 300, 1.5, 100000, 1e20]", "[i * 1.5 for i in range(200)]", "[str(i) for i in range(200)]", "[(1, 'a'): 5, None: [:], 2.5: 'k', 'k': 2.5]", "[c for c in 'abcab']", "['ab'[0]: 'cd'[1], 'ab'[1]: ['x', 'ab'[1]]]"]
# (program, expected output)
A = "".join(f"v = {v}\nsave('a{i}', v)\nw = load('a{i}')\nif str(v) != str(w) or v != w and {i} != 12: print('DIFF', {i}, v, w)\n" for i, v in enumerate(VALUES)) + """print('values')
D = [1:2, 'hey':[1, 2, 3]]
D['self'] = D
D['shared'] = D['hey']
save('graph', D)
E = load('graph')
E['hey'].append(4)
print(E['shared'], D['shared'], len(E['self']['self']['self']))
E['self']['new'] = 1
print('new' in E, 'new' in D)
def f():
  l = []
  for i in range(50): l.append(['const', 2.25, i])
  return l
l = f()
save('consts', l)
print(load('consts') == l, l[49])
def bad(v):
  try:
    save('graph', v)
    print('no error')
  except TypeError: print('TypeError')
bad(f)
bad([1, [2, [f]]])
print(load('graph')['shared'])
k = [1, 2, f]
k.pop()
save('cleaned', k)
print(load('cleaned'), k, f()[1])
b = bytearray(3)
b[1] = 200
save('b', [b, b])
c = load('b')
c[0][2] = 7
print(c[1][1], c[1][2], b[2])
s = chr(0) + chr(1) + 'abc'
save('zeros', s)
print(load('zeros') == s, len(load('zeros')))
try: load('broken')
except ValueError: print('ValueError')
try: load('alien')
except ValueError: print('ValueError')
try: load('session')
except ValueError: print('ValueError')
try: save('graph/much too long name', [1])
except ValueError: print('name')
heap(0x6400)
save('h', [l, l, D])
h = load('h')
heap(0x4000)
h[0][3][0] = 'x'
print(h[1][3], h[2]['hey'], l[3])
r = [i for i in range(3000)]
save('big', r)
r = 0
r = load('big')
print(len(r), r[0], r[2999])
r = 0
def g(n):
  for i in range(n):
    x = [i, [str(i): [i, 'v']]]
    save('t', x)
    y = load('t')
    if y != x: print('DIFF', x, y)
g(4)
print('end')
"""
WANT = ["values", "[1, 2, 3, 4] [1, 2, 3] 4", "True False", "True ['const', 2.25, 49]", "TypeError", "TypeError", "[1, 2, 3]",
        "[1, 2] [1, 2] ['const', 2.25, 1]", "200 7 0", "True 5", "ValueError", "ValueError", "ValueError", "name", "['x', 2.25, 3] [1, 2, 3] ['const', 2.25, 3]", "3000 0 2999", "end"]
B = "g = load('graph')\nprint(g['shared'], len(g))\ng['hey'].append(9)\nprint(g['self']['shared'])\nv = load('consts')\nprint(v[7], len(v))\nprint(load('a13'), load('a8'))\n"
WANTB = ["[1, 2, 3] 4", "[1, 2, 3, 9]", "['const', 2.25, 7] 50", "(1, (2.5, 'a'), [None, False]) string"]


# memory full: the copies of the constants do not fit, or the file does not fit; neither may corrupt the values
FULL = f"""def f():
  return ['{'a' * 70}', '{'b' * 70}', 2.5]
l = f()
save('ok', l)
def g():
  k = []
  try:
    while 1: k.append(bytearray(500))
  except MemoryError: pass
  try:
    while 1: k.append(bytearray(20))
  except MemoryError: pass
  c = None
  try:
    while 1: c = [c]
  except MemoryError: pass
  try:
    save('m', l)
    print('was saved')
  except MemoryError: print('MemoryError')
  try:
    x = load('ok')
    print('did load')
  except MemoryError: print('MemoryError')
  c = 0
  k.pop(0)
  print(l == f(), len(k) > 40)
g()
save('m', l)
print(load('m') == l, load('ok') == l)
"""
WANTF = ["MemoryError", "MemoryError", "True True", "True True"]


def go(prg, tiny):
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "g.py"; saved = {}
        p.write_text(A.replace("3000", "300").replace("2999", "299") if tiny else A)
        def after(x): saved.update({f.name: f.read_bytes() for f in x.iterdir() if f.is_file()})
        try:
            # session: a file of the removed dump command
            a = run.run(p, prg=prg, files={"broken": bytes(range(1, 9)), "alien": b"print(1)", "session": bytes([2, 1, 2, 3]) + bytes(600)}, after=after, cycles=20_000_000_000)
            p.write_text(B)
            b = run.run(p, prg=prg, files={k[:-2]: v for k, v in saved.items() if k.endswith(".s")}, cycles=5_000_000_000)
        except Exception as e: return [repr(e)[:300]], [], {}
        return a, b, {k: len(v) for k, v in saved.items()}


def main():
    builds = [(run.build.build(test=True, stress=s)[0], s) for s in (False, True)]
    with cf.ThreadPoolExecutor(2) as ex: res = list(ex.map(lambda b: go(*b), builds))
    bad = []
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "full.py"; p.write_text(FULL)
        got = run.run(p, prg=builds[0][0], cycles=5_000_000_000)
        if got != WANTF: bad.append(("memory full", got))
    for (_, s), (a, b, n) in zip(builds, res):
        w = [x.replace("3000", "300").replace("2999", "299") for x in WANT] if s else WANT
        bad += [("stress" if s else "", x, y) for x, y in zip(a + [""] * 30, w) if x != y][:4] + ([("at the end", a[len(w):][:3])] if len(a) != len(w) else [])
        if b != WANTB: bad.append(("second session", b))
        if n.get("consts.s", 0) > 50 * 40 + 200: bad.append(("constants are copied", n))      # constants only once, no code included
    return not bad, f"{len(VALUES)} values, sizes {({k[:-2]: v for k, v in res[0][2].items() if k in ('graph.s', 'consts.s', 'big.s', 'a0.s')})}, wrong: {bad}"
