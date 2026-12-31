"""Makes the disk build/admiral.d64: the system with its modules, samples/*.py as strings and lib/*.asm as libraries that load reads."""
import io, pathlib, re, shutil, tempfile, tokenize
import build, makelib, run


COMPACT = {"shell", "less"}             # these are loaded often: a shorter file loads faster


def compact(text):
    """The same program without comments, empty lines and needless spaces; the indent is one space."""
    out, depth, start, last = [], 0, True, None
    for t in tokenize.generate_tokens(io.StringIO(text).readline):
        if t.type == tokenize.INDENT: depth += 1
        elif t.type == tokenize.DEDENT: depth -= 1
        elif t.type == tokenize.NEWLINE: out.append("\n"); start = True
        elif t.type not in (tokenize.COMMENT, tokenize.NL, tokenize.ENDMARKER):
            if start: out.append(" " * depth)
            elif t.start != last.end and tokenize.OP not in (t.type, last.type): out.append(" ")
            out.append(t.string); start, last = False, t
    return "".join(out)


def packed(prg):
    """A self-extracting PRG, about a third shorter: loads faster from disk. Without exomizer the same PRG as it is."""
    if not shutil.which("exomizer"): return prg
    out = build.ROOT / f"build/{pathlib.Path(prg).stem}-packed.prg"; r = run.sh("exomizer", "sfx", "sys", "-n", "-q", "-o", out, prg)
    if r.returncode: raise SystemExit(r.stdout + r.stderr)
    return out


def system(prg):
    """ADMIRAL on the disk: the system followed by qdisk, which the startup (src/intro.asm) turns on if the loader asks. Packed."""
    (code, at), = makelib.library("qdisk", prg)[0].values(); out = build.ROOT / "build/disk.prg"
    out.write_bytes(pathlib.Path(prg).read_bytes() + makelib.w(len(code), makelib.labels("qdisk", prg)["qfun"]) + code)
    return packed(out)


def boot(prg):
    """Fast startup (boot/): {file on disk: path}. LOADER reads the system ADMIRAL with the drive code &QDISK."""
    d = build.ROOT / "build"; sysfile = system(prg); data = sysfile.read_bytes(); a = b = 0
    for x in data: a = (a + x) & 255; b = (b + a) & 255
    entry = re.match(rb"\x01\x08....\x9e ?(\d+)", data, re.S)[1].decode()
    for src, out, fmt in (("boot", "boot.prg", "cbm"), ("drive", "drive.bin", "plain")):
        r = run.sh("acme", "-f", fmt, f"-DSUM={a | b << 8}", f"-DENTRY={entry}", "-l", d / f"{src}.lbl", "-o", d / out, f"boot/{src}.asm", cwd=build.ROOT)
        if r.returncode: raise SystemExit(r.stdout + r.stderr)
    code = (d / "drive.bin").read_bytes(); usr = b"\x00\x06" + bytes([len(code)]) + code; c = 0         # $0600, length, code, sum with carries
    for x in usr: c += x; c = (c & 255) + (c >> 8)
    (d / "drive.usr").write_bytes(usr + bytes([c]))
    return {"loader": d / "boot.prg", "&qdisk,u": d / "drive.usr", "admiral": sysfile}


def make(prg=None, out=None):
    prg = prg or build.build()[0]; out = out or build.ROOT / "build/admiral.d64"
    c = lambda *a: run.sh(run.VICE / "c1541", *a)
    pathlib.Path(out).unlink(missing_ok=True)
    c("-format", "admiral,07", "d64", out, *(x for n, f in boot(prg).items() for x in ("-write", f, n)))
    for m in build.MODULES: c("-attach", out, "-write", pathlib.Path(prg).with_suffix("." + m), m)       # the heap displaces these, see src/module.asm
    with tempfile.TemporaryDirectory() as d:
        for p in sorted((build.ROOT / "samples").glob("*.py")):
            f = pathlib.Path(d) / p.stem; s = p.read_text(); f.write_bytes(run.graph(run.petscii(compact(s) if p.stem in COMPACT else s)))
            c("-attach", out, "-write", f, f"{p.stem},s")
        for n, data in makelib.files().items():
            f = pathlib.Path(d) / f"{n}.lib"; f.write_bytes(data); c("-attach", out, "-write", f, f"{n},s")
    return out


if __name__ == "__main__":
    print(run.sh(run.VICE / "c1541", "-attach", make(), "-list").stdout)
