# callable text: a nameless def is a function, other text a program that is run at global level
my_var = 123
my_code = "print(my_var)"
my_code()
s = "x = x + 1; print(x)"
x = 1
def f():
    x = 10
    s()
    print(x)
f(); s(); print(x)
neg = """def(n):
    if n < 0: return "neg"
    y = n * 2
    def twice(a): return a * 2
    return twice(y)"""
print(neg(-1), neg(3), neg(5))
def h(code):
    r = []
    for i in range(6):
        if code(i): continue
        r.append(i)
    return r
print(h("def(i): return i == 2"), h("def(i): pass"), h("def(i):\n  if i > 3: return 'out'"))
def w():
    global k
    k = 0
    while True:
        try:
            k += 1
            "try:\n  while True:\n    k += 1\n    if k < 3: continue\n    break\nexcept: pass"()
            1 // 0
        except: break
    return k
print(w())
for i in range(5):
    "if i == 3: i = 30"()
print(i)
def rec(n):
    "own = 0"()
    if n > 0: rec(n - 1)
    "own += 10"()
    return own
print(rec(3))
z = 5
def gl():
    global z
    "z = 6"()
    "global new\nnew = 7"()
    "new += 1; other = 1"()
    return other
print(gl(), z, new, other)
def inner():
    "'m = 1'()\n'm += 1'()"()
    return m
print(inner())
"""
def fib(n):
    if n < 2: return n
    return fib(n - 1) + fib(n - 2)

t = '''two
lines'''
"""()
print(fib(10), t, len(t))
# one named def defines, like many
"def one(a): return a + 1"()
"def two(a): return a + 2\ndef three(a): return two(a) + one(0)"()
print(one(1), two(1), three(1))
try: "v = 1\nw = = 2"()
except SyntaxError: print("syntax")
try: "print(1)\nprint(1 // 0)"()
except ZeroDivisionError: print("zero")
u = [1, 2]
"for e in u: 'print(e)'()"()
""()
"# only a comment"()
print("x = 7"(), x, "# k\n\ndef (a, b): return a - b\n# end\n"(5, 3))
def deep(n):
    if n == 0: return 0
    "r = 1"()
    return deep(n - 1) + r
print(deep(8))
d = {"x": 1, "f": "def(a): return a * 2", "l": ["def(): return 'first'", "def(): return 'second'"]}
print(d["f"](4), d["l"][1](), [g() for g in d["l"]], ("def(q): " + "return -q")(3))
fact = "def(n):\n  if n < 2: return 1\n  return n * fact(n - 1)"
print(fact(6), fact(5))
print("def(t): return t(2)"("def(x): return x * 100"))
print("""a
  b "c" 'd'
e""", """x\
y""")
def doc():
    """multi-line
    description"""
    return 1
print(doc())
