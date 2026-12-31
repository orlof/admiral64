"""The calculations of the fast math module (src/qmath.asm) give the same bits as the BASIC ROM, and sqrt the correctly rounded
root: random numbers, one routine at a time. Also loading, moving and removing the module: the bytes in memory are compared with
what they should be at that place.
python3 tests/qmath.py [COUNT] also shows the clock cycles."""
import concurrent.futures as cf, os, pathlib, shutil, subprocess, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makelib, run

# name: routine of the module, routine of the ROM, kind (see qmath.c), exponents. Second row: numbers that occur in programs
CASES = {
    "mul": ("tmulg", 0xba2b, "2", 1, 255), "mul2": ("tmulg", 0xba2b, "2", 110, 145),
    "add": ("tadd", 0xb86a, "2", 1, 255), "add2": ("tadd", 0xb86a, "2", 118, 140), "add3": ("tadd", 0xb86a, "2", 127, 130),
    "sub": ("tsub", 0xb853, "2", 120, 140), "div": ("tdiv", 0xbb12, "2", 1, 255), "div2": ("tdiv", 0xbb12, "2", 110, 145),
    "int": ("tint", 0xbccc, "i", 100, 170), "int2": ("tint", 0xbccc, "i", 126, 138), "round": ("tround", 0xbc1b, "1", 1, 255),
    "exp": ("texp", 0xbfed, "1", 90, 136), "exp2": ("texp", 0xbfed, "1", 120, 136),
    "sin": ("tsin", 0xe26b, "1", 100, 150), "sin2": ("tsin", 0xe26b, "1", 122, 134), "cos": ("tcos", 0xe264, "1", 110, 145),
    "tan": ("ttan", 0xe2b4, "1", 100, 150), "tan2": ("ttan", 0xe2b4, "1", 122, 134), "atan": ("tatan", 0xe30e, "1", 1, 255), "atan2": ("tatan", 0xe30e, "1", 120, 136),
    "log": ("tlog", 0xb9ea, "p", 1, 255), "log2": ("tlog", 0xb9ea, "p", 120, 138),
    "sqrt": ("tsqrt", 0xbf71, "s", 1, 255), "sqrt2": ("tsqrt", 0xbf71, "s", 115, 150)}


BIG = "def g(n):\n x=bytearray(n)\n return sin(1),7/3,1.5*2.5,300*200\n\n"
# typed keys and where the module is at the end: 0 = below the compiler, 1 = at the top of the heap in the compiler's place, None
# = removed
MOVES = {"load": ("qmath=load('qmath')()\n", 0), "twice": ("qmath=load('qmath')()\nqmath=0\nqmath=load('qmath')()\n", 0),
         "compiler made room": ("qmath=load('qmath')()\nx=bytearray(30000)\n", 1), "and came back": ("qmath=load('qmath')()\nx=bytearray(30000)\ndel x\n", 0),
         "load without the compiler": ("x=bytearray(28500)\ny=load('qmath')()\n", 1),
         "in a program": (BIG + "qmath=load('qmath')()\nprint(g(9),g(33000))\n", 0), "del": ("qmath=load('qmath')()\ndel qmath\nx=bytearray(27000)\n", None),
         "without a variable": ("load('qmath')()\nx=bytearray(27000)\n", None), "local of a function": ("def f():\n t=load('qmath')()\n return 1.5*3\n\nf()\nx=bytearray(27000)\n", None),
         "does not fit": ("x=bytearray(35500)\nqmath=load('qmath')()\n", None)}


def move(name):
    """The module in memory: bytes relocated to their place, multiplication tables and hooks. After removal the opcode table is the original."""
    keys, want = MOVES[name]; prg, _ = run.build.build(); sym = run.build.symbols(prg); f = prg.with_suffix(".qmath").read_bytes(); base = sym["M3BASE"]; mod = bytearray(f[2:])
    with tempfile.TemporaryDirectory() as t:
        d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir(); (d / "8/qmath.s").write_bytes(makelib.files()["qmath"]); shutil.copy(prg, d / "admiral.prg"); shutil.copy(prg.with_suffix(".compiler"), d)
        r = run.machine(d / "admiral.prg", d, 900_000_000, run.petscii(keys)); s = run.screen(d); m = (d / "dump").read_bytes()
    if r.returncode: return [(name, r.stderr)]
    core = prg.read_bytes()[2:]; a, b = sym["optab"], sym["vdiv"] + 2; orig = bytearray(core[sym["core_src"] - 0x801 + a - sym["CORE"]:][:b - a])        # opcode table and vectors
    if want is None: return [] if not m[sym["nmod"]] and m[a:b] == orig else [(name, "still hooked", s[-4:])]
    want *= sym["HEAPTOP"] - sym["M1BASE"] >> 8; fun = sym["mfun"] + want * 256
    if m[sym["nmod"]] != 2 or m[sym["mods"]] | m[sym["mods"] + 1] << 8 != fun: return [(name, "place", m[sym["nmod"]], hex(m[sym["mods"] + 1]), s[-4:])]
    i = sym["m3data"] - base; mod[i + 2] += want                    # the object's own address and the words of the relocation table
    for k in mod[sym["trel"] - base:]:
        i += k
        if 0 < k < 255: mod[i + 1] = mod[i + 1] + want & 255
        if not k: break
    at = base + want * 256; skip = set(range(sym["kexp"] - base, sym["kexp"] - base + 199)); bad = []
    i = sym["mfun"] + 6 - base
    while not mod[i] & 1:                                           # when hooked, the table holds the core's value
        k = mod[i]; old = orig[k:k + 2]; orig[k:k + 2] = mod[i + 1:i + 3]; mod[i + 1:i + 3] = old; i += 3
    bad += [(name, "byte", hex(base + i)) for i in range(sym["TAB"] - base) if i not in skip and m[at + i] != mod[i] and mod[i]]      # 0 = operand that changes in use
    if m[a:b] != orig: bad.append((name, "hooks", [hex(a + i) for i in range(b - a) if m[a + i] != orig[i]]))
    tab = sym["TAB"] + want * 256
    bad += [(name, "table", x) for x in range(511) for o, v in ((0, x * x // 4), (1024, 65535 - (x - 255) ** 2 // 4)) if m[tab + o + x] | m[tab + o + 512 + x] << 8 != v]
    return bad[:5]


def main(count=3000, show=False):
    prg, _ = run.build.build(test=True); sym = run.build.symbols(prg)
    with tempfile.TemporaryDirectory() as d:
        exe = pathlib.Path(d) / "qmath"
        subprocess.run(["cc", "-O2", "-w", "-o", exe, pathlib.Path(__file__).with_suffix(".c")], check=True)
        def one(n):
            at, rom, kind, lo, hi = CASES[n]
            r = subprocess.run([exe, run.ROMS, prg.with_suffix(".qmath"), *(f"{sym[s]:x}" for s in ("TAB", "error", "kexp")), str(count), n, f"{sym[at]:x}", f"{rom:x}", kind, str(lo), str(hi)], capture_output=True, text=True)
            return n, r.returncode, r.stdout.strip() + r.stderr
        with cf.ThreadPoolExecutor(min(8, (os.cpu_count() or 4) // 2)) as ex: res = list(ex.map(one, CASES))
    if show:
        for n, _, out in res: print(f"{n:10} differences {out}")
    with cf.ThreadPoolExecutor(3) as ex: bad = sum(ex.map(move, MOVES), [])
    return not bad and not any(c for _, c, _ in res), f"{len(CASES)} x {count} calculations, {len(MOVES)} moves, wrong: {[(n, o[:300]) for n, c, o in res if c] + bad}"


if __name__ == "__main__": print(main(int(sys.argv[1]) if sys.argv[1:] else 3000, True))
