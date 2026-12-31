"""qdisk (lib/qdisk.asm) in our own emulator: the drive has no processor, so load reads with the Kernal. Collection moves the
module, the vector vload follows it and returns to the core's own loader on removal. The same with the stress build too. Fast
loading is tested in VICE, see tests/qdisk.py."""
import concurrent.futures as cf, pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makelib, run

# p() = address of the module from the vector (the code starts after a 5-byte header); 0 = the core's own loader. Bytes 1-2 are
# the object's own address (mcadr, src/mc.asm)
HEAD = """def p():
  a=peek(%d)+256*peek(%d)
  if a<0x3000: return 0
  x=load("items")
  a=peek(%d)+256*peek(%d)
  if a<0x3000: return 0
  a-=5
  if peek(a+1)+256*peek(a+2)!=a: print("wrong address")
  return a

def m(n):
  z=bytearray(n)
  return len(z)

"""
CASES = {
    "moves": ('g=[0]*400\nqdisk=load("qdisk")()\na=p()\ng=0\nx=m(20000)+m(20000)\nb=p()\nprint(a>0,b>0,a!=b,load("items"),len(load("string")))\n', "True True True (1, 2, 'three') 3000"),
    "removal": ('qdisk=load("qdisk")()\na=p()\ndel qdisk\nx=m(20000)+m(20000)\nprint(a>0,p(),load("items"))\n', "True 0 (1, 2, 'three')"),
    "without a variable": ('load("qdisk")()\nx=m(20000)+m(20000)\nprint(p(),load("items"))\n', "0 (1, 2, 'three')"),
    "again": ('qdisk=load("qdisk")()\nfor i in range(3): qdisk=load("qdisk")()\n\nx=m(20000)+m(20000)\nprint(p()>0,qdisk(),load("items"))\n', "True None (1, 2, 'three')"),
    "in a dictionary": ('d=["q":load("qdisk")()]\nx=m(20000)+m(20000)\na=p()\nd=0\nx=m(20000)+m(20000)\nprint(a>0,p())\n', "True 0"),
    "errors": ('qdisk=load("qdisk")()\nfor n in ("ghost","items"):\n  try: print(len(load(n)))\n  except OSError: print("oserr")\n\nsave("u",[p()>0])\nprint(load("u"))\n', "oserr 3 [True]"),
}
STRESS = 'qdisk=load("qdisk")()\nfor i in range(12):\n  x=[i,str(i)*3]\n  if load("items")!=(1,2,"three"): print("wrong",i)\n  save("u",x)\n  if load("u")!=x: print("wrong",i)\n\na=p()\ndel qdisk\nx=m(20000)+m(20000)\nprint(a>0,p())\n'


def one(job):
    name, prg = job; text, want = CASES.get(name) or (STRESS, "True 0"); sym = run.build.symbols(prg); at = (sym["vload"], sym["vload"] + 1) * 2
    with tempfile.TemporaryDirectory() as t:
        p = pathlib.Path(t) / "q.py"; p.write_text(HEAD % at + text)
        try: got = " ".join(run.run(p, prg=prg, cycles=4_000_000_000, files={"qdisk": makelib.files(prg)["qdisk"], "items": makelib.image((1, 2, "three")), "string": "a" * 3000}))
        except Exception as e: got = repr(e)[:300]
    return [] if got == want else [(name, prg.name, got)]


def main():
    norm, stress = run.build.build(test=True)[0], run.build.build(test=True, stress=True)[0]
    jobs = [(n, norm) for n in CASES] + [("stress", norm), ("stress", stress)]
    with cf.ThreadPoolExecutor(3) as ex: bad = sum(ex.map(one, jobs), [])
    return not bad, f"{len(jobs)} runs, wrong: {bad}"


if __name__ == "__main__": print(*main())
