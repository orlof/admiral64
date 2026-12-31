d = {}
print(d, len(d))
d["a"] = 1
d["b"] = [1, 2]
d[3] = "x"
d[2.5] = None
d[(1, 2)] = True
print(d)
print(d["a"], d["b"], d[3], d[2.5], d[(1, 2)], len(d))
d["a"] = 5
d["a"] += 7
print(d["a"], "a" in d, "z" in d, 3 in d, 4 in d, "z" not in d)
del d["b"]
print(d, len(d))
print(d.get("a"), d.get("q"), d.get("q", 9))
print(d.pop("a"), d)
e = {"one": 1, "two": 2, "three": 3}
for k in e:
    print(k, e[k])
for k, v in e.items():
    print(k, v)
print(e.keys() == e.keys(), sorted(e.values()), list(e), tuple(e))
print([k + "!" for k in e if e[k] > 1])
print([v * 2 for k, v in e.items()])
n = {1: {2: {3: 4}}, "l": [{5: 6}]}
print(n[1][2][3], n["l"][0][5], n)
n[1][2][3] += 10
n["l"].append({})
print(n)
if {}:
    print("no")
if not {}:
    print("empty")
def count(s):
    r = {}
    for c in s:
        r[c] = r.get(c, 0) + 1
    return r
print(count("abracadabra"))
big = {}
for i in range(120):
    big[i * 3] = str(i)
s = 0
for i in range(0, 360, 3):
    s += int(big[i])
print(len(big), s, big[357], 358 in big)
for i in range(0, 360, 6):
    del big[i]
print(len(big), 3 in big, 6 in big, big[357])
print({1.0: 1, 2: 3}[2], {1: 1, 1: 2}, {1.0: "f"}[1], {True: 5}[1])
a = [3, 1, 2]
a[0], a[2] = a[2], a[0]
print(a)
i, a[i] = 1, 9
print(i, a)
x, y = 1, 2
x, y = y, x
print(x, y)
p, q = (5, 6) if x else (7, 8)
print(p, q)
w = [0, 0]
w[0], w[1], p = [7, 8, 9]
print(w, p)
def swap(l, i, j):
    l[i], l[j] = l[j], l[i]
    t, u = i, j
    return t, u
print(swap(a, 0, 1), a)
for i, c in enumerate("abc"):
    print(i, c)
for a1, b1, c1 in [(1, 2, 3), [4, 5, 6]]:
    print(a1 + b1 + c1)
print([i * j for i, j in enumerate([5, 6, 7])], list(enumerate([9])))
print(min(3, 1, 2), max(3, 1, 2), min([4.5, 2]), max("hello"), min("b", "a"), sum([1, 2, 3.5]), sum(range(100)), sum([]))
print(sorted([3, 1, 2]), sorted("hello"), max([x * x for x in range(-3, 3)]), sorted(e))
z = [3, 2, 1]
print(sorted(z), z)
long = [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35]
print(len(long), sum(long), long[31], long[32], long[34])
del z[0]
print(z)
del z
z = 4
print(z)
w = {"k": [1, 2, 3]}
w["k"][1] = 7
del w["k"][0]
print(w, w == w)
print([{1: 2}, {}, [3, 4][0:1], {"a": [5, 6][1:]}], {"x": 1 if 0 else 2, (1, 2): {}})
if {1: 2}: print("true")
def h(a, b): return {a: b, b: a}
print(h("k", 3)["k"], [1, 2, 3][1:2], {0: "ab"}[0][1:])
# binary search: order, mixed keys and equality of numbers
m = {"b": 1, 3: 2, None: 3, (2, "x"): 4, -5: 5, 2.5: 6, "a": 7, (2,): 8, True: 9, "ab": 10, "": 11, -5.5: 12, (1, 9, 9): 13}
m[65535], m[-65535], m[100000.5], m[(2, None)], m[((1, 2), 3)] = 14, 15, 16, 17, 18
print(m)
print(m[1], m[1.0], m[3.0], m[None], m[(2.0, "x")], m[-65535], m[100000.5], m[""], m[((1, 2), 3)], m[(2,)])
print(2 in m, 2.6 in m, "aa" in m, (2, 1) in m, () in m, (1, 9) in m, 0 in m, False in m, -5.0 in m)
for k in list(m):
    v = m.pop(k)
    if k in m or len(m) + len([v]) == 0: print("error", k)
print(m, len(m))
print({1: "a", 2: "b"} == {2: "b", 1: "a"}, {1: 2} == {1: 3}, {1: 2} == {1: 2, 3: 4})
r = 1
ref = []
d = {}
for i in range(300):
    r = (r * 75 + 74) % 257
    k = r - 128
    if r % 3 == 0: k = str(r * 3)
    if r % 7 == 0: k = r / 4
    if r % 11 == 0: k = (r % 5, str(r))
    if k in d:
        if d[k] != k: print("error", k, d[k])
        if i % 2 == 0:
            del d[k]
            ref.remove(k)
    else:
        d[k] = k
        ref.append(k)
bad = 0
for k in ref:
    if k not in d or d[k] != k: bad += 1
print(len(d), len(ref), bad)
print(d)
long = "x" * 253
w = {}
for s in ["", "y", "z", "yy" * 10]:
    for t in [long, long + "x", long + "xx", long * 2]: w[t + s] = len(t + s)
print([w[k] == len(k) for k in w], w.keys() == sorted(w.keys()))
for bad in [[1], {}, (1, [2])]:
    try:
        w[bad] = 1
        print("no error")
    except TypeError: print("TypeError")
# over 127 pairs: the lengths in the search do not fit in a byte
for n in (128, 256, 383):
    w = {}
    j = 0
    for i in range(n):
        j = (j + 5) % n
        w[j * 2] = j
    a = 0
    for i in range(n):
        if w[i * 2] == i and i * 2 + 1 not in w: a += 1
    print(n, a, len(w))
