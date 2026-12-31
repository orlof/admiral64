# mandelbrot with integers, 50 = 1.0
# the original has 79 columns, this draws every other one: 39
chars = ".,'~=+:;*%&$OXB#"
f = 50
# division towards zero as in integer basic
def div(a, b):
    if a < 0: return -(-a // b)
    return a // b

def point(c, d):
    a = c
    b = d
    for i in range(16):
        q = div(b, f)
        s = b - q * f
        t = div(a * a - b * b, f) + c
        b = 2 * (a * q + div(a * s, f)) + d
        a = t
        p = div(a, f)
        q = div(b, f)
        if p * p + q * q >= 5: return chars[i]
    return " "

for y in range(-12, 13):
    d = div(y * 416, 100)
    for x in range(-49, 29, 2):
        print(point(div(x * 229, 100), d), end="")
    print()
