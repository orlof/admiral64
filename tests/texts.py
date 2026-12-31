"""Callable def texts: self, cache, visibility, errors, save and running out of memory."""
import concurrent.futures as cf, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makelib, run

# (program, expected output)
CASES = [
    ("t = 'def(x): return x * 2'\nprint(t(21), t(1.5), t(t(3)))\n", ["42 3.0 12"]),
    ("o = [\n  'n': 5,\n  'boost': 'def(self, k):\\n  self.n += k\\n  return self.n',\n  'twice': 'def(self):\\n  return self.boost(1) + self.boost(1)'\n]\n"
     "print(o.boost(2), o.n, o.twice(), o.n)\nprint(o['boost'](o, 1), o.twice)\n", ["7 7 17 9", "10 def(self):", "return self.boost(1) + self.boost(1)"]),
    ("print('def(a, b): return a - b'(9, 4))\nl = ['def(): return 1', 'def(): return 2']\nprint([g() for g in l])\n", ["5", "[1, 2]"]),
    # def does not create a name or see the variables of the caller
    ("y = 1\ndef k():\n  y = 2\n  s = 'def(): return y'\n  'z = 3'()\n  return s()\nprint(k())\ntry: print(def_)\nexcept NameError: print('no name!')\n", ["1", "no name!"]),
    # recursion, nested functions, try, exec, global, None by default
    ("o = ['fib': 'def(self, n): return n if n < 2 else self.fib(n - 1) + self.fib(n - 2)']\nprint(o.fib(9))\n".replace("return n if n < 2 else self.fib(n - 1) + self.fib(n - 2)", "\\n  if n < 2: return n\\n  return self.fib(n - 1) + self.fib(n - 2)"), ["34"]),
    ("s = '''\n# comment\n\ndef(n):\n  global counter\n  counter += n\n  def g(x): return x + 1\n  try: a = 1 // 0\n  except ZeroDivisionError: a = g(n)\n  'counter += 0'()\n  a += 10\n  return a\n# end\n\n'''\ncounter = 0\nprint(s(1), s(2), counter)\n",
     ["12 13 3"]),
    ("s = 'def(): pass'\nprint(s())\nfor i in range(300): s()\nprint(i)\n", ["None", "299"]),
    # the value stays text: editing changes the behavior, save and load work after a call
    ("o = ['a': 'def(self): return 1']\nx = o.a()\no.a = 'def(self): return 2'\nprint(x, o.a())\nsave('item', o)\np = load('item')\nprint(p.a(), p == 0, p.a, o.a())\nprint(load('double')(21))\n",
     ["1 2", "2 False def(self): return 2 2", "42"]),
    # a library function and text together
    ("heap(0x6400)\nv = load('vic')\nv.bitmap(0x4000)\nv.screen(0x6000)\nv.clear()\nh = load('hires')\nh.box(0, 0, 100, 50, 1)\n"
     "print(peek(0x4000), peek(0x4001), peek(0x4000 + 320 * 6 + 2))\nheap(0x4000)\ndel h\ndel v\n", ["255 128 255"]),
    # a named def always defines, a program returns None and does not see the variables of the caller
    ("def k():\n  y = 5\n  load('lib')()\n  'y = 6'()\n  return y\ny = 1\nprint(k(), y, one(), two(), 'def three(): return 3'(), three(), ''(), '# k'())\n", ["5 6 1 2 None 3 None None"]),
    ("def k(n):\n  s = 0\n  for i in range(n):\n    'z = 1\\nz += 1'()\n    s += z\n  return [s, i, n]\nprint(k(20), [('q = ' + str(j))() for j in range(3)], q)\n", ["[40, 19, 20] [None, None, None] 2"]),
    ("try: \"x = 1\\nprint('a')\\n1 // 0\"()\nexcept ZeroDivisionError: print(x)\ntry:\n  t = 'return 1'\n  t()\nexcept SyntaxError: print('no return')\n", ["a", "1", "no return"]),
    # errors
    *[(f"try: {s}\nexcept Exception as e: print(e)\nprint(6 * 7)\n", [e, "42"]) for s, e in (
        ("'x = 1'(1)", "TypeError"), ("'a = ('()", "SyntaxError"), ("'def(): pass\\nx = 1'()", "SyntaxError"), ("'x = 1\\ndef(): pass'()", "SyntaxError"),
        ("'def(): pass\\ndef(): pass'()", "SyntaxError"), ("'def(x): pass'()", "TypeError"), ("'def(x: pass'(1)", "SyntaxError"), ("'def(: pass'()", "SyntaxError"),
        ("'if 1:\\n  def(): pass'()", "SyntaxError"), ("'def f(x): pass'(1)", "TypeError"),
        ("'def(): return undef'()", "NameError"), ("'def(x):\\n  y = 1\\n  return x // 0'(5)", "ZeroDivisionError"), ("(5)(1)", "TypeError"))],
    ("def deep(n):\n  if n: return deep(n - 1)\n  return 'def(): return 7'()\nprint(deep(40))\ntry: print(deep(62))\nexcept RecursionError: print('deep')\n", ["7", "deep"]),
    # many texts, memory filling up: the cache is emptied
    ("l = ['def(x): return x + ' + str(i) for i in range(30)]\nprint(sum([g(1) for g in l]), sum([g(1) for g in l]))\n", ["465 465"]),
    # the cache takes no memory from the program: the same amount fits before the calls and after them
    ("def fill():\n  global m\n  m = []\n  try:\n    while True: m.append([1, 2, 3])\n  except MemoryError: n = len(m)\n  m = 0\n  return n\na = fill()\nx = sum([g(1) for g in l])\nprint(abs(a - fill()) < 3, x)\n", ["True 465"]),
    ("m = []\ntry:\n  while True: m.append([1, 2, 3])\nexcept MemoryError:\n  n = len(m)\n  m = 0\nprint(l[3](1), n > 500)\nl = 0\n", ["4 True"]),
    ("o = ['big': 'def(self, k):\\n  s = 0\\n  for i in range(k): s += len([i, str(i)])\\n  return s']\n"
     "print(o.big(3000))\n", ["6000"]),
    ("o.d = 'def(self): return 11'\nprint(o.d())\nx = 0\nprint(o.d())\n", ["11", "11"]),
    ("print(o.d(), o.big(2))\n", ["11 4"]),
]


def check(stress):
    # the stress build collects garbage on every allocation: filling the memory would take minutes in it
    cases = [(s, w) for s, w in CASES if not (stress and "MemoryError" in s)]
    src = "".join(s + f"print({9000 + i})\n" for i, (s, _) in enumerate(cases)); bad = []
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "texts.py"; p.write_text(src)
        try: got = run.run(p, prg=run.build.build(test=True, stress=stress)[0], cycles=6_000_000_000, files=makelib.files() | {"double": "def(x): return x * 2", "lib": "def one(): return 1\ndef two(): return one() + 1\n"})
        except Exception as e: return [(stress, str(e)[:300])]
    a = 0
    for i, (s, w) in enumerate(cases):
        if str(9000 + i) not in got: return bad + [(stress, s, "did not go on", got[a:][:8])]
        b = got.index(str(9000 + i))
        if got[a:b] != w: bad.append((stress, s, w, got[a:b]))
        a = b + 1
    return bad


def main():
    with cf.ThreadPoolExecutor(2) as ex: bad = sum(ex.map(check, (False, True)), [])
    return not bad, f"{len(CASES)} cases, wrong: {bad}"


if __name__ == "__main__": print(main())
