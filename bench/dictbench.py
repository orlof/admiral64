"""Speed of dictionaries: ms / hit, miss, new key with dictionaries of different sizes."""
import pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run
prg=run.build.build(test=True)[0]
import concurrent.futures as cf
def src(n,kind):
    k=("i*7" if kind=="int" else "'k'+str(1000+i*7%N)").replace("N",str(max(n*7,1)))
    k2="i*7" if kind=="int" else "'k'+str(1000+i*7)"
    m="i*7+3" if kind=="int" else "'k'+str(1003+i*7)"
    rep=max(1,1200//n)
    return f"""ks=[]
ms=[]
for j in range({n}):
  i = j * 37 % {n}
  ks.append({k2})
  ms.append({m})
def look(d, q):
  t = ticks()
  for r in range({rep}):
    for k in q: k in d
  return ticks() - t
def base(q):
  t = ticks()
  for r in range({rep}):
    for k in q: pass
  return ticks() - t
def build():
  t = ticks()
  for r in range({max(1,300//n)}):
    d = [:]
    for k in ks: d[k] = 1
  return ticks() - t
d = [:]
for k in ks: d[k] = 1
ok = 0
for k in ks:
  if k in d: ok += 1
for k in ms:
  if k not in d: ok += 1
print(ok, base(ks), look(d, ks), look(d, ms), build())
"""
def go(a):
    n,kind=a
    p=pathlib.Path(tempfile.mkdtemp())/"b.py"; p.write_text(src(n,kind))
    try: r=run.run(p,prg=prg,cycles=6*10**9)[-1].split()
    except Exception as e: return a,repr(e)[:200]
    assert int(r[0])==2*n,(a,r)
    b,h,m,bu=map(int,r[1:]); ops=max(1,1200//n)*n
    ms=1000/60
    return a,[round((h-b)*ms/ops,2),round((m-b)*ms/ops,2),round(bu*ms/(max(1,300//n)*n),2)]
J=[(n,k) for k in("int","str") for n in (3,5,10,20,35,50,100,200,400)]
with cf.ThreadPoolExecutor(3) as ex:
    for a, r in ex.map(go, J): print(a[1], a[0], *r)
