"""Runs a program in the windowless C64 emulator (tools/emu.c) and returns the lines of its output.
Drive 8 = the test's own files, drive 9 = input SRC and output OUT. A .bas file is run with BASIC V2."""
import ast, functools
import contextlib, io, os, pathlib, re, shutil, subprocess, sys, tempfile, threading
sys.path.insert(0, str(pathlib.Path(__file__).parent))
import build

ROOT = build.ROOT
VICE = pathlib.Path(os.environ.get("VICE_BIN", "/Applications/vice-arm64-gtk3-3.10/bin"))
# the ROMs are not in the repository: they are read from the VICE installation
ROMS = pathlib.Path(os.environ.get("C64_ROMS", VICE.parent / "VICE.app/Contents/Resources/share/vice/C64"))


def sh(*a, **k):
    return subprocess.run([str(x) for x in a], capture_output=True, text=True, **k)


def petscii(text):
    """ASCII -> PETSCII in lower case mode."""
    tr = {"\n": 13, "|": 0xDD, "~": 0xDE, "_": 0x5F}
    return bytes(tr.get(c) or (ord(c) - 32 if "a" <= c <= "z" else ord(c) + 128 if "A" <= c <= "Z" else ord(c))
                 for c in text if ord(c) < 128)


def ascii_(data):
    return "".join("\n" if c == 13 else "|" if c == 0xDD else "~" if c == 0xDE else chr(c + 32) if 0x41 <= c <= 0x5A else chr(c - 128) if 0xC1 <= c <= 0xDA
                   else chr(c - 32) if 0x61 <= c <= 0x7A else chr(c) for c in data)


def graph(chars):
    """The bytes of a string as a file of the save command (src/image.asm): a 1-tuple whose item is the string."""
    n = len(chars); size = (n + 7) & ~1; total = size + 8 + 12; top = 0x9000
    w = lambda *v: b"".join((x & 0xFFFF).to_bytes(2, "little") for x in v)
    root = top - total; data = root + 12; text = data + 8
    return (bytes([1, top >> 8]) + w(total, root + 4) + w(13, 0) + b"\x35" + w(data + 4) + b"\0" + w(1, 1) +
            w(9, 0) + b"\x30" + w(text + 4) + b"\0" + w(size, 0, n) + chars + bytes(size - 6 - n))


def ungraph(f):
    """The bytes of the string in a file of the save command."""
    top, total, root = f[1] << 8, int.from_bytes(f[2:4], "little"), int.from_bytes(f[4:6], "little")
    at = lambda a, k=2: int.from_bytes(f[6 + ((a - top) & 0xFFFF) - 65536 + total:][:k], "little")
    assert f[0] == 1 and len(f) == total + 6, "not an object graph"
    s = at(at(root + 1) + 1); i = 6 + s - top + total
    assert at(at(root + 1), 1) == 0x30, "not a string"
    return f[i + 2:i + 2 + at(s)]


LOCK = threading.Lock()


RANK = {bool: 0, int: 0, float: 0, type(None): 0x21, str: 0x30, tuple: 0x32}


def order(a, b):
    """Order of dictionary keys, see keycmp in src/dict.asm."""
    x, y = RANK[type(a)], RANK[type(b)]
    if x != y: return -1 if x < y else 1
    if x == 0x32:
        for i, j in zip(a, b):
            if c := order(i, j): return c
        a, b = len(a), len(b)
    return 0 if a == b else -1 if a < b else 1


class Sorted(dict):
    """A Python dictionary that is iterated in key order as on the C64."""
    def __iter__(self): return iter(sorted(super().keys(), key=functools.cmp_to_key(order)))
    def keys(self): return list(self)
    def values(self): return [self[k] for k in self]
    def items(self): return [(k, self[k]) for k in self]
    def __repr__(self): return "{" + ", ".join(f"{k!r}: {v!r}" for k, v in self.items()) + "}"


class Wrap(ast.NodeTransformer):
    def visit_Dict(self, n):
        self.generic_visit(n)
        return ast.copy_location(ast.Call(ast.Name("__sorted", ast.Load()), [n], []), n)

    def visit_Call(self, n):
        """What is called can be text: t(1) -> __code(t)(1)."""
        self.generic_visit(n)
        if not isinstance(n.func, ast.Attribute): n.func = ast.copy_location(ast.Call(ast.Name("__code", ast.Load()), [n.func], []), n)
        return n


def compiled(src): return compile(ast.fix_missing_locations(Wrap().visit(ast.parse(src))), "test", "exec")


def cpython(src, env=None):
    """The same program in CPython: the text of its output. Capturing the output is shared by all threads."""
    f = io.StringIO(); g = dict(env or {}) | {"__sorted": Sorted}

    def code(t):
        """A string can be called: a nameless def is a function, other text a program that is run at global level."""
        if not isinstance(t, str): return t
        fun = re.sub(r"\A((?:\s|#.*\n)*)def\s*\(", r"\1def __f(", t)
        if fun != t: exec(compiled(fun), g); return g.pop("__f")
        return lambda: exec(compiled(t), g)
    g["__code"] = code
    with LOCK, contextlib.redirect_stdout(f): exec(compiled(src), g)
    return f.getvalue()


def emulator():
    with LOCK: return _emulator()


def _emulator():
    exe, src = ROOT / "build/emu", ROOT / "tools/emu.c"
    if not exe.exists() or exe.stat().st_mtime < src.stat().st_mtime:
        exe.parent.mkdir(exist_ok=True); tmp = exe.with_suffix(f".{os.getpid()}")
        r = sh("cc", "-O2", "-Wall", "-o", tmp, src)
        if r.returncode: raise SystemExit(r.stderr)
        tmp.replace(exe)
    return exe


def machine(prg, d, cycles, keys=None, opt=()):
    """Starts the machine; d/8 and d/9 are the disks and d/dump the memory at the end."""
    opt = [*opt]
    if keys is not None: (d / "keys").write_bytes(keys); opt += ["-keys", d / "keys"]
    return sh(emulator(), "-roms", ROMS, "-prg", prg, "-sys", f"{pathlib.Path(prg).with_suffix('')}.", "-8", d / "8", "-9", d / "9", "-cycles", cycles, "-dump", d / "dump", *opt, timeout=170)


def screen(d):
    """The text screen as lines."""
    m = (d / "dump").read_bytes()[0x400:0x7E8]
    def ch(c):
        c &= 127
        return chr(c + 96) if 1 <= c <= 26 else chr(c) if 32 <= c <= 90 else {0: "@", 27: "[", 28: "\\", 29: "]", 30: "^", 31: "_", 93: "|"}.get(c, "?")
    return ["".join(map(ch, m[i:i + 40])).rstrip() for i in range(0, 1000, 40)]


def run(path, cycles=300_000_000, prg=None, files={}, after=None):
    """Returns the lines of the output. The C64 itself tokenizes, compiles and runs a .py file.
    files: {name: text} for drive 8, after(directory) is called after the run: the files of the disk are name.s."""
    path = pathlib.Path(path); d = pathlib.Path(tempfile.mkdtemp(prefix="pyc64-")); (d / "8").mkdir(); (d / "9").mkdir()
    if path.suffix == ".bas":
        prog = d / "prog.prg"; out = d / "8/out.s"
        r = sh(VICE / "petcat", "-w2", "-o", prog, "--", path)
        if r.returncode: raise SystemExit(r.stderr)
    else:
        prog = prg or build.build(test=True)[0]; out = d / "9/out.s"
        (d / "9/src.s").write_bytes(petscii(path.read_text()))
    for n, text in files.items(): (d / f"8/{n}.s").write_bytes(text if isinstance(text, bytes) else graph(petscii(text)))
    r = machine(prog, d, cycles)
    if r.returncode or not out.exists(): raise RuntimeError(f"{path.name}: exit {r.returncode}, {r.stderr.strip()}, {d}")
    if after: after(d / "8")
    text = ascii_(out.read_bytes()).split("\n")
    shutil.rmtree(d)            # a failed run is kept for inspection
    return [x.strip() for x in text if x.strip()]


def interactive(keys, files={}, cycles=300_000_000, prg=None):
    """Types the text to the real system. Returns (lines of the screen, {file: text})."""
    with tempfile.TemporaryDirectory(prefix="pyc64-") as t:
        d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir()
        for n, text in files.items(): (d / f"8/{n}.s").write_bytes(text if isinstance(text, bytes) else graph(petscii(text)))
        r = machine(prg or build.build()[0], d, cycles, b"".join(petscii(c) if c == "\n" or " " <= c <= "~" else bytes([ord(c)]) for c in keys))
        if r.returncode: raise RuntimeError(f"exit {r.returncode}, {r.stderr.strip()}\n" + "\n".join(screen(d)))
        return screen(d), {f.stem: ascii_(ungraph(f.read_bytes())) for f in (d / "8").glob("*.s") if not isinstance(files.get(f.stem), bytes)}


if __name__ == "__main__":
    for f in sys.argv[1:]: print(f, *run(f), sep="\n  ")
