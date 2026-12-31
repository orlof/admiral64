"""Assembles the machine code libraries: lib/*.asm -> a file that load reads: {name: (bytearray, offset)}.

The source line "; export name = label" exports a function to programs. The code is assembled at three addresses: the words that differ are the
relocation table, and if half of an address (#<label or #>label) depends on the location, the source is rejected.
Line "; export = label": the value of the file is directly (bytearray, offset). Line "; attach module" adds the fast math module (src/qmath.asm).
Line "; py file.py" adds the functions of the file to the library as text (nameless def): they are compiled on the first call."""
import functools, pathlib, re, subprocess, sys, tempfile
import build, run

HDR = 5
BASES = (0x5000, 0x5101, 0x62F3)


def w(*v): return b"".join((x & 0xFFFF).to_bytes(2, "little") for x in v)


def image(value, top=0x9000):
    """A value in the format of the save command (src/image.asm). The same Python object is stored once."""
    blobs, seen = [], {}                # objects from top to bottom: (address, bytes)
    at = top

    def alloc(data, kids):
        nonlocal at
        size = (len(data) + 5) & ~1; at -= size
        blobs.insert(0, w(size | kids, 0) + data + bytes(size - 4 - len(data))); return at + 4

    def seq(typ, data, n, kids):
        d = alloc(data, kids); return bytes([typ]) + w(alloc(b"\x35" + w(d) + b"\0" + w(n, n), 1))

    def val(v):
        if type(v) is int: assert 0 <= v < 65536; return b"\0" + w(v)
        if id(v) in seen: return seen[id(v)]
        if type(v) is str:
            r = b"\x30" + w(alloc(w(len(v)) + run.petscii(v), 0))
        elif type(v) is bytes: r = seq(0x33, v, len(v), 0)
        elif type(v) is tuple: r = seq(0x32, b"".join(map(val, v)), len(v), 1)
        elif type(v) is dict: r = seq(0x34, b"".join(val(x) for k in sorted(v) for x in (k, v[k])), 2 * len(v), 1)
        else: raise TypeError(type(v))
        seen[id(v)] = r; return r
    root = val((value,)); root = root[1] | root[2] << 8
    return bytes([1, top >> 8]) + w(top - at, root) + b"".join(blobs)


def assemble(src, base, core):
    with tempfile.TemporaryDirectory() as d:
        o = pathlib.Path(d) / "o"
        r = subprocess.run(["acme", "-f", "plain", f"-DBASE={base}", *(f"-D{n}={core[s]}" for n, s in NEEDS.items()), "-o", str(o), "-l", str(o) + ".l", str(src)],
                           cwd=build.ROOT, capture_output=True, text=True)
        if r.returncode: raise SystemExit(r.stdout + r.stderr)
        return o.read_bytes(), symbols(pathlib.Path(str(o) + ".l"))


def symbols(p): return {n: int(v, 16) for n, v in re.findall(r"^\s*(\w+)\s*=\s*\$([0-9a-f]+)\b", p.read_text(), re.M)}


def check_abi(sym, core, prg):
    """The zero page locations and services used by a library must be the same as in the system."""
    for n in ABI:
        if core[n] != sym[n]: raise SystemExit(f"{n}: library ${sym[n]:x}, system ${core[n]:x}")
    code = prg.read_bytes()
    for s, c in SERVICES.items():
        i = core["core_src"] - 0x801 + 2 + sym[s] - core["CORE"]; assert code[i:i + 3] == b"\x4c" + w(core[c]), f"service {s}"


SERVICES = {"SYS_TEXT": "textmode", "SYS_OUT": "cout", "SYS_GFX": "needgfx", "SYS_ITEM": "fetchel", "SYS_SEQ": "loadany", "SYS_NONE": "isnone", "SYS_ARG": "argb", "SYS_ERR": "error",
            "SYS_MOD": "sysmod", "SYS_TOP": "systop", "SYS_STR": "sysstr", "SYS_VAL": "sysval"}
ABI = "typ lo hi gfx gcol p g1 g2 g3 a1 a2 t0 t1 t2 t3 n1 n2 ls vs b1 b2 idx TY_NONE TY_STR TY_FUN E_TYPE E_VALUE E_IO ubase vmap vscr vchr hlim htop hp gcon live phase DATA IRQCODE optab vload vlend vadd vsub vmul vdiv perm gtop sysid errline HEAPTOP RAMIO KERN".split()
# names that depend on the system, for the libraries qmath and qdisk
NEEDS = {n.upper(): n for n in "IDENT M1BASE M3TOP M3BASE USER TAB mfun tfadd kexp LB capp kload OP_pnone OP_ret".split()}


@functools.lru_cache(None)
def library(name, prg=None):
    """({function: (code, offset)}, words to correct). Function "" is the value of the library as such. prg = the system build"""
    prg = prg or build.build()[0]; core = symbols(prg.with_suffix(".lbl")); src = pathlib.Path(name) if str(name).endswith(".asm") else build.ROOT / f"lib/{name}.asm"; text = src.read_text()
    out = [assemble(src, b, core) for b in BASES]; (x, sym), codes = out[0], [c for c, _ in out]
    check_abi(sym, core, prg); near = lambda i: max((v, n) for n, v in sym.items() if v <= BASES[0] + i and v >= BASES[0])[1]
    fix, i, last = [], 0, 0
    while i < len(x):
        if len({c[i] for c in codes}) > 1:
            words = [int.from_bytes(c[i:i + 2], "little") for c in codes]
            if len({(v - b) & 0xFFFF for v, b in zip(words, BASES)}) != 1: raise SystemExit(f"{src}: half of an address at {i}, {near(i)}")
            if i not in (1, 3): fix.append(i)
            i += 2; continue
        i += 1
    table = bytearray()
    for i in fix:
        while i - last > 254: table.append(255); last += 255
        table.append(i - last); last = i
    assert sym["libtab"] - BASES[0] == len(x)
    if "\n; attach module\n" in text: x += prg.with_suffix(".qmath").read_bytes()[2:]
    code = bytearray(x) + table + b"\0"; code[3:5] = w(len(x)); code = bytes(code)
    exp = re.findall(r"^; export (\w*) ?= (\w+)", text, re.M); assert exp
    lib = {n: (code, sym[l] - BASES[0] - HDR) for n, l in exp}
    for f in re.findall(r"^; py (\S+)", text, re.M):
        for t in re.split(r"^(?=def )", (build.ROOT / "lib" / f).read_text(), flags=re.M):
            if t.strip(): lib[re.match(r"def (\w+)", t)[1]] = re.sub(r"^def \w+", "def", t.rstrip())
    return lib, len(fix)


def labels(name, prg):
    """The labels of a library from the start of the object's data."""
    _, sym = assemble(build.ROOT / f"lib/{name}.asm", BASES[0], symbols(prg.with_suffix(".lbl"))); return {n: v - BASES[0] for n, v in sym.items()}


def names(): return sorted(p.stem for p in (build.ROOT / "lib").glob("*.asm") if "; export " in p.read_text())


def files(prg=None):
    """{name: file}. The libraries qmath and qdisk work only with the build prg."""
    return {n: image(l.get("", l)) for n in names() for l in [library(n, prg)[0]]}


if __name__ == "__main__":
    for n in names():
        l, k = library(n); f = image(l)
        print(f"{n:8} code {len(next(v for v in l.values() if type(v) is tuple)[0])}, relocations {k}, file {len(f)} bytes:", *l)
