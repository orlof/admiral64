"""The pager on the disk, samples/less.py: the screen after random key presses compared with a model, and the files command of the
shell, which uses it."""
import concurrent.futures as cf, pathlib, random, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makedisk, run

SRC, SHELL = (makedisk.compact((run.ROOT / f"samples/{n}.py").read_text()) for n in ("less", "shell"))      # as on the disk
UP, DOWN, HOME, STOP = "\x91", "\x11", "\x13", "\x03"


def go(keys, files, cycles=60_000_000):
    """The screen when the keys have been read; the program may be left waiting."""
    with tempfile.TemporaryDirectory(prefix="pyc64-") as t:
        d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir()
        for n, s in files.items(): (d / f"8/{n}.s").write_bytes(run.graph(run.petscii(s)))
        run.machine(run.build.build()[0], d, cycles, b"".join(run.petscii(c) if c == "\n" or " " <= c <= "~" else bytes([ord(c)]) for c in keys))
        return run.screen(d)


def view(lines, keys):
    """Model: what less shows."""
    rows = [s[i:i + 39] for s in lines for i in range(0, max(len(s), 1), 39)]; n = len(rows); t = 0
    for c in keys: t = max(0, min({" ": t + 24, "b": t - 24, DOWN: t + 1, UP: t - 1, HOME: 0}.get(c, t), n - 24))
    return [s.rstrip() for s in (rows[t:t + 24] + [""] * 24)[:24]] + [f"{t + 1}-{min(t + 24, n)}/{n}  space/b page  q quit"]


ODD = str.maketrans("{}~`", "????")       # these have no screen character of their own


def pager(c):
    name, lines, keys = c; text = "\n".join(lines)
    got = go('less=load("less")\nless(load("t"))\n' + keys, {"less": SRC, "t": text}, 100_000_000); want = [s.translate(ODD) for s in view(lines, keys)]
    return [] if got == want else [(name, keys, [(i, a, b) for i, (a, b) in enumerate(zip(got, want)) if a != b][:4])]


def variables(c):
    """vars: n variables and kb kilobytes allocated. When there is little space, the lines are printed at once and the compiler does not make room."""
    name, n, kb, keys, want = c; got = go(f'load("shell")()\nfor i in range({n}): ("a"+str(100+i)+"=i")()\n\nz=[bytearray(1000) for i in range({kb})]\ncls()\nvars\n' + keys, {"shell": SHELL, "less": SRC}, 150_000_000)
    return [] if want(got) else [(name, got)]


def shell(c):
    """files: n files on the disk. A short list is printed, a long one is paged, and without less everything is printed."""
    name, n, less, keys, want = c; files = {"shell": SHELL, **({"less": SRC} if less else {})}
    files |= {f"f{i:03d}": "x" for i in range(n - len(files))}; got = go('load("shell")()\ncls()\nfiles\n' + keys, files, 150_000_000)
    return [] if want(got) else [(name, got)]


def main():
    r = random.Random(5); ks = lambda n: "".join(r.choice([" ", "b", DOWN, DOWN, DOWN, UP, UP, UP, HOME, "x"]) for _ in range(n))
    long = [f"{i} " + "abcdefghij" * r.choice([0, 1, 3, 4, 8, 12]) for i in range(40)]
    jobs = [("random", long if i % 2 else [f"line {j}" for j in range(70)], ks(25)) for i in range(6)]
    jobs += [("lines", [f"line {j}" for j in range(n)], k) for n in (1, 23, 24, 25, 26) for k in ("", " ", DOWN + DOWN + UP)]
    jobs += [("width", ["a" * n + "." for n in (0, 37, 38, 39, 77, 78)] * 5, " " + UP * 3), ("empty", [""], " "), ("empty lines", [""] * 30 + ["final"], " ")]
    for p in sorted((run.ROOT / "samples").glob("*.py")):       # the programs on the disk as source, 19 kB together
        s = p.read_text(); jobs += [(p.stem, (makedisk.compact(s) if p.stem in makedisk.COMPACT else s).split("\n"), " " * k) for k in (0, 2, 20)]
    jobs += [("19 kB", "".join(c for c in (run.ROOT / "samples/shell.py").read_text() * 3 if c < "~")[:19000].split("\n"), k) for k in ("", " " * 40)]
    cut = lambda s: s[:36] + "..."      # a vars line of the shell
    vs = [("vars, 24 lines", 22, 0, "", lambda s: s[:22] == [f"a{100 + i} = {i}" for i in range(22)] and s[23].startswith("z = ") and s[24] == "py>"),
          ("vars 40", 40, 0, " ", lambda s: s[24].startswith("19-42/42  space") and s[21] == "a139 = 39" and s[23].startswith("z = ")),
          # nested big value (like a library) and a list inside itself: only one line's worth is formatted, so the time is under
          # 10 s and not 40
          ("vars, big values", 2, 9, "b=(z[0],1)\nc=[1]\nc.append(c)\nd=[(1,),(),[],'x',(2,None)]\ncls()\nt=ticks()\nvars\nprint(ticks()-t<600)\n",
           lambda s: "True" in s and all(x in s for x in ("b = (<bytearray: 1000>, 1)", "c = " + "[1, " * 8 + "...", "d = [(1,), (), [], 'x', (2, None)]", cut("z = [" + "<bytearray: 1000>, " * 3)))),
          # a dictionary by the same rules: a big value or key does not slow it down, a short one is as in str
          ("vars, dictionaries", 2, 9, "b=[1:z,2:z]\nc=[:]\nc['x']=c\nd=[2:'q',1:[:],(1,2):[3:None]]\ne=[:]\nfor i in range(99): e[i]=z\n\nf=['a'*60:z]\nh=bytearray(9)\nj=['a':h,'b':[h]]\ng=['k'*33:'v'*9]\ncls()\nt=ticks()\nvars\nprint(ticks()-t<600)\n",
           lambda s: "True" in s and all(x in s for x in (cut("b = [1:[" + "<bytearray: 1000>, " * 3), "c = " + "['x':" * 6 + "['...", "d = [1:[:], 2:'q', (1, 2):[3:None]]", cut("e = [0:[" + "<bytearray: 1000>, " * 3), "f = ['" + "a" * 30 + "...",
                                                           "g = ['" + "k" * 30 + "...", "h = <bytearray: 9>", cut("j = ['a':<bytearray: 9>, 'b':[<bytearray: 9>]]")))),
          ("vars, low memory", 40, 26, "", lambda s: s[-1] == "py>" and s[-4] == "a139 = 39" and s[-2].startswith("z = "))]
    row = lambda s: s.split()[1:2]
    cases = [("24 lines", 23, True, "", lambda s: "space" not in s[-1] and row(s[0]) == ["f000"] and s[23].endswith("blocks free") and s[24] == "py>"),
             ("25 lines", 24, True, "", lambda s: s[24].startswith("1-24/25  space") and row(s[0]) == ["f000"]),
             ("to the end", 24, True, " ", lambda s: s[24].startswith("2-25/25  space") and s[23].endswith("blocks free")),
             ("quit and again", 40, True, "q7\nfiles\n q8\n", lambda s: s[-3:] == ["py> 8", "8", "py>"] and s[-4].endswith("blocks free")),
             ("RUN/STOP", 40, True, STOP + "7\n", lambda s: s[-3:] == ["py> 7", "7", "py>"] and "Keyb" not in "".join(s)),
             ("RUN/STOP while paging", 40, True, " " * 3 + "x" * 200 + STOP + "\n7\n", lambda s: s[-3:] == ["py> 7", "7", "py>"] and "free" in s[-5] + s[-4]),   # a key pressed when RUN/STOP is released may be lost: hence RETURN
             ("full disk", 144, True, " " * 9, lambda s: s[24].startswith("122-145/145  space") and s[23].endswith("blocks free")),
             ("without less", 40, False, "7\n", lambda s: s[-3:] == ["py> 7", "7", "py>"] and s[-4].endswith("blocks free") and "Error" not in "".join(s))]
    with cf.ThreadPoolExecutor(4) as ex: bad = sum([*ex.map(pager, jobs), *ex.map(shell, cases), *ex.map(variables, vs)], [])
    return not bad, f"{len(jobs)} views, {len(cases)} disk and {len(vs)} variable listings, wrong: {bad}"


if __name__ == "__main__": print(*main())
