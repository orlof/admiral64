"""reset(): memory to its state after startup and back to the prompt of the core from anywhere, also from the shell, from inside a
program and with full memory without the compiler. Only qdisk stays."""
import concurrent.futures as cf, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makedisk, makelib, run

SHELL = makedisk.compact((run.ROOT / "samples/shell.py").read_text())
FULL = "def f():\n  global x, y\n  y = 5\n  x = []\n  for n in [9000, 900, 90, 9, 0]:\n    try:\n      while True: x.append(bytearray(n))\n    except MemoryError: pass\nf()\n"


def go(keys, cycles=250_000_000):
    """(lines of the screen, memory) after the typed keys."""
    prg = run.build.build()[0]; libs = makelib.files(prg)
    with tempfile.TemporaryDirectory(prefix="pyc64-") as t:
        d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir()
        for n in ("qdisk", "qmath", "hires", "vic", "status", "sprites"): (d / f"8/{n}.s").write_bytes(libs[n])
        for n, s in (("shell", SHELL), ("full", FULL), ("text", "a" * 900), ("deep", DEEP + "f()\n")): (d / f"8/{n}.s").write_bytes(run.graph(run.petscii(s)))
        run.machine(prg, d, cycles, b"".join(run.petscii(c) if c == "\n" or " " <= c <= "~" else bytes([ord(c)]) for c in keys))
        return [x for x in run.screen(d) if x], (d / "dump").read_bytes()


def state(m):
    """What reset must restore: modules, vectors, heap limits and contents, text mode, sprites, sound and interrupt. The compiler is in memory."""
    s = run.build.symbols(run.build.build()[0]); w = lambda a: m[a] | m[a + 1] << 8; vec = [w(0xFD0 + 2 * i) for i in range(6)]
    return dict(modules=m[s["nmod"]] // 2, loading=vec[0] == s["kload"], math=vec[2:] == [s["farith"]] * 3 + [s["divrom"]], bottom=m[0x1000], text=m[0x101C], heap=m[s["htop"]],
                sprites=m[66560 + 0x15], width=m[66560 + 0x1D], irq=w(0x314), raster=m[66560 + 0x1A] & 15, used=m[s["htop"]] * 256 - w(s["hp"]))


OK = dict(modules=0, loading=True, math=True, bottom=0x30, text=0, heap=0xB4, sprites=0, width=0, irq=0xEA31, raster=0); FAST = OK | dict(modules=1, loading=False)
QD, QM, END = 'qdisk=load("qdisk")()\n', 'qmath=load("qmath")()\n', "reset()\ndir()\n"
VIC = 'heap(0x6400)\nv=load("vic")\nh=load("hires")\nv.bitmap(0x4000)\nv.screen(0x6000)\nv.hires()\nh.line(0,0,99,99)\n'
DEEP = "def g(n):\n  if n: return g(n-1)\n  try:\n    for i in range(9): reset()\n  except Exception: print('wrong')\n  print('went on')\n\ndef f():\n  x=[g(5) for i in range(3)]\n  print('went on')\n\n"
# interrupt in an area reserved with heap: counts frames; the other one is a raster interrupt without the Kernal timer
IRQ = "heap(0x4000)\npoke(0x3031,bytearray([238,0,4,76,49,234]))\npoke(0x315,48)\n"          # $ea31 -> $3031 with one byte
RASTER = "heap(0x4000)\npoke(0x3031,bytearray([238,0,4,238,25,208,76,49,234]))\npoke(0xdc0d,127)\npoke(0x315,48)\npoke(0xd012,100)\npoke(0xd01a,1)\n"
CASES = {   # keys, last lines of the screen, state
    "variables": ("a=1\ndef f(): return a\n\n" + END, [">>> reset()", ">>> dir()", "[]", ">>>"], OK),
    "qdisk stays": (QD + "a=1\n" + END + "len(load('text'))\n", ["['qdisk']", ">>> len(load('text'))", "900", ">>>"], FAST),
    "another name": (QD.replace("qdisk=", "quick=") + END, ["['quick']", ">>>"], FAST),
    "qmath removed": (QM + END + "1.5*2+7//2\n", ["[]", ">>> 1.5*2+7//2", "6.0", ">>>"], OK),
    "both": (QM + QD + END + "1.5*2+7//2\nlen(load('text'))\n", ["['qdisk']", ">>> 1.5*2+7//2", "6.0", ">>> len(load('text'))", "900", ">>>"], FAST),
    "bitmap": (QD + VIC + END, ["['qdisk']", ">>>"], FAST),
    "status display": ("s=load('status')\ns.status()\n" + END, ["[]", ">>>"], OK),
    "interrupt": (IRQ + END + "x=[bytearray(9000) for i in range(3)]\nlen(x)\nreset()\n2\n", ["3", ">>> reset()", ">>> 2", "2", ">>>"], OK),
    "raster interrupt": (RASTER + END + "3\n", ["[]", ">>> 3", "3", ">>>"], OK),
    "memory full": ("load('full')()\ndir()\n" + END, ["MemoryError: del name or reset()", ">>> reset()", ">>> dir()", "[]", ">>>"], OK),
    "full and qdisk": (QD + "load('full')()\n1\n" + END, ["MemoryError: del name or reset()", ">>> reset()", ">>> dir()", "['qdisk']", ">>>"], FAST),
    "deep": (DEEP + "f()\ndir()\n", [">>> f()", ">>> dir()", "[]", ">>>"], OK),
    "in program text": ("s='x=1\\nreset()\\nprint(5)'\n".replace("\\n", "'+chr(13)+'") + "s()\ndir()\n", [">>> s()", ">>> dir()", "[]", ">>>"], OK),
    "in a block": ("for i in [1,2]:\n  print(i)\n  reset()\n\ndir()\n", ["1", ">>> dir()", "[]", ">>>"], OK),
    "twice": (QD + "reset()\nreset()\na=3\na\n" + END, [">>> a", "3", ">>> reset()", ">>> dir()", "['qdisk']", ">>>"], FAST),
    "argument": ("a=1\nreset(1)\ndir()\n", [">>> reset(1)", "TypeError", ">>> dir()", "['a']", ">>>"], None),
    # the shell is a program like any other
    "shell": (QD + QM + 'load("shell")()\nx=5\nreset()\ndir()\n1.5*2+7//2\n', ["py> x=5", "py> reset()", ">>> dir()", "['qdisk']", ">>> 1.5*2+7//2", "6.0", ">>>"], FAST),
    "program from the shell": ('load("shell")()\n' + "load('deep')()\ndir()\n", ["py> load('deep')()", ">>> dir()", "[]", ">>>"], OK),
    "shell, full": (QD + 'load("shell")()\nload("full")()\n' + END, ["py> reset()", ">>> dir()", "['qdisk']", ">>>"], FAST),
    "shell again": (QD + 'load("shell")()\nreset()\nload("shell")()\ndir()\nquit\n' + END, ["py> quit", ">>> reset()", ">>> dir()", "['qdisk']", ">>>"], FAST),
}


def one(name):
    keys, want, st = CASES[name]; rows, m = go(keys); got = state(m); used = got.pop("used"); most = 200 + 500 * m[run.build.symbols(run.build.build()[0])["nmod"]] // 2 + 1000 * ("text" in keys)      # the list of dir(); qdisk; loaded text
    return [] if rows[-len(want):] == want and (not st or st == got and used < most) else [(name, rows[-len(want) - 2:], {k: v for k, v in got.items() if st and st[k] != v}, used)]


def main():
    with cf.ThreadPoolExecutor(4) as ex: bad = sum(ex.map(one, CASES), [])
    return not bad, f"{len(CASES)} cases, wrong: {bad}"


if __name__ == "__main__": print(*main())
