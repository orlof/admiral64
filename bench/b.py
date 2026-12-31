# Every measurement is one if block: compiling and reading from disk are not included in the time.
def report(t):
    print(ticks() - t)
def f():
    global a
    a = a + 1

# 1 empty loop
if 1:
    t = ticks()
    for i in range(3000): pass
    report(t)

# 2 counter and condition
if 1:
    t = ticks()
    i = 0
    while i < 1500:
        i = i + 1
    report(t)

# 3 primes by division
if 1:
    t = ticks()
    c = 0
    for n in range(3, 250, 2):
        p = 1
        d = 3
        while d * d <= n:
            if n % d == 0:
                p = 0
                break
            d = d + 2
        c = c + p
    report(t)

# 4 filling the screen
if 1:
    t = ticks()
    for i in range(1000):
        poke(1024 + i, 1)
    report(t)

# 5 subroutine
if 1:
    t = ticks()
    a = 0
    for i in range(1000):
        f()
    report(t)

# 6 integer arithmetic
if 1:
    t = ticks()
    s = 1
    for i in range(500):
        s = (s * 7 + i) % 1000
    report(t)

# 7 floats
if 1:
    t = ticks()
    x = 1.0
    for i in range(500):
        x = x * 1.01 + 0.5
    report(t)

# 8 sine
if 1:
    t = ticks()
    y = 0.0
    for i in range(100):
        y = y + sin(i / 10)
    report(t)
print(c)
print(a)
print(s)
print(x)
print(y)
