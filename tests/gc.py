# garbage collection stress: lots of garbage, live objects of different ages
def lcg(s): return (s * 77 + 13) % 1009
keep = []; s = 5
for i in range(60): keep.append([i, str(i) + "x", i / 4, (i, [i * 2])])
x = 0.5
for i in range(6000): x = x * 1.0 + 0.25
print(x)
bad = 0
for i in range(60):
    k = keep[i]
    if k[0] != i or k[1] != str(i) + "x" or k[2] != i / 4 or k[3][1][0] != i * 2: bad += 1
print(bad)
for r in range(1500):
    s = lcg(s)
    j = s % 60
    keep[j] = [s, "abc" * (s % 5), [s, [s / 2]]]
    keep[(j + 7) % 60] = keep[j]
    if s % 3 == 0: keep.append(keep.pop(s % 50))
t = 0
for k in keep:
    if len(k) == 3:
        if k[2][1][0] * 2 != k[0] or len(k[1]) != k[0] % 5 * 3: bad += 1
        t += k[0]
print(bad, len(keep), t)
big = []
for i in range(3000): big.append(i)
q = 0
for v in big: q += v
print(len(big), q, big[2999])
big = 0
c = [1, 2]; c.append(c[0]); d = [c, c]; c.append(0.5)
for i in range(300): z = [i] * 100
print(d, d[0] is d[1], z[99])
s = ""
for i in range(200): s = s + chr(48 + i % 10)
print(len(s), s[190:])
w = [(i * 37) % 101 for i in range(101)]
w.sort(); print(w == list(range(101)))
# there are more containers than fit on the mark stack (src/gc.asm)
n = [[i, [str(i)]] for i in range(330)]
for i in range(80): y = 'abc' * (150 + i)
t = 0
for i in range(330):
    if n[i][0] == i and n[i][1][0] == str(i): t += 1
print(t, len(y), n[329])
