"""Where the cycles go: python3 tools/profile.py program.py [lines]. Runs the program with the test build in the windowless
emulator and counts cycles by routine (global labels, not local ones that start with a dot). Display DMA is not included."""
import array, bisect, pathlib, re, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent))
import build, run


def profile(path, cycles=3_000_000_000):
    """[(cycles, routine)], largest first."""
    prg, _ = build.build(test=True)
    lab = sorted({int(a, 16): n for n, a in re.findall(r"^\s*(\w+)\s*=\s*\$([0-9a-f]{4})\b", prg.with_suffix(".lbl").read_text(), re.M)
                  if int(a, 16) >= 0xf00 and not re.match(r"[A-Z]", n) and not n.endswith("_src")}.items())
    at = [a for a, _ in lab]; sums = {}
    with tempfile.TemporaryDirectory() as t:
        d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir()
        (d / "9/src.s").write_bytes(run.petscii(pathlib.Path(path).read_text()))
        r = run.machine(prg, d, cycles, opt=["-prof", d / "prof"])
        if r.returncode: raise SystemExit(r.stderr)
        print(run.ascii_((d / "9/out.s").read_bytes()), end="")
        a = array.array("Q", (d / "prof").read_bytes())
    for i, n in enumerate(a):
        if not n: continue
        pc = i & 0xFFFF; k = bisect.bisect(at, pc) - 1
        name = ("KERNAL" if pc >= 0xE000 else "BASIC") if i > 0xFFFF else lab[k][1] if k >= 0 else "startup"
        sums[name] = sums.get(name, 0) + n
    return sorted(((n, k) for k, n in sums.items()), reverse=True)


if __name__ == "__main__":
    p = profile(sys.argv[1]); total = sum(n for n, _ in p)
    print(f"{total} cycles, about {total / 985248:.1f} s")
    for n, k in p[:int(sys.argv[2]) if len(sys.argv) > 2 else 20]: print(f"{100 * n / total:5.1f} % {n:11} {k}")
