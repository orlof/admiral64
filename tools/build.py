"""Assembles the system: build/admiral.prg. The tables are made from src/ops.txt and src/tokens.txt."""
import functools, pathlib, re, subprocess, sys, tempfile, threading, zlib

ROOT = pathlib.Path(__file__).resolve().parent.parent
SYM = {"==": "EQ", "!=": "NE", "<=": "LE", ">=": "GE", "<<": "SHL", ">>": "SHR", "//": "FDIV",
       "<": "LT", ">": "GT", "|": "BOR", "^": "BXOR", "&": "BAND", "+": "ADD", "-": "SUB",
       "*": "MUL", "/": "DIV", "%": "MOD", "=": "ASSIGN", "(": "LPAR", ")": "RPAR", "[": "LBRA",
       "]": "RBRA", ",": "COMMA", ":": "COLON", ".": "DOT",
       ";": "SEMI", "str": "STRFN"}
# priority and opcode, for comparisons the condition: less 1 + greater 2 + equal 4
BIN = {"==": (4, 4), "!=": (4, 3), "<=": (4, 5), ">=": (4, 6),
       "<": (4, 1), ">": (4, 2), "|": (5, "bor"), "^": (6, "bxor"), "&": (7, "band"),
       "<<": (8, "shl"), ">>": (8, "shr"), "+": (9, "add"), "-": (9, "sub"),
       "*": (10, "mul"), "/": (10, "div"), "//": (10, "floordiv"), "%": (10, "mod")}
MATH = "sin cos tan atan exp log sqrt".split()      # order = fntab in romfn.asm
VARARGS, VOID = 0x80, 0x40
FN = {"print": ("print", VARARGS), "range": ("range", VARARGS), "peek": ("peek", 1), "poke": ("poke", 2 | VOID),
      "sys": ("sys", 1 | VOID), "ticks": ("ticks", 0), "random": ("random", 0), "abs": ("abs", 1),
      "int": ("int", 1), "len": ("len", 1), "chr": ("chr", 1), "ord": ("ord", 1), "str": ("str", 1),
      "float": ("float", 1), "bytearray": ("bytearray", 1), "input": ("input", VARARGS),
      "save": ("save", 2 | VOID), "load": ("load", 1), "dir": ("dir", 0), "files": ("files", 0), "dos": ("dos", 1 | VOID), "err": ("error", 0),
      "list": ("list", VARARGS), "tuple": ("tuple", VARARGS), **{m: ("fn", 1) for m in MATH}}
LIB = "cls color at key joy wait heap reset".split()      # order = the tables in gfx.asm
FN |= {n: ("lib", VARARGS if n in ("key", "joy") else VARARGS | VOID) for n in LIB}
T_BIN0 = 8


def pet7(c):
    """7-bit internal character: lower case $41-, upper case $61-."""
    return ord(c) - 32 if c.islower() else ord(c) + 32 if c.isupper() else ord(c)


def tables(d):
    d.mkdir(exist_ok=True)
    ops = (ROOT / "src/ops.txt").read_text().split()
    assert ops.index("jf") % 2 == 0 and ops.index("jt") == ops.index("jf") + 1
    for g in "ldg stg loopg".split():       # families in the same order, see src/peep.asm
        assert ops.index(g.replace("g", "l")) - ops.index(g) == ops.index("ldl") - ops.index("ldg"), g
    (d / "optab.inc").write_text("".join(f"        !word op_{n}\n" for n in ops))
    rows = [l.split(maxsplit=1) for l in (ROOT / "src/tokens.txt").read_text().splitlines()]
    syms = " ".join(r for k, r in rows if k == "sym").split()
    kws = " ".join(r for k, r in rows if k == "kw").split()
    meths = " ".join(r for k, r in rows if k == "meth").split()
    fns = kws[kws.index("print"):kws.index("min")]
    assert syms[:len(BIN)] == [s for s in syms if s in BIN]
    gen = [f"OP_{n} = {i * 2}" for i, n in enumerate(ops)]
    gen += [f"T_{SYM.get(n, n.upper())} = {T_BIN0 + i}" for i, n in enumerate(syms + kws)]
    gen += [f"T_SORT = T_METH0+{meths.index('sort')}"]
    gen += [f"NOPS = {len(ops)}"]
    gen += [f"T_BIN0 = {T_BIN0}", f"NBIN = {len(BIN)}", "T_FN0 = T_PRINT", f"T_METH0 = {T_BIN0 + len(syms + kws)}", "T_EXC0 = T_EXCEPTION", "T_LIB0 = T_CLS", f"FN_PEEK = {fns.index('peek')}", f"FN_MATH0 = {fns.index('sin')}"]
    assert T_BIN0 + len(syms + kws + meths) < 256 and len(ops) <= 128
    assert fns[fns.index("sin"):][:len(MATH)] == MATH and fns[-len(LIB):] == LIB
    (d / "gen.inc").write_text("\n".join(gen) + "\n")

    def strings(label, words):
        out = [label]
        for w in words:
            b = [pet7(c) for c in w]; b[-1] |= 0x80
            out.append("        !byte " + ",".join(map(str, b)))
        assert sum(map(len, words)) < 255       # match (src/front3.asm) goes through the table with one byte index
        return out + ["        !byte 0"]
    parts, head = [[], []], [0] * 26        # lower case words by first letter in two tables, see ident
    split = next(c for c in range(26) if sum(len(w) for w in kws if "a" <= w[0] <= chr(97 + c)) > 128)
    for c in range(26):
        low = parts[c >= split]
        g = [w for w in kws if w[0] == chr(97 + c)]
        for i, w in enumerate(g):
            if not i: head[c] = len(low) + 1
            b = [pet7(x) for x in w[1:]]; b[-1] |= 0x80
            low += [T_BIN0 + len(syms) + kws.index(w) | (0x80 if i == len(g) - 1 else 0)] + b
    assert max(map(len, parts)) < 256, "ident (src/front.asm) handles tables of 255 bytes"
    assert T_BIN0 + len(syms + kws) <= 128      # bit 7 of a token marks the last word of the letter
    row = lambda l, v: f"{l} !byte " + ",".join(map(str, v))
    (d / "tables.inc").write_text("\n".join(
        strings("symtab", syms) + strings("methtab", meths) + [
            row("kwhead", head), row("kwlow", parts[0]), row("kwlow2", parts[1]), f"KWSPLIT = {65 + split}",
            row("binprec", [BIN[s][0] for s in syms[:len(BIN)]]),
            row("binop", [f"OP_{o}" if isinstance(o, str) else o for o in (BIN[s][1] for s in syms[:len(BIN)])]),
            row("fnop", ["OP_" + FN[f][0] for f in fns]),
            row("fnargs", [FN[f][1] for f in fns])]) + "\n")
    (d / "uptab.inc").write_text("\n".join(strings("uptab", [w for w in kws if w[0].isupper()])) + "\n")


def symbols(prg):
    return {n: int(v, 16) for n, v in re.findall(r"^\s*(\w+)\s*=\s*\$([0-9a-f]+)\b", prg.with_suffix(".lbl").read_text(), re.M)}


LOCK = threading.Lock()
MODULES = {"compiler": ("m1_src", "M1BASE", "M1LOAD")}


def build(test=False, stress=False):
    with LOCK: return _build(test, stress)      # tests ask for the same build from many threads


@functools.lru_cache(None)
def _build(test, stress):
    d = ROOT / "build"; tables(d)
    out = d / ("stress.prg" if stress else "test.prg" if test else "admiral.prg")
    ident = zlib.crc32(b"".join(f.read_bytes() for f in sorted((ROOT / "src").iterdir()) + [pathlib.Path(__file__)]) + bytes([test, stress])) & 0xFFFF | 1      # the low byte is not 0, see need
    def acme(out, reloc):
        r = subprocess.run(["acme", "-f", "cbm", f"-DTEST={int(test)}", f"-DSTRESS={int(stress)}", f"-DIDENT={ident}", f"-DRELOC={reloc}", "-o", str(out),
                            "-l", str(out.with_suffix(".lbl")), "src/main.asm"], cwd=ROOT, capture_output=True, text=True)
        if r.returncode: raise SystemExit(r.stdout + r.stderr)
        return r, bytearray(out.read_bytes()), symbols(out)
    r, code, sym = acme(out, 0)
    with tempfile.TemporaryDirectory() as t: _, low, _ = acme(pathlib.Path(t) / "low.prg", 256)
    # the fast math module to its own file. Relocation table (trel, src/qmath2.asm, format in src/mc.asm): a version assembled one page lower
    # differs only in the high bytes of its own addresses. The table has the place of the word, the byte before the high byte; the core corrects
    # the object's own address
    at, base = sym["m3_src"] - 0x801 + 2, sym["M3BASE"]; code, qmath, low = code[:at], code[at:], low[at:]; last, table = sym["m3data"] - base, []; own = last + 2
    for i, (a, b) in enumerate(zip(qmath, low)):
        if a != b and i != own:
            assert a - b == 1 and i - 1 > last, hex(base + i)
            while i - 1 - last > 254: table.append(255); last += 255
            table.append(i - 1 - last); last = i - 1
    assert base + len(qmath) <= sym["TAB"], "the fast math module does not fit"
    i = sym["trel"] - base; room = sym["TAB"] - sym["trel"]
    assert len(table) < room and (stress or room < len(table) + 3), f"M3BASE (src/main.asm): {room} bytes for the relocation table, needed {len(table) + 1}"
    qmath[i:i + len(table)] = bytes(table); qmath += bytes(sym["TAB"] - base - len(qmath))
    out.with_suffix(".qmath").write_bytes(base.to_bytes(2, "little") + qmath); out.write_bytes(code)
    m = re.search(r"low (\d+).*?d000 (\d+).*?e000 (\d+).*?compiler (\d+).*?heap (\d+)", r.stdout + r.stderr)
    for name, (src, start, load) in MODULES.items():
        i = sym[src] - 0x801 + 2 + sym[load] - sym[start]       # the compiler to disk: 28 full blocks without a load address, see need1
        out.with_suffix("." + name).write_bytes(code[i:i + 28 * 254])
    size = dict(zip(("low", "d000", "e000", "compiler", "heap"), map(int, m.groups())), qmath=sym["M3TOP"] - base)
    return out, size


if __name__ == "__main__":
    out, size = build("test" in sys.argv[1:])
    print(out, size)
