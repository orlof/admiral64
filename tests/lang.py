# features of the compiler; also run in CPython
a = 5; b = 3
print(a, b, a+b*2, (a+b)*2, -a+1, -(a+b), 2*-3)
print(a & b, a | b, a ^ b, ~a, a << 4, -a >> 1, 1 << 15, 3 << 15, 300 >> 3, -1 >> 20)
print(a == 5, a != 5, not a, not not a, a > b and b > 1, a < b or b)
print(0 or 7, 0 and 7, 3 and 4, None or 2, a is None, None is None, a is not None)
print(True + 1, True, False, None, None == 0, 1 == True)
print(1 if a > b else 2, 1 if a < b else 2, (10 if a else 20) + 1)
print(1 if a < b else 2 if a < 0 else 3)
print(0xff, 0xD020, 65535, 65536, 100000, 4000000000, -70000)
print(1.5, 0.5, -0.25, 3.0, 1e3 * 1, .5 + .5, 10 / 4, 6 / 3)
print(abs(-5), abs(2.5), abs(-65536), int(3.99), int(-3.99), int(7), int(70000.5))
x, y = 1, 2
x, y = y, x
print(x, y)
a += 2; a *= 3; a -= 1; a //= 2; a %= 7; a <<= 3; a |= 1; a ^= 2; a >>= 1
print(a)
if a == 1: print(1)
elif a == 13: print(13)
else: print(99)
if a == 1:
    print(1)
elif a == 2:
    print(2)
else:
    if a > 100: pass
    else:
        print(3)
    print(4)

def add(p, q):
    s = p + q
    return s

def outer(n):
    global count
    total = 0
    for i in range(n):
        if i % 2: continue
        t, u = add(i, 1), i
        total += t * u
        count = count + 1
    while True:
        total += 1
        if total % 10 == 0:
            break
    return total

count = 0
print(outer(10), count, add(1, add(2, 3)))
def early(n):
    for i in range(10):
        for j in range(10):
            if i * j == n: return i * 10 + j
def collatz(n):
    s = 0
    while n != 1 and s < 1000:
        n = n // 2 if n % 2 == 0 else 3 * n + 1
        s += 1
    return s
print(early(42), early(97), collatz(27))
print(add)
i = 10
while i:
    i -= 1
    if not (i > 3 or i == 1): continue
    print(i)
n = 0
for x in range(3):
    for y in range(3):
        if x == y or (x == 0 and not y == 2): continue
        n += x * 10 + y
print(n)
long_name_1 = 1
long_name_2 = 2
Upper = 3
print(long_name_1, long_name_2, Upper)
# a token in the last byte of a page: one method call at every offset
l = []
for k in range(256):
    ("if 1:\n  x = '" + "a" * (k // 2) + "'\n  y = '" + "b" * (k - k // 2) + "'\n  l.append(k)\n")()
print(len(l))
# newline inside brackets
l = [1, 2,    # comment

  3,
4]
def adder(a,
          b):
    if (a > 0 and
        b > 0):
        return (a +
    b)
    return {'a': 1,
            'b': [2,
                  3]}
print(l, adder(3,
 4), adder(0, 1), '''x
(''')
# chained comparison: the middle one is evaluated once, false ends it
calls = 0
def once(x):
    global calls
    calls += 1
    return x
for a in range(-1, 5):
    print(a, 0 <= a < 4, 0 < a <= 2 < 3, not 1 <= a <= 3, 1 == a == 1, 3 > a > 0 > -1, 1 != a != 2)
    if 0 <= a < 3 and 1 <= a <= 5 or a == 4: print("andor")
    if not 0 <= a < 3: print("no")
    print("y" if 0 < a < 3 else "n", 0 < a < 3 or "x", 0 < a < 3 and "y")
print(1 < once(2) < 3, calls)
print(1 < once(0) < once(9), calls)
print(1 < once(5) < once(9) < once(7) < once(1), calls)
print("a" <= "m" <= "z", "a" <= "q" < "c", 0.5 < 1 < 1.5, 1 < 70000 < 80000.5, None is None is None)
a = 0
while 0 <= a < 5: a += 1
print(a, [x for x in range(10) if 2 < x < 6])
a, b = 1 < 2 < 3 < 4 < 5, 0 < (5 if 1 < a < 9 else 0) < 5
print(a, b)

# default arguments
def f(a, b=2, c="x"): return a, b, c
print(f(1), f(1, 5), f(1, 5, None))
def f(x=1.5, y=(1, 2)): return x, y
print(f(), f(7), f(7, 8))
def need(a, b, c=3): return a + b + c
def few(n=3): return n
for k in range(6):
    try:
        if k == 0: need()
        if k == 1: need(1)
        if k == 2: print(need(1, 2), need(1, 2, 4))
        if k == 3: need(1, 2, 3, 4)
        if k == 4: few(1, 2)
        if k == 5: print(few(), few(5))
    except TypeError: print("TypeError", k)
def acc(n, s=0):
    if n == 0: return s
    return acc(n - 1, s + n)
print(acc(20), acc(20, 5))
def loc(a=-1, b=[1, 2][1], c=max(3, 4), d=not 0 < 1 < 2):
    q = a + b
    z = [q, c, d]
    return z
print(loc(), loc(1), loc(1, 2, 3, 4))
g1 = 5
def outer2(v):
    def inn(w=10, u="abc", g1=g1): return g1 + w, u
    return inn(), inn(v), inn(v, 1, 2)
print(outer2(1))
