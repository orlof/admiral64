"""Attaching modules to the vectors of the core (src/mem.asm). The module is the example of wiki/Modules.md as it is: it changes
the border color for every block read. Another one for the same vector changes the background. Everything also with the stress
build, where every allocation moves objects."""
import concurrent.futures as cf, pathlib, re, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makelib, run

# e(): how many times the border and background modules were called during one load, and the number of attached modules
HEAD = """def e():
  a=peek(53280)
  b=peek(53281)
  x=load("string")
  return peek(53280)-a&15,peek(53281)-b&15,peek(%d)//2

def g():
  for i in range(4): x=bytearray(9000)

"""
CASES = {
    "one": ("print(e())\nk=load('border')()\nprint(e(),k())\ndel k\ng()\nprint(e())\n", ["(0, 0, 0)", "(4, 0, 1) None", "(0, 0, 0)"]),
    "chain, older removed": ("k=load('border')()\nt=load('ground')()\nprint(e())\ndel k\ng()\nprint(e())\ndel t\ng()\nprint(e())\n", ["(4, 4, 2)", "(0, 4, 1)", "(0, 0, 0)"]),
    "chain, newer removed": ("k=load('border')()\nt=load('ground')()\ndel t\ng()\nprint(e())\nt=load('ground')()\nprint(e())\n", ["(4, 0, 1)", "(4, 4, 2)"]),
    "same twice": ("k=load('border')\na=k()\nb=k()\nprint(e())\ndel a\ndel b\ng()\nprint(e())\ndel k\ng()\nprint(e())\n", ["(4, 0, 1)", "(4, 0, 1)", "(0, 0, 0)"]),
    "full": ("l=[]\ntry:\n  while 1: l.append(load('border')())\nexcept MemoryError: print(len(l),e())\nl.pop(1)\ng()\nprint(e())\nl=0\ng()\nprint(e())\n", ["4 (0, 0, 4)", "(12, 0, 3)", "(0, 0, 0)"]),
    "moves": ("z=[bytearray(500) for i in range(12)]\nk=load('border')()\nt=load('ground')()\nwhile z:\n  z.pop(0)\n  g()\n  if e()!=(4,4,2): print('wrong',len(z))\n\nprint(e())\n", ["(4, 4, 2)"]),
    "wrong build": ("try: k=load('stale')()\nexcept OSError: print('oserr',e())\n", ["oserr (0, 0, 0)"]),
    "with qmath": ("k=load('border')()\na=1.5*2.5+sin(1)-7/3\nq=load('qmath')()\nprint(e(),1.5*2.5+sin(1)-7/3==a)\ndel k\ng()\nprint(e(),1.5*2.5+sin(1)-7/3==a,1000//7)\ndel q\ng()\nprint(e(),1.5*2.5+sin(1)-7/3==a)\n",
                   ["(4, 0, 2) True", "(0, 0, 1) True 142", "(0, 0, 0) True"]),
}


def example(text, prg):
    """Library file from source text."""
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "m.asm"; p.write_text(text); return makelib.image(makelib.library(str(p), prg)[0][""])


def one(job):
    name, prg, files = job; text, want = CASES[name]
    with tempfile.TemporaryDirectory() as t:
        p = pathlib.Path(t) / "v.py"; p.write_text(HEAD % run.build.symbols(prg)["nmod"] + text)
        try: got = run.run(p, prg=prg, cycles=8_000_000_000, files=files)
        except Exception as e: got = [repr(e)[:300]]
    return [] if got == want else [(name, prg.name, got)]


def main():
    doc = re.search(r"```asm\n(.*?)```", (run.build.ROOT / "wiki/Modules.md").read_text(), re.S)[1]; jobs = []; assert doc.count("inc $d020") == 1
    for s in (False, True):
        prg = run.build.build(test=True, stress=s)[0]
        files = {"border": example(doc, prg), "ground": example(doc.replace("$d020", "$d021"), prg), "stale": example(doc.replace("!word IDENT", "!word (IDENT+256)&$ffff"), prg), "qmath": makelib.files(prg)["qmath"], "string": "a" * 900}
        jobs += [(n, prg, files) for n in CASES]
    with cf.ThreadPoolExecutor(4) as ex: bad = sum(ex.map(one, jobs), [])
    return not bad, f"{len(jobs)} runs, wrong: {bad}"


if __name__ == "__main__": print(*main())
