"""Interactive mode has one color, set by color(): it is read from color memory at the first and fifth character of the row."""
import pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

CASES = [   # keys, {screen row: (color of the 1st and 5th character)}, (background, border)
    ("print('my printout')\nq+1\n", {">>> print('my printout')": (15, 15), "my printout": (15, 15), "NameError: q": (15, 15)}, (0, 0)),
    ("color(3, 6, 2)\nprint('on blue')\n1/0\n", {">>> print('on blue')": (3, 3), "on blue": (3, 3), "ZeroDivisionError": (3, 3)}, (6, 2)),
]


def main():
    bad = []
    for keys, want, back in CASES:
        with tempfile.TemporaryDirectory() as t:
            d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir()
            run.machine(run.build.build()[0], d, 60_000_000, run.petscii(keys))
            m = (d / "dump").read_bytes(); rows = run.screen(d); col = m[65536:66560]; vic = m[66560:]
        if (vic[0x21] & 15, vic[0x20] & 15) != back: bad.append(("background", keys[:20]))
        for line, w in want.items():
            y = rows.index(line) if line in rows else -1
            got = y >= 0 and (col[y * 40] & 15, col[y * 40 + 4] & 15)
            if got != w: bad.append((line, w, got))
    return not bad, f"{len(CASES)} screens, wrong: {bad}"
