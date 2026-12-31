"""Collection of names: 253 ids are recycled, names in use survive."""
import concurrent.futures as cf, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

CASES = {
    # parameter names are freed when the function is replaced
    "replaced": ("keep = 7\ndef g(aa, bb): return aa + bb + keep\nfor i in range(700): ('def f(x' + str(i) + '): return x' + str(i) + ' + 1')()\nprint(f(4), g(1, 2), keep, i)\n", ["5 10 7 699"]),
    # names that have no value but are referred to by code
    "reference from code": ("def later(): return zebra + hippo\nfor i in range(600): ('def f(p' + str(i) + '): return 0')()\nzebra = 30\nhippo = 12\nprint(later())\n"
                            "try: unknown_id\nexcept NameError: print('ok')\nhorse\n", ["42", "ok", "NameError: horse"]),
    # program text from inside a function: the locals of the function survive the collection
    "text": ("def h(par):\n  loc = 5\n  'more = 9'()\n  for k in range(400): ('def f(q' + str(k) + '): return ' + str(k))()\n"
             "  return [loc + more + par, f(0), more]\nprint(h(100))\n", ["[114, 399, 9]"]),
    "full": ("n = 0\ntry:\n  for i in range(400):\n    ('v' + str(i) + ' = i')()\n    n = i + 1\nexcept MemoryError as e: print(e)\nprint(n, v0, v100, v249)\nnew_name = 1\nprint(v7)\n",
             ["too many names", "250 0 100 249", "MemoryError: too many names", "7"]),
    "del": ("for i in range(248): ('v' + str(i) + ' = i')()\nfor i in range(100, 200): ('del v' + str(i))()\nfor i in range(100): ('w' + str(i) + ' = i * 2')()\n"
            "print(v99, v200, v247, w0, w99)\ntry: v150\nexcept NameError: print('destroyed')\n", ["99 200 247 0 198", "destroyed"]),
    # names at the start of the same block survive when the collection hits the middle of the block
    "mid-block": ("for i in range(236): ('def f(p' + str(i) + '): return 0')()\nif True:\n" + "".join(f"  nn{i} = {i}\n" for i in range(40)) + "  print(nn0 + nn39, nn12, nn20)\n", ["39 12 20"]),
}


def go(prg, src):
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "n.py"; p.write_text(src)
        try: return run.run(p, prg=prg, cycles=8_000_000_000)
        except Exception as e: return [repr(e)[:200]]


def main():
    jobs = [(k, s) for k in CASES for s in (False, True)]
    prg = {s: run.build.build(test=True, stress=s)[0] for s in (False, True)}
    with cf.ThreadPoolExecutor(4) as ex: got = dict(zip(jobs, ex.map(lambda j: go(prg[j[1]], CASES[j[0]][0]), jobs)))
    bad = {j: g for j, g in got.items() if g != CASES[j[0]][1]}
    return not bad, f"{', '.join(CASES)}, wrong: {bad}"
