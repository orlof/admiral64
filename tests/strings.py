# strings of over 255 characters
s = "abcdefghij" * 100
print(len(s), s[995:], s[255:258], s[-1], s[511], s[512])
t = s + "lotus"
print(len(t), t.find("lotus"), t.find("jl"), "jlo" in t, "zz" in t, t.find("cde"))
print(t == s, t == s + "lotus", s < t, t < s, t > s, s + "a" < s + "b", s[1:] < s, s[:300] == s[:299])
u = s[250:770]
print(len(u), u == s[250:770], u[:4], u[-4:], u[255], u[256])
d = {}
d[s] = 1; d[t] = 2; d["abc"] = 3
print(d[s], d[t], d["abc"], len(d), s[:999] in d)
w = ",".join([str(i) for i in range(400)])
print(len(w), w[-7:])
l = w.split(",")
print(len(l), l[255], l[256], l[399], ",".join(l) == w)
print(len(" ".join([])), " ".join(["x"]), "-".join(["ab", "", "c"]))
x = t.split("j")
print(len(x), x[0], x[99], x[100])
v = t.upper()
print(v[996:], v.lower() == t, len(v))
n = 0
for c in t:
    if c == "a": n += 1
print(n, len(str([i for i in range(300)])), str([i for i in range(300)])[-10:])
print(("ab" * 200)[398:], len("x" * 0), not ("" * 5), not t, len("" + ""), "" == "", "" < "a")
q = ""
for i in range(700): q += chr(48 + i % 10)
print(len(q), q[690:], q[254:258])
print(t.index("lot"), "a b  c ".split(), "a,,b".split(","))
y = """four "seven" eight"""
print(y, len(y))
# one-character strings are in the value itself: comparison, keys, joins, slices
s = "bananas"
d = {}
for c in s: d[c] = d.get(c, 0) + 1
print(d, d["a"], d["n"], "b" in d, "x" in d)
d["aa"] = 5
d["b" + ""] = 9
print(d, d["a" + "a"], d[s[0]], d["aabb"[0:1]])
l = [c for c in s]
l.sort()
print(l, l.index("n"))
print(s[0] == "b", s[0] == s[1], s[1] == s[3], s[1] < s[2], s[2] < "nn", "a" < s[1], s[1] <= "a", "" < s[1], s[1] != "ab")
print(s[0] + s[1], s[0] * 3, s[1] + "x" + s[2], (s[1] + s[2]) * 2, len(s[0]), s[0][0], s[0][-1:], [s[0], (s[1],)])
print(s[0].join([s[1], s[2], s[3]]), "a,b".split(s[1]), s.split(s[2]), s.find(s[2]), s[2] in s, s[2] in "xyz")
print(int("7x"[0]), float("7x"[0]), str(s[0]), 0 or s[0], not s[0], chr(0) == "", len(chr(0)))
for c in s[0]: print(c, c.upper())
print(s.upper()[1], s[1].upper() + s[1], list(s[1]), tuple(s[2]), max(l), min(l), sorted(s[:3]))
