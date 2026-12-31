"""Line input at the prompt and in input(): DEL does not erase the prompt or the previous line, other screen editing works."""
import concurrent.futures as cf, pathlib, sys
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

DEL, LEFT, RIGHT, UP, DOWN, HOME, CLR = "\x14", "\x9d", "\x1d", "\x91", "\x11", "\x13", "\x93"
CLS = "cls()\n"
BOTTOM = CLS + "for i in range(23): print(i)\n\n"          # prompt to the bottom of the screen
CASES = [   # keys, last lines of the screen (without the last prompt)
    (CLS + "print(1)\nab" + DEL * 9 + "print(2)\n", [">>> print(1)", "1", ">>> print(2)", "2"]),
    (CLS + "print(1)\n12" + LEFT + DEL * 9 + "\n", [">>> print(1)", "1", ">>> 2", "2"]),
    (CLS + "def f():\n" + DEL * 9 + "  return 5\n" + DEL * 3 + "\nf()\n", [">>> def f():", "...   return 5", "...", ">>> f()", "5"]),
    # the line scrolls the screen: its start moves along
    (BOTTOM + "x" * 60 + DEL * 80 + "7\n", ["21", "22", ">>> 7", "7"]),
    (BOTTOM + "x" * 150 + DEL * 170 + "8\n", ["21", "22", ">>> 8", "8"]),
    # input stops at column 79, and one can go on from there
    (CLS + "len('" + "a" * 90 + DEL * 2 + "')\n", ["68"]),
    (CLS + "len('" + "a" * 60 + DEL * 40 + "')\n", ["20"]),
    (CLS + 'a=input("name? ")\nxy' + DEL * 9 + 'ok\na\n', ['>>> a=input("name? ")', "name? ok", ">>> a", "'ok'"]),
    (CLS + "a=input()\nxy" + DEL * 9 + "ok\na\n", [">>> a=input()", "ok", ">>> a", "'ok'"]),
    # left and right stay on their own line, also inside quotes; HOME to the start of the line
    (CLS + "print(1)\n15" + LEFT * 9 + "2" + RIGHT * 9 + "7\n", [">>> print(1)", "1", ">>> 2157", "2157"]),
    (CLS + "len('abc" + LEFT * 2 + "x" + RIGHT * 5 + "d')\n", [">>> len('axbcd')", "5"]),
    (CLS + "1+2" + HOME + "5" + RIGHT * 9 + "0\n", [">>> 51+20", "71"]),
    (CLS + "123" + CLR + "4+4" + LEFT * 9 + "5\n", ["54+4", "58"]),
    # typing in the middle of a line pushes the rest to the right: quotes, the line continuing on a second row, and a full line
    (CLS + "len(ab)" + LEFT + '"' + LEFT * 3 + '"' + "x y\n", ['>>> len("x yab")', "5"]),
    (CLS + "len('" + "a" * 30 + "')" + LEFT * 2 + "b" * 20 + "\n", ["50"]),
    (BOTTOM + "len('" + "a" * 30 + "')" + LEFT * 2 + "b" * 20 + "\n", ["50"]),
    (CLS + "len('" + "a" * 60 + "')" + LEFT * 5 + "b" * 40 + "\n", ["68"]),
    # up and down do nothing: the history is in the shell on the disk
    (CLS + "9\n1+1" + UP * 3 + DOWN * 3 + LEFT + "2\n", [">>> 1+21", "22"]),
    (CLS + "a=input('? ')\nk" + UP * 2 + DOWN + "m\na\n", ["? km", ">>> a", "'km'"]),
]


def check(case):
    keys, want = case
    try: rows = run.interactive(keys, cycles=60_000_000)[0]
    except RuntimeError as e: return [(want, str(e)[:900])]
    rows = [r for r in rows if r]
    while rows and rows[-1] == ">>>": rows.pop()
    return [] if rows[-len(want):] == want else [(want, rows[-6:])]


def main():
    with cf.ThreadPoolExecutor(5) as ex: bad = sum(ex.map(check, CASES), [])
    return not bad, f"{len(CASES)} inputs, wrong: {bad}"


if __name__ == "__main__": print(main())
