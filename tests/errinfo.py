"""Error information (err), the value of a program text and None comparisons, also with the stress build."""
import concurrent.futures as cf, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

CASES = [   # (program, output lines)
    ("def r(s):\n  try: return s()\n  except Exception as e: return [e, err()]\nprint([err()])\n", ["['']"]),
    ("print(r('x=1\\nx=2\\nq+1'))\n", ["['NameError', 'NameError: q line 3']"]),
    ("print(r('def g(n): return n/0\\n\\nx=1\\ng(1)'))\n", ["['ZeroDivisionError', 'ZeroDivisionError line 1']"]),
    ("print(r('x=1\\nraise ValueError(\"own\")'))\n", ["['own', 'ValueError: own line 2']"]),
    ("print(r('[:][None]'))\nprint(r('raise KeyError'))\n", ["['KeyError', 'KeyError: None line 1']", "['KeyError', 'KeyError line 1']"]),
    ("print(r('x=(1'))\nprint(r('load(\"ghost\")'))\n", ["['SyntaxError', 'SyntaxError line 1']", "['62, file not found,00,00', 'OSError: 62, file not found,00,00 line 1']"]),
    # the information survives garbage collection and other calls; the value is a temporary string
    ("def h(n):\n  try: raise ValueError('ab' * n)\n  except ValueError: pass\n  s = ''\n  for i in range(300): s = str(i) + 'x'\n  return err()\nprint(h(3), h(1))\n",
     ["ValueError: ababab ValueError: ab"]),
    # nested handlers and texts: execution continues from the right place
    ("def k(a):\n  b = a + 1\n  try:\n    try: 'x=1\\n1/0'()\n    except KeyError: print('no')\n  except ZeroDivisionError: c = err()\n  return [a, b, c]\nprint(k(5))\n",
     ["[5, 6, 'ZeroDivisionError line 2']"]),
    # a re-raised error keeps its message and line
    ("def q():\n  try:\n    try: 'x=1\\nraise ValueError(\"own\")'()\n    except ValueError: raise\n  except Exception as e: return [e, err()]\nprint(q())\n", ["['own', 'ValueError: own line 2']"]),
    ("print('1+2'(), 'x=5'(), 'x'(), ''(), '5\\nx=1'())\n", ["3 None 5 None None"]),
    ("print('def z(): return 1'(), 'z()'(), '[1, \"a\"]'(), 'for i in range(3): i'())\n", ["None 1 [1, 'a'] 2"]),
    ("def f():\n  v = 'x=1'()\n  return [v == None, v != None, v is None, [v] == [None]]\nprint(f())\n", ["[True, False, True, True]"]),
    ("m = bytearray([24, 96])\nw = m(77)\nv = 'x=1'()\nprint(w == None, len([None: 1, w: 2, v: 3]))\n", ["True 1"]),
    ("err = 5\nprint(err + 1)\ndel err\n", ["6"]),
    # dir(): names of the globals; a slice of 0 or 1 characters does not allocate from the heap
    ("print('CASES' in dir(), 'h' in dir(), 'z' in dir(), 'zz' in dir())\nzz = 1\nprint('zz' in dir())\ndel zz\nprint('zz' in dir())\n", ["False True True False", "True", "False"]),
    ("def f(s):\n  a = peek(43)\n  for i in range(20): b = [0, 0]\n  b = a = peek(43)\n  for i in range(99): x = s[1:2]; y = s[2:2]\n  a -= peek(43)\n"
     "  for i in range(300): z = str(i) + 'x'\n  return [a, x, y, x == 'b', y == '', x + y + x, [x: 1]['b'], s[-1:], s[9:], 'a,,b'.split(','), 'c'[0:1], 'c'[1:]]\nprint(f('abc'))\n",
     ["[0, 'b', '', True, True, 'bb', 1, 'c', '', ['a', '', 'b'], 'c', '']"]),
    # key(): the empty string is a constant that does not allocate from the heap and survives collection, saving and comparisons
    ("def f():\n  a = peek(43)\n  for i in range(200): k = key()\n  a -= peek(43)\n  d = [k: 1, '': 2]\n  for i in range(300): s = str(i) + 'x'\n  save('e', [k, d, 'z'])\n"
     "  return [a, k, d, k + 'a', k * 3, len(k), k == '', k in ['b', ''], k is None, load('e')]\nprint(f())\n",
     ["[0, '', ['':2], 'a', '', 0, True, True, False, ['', ['':2], 'z']]"]),
]


def check(stress):
    src = "".join(s + f"print({9000 + i})\n" for i, (s, _) in enumerate(CASES)); bad = []; a = 0
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "e.py"; p.write_text(src)
        try: got = run.run(p, prg=run.build.build(test=True, stress=stress)[0], cycles=6_000_000_000)
        except Exception as e: return [(stress, str(e)[:300])]
    for i, (s, w) in enumerate(CASES):
        if str(9000 + i) not in got: return bad + [(stress, s, "did not continue", got[a:][:8])]
        b = got.index(str(9000 + i))
        if got[a:b] != w: bad.append((stress, s, w, got[a:b]))
        a = b + 1
    return bad


def main():
    with cf.ThreadPoolExecutor(2) as ex:
        jobs = [ex.submit(check, False), ex.submit(check, True)]; bad = sum((j.result() for j in jobs), [])
    return not bad, f"{len(CASES)} cases, wrong: {bad}"
