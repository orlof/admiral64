"""Runs tests/*.py on the C64 and in CPython and compares the outputs."""
import concurrent.futures as cf, math, os, pathlib, sys, tempfile
T = pathlib.Path(__file__).parent
sys.path[:0] = [str(T.parent / "tools"), str(T)]
import run

FAST = {"sin": math.sin, "sqrt": math.sqrt}
# source -> last line of the output
ERRORS = {
    "print(1)\nx = = 2\n": "SyntaxError line 1", "if 1:\n  y = 1\n   z = 2\n": "SyntaxError line 3",
    "print(foo)\n": "NameError: foo", "def f():\n  return q\nf()\n": "NameError: q",
    "def f():\n  print(q)\n  q = 1\nf()\n": "NameError", "def f(a): return a\nf()\n": "TypeError",
    "def f(): return f()\nf()\n": "RecursionError", "x = None + 1\n": "TypeError",
    "x = 1e38 * 10\n": "OverflowError", "sqrt(-1)\n": "ValueError", "peek()\n": "TypeError",
    "break\n": "SyntaxError line 1",
    "print(1 < 2 <)\n": "SyntaxError line 1", "print(1 < < 2)\n": "SyntaxError line 1", "print(1 < 2 in [2])\n": "SyntaxError line 1", "print(1 < 2 < 'a')\n": "TypeError", "x = " + "(" * 40 + ")" * 40 + "\n": "SyntaxError line 1",
    # RUN/STOP: the same flag that the Kernal interrupt sets
    "while True: poke(145, 127)\npass\n": "KeyboardInterrupt",
    "x = []\nwhile True: x.append([1])\n\npass\n": "MemoryError", "x = 0\nx = [1][1]\n": "IndexError",
    "x = 'a' + 1\n": "TypeError", "x = int('z')\n": "ValueError", "x = (1, 2)\nx[0] = 1\n": "TypeError",
    "a, b = [1]\n": "ValueError", "x = 'abc\n": "SyntaxError line 1", "x = []\nx.append(x)\nprint(x)\n": "RecursionError",
    "x = [:]\nx['q']\n": "KeyError: q", "x = [1: 2]\ndel x[5]\n": "KeyError: 5", "x = [[1]: 2]\n": "TypeError",
    "d = [:]\nprint(d.nokey)\n": "KeyError: nokey", "d = ['x': 1]\nd.x()\n": "TypeError", "d = 1\nd.x = 3\n": "TypeError", "d = [:]\nd.\n": "SyntaxError line 1",
    "x = [1: 2, 3]\n": "SyntaxError line 1", "x = [1, 2: 3]\n": "SyntaxError line 1", "x = {1: 2}\n": "SyntaxError line 1",
    "x = [1: 2 for i in [1]]\n": "SyntaxError line 1", "x = [:, 1]\n": "SyntaxError line 1", "x = 1)\n": "SyntaxError line 1", "'x = 1\\ny = [1,\\n2'()\n": "SyntaxError line 3", "x = [1,\n  2, # k\n\n  foo]\n": "NameError: foo", "'x = 1\\ny = [1,\\n2]\\n1 // 0'()\n": "ZeroDivisionError line 4",
    "raise ValueError('message')\n": "ValueError: message", "raise KeyError\n": "KeyError",
    "try:\n  raise IndexError(7)\nexcept KeyError:\n  print(1)\n": "IndexError: 7",
    "try:\n  x = 1\nprint(2)\n": "SyntaxError line 3", "x = min(5)\n": "TypeError", "x = [1 2]\n": "SyntaxError line 1", "x = ~5\n": "SyntaxError line 1",
    "('x = ' + '1 + ' * 60 + '1')()\n": "SyntaxError line 1", "'x = 1\\ny = \"\"\"abc'()\n": "SyntaxError line 2",
    "'def(x): return x'()\n": "TypeError line 1", "'x = 1'(2)\n": "TypeError", "def(x): return x\n": "SyntaxError line 1", "'x = 1\\ndef(x): return x'()\n": "SyntaxError line 2",
    "if 1:\n  def(x): return x\n": "SyntaxError line 2", "'def f():\\n  def(x): return x'()\n": "SyntaxError line 2", "d = ['a': 'x = 1']\nd.a()\n": "TypeError", "exec = 5\nexec('x')\n": "TypeError",
    "(1)()\n": "TypeError", "'break'()\n": "SyntaxError line 1",
    "'return 1'()\n": "SyntaxError line 1", "'\"x = 1\\\\n1 // 0\"()'()\n": "ZeroDivisionError line 2",
    "s = 's()'\ns()\n": "RecursionError line 1",
    "try:\n  while True: poke(145, 127)\nexcept Exception:\n  print(1)\n": "KeyboardInterrupt",
    "def f(a=1, b): pass\npass\n": "SyntaxError line 1", "def f(a=): pass\npass\n": "SyntaxError line 1",
    # the default value is evaluated on every call
    "def f(a=[]):\n  a.append(1)\n  return a\nf()\nprint(f())\n": "[1]", "k = 5\ndef f(a=k): return a\nk = 6\nprint(f())\n": "6",
    "def m(self, dx=1): self.x += dx\np = ['x': 0, 'm': m]\np.m()\np.m(5)\nprint(p.x)\n": "6",
    "t = 'def(x, y=10): return x * y'\nprint(t(2), t(2, 3))\n": "20 6",
    "del qq\nprint(qq)\n": "NameError: qq", "1, x = 2, 3\n": "SyntaxError line 1",
    "try:\n  1 / 0\nexcept ZeroDivisionError as e:\n  raise TypeError(e)\n": "TypeError: ZeroDivisionError",
}


def names(n, m=0): return "".join(f"  n{i} = {i}\n" for i in range(m, m + n))


# only the size of a bytearray is shown, wherever it is
ERRORS |= {
    "b = bytearray([7, 200])\nprint(b, [b], (b,), [1: b, 'x': [b, 'q']])\n": "<bytearray: 2> [<bytearray: 2>] (<bytearray: 2>,) [1:<bytearray: 2>, 'x':[<bytearray: 2>, 'q']]",
    "print(bytearray(0), str(bytearray(255)) + '|' + str([bytearray(256)]), len(str(bytearray(1000))))\n": "<bytearray: 0> <bytearray: 255>|[<bytearray: 256>] 17",
    "b = bytearray([7, 200])\nprint(list(b), tuple(b), b[1], list(b[:1]))\n": "[7, 200] (7, 200) 200 [7]",
}


# 64 names in a function and its inner functions together, a global and an inner function take two. Stack overflow with a big
# function is a RecursionError
ERRORS |= {
    "def f(a):\n" + names(63) + "  return a + n0 + n31 + n32 + n62\nprint(f(1000))\n": "1125",
    "def f(a):\n" + names(64) + "  return a\nprint(f(1))\n": "SyntaxError line 65",
    "def f():\n" + names(40) + "  def g(a):\n" + names(21, 40).replace("  ", "    ") + "    return a + n60\n  return g(n39) + n38\nprint(f())\n": "137",
    "def f():\n" + names(40) + "  def g(a):\n" + names(22, 40).replace("  ", "    ") + "  return 1\nprint(f())\n": "SyntaxError line 64",
    "def f(a, b):\n  global " + ", ".join(f"g{i}" for i in range(31)) + "\n  g0 = a\n  g30 = b\nf(3, 4)\nprint(g0, g30)\n": "3 4",
    "def f(a, b, c):\n  global " + ", ".join(f"g{i}" for i in range(31)) + "\n  g0 = a\n": "SyntaxError line 2",
    "x = 9\ndef f():\n  x = 1\n  def g(y):\n    global x, z\n    x = y\n    z = x + 1\n  g(5)\n  return x\nprint(f(), x, z)\n": "1 5 6",
    "def f():\n  global x\n  global x, y\n  x = 1\n  for y in [7]: pass\n  z = 3\n  return z\nprint(f(), x, y)\n": "3 1 7",
    "def f(x):\n  global x\n  return x\npass\n": "SyntaxError line 2", "def f():\n  x = 1\n  global x\npass\n": "SyntaxError line 3",
    # the last slot of the frame stack is just before the first name in the table
    "def f(n): return f(n + 1)\ntry: f(0)\nexcept RecursionError: pass\n'def g(q):\\n  q += 1\\n  return q'()\nq = 5\nprint(g(1), q)\n": "2 5",
    "def b():\n" + names(64) + "  return n63\ndef r(n):\n  if n == 0: return b()\n  return 0 + (0 + r(n - 1))\nk = [0, 0, 0]\nfor i in range(20, 62):\n  try: k[r(i) // 63] += 1\n"
    "  except RecursionError: k[2] += 1\nprint(k[0], k[1] + k[2], k[1] > 10, k[2] > 10, i)\n": "0 42 True True 61",
}


# An inner function can only be called by name, and the kind of a name cannot change (wiki/Language.md). H = inner function on
# lines 2-3
H = "def f(g=0):\n  def h():\n    return 1\n"
ERRORS |= {H + f"  {s}\npass\n": "SyntaxError line 4" for s in (
    "return h", "x = h", "return g(h)", "return [h]", "print(h)", "return h if g else 1", "h.append(1)", "return h[0]", "return 1 + h", "x = y = h", "return [h for i in [1]]",
    "h = 1", "h += 1", "for h in [1]: pass", "a, h = 1, 2", "return [1 for h in [1]]", "a = h = 1")}
ERRORS |= {
    "def f():\n  def h(): return 1\n  def i(a=h): return a\n  return i()\npass\n": "SyntaxError line 3",
    "def f():\n  def h(): return 1\n  def i(): return h\n  return i()\npass\n": "SyntaxError line 3",
    "def f():\n  global h\n  def h(): return 1\npass\n": "SyntaxError line 3", "def f():\n  h = 1\n  def h(): return 1\npass\n": "SyntaxError line 3",
    "def f(h):\n  def h(): return 1\npass\n": "SyntaxError line 2",
    "def f():\n  h = 1\n  def g():\n    nonlocal h\n    def h(): return 1\npass\n": "SyntaxError line 5",
    "def f():\n  nonlocal x\n  x = 1\npass\n": "SyntaxError line 3", "nonlocal x\n": "SyntaxError line 1",
    "def f():\n  global x\n  def g():\n    nonlocal x\n    x = 1\npass\n": "SyntaxError line 5",
    "def f(x):\n  nonlocal x\npass\n": "SyntaxError line 2", "def f():\n  x = 1\n  def g():\n    del x\npass\n": "SyntaxError line 4",
    "def f():\n  x = 1\n  def g(x):\n    nonlocal x\npass\n": "SyntaxError line 4",
    # allowed: del and a new value for the name of an inner function, the same name in different functions
    "def f():\n  def h(): return 1\n  a = h()\n  del h\n  try: h()\n  except NameError: return a\nprint(f())\n": "1",
    "def f():\n  def h(): return 1\n  def g():\n    nonlocal h\n    h = 5\n  g()\n  try: h()\n  except TypeError: return 'no'\nprint(f())\n": "no",
    "def f():\n  def h(): return 1\n  def g(h): return h\n  return g(h() + 1)\nprint(f())\n": "2",
    # 9 nested functions, a variable of the outermost one in the innermost
    **{"".join("  " * i + f"def f{i}(a{i}):\n" for i in range(n)) + "  " * n + f"return a0 * 10 + a{n - 1}\n" + "".join("  " * i + f"return f{i}(a{i - 1} + 1)\n" for i in range(n - 1, 0, -1)) + "print(f0(4))\n": w
       for n, w in ((9, "52"), (10, "SyntaxError line 10"))},
    # the outer function is a nameless text function called from different depths
    "t = 'def(n):\\n  k = n\\n  def h(m):\\n    nonlocal k\\n    k += 1\\n    return k + m + (h(m - 1) if m else 0)\\n  return [h(2), k]'\ndef f(): return t(5)\nprint(t(1), f())\n": "[12, 4] [24, 8]",
}


def c64(text):
    """The tests are written for CPython; on the C64 a dictionary is [a: b], an empty one [:] and ~x is ^x."""
    return text.replace("{}", "[:]").replace("{", "[").replace("}", "]").replace("~", "^")


def host(p):
    # the C64 prints no space after the colon of a dictionary
    return [c64(x.replace(": ", ":") if "{" in x else x) for x in run.cpython(p.read_text(), FAST).split("\n")[:-1]]


def same(g, w):
    g, w = g.split(), w.split()
    if w[:1] == ["<function"]: return g == ["<function>"]
    if len(g) != len(w): return False
    for a, b in zip(g, w):
        if a == b: continue
        try:
            if abs(float(b)) >= 2**32:      # an integer this big is printed rounded
                if not math.isclose(float(a), float(b), rel_tol=1e-8): return False
                continue
            # the type must match: 2 and 2.0 are different outputs
            if ("." in a or "e" in a) != ("." in b or "e" in b): return False
            if not math.isclose(float(a), float(b), rel_tol=2e-9, abs_tol=1e-12): return False
        except ValueError: return False
    return True


def check(name):
    if name == "editor":
        import editor
        return editor.main()
    if name == "graph":
        import graph
        return graph.main()
    if name == "names":
        import names
        return names.main()
    if name == "big":
        import big
        return big.main(PRG)
    if name == "stress":
        import stress
        return stress.main(["arith.py", "flow.py", "lang.py", "objects.py", "dicts.py", "excs.py", "gc.py", "strings.py", "strcall.py", "attrs.py", "outer.py"], c64)
    if name == "samples":
        import samples
        return samples.main(PRG)
    if name == "full":
        import full
        return full.main(PRG)
    if name == "texts":
        import texts
        return texts.main()
    if name == "rnd":
        import rnd
        return rnd.main()
    if name == "gfx":
        import gfx
        return gfx.main(PRG)
    if name == "mc":
        import mc
        return mc.main()
    if name == "lineinput":
        import lineinput
        return lineinput.main()
    if name == "diskshell":
        import diskshell
        return diskshell.main()
    if name == "reset":
        import reset
        return reset.main()
    if name == "less":
        import less
        return less.main()
    if name == "irq":
        import irq
        return irq.main()
    if name == "qmath":
        import qmath
        return qmath.main()
    if name == "qload":
        import qload
        return qload.main()
    if name == "vectors":
        import vectors
        return vectors.main()
    if name == "fused":
        import fused
        return fused.main()
    if name == "modules":
        import modules
        return modules.main()
    if name == "errinfo":
        import errinfo
        return errinfo.main()
    if name == "colors":
        import colors
        return colors.main()
    if name == "disk":
        import disk
        return disk.main(PRG)
    if name == "errors":        # all in the same run: also tests recovery from an error
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d) / "errors.py"
            p.write_text("".join(f"{s}print({1000 + i})\n" for i, s in enumerate(ERRORS)))
            got = run.run(p, prg=PRG)
        bad = []
        for i, w in enumerate(ERRORS.values()):
            a = got.index(str(999 + i)) + 1 if str(999 + i) in got else 0
            b = got.index(str(1000 + i)) if str(1000 + i) in got else a + 1
            if got[a:b][-1:] != [w]: bad.append((w, got[a:b]))
        return not bad, f"{len(ERRORS)} errors, wrong: {bad}"
    p = T / name
    with tempfile.TemporaryDirectory() as d:
        q = pathlib.Path(d) / name; q.write_text(c64(p.read_text())); got = run.run(q, prg=PRG)
    if name == "bank.py": return got == ["5", "77", "ZeroDivisionError"], str(got)
    want = p.with_suffix(".out").read_text().split("\n")[:-1] if p.with_suffix(".out").exists() else host(p)
    bad = [(i + 1, w, g) for i, (g, w) in enumerate(zip(got + [""] * len(want), want)) if not same(g, w)]
    return not bad and len(got) == len(want), f"{len(want)} lines, got {len(got)}, errors (line, expected, got): {bad[:10]}"


if __name__ == "__main__":
    PRG, size = run.build.build(test=True)
    names = sys.argv[1:] or ["arith.py", "flow.py", "bank.py", "lang.py", "objects.py", "dicts.py", "excs.py", "gc.py", "strings.py", "strcall.py", "attrs.py", "outer.py", "errors", "disk", "mc", "irq", "editor", "colors", "errinfo", "lineinput", "diskshell", "reset", "less", "gfx", "full", "samples", "big", "names", "rnd", "texts", "graph", "stress", "qmath", "qload", "vectors", "fused", "modules"]
    def safe(n):
        try: return check(n)
        except Exception as e: return False, repr(e)[:300]
    with cf.ThreadPoolExecutor(min(6, (os.cpu_count() or 4) // 2)) as ex: res = list(ex.map(safe, names))
    for n, (ok, msg) in zip(names, res): print("OK  " if ok else "FAIL", n, msg)
    print(size)
    sys.exit(not all(r[0] for r in res))
