"""Interactive mode of the disk, samples/shell.py: editing, history, blocks, RUN/STOP, colors and running out of memory."""
import concurrent.futures as cf, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makedisk, makelib, run

DEL, LEFT, RIGHT, UP, DOWN, HOME, CLR, STOP = "\x14", "\x9d", "\x1d", "\x91", "\x11", "\x13", "\x93", "\x03"
SRC = makedisk.compact((run.ROOT / "samples/shell.py").read_text())     # as on the disk
FULL = "def f():\n  global x\n  x=[]\n  for n in [9000,900,90,9,0]:\n    try:\n      while True: x.append(bytearray(n))\n    except MemoryError: pass\nf()\n"
CASES = [   # keys, last screen rows before the row "py> quit"
    ("1+2\n'a'\ny=6\ny\n1/0\nq+1\n", ["py> 1+2", "3", "py> 'a'", "'a'", "py> y=6", "py> y", "6", "py> 1/0", "ZeroDivisionError line 1", "py> q+1", "NameError: q line 1"]),
    # editing: insertion, past the start and the end, line wrap, scrolling at the bottom, CLR keeps the line
    ("len('ab')" + LEFT * 2 + "xyz" + DEL + RIGHT * 9 + "+1" + HOME + DEL * 2 + "2+\n", ["py> 2+len('abxy')+1", "7"]),
    ("\n" * 30 + "len('" + "a" * 100 + "')" + LEFT * 3 + "b" * 20 + DEL * 5 + HOME + "1+\n", ["bbbbba')", "116"]),
    *[("len('" + "a" * n + "')\n4\n", [str(n), "py> 4", "4"]) for n in (28, 29, 30, 68, 69)],
    ("print('a\"b')\n12" + CLR + "3\n", ["py> 123", "123"]),
    # history: an unfinished line comes back, a long one changes to a short one, no going past the ends
    ("len('" + "a" * 80 + "')\n7\npar" + UP * 5 + DOWN * 9 + "\n" + UP * 2 + "\n", ["py> par", "NameError: par line 1", "py> 7", "7"]),
    ("7\nlen('" + "a" * 80 + "')\n" + UP * 9 + "\n", ["a" * 9 + "')", "80", "py> 7", "7"]),
    # spaces at the ends are removed before the run and the history: the same command is there once, spaces alone not at all
    ("7\n8\n  8  \n   \n" + UP + "+1\n" + UP * 3 + "\n", ["py>   8", "8", "py>", "py> 8+1", "9", "py> 7", "7"]),
    ("  for i in [1]:  \nprint(i)  \n\n" + CLR + UP + "\n\n\n", ["py> for i in [1]:", "..>   print(i)", "..>", "1"]),
    # blocks: automatic indentation, else, brackets, a block from the history
    ("def f(n):\nif n:\nreturn 1\n" + DEL * 2 + "else:\nreturn 2\n\n[f(0),f(1)]\n" + CLR + UP * 2 + "\n\n\n\n\n\nf(1)\n",
     ["py> def f(n):", "..>   if n:", "..>     return 1", "..>   else:", "..>     return 2", "..>", "py> f(1)", "1"]),
    ("try: 1/0\nexcept Exception: print(3)\n\nx=[1,\n2]\n\nx\n", ["py> try: 1/0", "..> except Exception: print(3)", "..>", "3", "py> x=[1,", "..> 2]", "..>", "py> x", "[1, 2]"]),
    # RUN/STOP is held down for a moment: a line, a block and a program are interrupted, the shell is not; also when pressed many times
    ("12+" + STOP + "3\nif 1:\n" + STOP + "4\nwhile True: key()\n\nzzz" + STOP * 3 + "5\n", ["KeyboardInterrupt", "py> 5", "5"]),
    ("raise KeyboardInterrupt\n\nprint('q',end='')\n7\n", ["KeyboardInterrupt", "py> print('q',end='')", "q", "py> 7", "7"]),
    ("help=5\nprint(help)\n8\nhelp\n", ["An empty line ends a block."]),
    ("files\n", ["py> files", "17   shell             seq", "647 blocks free"]),
    ("b='x'*99\na=1\ndef Cc(): return a\n\nvars\nfiles=3\nprint(files)\n",
     ["py> vars", "a = 1", "b = '" + "x" * 31 + "...", "Cc = <function>", "py> files=3", "py> print(files)", "3"]),
]


def one(c):
    keys, want = c
    try: rows = [x for x in run.interactive('load("shell")()\n' + keys + "quit\n", {"shell": SRC}, 700_000_000)[0] if x]
    except RuntimeError as e: return [(want, str(e)[:300])]
    i = rows.index("py> quit") if "py> quit" in rows else 0
    return [] if rows[:i][-len(want):] == want and rows[i + 1:] == [">>>"] else [(want, rows)]


def full(_):
    """Memory full: back to the prompt of the core, where the memory can be freed."""
    rows = [x for x in run.interactive('load("shell")()\nload("f")()\n1\nx=0\nshell()\n2\nquit\n', {"shell": SRC, "f": FULL}, 3_000_000_000)[0] if x]
    return [] if ">>> x=0" in rows and rows[-4:] == ["py> 2", "2", "py> quit", ">>>"] else [("memory", rows)]


def quiet(_):
    """Waiting and typing do not allocate from the heap: garbage collection would stop the cursor for up to 0.7 seconds."""
    hp = []
    for n in (5, 105):
        with tempfile.TemporaryDirectory() as t:
            d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir(); (d / "8/shell.s").write_bytes(run.graph(run.petscii(SRC)))
            run.machine(run.build.build()[0], d, 700_000_000, run.petscii('load("shell")()\n') + b" " * n + b"\x9d\x1d" * n)
            m = (d / "dump").read_bytes(); hp.append(m[0x2b] + 256 * m[0x2c])
    return [] if hp[0] - hp[1] < 1000 else [("memory was used", hp)]


def colors(_):
    with tempfile.TemporaryDirectory() as t:
        d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir(); (d / "8/shell.s").write_bytes(run.graph(run.petscii(SRC)))
        run.machine(run.build.build()[0], d, 700_000_000, run.petscii('load("shell")()\ncolor(3,1,1)\n7777777\nq+1\n8888888\n'))
        m = (d / "dump").read_bytes(); rows = run.screen(d); col = m[65536:66560]
    # the white of the input would be the color of the background: replaced by the color of the output
    want = {"py> 7777777": (5, 3), "7777777": (3, 3), "NameError: q line 1": (10, 10), "py> 8888888": (5, 3), "8888888": (3, 3)}
    got = {r: (col[y * 40] & 15, col[y * 40 + 4] & 15) for y, r in enumerate(rows) if r in want}
    bad = [] if got == want else [("colors", got)]
    if (col[42] & 15, col[58] & 15) != (14, 7): bad.append(("logo", col[42] & 15, col[58] & 15))
    # the colors of a program are undone: bitmap mode paints the screen, a text program does not; end, error in bitmap mode and RUN/STOP
    gfx = "color(5,6,2)\nheap(0x6400)\nv=load('vic')\nv.bitmap(0x4000)\nv.screen(0x6000)\nv.hires()\n"
    for own in ((), (3, 6, 2)):
        for name, text, err in (("a", gfx + "heap(0x4000)\n", None), ("a", gfx + "1/0\n", "ZeroDivisionError line 7"), ("a", gfx + "raise KeyboardInterrupt\n", "KeyboardInterrupt"), ("a", "color(7,1,1)\nprint(5)\n", None)):
            with tempfile.TemporaryDirectory() as t:
                d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir(); (d / "8/vic.s").write_bytes(makelib.files()["vic"])
                for n, s in (("shell", SRC), (name, text)): (d / f"8/{n}.s").write_bytes(run.graph(run.petscii(s)))
                run.machine(run.build.build()[0], d, 900_000_000, run.petscii('load("shell")()\n' + (f"color{own}\n" if own else "") + "7777777\nload('a')()\n\n8888888\n"))
                m = (d / "dump").read_bytes(); rows = run.screen(d); col = m[65536:66560]
            c = own or (15, 0, 0); at = {r: (col[y * 40] & 15, col[y * 40 + 4] & 15) for y, r in enumerate(rows)}
            old = {(c[0], c[0])}            # 7777777 before the program, 8888888 after it
            if {at.get("7777777"), at.get("8888888")} != old or at.get("py> 8888888") != (5, 1) or (m[66560 + 0x21] & 15, m[66560 + 0x20] & 15) != c[1:] or (err and at.get(err) != (10, 10)): bad.append((own, text[-30:], at))
    return bad


def display(m):
    """Sprite of the status display from memory -> (on, state, free KB, length of the used bar, position of the line or None)"""
    rom = (run.ROMS / "chargen-901225-01.bin").read_bytes()
    font = {rom[c * 8:c * 8 + 8]: chr(c + 64) if 0 < c < 27 else chr(c) for c in [32, *range(1, 27), *range(48, 58)]}
    s = m[0x2c0:0x2ff]; txt = "".join(font.get(bytes(s[r * 24 + c + 3 * y] for y in range(8)), "?") for r in (0, 1) for c in range(3))
    row = lambda y: "".join(f"{b:08b}" for b in s[3 * y:3 * y + 3]).rstrip("0")
    ok = row(18) == row(19) == "1" * len(row(18)) and row(16) == row(17) and row(16).count("1") < 2 and row(20) == "1" * 24 and txt[5] == "K"
    if m[66560 + 0x15] >> 7 and (m[66560 + 0x1b] >> 7 or m[66560 + 0x2e] & 15 != 3 or m[66560 + 0x1d] != 128 or m[66560 + 0xe:66560 + 0x10] != bytes([40, 229])): ok = False    # in front of the text, cyan, wide, bottom corner
    return m[66560 + 0x15] >> 7, txt[:3].strip() if ok else ("broken", txt), int(txt[3:5]) if txt[3:5].strip().isdigit() else None, len(row(18)), len(row(16)) - 1 if row(16) else None


def sprite(_):
    """The status display is on from the start, F1 off and back on, state as text, unallocated heap, bar of the used heap and line of the last collection."""
    work = "def w():\n  x=[]\n  for i in range(400): x.append(['a'*20+str(i)])\n  while True: s='b'*200\nw()\n"
    big = "".join(f"def f{i}(a):\n  return a+{i}\n" for i in range(300))
    def look(keys, cycles=700_000_000):
        with tempfile.TemporaryDirectory() as t:
            d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir(); [(d / f"8/{n}.s").write_bytes(makelib.files()[n]) for n in ("status", "edit")]
            for n, s in (("shell", SRC), ("w", work), ("big", big)): (d / f"8/{n}.s").write_bytes(run.graph(run.petscii(s)))
            run.machine(run.build.build()[0], d, cycles, run.petscii('load("shell")()\n') + b"".join(b"\x85" if c == "~" else run.petscii(c) for c in keys))
            m = (d / "dump").read_bytes(); return *display(m), m[44] - m[12], m[44] - m[12] + 0xd0 - m[0x9e], 0 if display(m)[0] else m[66560 + 0x1d]     # the width stays only when it is on
    bar = lambda pages: 24 - ((pages >> 3) + (pages >> 4) + (pages >> 3 & 1))
    bad = [(k, g) for k, w in (("~", 0), ("~~~", 0), ("quit\n", 0), ("~quit\n", 0)) for g in [look(k)] if g[0] != w or g[-1]]
    # the editor does not touch sprites: the display is on during editing and after it (~ leaves the editor), and the next F1 turns it off
    ed = 'load("edit")("hey")\n'
    for k, w in ((ed, (1, "RUN")), (ed + "~", (1, "KEY")), (ed + "~~", (0,))):
        g = look(k)
        if g[:len(w)] != w: bad.append((k, g))
    # at rest the number and the bar are exactly the state of the heap, also when the lower limit has been raised
    for k in ("", "~~", "heap(0x8000)\n", "x=bytearray(20000)\n"):
        on, word, n, used, mark, free, room, _ = g = look(k)            # the number includes the space of the modules
        if (on, word, n, used) != (1, "KEY", room >> 2, bar(free)): bad.append((k, g, bar(free)))
    load = [look('load("big")()\n', c * 1_000_000) for c in range(26, 70, 4)]
    if not {"CMP", "DSK"} <= {g[1] for g in load}: bad.append(("disk and compilation", load))
    # collection repeats about every 1.75 million cycles, and RUN lasts 0.23 of that: a denser interval over the whole round always hits both
    def steady(c):
        g = look('load("w")()\n', c); return g if g[1] in ("RUN", "GC") else look('load("w")()\n', c + 20_000)    # in the middle of drawing: the next frame
    busy = [steady(40_000_000 + c * 150_000) for c in range(13)]
    # memory is updated twice a second and when the state changes: the bar grows to the right from the line and is full during collection
    if {"RUN", "GC"} != {g[1] for g in busy} or not all(g[4] is not None and g[3] > g[4] > 12 for g in busy) or not all(g[2] < 12 and g[3] >= 23 for g in busy if g[1] == "GC"): bad.append(("run and collection", busy))
    return [("status display", bad)] if bad else []


def main():
    with cf.ThreadPoolExecutor(4) as ex:
        jobs = [ex.submit(full, 0), ex.submit(quiet, 0), ex.submit(colors, 0), ex.submit(sprite, 0), *[ex.submit(one, c) for c in CASES]]; bad = sum((j.result() for j in jobs), [])
    return not bad, f"{len(CASES) + 4} cases, wrong: {bad}"


if __name__ == "__main__": print(main())
