"""Test of the editor: keys from the buffer, the result is saved to disk and read from there. In addition the screen and
the cursor are compared with a model after random keys."""
import concurrent.futures as cf, pathlib, random, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makelib, run

F1, F2, CUT, PASTE, F5, F6, UP, DOWN, RIGHT, LEFT, HOME, DEL, STOP = "\x85\x89\x86\x8a\x87\x8b\x91\x11\x1d\x9d\x13\x14\x03"
KILL = HOME + CUT + CUT          # the whole line
LINES = [f"line{i} = {i}" for i in range(60)]
EDIT = {"edit": makelib.files()["edit"]}
FILES = {**EDIT, "l": "\n".join(LINES) + "\n", "bad": "a = 1\nb = 2\nc = q\nprint(a)\n"}
# a new program with its indentation; a run that fails; return to the line of the error; a long text
KEYS = (f'edit=load("edit")\na=edit()\ndef f(n):\nif n:\nprint("Hey")\n{DEL}{DEL}return n\n{DEL}{DEL}{LEFT}{RIGHT}f(1){F1}save("a",a)\n'
        f'tb=load("bad")\ntb()\ntb=edit(tb)\n{RIGHT * 5}{DEL}7{F1}tb()\nsave("b",tb)\nsave("d",str(c))\n'
        f'l=load("l")\nl=edit(l)\n{F5}{F5}{DOWN}{RIGHT}{KILL}{DOWN}x\nyy{UP}{UP}{HOME}zz{F1}save("c",l)\n'
        # RUN/STOP: at once without changes, after changes only with y; edit() gives an empty text
        f'o="older"\nq=edit(o)\n{STOP}q=q+edit(o)\ntext {STOP}y'
        f'q=q+edit(o)\n{DEL}{RIGHT}{DEL}{STOP}ni{F1}q=q+str(len(edit()))\ngone{STOP}yq=q+o+edit("x")\n{KILL}{F2}ysave("e",q)\n'
        f"r='it\\'s'\nr=r+edit('\"a\"')\n'{F1}save('f',r)\n"
        # moving lines: three cuts accumulate, pasted twice; the clipboard survives other keys
        f'g=load("l")\ng=edit(g)\n{CUT * 6}{DOWN}{PASTE}{RIGHT}{LEFT}{PASTE}{F5}{F6}{F1}save("g",g)\n'
        f'h=load("l")\nh=edit(h)\n{RIGHT}{CUT}{DOWN}{HOME}{CUT}{UP}{PASTE}{F1}save("h",h)\n')
WANT = {"a": 'def f(n):\n  if n:\n    print("Hey")\n  return n\nf(1)', "b": "a = 1\nb = 2\nc = 7\nprint(a)\n",
        "d": "7", "e": "olderolderilder0olderx", "f": "it's'\"a\"",
        "g": "\n".join([LINES[3], *LINES[:3], *LINES[:3], *LINES[4:]]) + "\n",
        "h": "\n".join([LINES[1] + LINES[0][0], "", *LINES[2:]]) + "\n",
        "c": "\n".join(LINES[:45] + ["zz" + LINES[46], "x", "yy" + LINES[47]] + LINES[48:]) + "\n"}


# short, empty and over 40 character lines; more than a screenful
LONG = "".join(f"line {i}" + " = long expression text" * (i * 7 % 5) + ("\n\n" if i % 9 == 0 else ":\n" if i % 5 == 0 else "\n") for i in range(40))
MOVES = {"D": DOWN, "U": UP, "R": RIGHT, "L": LEFT, "x": "x", "DEL": DEL, "RET": "\r", "HOME": HOME, "CUT": CUT, "PASTE": PASTE, "PG": F5, "PU": F6}


class Model:
    """Text and cursor as in the editor."""
    def __init__(self, t): self.t = t; self.c = 0; self.clip = self.last = ""
    def bol(self, i): return self.t.rfind("\n", 0, i) + 1
    def eol(self, i): return (self.t + "\n").index("\n", i)
    def ins(self, s): self.t = self.t[:self.c] + s + self.t[self.c:]; self.c += len(s)

    def key(self, k):
        t, c = self.t, self.c; b = self.bol(c); e = self.eol(c); last, self.last = self.last, k
        if k == "R": self.c = min(c + 1, len(t))
        elif k == "L": self.c = max(c - 1, 0)
        elif k == "D": self.c = e if e == len(t) else min(e + 1 + c - b, self.eol(e + 1))
        elif k == "U": self.c = min(self.bol(b - 1) + c - b, b - 1) if b else 0
        elif k == "HOME": self.c = b
        elif k == "CUT":
            n = t[c:max(e, c + 1)]
            if n: self.clip = (self.clip if last == "CUT" else "") + n; self.t = t[:c] + t[c + len(n):]
        elif k == "PASTE": self.ins(self.clip)
        elif k == "x": self.ins("x")
        elif k == "DEL" and c: self.t = t[:c - 1] + t[c:]; self.c -= 1
        elif k == "RET": s = t[b:c]; self.ins("\n" + " " * (len(s) - len(s.lstrip(" ")) + 2 * s.rstrip(" ").endswith(":")))
        elif k in ("PG", "PU"):
            for _ in range(22): self.key("D" if k == "PG" else "U")
            self.last = k

    def screen(self, top):
        """24 rows of the screen starting from character top; the cursor position is reversed."""
        b = self.bol(self.c); col = self.c - b; off = 0
        while col - off >= 39: off += 20
        rows = [x[off:off + 40].ljust(40) for x in self.t[top:].split("\n")[:24]]; rows += [" " * 40] * (24 - len(rows))
        s = bytearray(c - 64 if 64 <= c < 96 else c - 32 if 96 <= c < 128 else c - 128 if c >= 192 else c for c in run.petscii("".join(rows)))
        s[self.t.count("\n", top, b) * 40 + col - off] ^= 128
        return bytes(s)

    def screens(self):
        """All views with the cursor on the screen: the top row depends on which keys made it into the queue."""
        top = self.bol(self.c)
        for _ in range(24):
            yield self.screen(top)
            if not top: return
            top = self.bol(top - 1)


def look(seed):
    """Random keys; returns the number of characters that differ."""
    r = random.Random(seed); m = Model(LONG); keys = ""
    while len(keys) < 150:
        k = r.choice([*MOVES, "D", "R", "R"]); n = r.choice([1, 1, 3, 15, 30]) if k in "DURL" else 1
        for _ in range(n): keys += MOVES[k]; m.key(k)
    with tempfile.TemporaryDirectory() as t:
        d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir(); (d / "8/m.s").write_bytes(run.graph(run.petscii(LONG))); (d / "8/edit.s").write_bytes(EDIT["edit"])
        run.machine(run.build.build()[0], d, 90_000_000, run.petscii('m=load("m")\nload("edit")(m)\n') + keys.encode("latin-1").replace(b"x", b"X"))
        s = (d / "dump").read_bytes()[0x400:0x400 + 960]
    return min(sum(a != b for a, b in zip(s, x)) for x in m.screens())


def main():
    got = run.interactive(KEYS, FILES)[1]
    bad = [(n, got.get(n)) for n, want in WANT.items() if got.get(n) != want]
    with cf.ThreadPoolExecutor(3) as ex: bad += [("screen", i, n) for i, n in enumerate(ex.map(look, range(20))) if n]
    return not bad, f"{len(WANT)} texts, 20 screens, wrong: {bad}"
