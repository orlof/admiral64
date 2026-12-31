"""Memory filled in different ways: after a MemoryError x = 0 frees the memory and work goes on.

When the program has also taken the place of the compiler (HINT), no other line can be run before that."""
import concurrent.futures as cf, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

FILL = {"list":"x = []\nwhile True: x.append([1])\n","string":"x = []\nwhile True: x.append('a' + str(len(x)))\n","float":"x = []\nwhile True: x.append(len(x) * 1.5)\n",
"dict":"x = [:]\ni = 0\nwhile True:\n  x[i] = [i]\n  i += 1\n","bytes":"x = []\nwhile True: x.append(bytearray(7))\n","large":"x = []\nwhile True: x.append(bytearray(900))\n",
"chain":"x = None\nwhile True: x = [x]\n","reserved":"heap(0x6400)\nx = None\nwhile True: x = [x]\n"}
WANT = ["MemoryError", "answer 3", "50 49"]
HINT = ">>> MemoryError: del name or reset()"
TIGHT = set(FILL) - {"string"}


def main(prg):
    def go(src):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d) / "full.py"
            p.write_text(src + "pass\nprint('answer', 1 + 2)\nx = 0\ny = [str(i) for i in range(50)]\nprint(len(y), y[49])\n")
            return run.run(p, prg=prg, cycles=700_000_000)
    with cf.ThreadPoolExecutor(3) as ex: got = dict(zip(FILL, ex.map(go, FILL.values())))
    bad = {k: g for k, g in got.items() if g != ([WANT[0], HINT, HINT, ">>> 50 49"] if k in TIGHT else WANT)}
    return not bad, f"{len(FILL)} ways, wrong: {bad}"
