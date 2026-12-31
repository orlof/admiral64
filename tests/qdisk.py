"""Fast boot (boot/) and load with qdisk (lib/qdisk.asm) on a real drive: VICE emulates the processor of the drive, which
tools/emu.c does not. Not part of tests/test.py. CASES boots the disk, compares the loaded system byte by byte, runs it up to the
prompt and checks that qdisk is on only after a fast load. LOADS runs a program from the disk whose output must match. Times are
measured with the CIA clock. VICE runs minimized and without sound.
python3 tests/qdisk.py [CASE ...]"""
import concurrent.futures as cf, os, pathlib, re, shutil, signal, socket, subprocess, sys, tempfile, time
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent / "tools"))
import build, makedisk, run
T = ("-drive8truedrive", "-drive8type")
# name: (VICE options, change to the disk, fast?, maximum seconds from LOAD to the start of the system)
CASES = {
    "1541": ((*T, "1541"), None, True, 19),
    "1541-II": ((*T, "1542"), None, True, 19),
    "1570": ((*T, "1570"), None, True, 19),
    "1571": ((*T, "1571"), None, True, 19),
    "drive 9 on": ((*T, "1541", "-drive9truedrive", "-drive9type", "1541"), None, True, 19),
    "1581": ((*T, "1581"), "d81", False, 55),
    "NTSC machine": ((*T, "1541", "-ntsc"), None, False, 75),
    "&QDISK missing": ((*T, "1541"), "&qdisk", False, 75),
    "ADMIRAL missing": ((*T, "1541"), "admiral", None, 0),
    "bad &QDISK": ((*T, "1541"), ("&qdisk", 0), False, 80),
    "bad sector": ((*T, "1541"), ("admiral", 40), None, 0),       # RUN/STOP is pressed
    "changed byte": ((*T, "1541"), ("admiral", -40), False, 85),
    "virtual drive": (("+drive8truedrive", "-trapdevice8"), None, False, 75),
}
Q = 'qdisk=load("qdisk")()\n'
# start of the programs: t loads a file and prints its name, speed (F under 5 s; with the Kernal a game 6.7 s, hamurabi 13.6 s),
# length and sum
HEAD = """poke(56334,peek(56334)|128)
for i in (56331,56330,56329,56328): poke(i,0)
def c():
  h=peek(56331)
  m=peek(56330)
  s=peek(56329)
  t=peek(56328)
  return (s>>4)*10+(s&15)+t/10+((m>>4)*10+(m&15))*60

def t(n):
  a=c()
  x=load(n)
  a=c()-a
  y=0
  for i in range(0,len(x),3): y+=ord(x[i])*(i&7)
  f="K"
  if a<5: f="F"
  print(n,f,len(x),y)

"""
ALL = 't("hamurabi")\nt("balls")\nt("mcdemo")\nh=load("hires")\nprint(len(h)>3)\n'
BIG = """def big():
  n=36000
  while 1:
    try: return bytearray(n)
    except MemoryError: n-=300


"""
BACK = """def f():
  x=bytearray(34000)
  x=0
  return c(),peek(158)

a=f()
b=c()-a[0]
n="K"
if b<7: n="F"
print("back",n,a[1],peek(158))
"""
# name: (VICE options, change to the disk, start: 1 = LOADER, 0 = ADMIRAL directly (without qdisk), program, output[, lines for
# the prompt after the program]; "F balls" = fast, "K balls" = Kernal, "- balls" = either)
LOADS = {
    "load 1541": ((*T, "1541"), None, 1, ALL, "F hamurabi|F balls|F mcdemo|True"),
    "load 1541-II": ((*T, "1542"), None, 1, ALL, "F hamurabi|F balls|F mcdemo|True"),
    "load 1571": ((*T, "1571"), None, 1, ALL, "F hamurabi|F balls|F mcdemo|True"),
    "load 1581": ((*T, "1581"), "d81", 1, 't("balls")\nt("hamurabi")\n', "- balls|- hamurabi"),
    "load NTSC": ((*T, "1541", "-ntsc"), None, 1, 't("balls")\nt("hamurabi")\n', "K balls|K hamurabi"),
    "load drive 9": ((*T, "1541", "-drive9truedrive", "-drive9type", "1541"), "9", 1, 't("balls")\nt("hamurabi")\n', "F balls|F hamurabi"),      # boot from drive 9, no disk in drive 8
    "load status display and sprites": ((*T, "1541"), None, 1, 'load("status").status()\nt("hamurabi")\nload("status").status()\npoke(53269,255)\nfor i in range(16): poke(53248+i,60+i*11)\n\nt("hamurabi")\nprint(peek(53269))\npoke(53269,0)\n', "F hamurabi|F hamurabi|255"),
    "save, files and dos in between": ((*T, "1541"), None, 1, 'k=0\nwhile k<12:\n  save("t",["a"*(k*90),k])\n  x=load("t")\n  if len(x[0])!=k*90 or x[1]!=k: print("wrong",k)\n  if k&1: dos("s0:t")\n  else: dos("v0")\n  k+=1\n\nt("balls")\nfiles()\nt("balls")\n', "F balls|F balls"),
    "copying in between": ((*T, "1541"), None, 1, 't("balls")\ndos("c0:u=fibo")\nt("u")\nsave("k",["b"*900,7])\nx=load("k")\nprint(len(x[0]),x[1])\ndos("c0:v=hamurabi")\nt("balls")\nt("balls")\n', "F balls|- fibo u|900 7|- balls|F balls"),
    "collection, out of memory": ((*T, "1541"), None, 1, BIG + 'for d in (600,2500,4000):\n  z=big()\n  n=len(z)-d\n  z=0\n  z=bytearray(n)\n  try: t("hamurabi")\n  except MemoryError: print("memerr")\n  z=0\n\nt("hamurabi")\n', "memerr|memerr|- hamurabi|F hamurabi"),
    "del qdisk": ((*T, "1541"), None, 1, 't("balls")\ndel qdisk\nfor i in range(3):\n  z=bytearray(25000)\n  z=0\n\nt("balls")\nqdisk=load("qdisk")()\nt("balls")\n', "F balls|K balls|F balls"),
    "read error": ((*T, "1541"), ("hamurabi", 7), 1, 'try: x=load("ghost")\nexcept OSError: print("oserr")\n\nt("balls")\ntry:\n  x=load("hamurabi")\n  print(len(x))\nexcept ValueError: print("valerr")\n\nt("balls")\n', "oserr|F balls|valerr|F balls"),
    "no &QDISK": ((*T, "1541"), "&qdisk", 1, 't("balls")\nt("hamurabi")\n', "K balls|K hamurabi"),
    "drive reset": ((*T, "1541"), None, 1, 't("balls")\ntry: dos("ui")\nexcept OSError: print("oserr")\n\nwait(180)\nt("fibo")\nt("balls")\n', "F balls|oserr|- fibo|F balls"),
    "compiler comes back": ((*T, "1541"), None, 1, BACK + 't("balls")\n' + BACK.split("\n\n")[1], "back F 208 180|F balls|back F 208 180"),
    "compiler comes back without qdisk": ((*T, "1541"), None, 0, BACK, "back K 208 180"),
    "compiler comes back, bad &QDISK": ((*T, "1541"), ("&qdisk", 0), 1, BACK + 't("balls")\n', "back K 208 180|K balls"),
    "free memory": ((*T, "1541"), None, 1, 'print(dir(),peek(4049)>175)\ndel qdisk\nx=bytearray(30000)\nx=0\nprint(peek(4049)<48)\n', "['qdisk', 'i', 'c', 't'] True|True"),
    "without qdisk": ((*T, "1541"), None, 0, 't("balls")\nt("hamurabi")\n', "K balls|K hamurabi"),
}


def labels(p): return {m[1]: int(m[2], 16) for m in re.finditer(r"(?m)^\s*(\w+)\s*=\s*\$([0-9a-f]+)", p.read_text())}


def chain(im, name):
    """Positions of the blocks of a file in the disk image."""
    off = lambda t, s: 256 * (sum(21 if i < 18 else 19 if i < 25 else 18 if i < 31 else 17 for i in range(1, t)) + s)
    t, s = 18, 1; out = []; want = run.petscii(name)
    while t:
        o = off(t, s)
        for e in range(o, o + 256, 32):
            if im[e + 2] and im[e + 5:e + 21].rstrip(b"\xa0") == want:
                t, s = im[e + 3], im[e + 4]
                while t: out.append(off(t, s)); t, s = im[out[-1]], im[out[-1] + 1]
                return out
        t, s = im[o], im[o + 1]


class Monitor:
    def __init__(self, port):
        for _ in range(100):
            try: self.s = socket.create_connection(("127.0.0.1", port), 1); break
            except OSError: time.sleep(.05)
        self.s.settimeout(.2); self.ask("")

    def ask(self, cmd, wait=5.):
        self.s.sendall(cmd.encode() + b"\n"); o, end = b"", time.time() + wait
        while time.time() < end:
            try: b = self.s.recv(65536)
            except socket.timeout:
                if b"(C:$" in o: break
                continue
            if not b: break
            o += b
        return o.decode("latin1")

    def go(self, *at):
        """Goes on until execution is at one of the addresses: (address, clock cycle)."""
        for a in at: self.ask(f"break exec {a:04x}", 1)
        self.ask("x", 40); m = re.findall(r"\.;([0-9a-f]{4}).*?(\d+)\s*$", self.ask("r"), re.M | re.I); self.ask("del")
        return int(m[-1][0], 16), int(m[-1][1])


def wanted(line):
    """Expected line of LOADS: the length and sum of the program are calculated from the file in the samples directory."""
    f, _, n = line.partition(" "); n, _, shown = n.partition(" ")
    if f not in ("F", "K", "-"): return line
    x = run.petscii((build.ROOT / "samples" / f"{n}.py").read_text())
    return f"{shown or n} {f} {len(x)} {sum(x[i] * (i & 7) for i in range(0, len(x), 3))}"


def load(job):
    i, name = job; opt, change, first, text, want, *after = LOADS[name]; port = 6950 + i; B = build.ROOT / "build"; c1541 = str(run.VICE / "c1541")
    cmd = lambda *a: subprocess.run([str(x) for x in a], capture_output=True)       # the output may contain PETSCII
    with tempfile.TemporaryDirectory(prefix="pyc64-") as d:
        d = pathlib.Path(d); disk = d / "d.d64"; shutil.copy(B / "admiral.d64", disk); (d / "rc").write_text("[Version]\nConfigVersion=3.10\n\n[C64SC]\nSaveResourcesOnExit=0\nConfirmOnExit=0\n")
        prog = lambda im: ((d / "tt").write_bytes(run.graph(run.petscii(HEAD + text + ("" if after else 'print("fin"+"ish")\n')))), cmd(c1541, im, "-write", d / "tt", "tt,s"))
        if change == "d81":
            for n in ("balls", "hamurabi", "qdisk"): cmd(c1541, disk, "-read", f"{n},s", d / n)
            disk = d / "d.d81"; cmd(c1541, "-format", "admiral,07", "d81", disk, *(x for n, f in BOOT.items() for x in ("-write", f, n)),
                                    *(x for n in ("balls", "hamurabi", "qdisk") for x in ("-write", d / n, f"{n},s")))
        prog(disk)
        if change == "&qdisk": cmd(c1541, disk, "-delete", change)
        elif isinstance(change, tuple):
            im = bytearray(disk.read_bytes()); at = chain(im, change[0])[change[1]]; im += b"\1" * 683; im[174848 + at // 256] = 5; disk.write_bytes(im)
        # after a slow boot qdisk is not there: load it, so that its own fallback to the Kernal is tried too
        slow = change in ("d81", "&qdisk") or change and change[0] == "&qdisk" or "-ntsc" in opt; typed = change == "9" or not first
        keys = ((Q if first and slow else "") + 'load("tt")()\n' + "".join(after)).replace("\n", "\\n")
        start = ("-9" if change == "9" else "-8", disk, "-keybuf-delay", "3", "-keybuf", 'load"loader",9\\nrun\\n' if change == "9" else 'load"admiral",8\\nrun\\n') if typed else ("-autostart", disk, "-keybuf-delay", "99" if slow else "23", "-keybuf", keys)
        p = subprocess.Popen([run.VICE / "x64sc", "-config", d / "rc", "-minimized", "+sound", "-warp", "+trapdevice8", "+trapdevice9", *opt, "-remotemonitor", "-remotemonitoraddress",
                              f"ip4://127.0.0.1:{port}", *start, "-limitcycles", "900000000"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            m = Monitor(port); end = time.time() + 50; got = []; out = []
            while time.time() < end and not any(x.endswith("finish") for x in out):
                m.s.sendall(b"x\n"); time.sleep(.5); out = [x[8:48].strip() for x in m.ask("sc", 3).splitlines() if "*C:" in x]
                if typed and keys and any("bytes free" in x and "drive" in x for x in out): m.ask("keybuf " + keys.replace('"', "\\x22"), 1); keys = ""
            at = max([k for k, x in enumerate(out) if x.startswith('>>> load("tt")')] or [0]); out = [x for x in out[at + 1:] if x and x != ">>>"]; want = [wanted(x) for x in want.split("|")] + ["finish"] * (not after)
            if "files()" in text: out = out[-len(want):]
            same = lambda a, b: a == b or " - " in b and a.replace(" F ", " - ").replace(" K ", " - ") == b
            ok = len(out) >= len(want) and all(same(a, b) for a, b in zip(out, want))
            return name, ok, "correct" if ok else " | ".join(out[-12:]), 0
        except OSError as e: return name, False, f"VICE stopped: {e!r}", 0
        finally: os.killpg(p.pid, signal.SIGKILL); p.wait()


def one(job):
    if job[1] in LOADS: return load(job)
    i, name = job; opt, change, fast, limit = CASES[name]; port = 6950 + i; B = build.ROOT / "build"
    sym, lbl = labels(B / "admiral.lbl"), labels(B / "boot.lbl"); want = WANT
    with tempfile.TemporaryDirectory(prefix="pyc64-") as d:
        d = pathlib.Path(d); disk = d / "d.d64"; shutil.copy(B / "admiral.d64", disk); (d / "rc").write_text("[Version]\nConfigVersion=3.10\n\n[C64SC]\nSaveResourcesOnExit=0\nConfirmOnExit=0\n")
        if change == "d81":
            disk = d / "d.d81"; run.sh(run.VICE / "c1541", "-format", "admiral,07", "d81", disk, *(x for n, f in BOOT.items() for x in ("-write", f, n)))
        elif isinstance(change, str): run.sh(run.VICE / "c1541", disk, "-delete", change)
        elif change:
            f, n = change; im = bytearray(disk.read_bytes()); at = chain(im, f)[abs(n)]
            if n < 0: im[at + 100] ^= 1                 # the contents change, but the disk's own check is intact
            else: im += b"\1" * 683; im[174848 + at // 256] = 5      # read error 23
            disk.write_bytes(im)
        p = subprocess.Popen([run.VICE / "x64sc", "-config", d / "rc", "-minimized", "+sound", "-warp", "+trapdevice8", *opt, "-remotemonitor", "-remotemonitoraddress",
                              f"ip4://127.0.0.1:{port}", "-autostart", disk, "-limitcycles", "300000000"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        try:
            m = Monitor(port); _, t0 = m.go(0xFFD5)
            if name == "bad sector":         # the LOAD of the Kernal retries forever until RUN/STOP is pressed (as before)
                a, t = m.go(0xFFD5); m.go(0xF6ED); m.ask("r a=7f"); m.ask("r pc=f6ef")
            a, t = m.go(lbl["run"], 0xE37B); sec = (t - t0) / 985248; text = m.ask("sc"); quick = "NO FAST" not in text.upper()
            if fast is None: return name, a == 0xE37B and "DISK ERROR" in text.upper(), "to BASIC with an error message", sec
            m.ask(f'bsave "{d}/mem" 0 0801 {0x801 + len(want) - 3:04x}'); mem = (d / "mem").read_bytes() if (d / "mem").exists() else b""
            same = mem == want[2:]
            if name == "changed byte": return name, not quick and [x ^ y for x, y in zip(mem, want[2:]) if x != y] == [1], "sum does not match -> Kernal", sec
            a, t = m.go(sym["repl_cold"]) if a == lbl["run"] else (a, t); sec = (t - t0) / 985248
            m.go(sym["repl"]); lo, hi = [int(re.search(rf"C:{x:04x}\s+([0-9a-f]{{2}})", m.ask(f"m {x:04x} {x:04x}"))[1], 16) for x in (sym["vload"], sym["vload"] + 1)]; on = lo | hi << 8 != sym["kload"]
            return name, a == sym["repl_cold"] and quick == on == fast and same and sec < limit, f"{'fast' if quick else 'Kernal'}, qdisk {'on' if on else 'off'}, contents {'same' if same else 'differ'}, {a:04x}", sec
        except (OSError, IndexError, AttributeError) as e: return name, False, f"VICE stopped: {e!r}", 0
        finally:
            os.killpg(p.pid, signal.SIGKILL); p.wait()         # x64sc is a script that starts the actual program


def main(names):
    global BOOT, WANT
    BOOT = makedisk.boot(build.ROOT / "build/admiral.prg"); WANT = BOOT["admiral"].read_bytes()
    with cf.ThreadPoolExecutor(6) as ex: res = list(ex.map(one, enumerate(names or [*CASES, *LOADS])))
    for n, ok, what, sec in res: print("OK   " if ok else "ERROR", f"{n}: {what}" + (f", {sec:.1f} s" if sec else ""))
    return all(r[1] for r in res)


if __name__ == "__main__": sys.exit(not main(sys.argv[1:]))
