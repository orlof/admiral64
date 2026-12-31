# strings, lists, tuples
s = "hey"
print(s, len(s), s + " " + 'friends', s * 3, "")
print(s[0], s[-1], s[1:], s[:2], s[-2:], s[5:], s[:], "abc"[1])
print("a" < "b", "ab" < "a", "a" == "a", "a" != "b", s == "hey", "ey" in s, "x" in s, "x" not in s, 1 == "1")
print(str(12) + str(1.5) + str(True) + str(None), int("42") + 1, float("2.5"), int("-7"), str([1, 'a']))
print("a,b,,c".split(","), " a  b ".split(), "-".join(["x", "y", "z"]), "abc".upper(), "AbC".lower())
print("hello".find("l"), "hello".find("z"), "hello".index("lo"), ord("0"), chr(49))
a = [1, 2, 3]
print(a, a[0], a[-1], a[1:], len(a), a + [4, 5], a * 2, [0] * 5, [], [[1, 2], ["x", (1, 2)]], (1,), ())
a.append(4); a.append("five"); a[0] = 10; a[1] += 5; a[-1] = 5
print(a, a.pop(), a.pop(0), a)
a.insert(0, 99); a.insert(100, 7); a.insert(-1, 8); a.remove(3)
print(a, a.index(8), 7 in a, 6 in a, 6 not in a)
a.sort(); print(a); a.reverse(); print(a)
w = ["pear", "apple", "fig"]; w.sort(); print(w)
print([1, [2, 3]] == [1, [2, 3]], [1, 2] == [1, 3], (1, 2) == (1, 2), [1] == [1, 2], [] == [], [1.0, True] == [1, 1])
for c in "abc": print(c, end="-")
print("!")
for x in [3, 1, 2]:
    if x == 1: continue
    print(x, end=" ")
print()
for x in (): print("never")
print([x * x for x in range(6)], [x for x in range(20) if x % 3 == 0 and x > 3], [c + c for c in "xy"])
print([[i * j for j in range(3)] for i in range(3)], [1 if x > 1 else 0 for x in (1, 2)])
print(list(range(5)), list("abc"), tuple([1, 2]), list((1, 2)), list(range(5, 0, -2)), list())
def swap(p, q): return q, p
t = swap(1, 2); m, n = swap(3, 4); print(t, m, n)
def f(n):
    r = [i for i in range(n)]
    b = c = n
    r[1] = b + c
    return r
print(f(4))
x = y = 3; print(x, y)
g = [[0] * 3 for i in range(3)]
g[1][2] = 7; g[2][0] -= 1; print(g, g[1][2])
b = bytearray(5); b[2] = 200; b[2] += 5; print(b[2], len(b), b[-1])
if []: print("bad")
if "x" and [0] and not "" and not (): print("truth")
print("a\nb", 'it"s', "it's", "Upper")
print(not a, [1, 2] + [3] == [1, 2, 3], a is a, "ab" * 0 == "", -1 * [1] == [] if False else 1)
def rom(v):
    def_ = int(v * 10) + abs(int(sin(v) * 100)) + 100000 % 7 + int(v // 0.5)
    return def_
def outer(v): return rom(v) + rom(v + 1) + int(sqrt(v))
print(outer(2.5), [str(q / 4) for q in range(3)])
