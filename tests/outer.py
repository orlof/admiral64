# an inner function sees the variables of the outer functions. Also run in CPython
x = "global"
z = "gz"


def reads(n):
    a = n * 2
    s = "ab"
    def h(k): return a + n + k + len(s)
    r = [h(1)]
    a = 100
    s += "c"
    r.append(h(1))
    return r
print(reads(5), reads(-7))


def count():
    n = 0
    f = 0.5
    def add(k):
        nonlocal n, f
        n += k
        f = f * 2
        return n
    add(1)
    n *= 10
    add(2)
    return [n, f]
print(count(), count())


# recursion, functions calling each other, walking a tree
def fact(n):
    def f(k):
        if k < 2: return 1
        return k * f(k - 1)
    return f(n)
print(fact(5), fact(8))


def parity(n):
    steps = 0
    def even(k):
        nonlocal steps
        steps += 1
        if k == 0: return True
        return odd(k - 1)
    def odd(k):
        nonlocal steps
        steps += 1
        if k == 0: return False
        return even(k - 1)
    return [even(n), steps]
print(parity(6), parity(9))


def tree(t):
    out = []
    deepest = 0
    def walk(s, level):
        nonlocal deepest
        if level > deepest: deepest = level
        for i in s:
            if len(str(i)) > 2: walk(i, level + 1)
            else: out.append(i)
    walk(t, 1)
    return [out, deepest]
print(tree([1, [2, 3, [4, 5]], [6, [7, [8, 9]]], 10]))


# every call has its own variables: the most recent running outer function is the right one
def rec(n):
    own = n * 10
    def h():
        nonlocal own
        own += 1
        return own
    a = h()
    below = rec(n - 1) if n > 0 else []
    return [a, h(), own] + below
print(rec(3))


def between(n):
    v = n
    def h(k):
        nonlocal v
        if k > 0:
            u = between(k - 1)
            v += 1
            return [v, u, h(k - 1)]
        return v
    return h(n)
print(between(2))


# three levels, the middle one does not use the name
def one(a):
    b = a + 1
    def two(c):
        d = c + 1
        def three(e):
            nonlocal b, d
            b += e
            d += b
            return [a, b, c, d, e, x]
        r = three(1)
        return [r, three(2), d, two(c - 1) if c > 0 else None]
    return [two(1), b]
print(one(10))


# nonlocal through two levels
def middle():
    n = 1
    def a():
        nonlocal n
        def b():
            nonlocal n
            n += 5
        b()
        n *= 2
    a()
    a()
    return n
print(middle())


# visibility: own, outer, global
def scope():
    x = "outer"
    y = "uy"
    def own():
        x = "own"
        return [x, y, z]
    def read(): return [x, y, z]
    def glob():
        global x
        return x
    def par(y): return [x, y]
    return [own(), read(), glob(), par(3), x]
print(scope())


def declared():
    global x
    x = "new"
    def h(): return x
    def g():
        x = "g"
        def i(): return x
        return i()
    return [h(), g(), x]
print(declared(), x)
x = 1


# value only after the def, missing value, del
def later():
    def h(): return value
    try: h()
    except NameError: print("no value")
    value = 7
    r = h()
    del value
    try: h()
    except NameError: print("deleted")
    value = 8
    return [r, h()]
print(later())


def delete():
    v = 1
    def h():
        nonlocal v
        del v
    h()
    try: return v
    except NameError: return "gone"
print(delete())


# all ways to store and to read
def ways(p, q=3):
    a = b = c = i = 0
    const = 2
    d = {"k": 1}
    l = [1, 2, 3, 4]
    msg = ""
    t = 0
    def h(p2=q, q2=q + const):          # the C64 evaluates default values on every call
        nonlocal a, b, c, i, msg, p, l, t
        a, b = 5, 6
        c = a = a + 1
        p += p2 + q2
        for i in range(4): t += i
        for i, b in enumerate("xyz"): pass
        d["k"] += 1
        d["u"] = l[1:3]
        l[0] = a
        l += [i]
        try: 1 // 0
        except ZeroDivisionError as e: msg += str(len(str(e)) > 0)
        return [p2, q2, -a, not c, a < p < 100, c if a else b, l[-1], "k" in d]
    r = h()
    r.append(h(1))
    a = 50
    r.append(h(2, 2))
    return [r, a, b, c, i, msg, p, l, t, d["k"], d["u"]]
print(ways(4))


def comps(n):
    def square(k): return k * k + n
    def total(): return sum([square(j) for j in range(n)])
    return [total(), [square(j) + total() for j in range(3)], sorted([square(-j) for j in range(4)]), max(square(2), square(1))]
print(comps(4))


# loop counter in the outer function, break and continue
def loops():
    i = j = 0
    def h(limit):
        nonlocal i, j
        for i in range(10):
            if i == 2: continue
            if i > limit: break
            j += i
        while j > 20: j -= 3
        return i
    return [h(4), i, j, h(7), i, j]
print(loops())


# an exception in between, and other frames on the stack
def exc(n):
    trace = []
    def throw(k):
        trace.append(k)
        if k == 0: raise ValueError("bottom")
        try: throw(k - 1)
        except KeyError: trace.append("no")
        trace.append("no")
    def catch():
        try: throw(n)
        except ValueError as e: trace.append(str(e))
        return len(trace)
    return [catch(), catch(), trace]
print(exc(3))


def frames():
    m = 1
    def call(f, n): return f(n) + m
    def h(n):
        nonlocal m
        m += n
        if n > 0: return call(abs_, -n) + h(n - 1)
        return m
    return [h(3), m]
def abs_(n): return n if n > 0 else -n
print(frames())


# collection in the middle: the code moves
def collect(n):
    s = []
    k = 0
    def add(t):
        nonlocal s, k
        for i in range(60): u = t + str(i) * 5
        s = s + [u]
        k += len(s)
        if len(s) < n: add(t + "x")
        return k
    r = add("a")
    return [r, k, s[0], s[-1]]
print(collect(12))


def many():
    if x:
        def h(): return "first"
    else:
        def h(): return "second"
    t = h()
    def h(): return t + "!"
    return h()
print(many())


# an inner function with the same name as a global function
def row(s): return "g" + s
def outside():
    def row(s): return "s" + s if len(s) > 2 else row(s + "-")
    def other(): return row("b")
    return row("a") + other()
print(outside(), row("c"))
