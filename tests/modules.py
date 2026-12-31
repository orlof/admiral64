"""The compiler at the top of the heap (src/module.asm): the heap takes its place, and it comes back from the disk. Also big texts
in the editor (lib/edit.asm)."""
import concurrent.futures as cf, pathlib, shutil, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makedisk, makelib, run

F = "def f(n):\n if n<2: return 1\n return n*f(n-1)\n\n"
MATH = "print(f(10),sin(1),7/3,-7//2,300*200)\n"; MATHS = "3628800 0.841470985 2.33333333 -4 60000"
TOP = "print(peek(158))\n"                       # upper limit of the heap (page)
ALL = str(run.build.symbols(run.build.build()[0])["M1BASE"] >> 8)
FULL = "MemoryError: del name or reset()"
DISK = "insert system disk, press return"
# name: typed keys, outputs in order (without prompt lines), modules on the disk
CASES = {
    "all in memory": (F + MATH + TOP, [MATHS, ALL], "admiral"),
    "whole heap": ("x=bytearray(39300)\nx=0\nprint(700+len(files()))\n" + F + MATH + TOP, ["701", MATHS, ALL], "admiral"),
    "files without the compiler": ("def f():\n x=bytearray(36000)\n return 700+len(files()),peek(158)\n\nprint(f())\n" + MATH.replace("f(10)", "3628800"), ["(701, 208)", MATHS], "admiral"),
    # the compiler is gone: only lines that free memory are accepted
    "compiler makes room": (F + "x=bytearray(36000)\nprint(1)\nheap(0x6400)\ndel x\n" + MATH, [FULL, FULL, MATHS], "admiral"),
    "big bytearray": ("def f():\n x=bytearray(36000)\n print(x)\n\nf()\n", ["<bytearray: 36000>"], "admiral"),
    "freeing by assignment": ("x=bytearray(36000)\nx = 0\nprint(5)\n", ["5"], "admiral"),
    "program goes on without the compiler": ("def g():\n x=bytearray(36000)\n s=0\n for i in range(0,36000,1000):\n  x[i]=i//1000\n  s+=x[i]*1.5\n return s\n\nprint(g())\nprint(g())\n", ["945.0", "945.0"], "admiral"),
    "disk missing": ("x=bytearray(36000)\ndel x\n\n", [DISK, DISK], None),
    "disk of the wrong build": ("x=bytearray(36000)\ndel x\n\n", [DISK, DISK], "test"),
}


def one(name, packed=False):
    keys, want, mods = CASES[name]; prg, _ = run.build.build(); run.build.build(test=True)
    with tempfile.TemporaryDirectory() as t:
        d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir(); shutil.copy(makedisk.packed(prg) if packed else prg, d / "admiral.prg")
        for m in run.build.MODULES if mods else (): shutil.copy(prg.with_name(f"{mods}.{m}"), d / f"admiral.{m}")
        r = run.machine(d / "admiral.prg", d, 600_000_000, run.petscii(keys)); out = " ".join(l for l in run.screen(d)[5:] if l and l[:3] not in (">>>", "..."))
    at = 0
    for w in want:                                  # a typed line that wraps may be left in between
        k = out.find(w, at)
        if k < 0: return [(name, packed, w, out[-300:])]
        at = k + len(w)
    return [(name, packed, r.stderr)] if r.returncode else []


def edit(kb, keys, want):
    """A big text in the editor: the compiler makes room when the text does not fit otherwise. keys in the editor, want(text) = result."""
    prg, _ = run.build.build(); text = "".join(f"{i:04d} {'line' * (i % 8)}\n" for i in range(kb * 1024 // 20))
    s, f = run.interactive(F + f"edit=load('edit')\nu=edit(load('t'))\n{keys}save('o',u)\nu=0\nv=edit('two')\n1\x85print(v)\n" + MATH, {"t": text, "edit": makelib.files()["edit"]}, prg=prg, cycles=900_000_000)
    bad = [] if f.get("o") == want(text) else [("edit", kb, len(f.get("o", "")), s[-6:])]
    return bad + [("edit", kb, w, s[-8:]) for w in ("1two", MATHS) if w not in " ".join(s)]


def main():
    cut = lambda t: t[t.index("\n") + 1:] + t[:t.index("\n") + 1]             # first line to the end
    edits = [(5, "a\x85", lambda t: "a" + t), (12, "a\x85", lambda t: "a" + t), (17, "a\x85", lambda t: "a" + t), (14, "\x87\x87b\x8b\x85", lambda t: t.replace("\n0044", "\nb0044")),
             (13, "\x86\x86" + "\x87" * 90 + "\x8a\x85", cut), (16, "abc\x89y", lambda t: t)]
    jobs = [(n, False) for n in CASES] + [("whole heap", True)] * bool(shutil.which("exomizer"))
    with cf.ThreadPoolExecutor(4) as ex: bad = sum(ex.map(lambda j: one(*j), jobs), []) + sum(ex.map(lambda e: edit(*e), edits), [])
    return not bad, f"{len(jobs) + len(edits)} cases, wrong: {bad}"


if __name__ == "__main__": print(main())
