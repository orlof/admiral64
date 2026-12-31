"""Test of the graphics and sound library: the bitmap is compared byte by byte with one computed in Python."""
import pathlib, random, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makelib, run

RND = random.Random(1)
# in high resolution x is 0-511 and y 0-255
LINES = [(0, 0, 319, 199), (319, 0, 0, 199), (10, 100, 300, 100), (160, 5, 160, 190), (0, 20, 400, 230),
         (5, 5, 5, 5), (0, 199, 319, 150), (0, 255, 511, 0), (511, 255, 0, 0)]
LINES += [tuple(RND.randint(0, m) for m in (360, 230, 360, 230)) for _ in range(12)]
DOTS = [(0, 0), (319, 199), (320, 5), (5, 200), (255, 7), (256, 8), (511, 3), (3, 255), (12.7, 13.2)]
ERASE = [(160, 5, 160, 60), (0, 0, 100, 60)]
FLIP = [(0, 0, 319, 199), (20, 0, 20, 199), (9, 50, 330, 60)]
TEXTS = [(0, 0, "Abc 1?"), (36, 24, "off screen"), (3, 7, "")]
# (ink, line) in multicolor mode: x 0-159, coordinates 0-255
MLINES = [(RND.randint(0, 3), *(RND.randint(0, 255) for _ in range(4))) for _ in range(12)]
MLINES += [(RND.randint(0, 3), *(RND.randint(0, r) for r in (159, 199, 159, 199))) for _ in range(25)] + [(-1, 0, 0, 159, 199), (2, 159, 0, 159, 199), (1, 0, 199, 159, 199)]
MDOTS = [(0, 0, 3), (159, 199, 2), (160, 5, 1), (5, 200, 1), (255, 255, 1), (80, 100, 1), (81, 100, -1)]
# the bitmap is allocated and selected as in programs
PIC = "heap(0x6400)\nv = load('vic')\nv.bitmap(0x4000)\nv.screen(0x6000)\n"
OFF = "heap(0x3000)\n"
# marks after the bitmap and the screen: drawing must not touch them
GUARD = "poke(0x5f40, bytearray([165] * 192))\npoke(0x63e8, bytearray([165] * 24))\n"
# the maximum line length is 190 characters, so the calls are on lines of their own
DRAW = PIC + "h = load('hires')\nplot, line = h.plot, h.line\ncolor(1, 6)\nv.clear()\nv.hires()\n" + "".join([f"line({a}, {b}, {c}, {d})\n" for a, b, c, d in LINES] +
    [f"plot({a}, {b})\n" for a, b in DOTS] + [f"line({a}, {b}, {c}, {d}, 0)\n" for a, b, c, d in ERASE] + [f"line({a}, {b}, {c}, {d}, -1)\n" for a, b, c, d in FLIP] +
    [f"h.text({a}, {b}, '{s}')\n" for a, b, s in TEXTS] + ["h.text(20, 12, 'abc', 0, 1)\nh.text(1, 1, 'xyz', -1)\nh.text(5, 1, 'xyz', 1, -1)\n"])
MDRAW = PIC + "h = load('mc')\nv.clear()\nv.multi()\nh.color(0, 2, 5, 7)\n" + "".join([f"h.line({a}, {b}, {c}, {d}, {i})\n" for i, a, b, c, d in MLINES] +
    [f"h.plot({a}, {b}, {i})\n" for a, b, i in MDOTS] + ["h.text(2, 3, 'Mc!', 2, 1)\nh.text(38, 9, 'xyz')\nh.text(9, 9, 'k', 3, -1)\n"])
DUMP = """def dump(a, n):
    for i in range(n):
        b = peek(a + i)
        if b != peek(a + i - 8): print(i, b)
"""


class Map:
    """Bitmap: bits bits per pixel."""
    def __init__(self, bits): self.m = bytearray(8000); self.bits = bits; self.w = 320 // bits; self.cells = set()

    def dot(self, x, y, ink=1):
        x, y = int(x // 1), int(y // 1); n = self.bits; f = (1 << n) - 1
        if 0 <= x < self.w and 0 <= y < 200:
            i = (y >> 3) * 320 + (x * n & 0x1F8) + (y & 7); s = 8 - n - (x * n & 7)
            self.m[i] = self.m[i] ^ f << s if ink < 0 else self.m[i] & ~(f << s) | ink << s
            if ink: self.cells.add(i >> 3)

    def line(self, x, y, ex, ey, ink=1):
        dx, dy = abs(ex - x), abs(ey - y); sx = 1 if ex >= x else -1; sy = 1 if ey >= y else -1; n = max(dx, dy); err = n // 2
        self.dot(x, y, ink)
        for _ in range(n):
            err += min(dx, dy); both = err >= n; err -= n * both
            if both or dx >= dy: x += sx
            if both or dx < dy: y += sy
            self.dot(x, y, ink)

    def text(self, col, row, s, ink=1, bg=0):
        rom = (run.ROMS / "chargen-901225-01.bin").read_bytes()[2048:]
        for c in run.petscii(s):
            if col > 39: return
            code = c - 128 if c >= 0xC0 else c - 64 if c >= 0x40 else c
            for y, b in enumerate(rom[code * 8:code * 8 + 8]):
                bits = [b >> 7 - k & 1 for k in range(8)] if self.bits == 1 else [0] + [bool(b >> k & 3) for k in (5, 3, 1)]
                for k, on in enumerate(bits):
                    if (v := ink if on else bg) >= 0: self.dot(col * len(bits) + k, row * 8 + y, v)
            col += 1


def bitmap():
    m = Map(1)
    for l in LINES: m.line(*l)
    for d in DOTS: m.dot(*d)
    for l in ERASE: m.line(*l, 0)
    for l in FLIP: m.line(*l, -1)
    for x in TEXTS: m.text(*x)
    m.text(20, 12, "abc", 0, 1); m.text(1, 1, "xyz", -1); m.text(5, 1, "xyz", 1, -1)
    return m.m


def mcmap():
    m = Map(2)
    for i, *l in MLINES: m.line(*l, i)
    for d in MDOTS: m.dot(*d)
    m.text(2, 3, "Mc!", 2, 1); m.text(38, 9, "xyz"); m.text(9, 9, "k", 3, -1)
    return m.m


# random lines and boxes from a file: half entirely inside the bitmap, half anywhere in 0-255; ink -1...3
MANY = bytes(RND.randrange(256) for _ in range(5 * 3000))
# hires: every other one inside the bitmap, the others x 0-511; every third one short; ink -1...1. Only the first 40 in color: the rest would cover all cells
HRAND = PIC + GUARD + """color(0, 0)
v.clear()
def f(m, a, e):
  r = load('r')
  line, box = m.line, m.box
  for i in range(a, e, 5):
    a, b, c, d, k = ord(r[i]), ord(r[i + 1]), ord(r[i + 2]), ord(r[i + 3]), ord(r[i + 4])
    if k & 8: a += 256
    if k & 16: c += 256
    if i & 1: a, b, c, d = a % 320, b % 200, c % 320, d % 200
    if i % 3 == 0: c, d = a + c % 20, b + (d % 20 if b < 230 else 0)
    if c < 512: (line if i % 7 else box)(a, b, c, d, k % 3 - 1)
m = load('hires')
color(1, 6)
f(m, 0, 200)
poke(0x3c00, peek(0x6000, 0x6000 + 1000))
f(m, 200, 15000)
print('ok')
"""
MRAND = PIC + GUARD + """v.clear()
def f():
  m, r = load('mc'), load('r')
  line, box = m.line, m.box
  i, n = 0, len(r)
  while i < n:
    a, b, c, d = ord(r[i]), ord(r[i + 1]), ord(r[i + 2]), ord(r[i + 3])
    if i & 1: a, b, c, d = a % 160, b % 200, c % 160, d % 200
    (line if i % 7 else box)(a, b, c, d, ord(r[i + 4]) % 5 - 1)
    i += 5
f()
print('ok')
"""


def hmap():
    """the bitmap and the cells that have a color after the first 40"""
    m = Map(1); cells = None
    for i in range(0, len(MANY), 5):
        if i == 200: cells = bytes(0x16 if j in m.cells else 0 for j in range(1000))
        a, b, c, d, k = MANY[i:i + 5]; a += 32 * (k & 8); c += 16 * (k & 16)
        if i & 1: a, b, c, d = a % 320, b % 200, c % 320, d % 200
        if i % 3 == 0: c, d = a + c % 20, b + (d % 20 if b < 230 else 0)
        if c < 512:
            for l in [(a, b, c, d)] if i % 7 else [(a, b, c, b), (c, b, c, d), (c, d, a, d), (a, d, a, b)]: m.line(*l, k % 3 - 1)
    return m.m, cells


def manymap():
    m = Map(2)
    for i in range(0, len(MANY), 5):
        a, b, c, d, k = MANY[i:i + 5]
        if i & 1: a, b, c, d = a % 160, b % 200, c % 160, d % 200
        for l in [(a, b, c, d)] if i % 7 else [(a, b, c, b), (c, b, c, d), (c, d, a, d), (a, d, a, b)]: m.line(*l, k % 5 - 1)
    return m.m


# free memory in bytes: the largest bytearray that fits
ROOM = ("def room():\n  a = 0\n  b = 40000\n  while b - a > 1:\n    m = (a + b) // 2\n    try:\n      bytearray(m)\n      a = m\n    except MemoryError: b = m\n  return a\n"
        "def kept():\n  for i in range(0, 8192, 97):\n    if peek(0x4000 + i) != 77: return i\n  return 'ok'\n")


# (program, expected output)
CASES = [
    # memory areas: peek(start, end) and poke(address, bytearray)
    ("b = bytearray([i & 255 for i in range(700)])\npoke(0x334, bytearray([7, 8, 9]))\nprint(list(peek(0x334, 0x337)), peek(0x335), peek(5, 5), len(peek(0xe000, 0xe3e9)))\n"
     "heap(0x5000)\npoke(0x4001, b)\nprint(list(peek(0x4001, 0x4001 + 700)) == list(b), list(peek(0x40ff, 0x4103)), list(peek(0x42bb, 0x42bd)))\nheap(0x3000)\n", ["[7, 8, 9] 8 <bytearray: 0> 1001", "True [254, 255, 0, 1] [186, 187]"]),
    ("poke(0x4c, bytearray([1, 2]))\nv = peek(0xd000, 0xd02f)\npoke(0xd015, 255)\npoke(0xd027, 5)\npoke(0xd000, v)\nprint(len(v), peek(0xd015), peek(0xd027) == v[39], v[21])\n", ["47 0 True 0"]),
    ("def t(f):\n  try: f()\n  except Exception: return err()\nfor s in ['peek(5,4)', 'peek(1,2,3)', \"peek('a',3)\", 'peek(1.5,3)', 'poke(832,[1])', \"poke('a',bytearray(2))\", 'peek(0x3000,0xcf00)']: print(t(s)[:10])\n",
     ["ValueError"] + ["TypeError"] * 5 + ["MemoryErro"]),
    # long names are not written over the bitmap
    (PIC + "v.clear()\nload('hires').plot(0, 0)\ntry:\n  for i in range(300): ('long_variable_named_' + str(i) + ' = i')()\nexcept MemoryError as e: pass\n"
     "print(peek(0x4000), peek(0x4001), long_variable_named_7, i > 100)\nheap(0x3000)\nfor i in range(300):\n  try: ('del long_variable_named_' + str(i))()\n  except Exception: pass\n", ["128 0 7 True"]),
    ("s = load('sprites')\nshape, sprite = s.shape, s.sprite\nshape(0, [1, 2, 3])\nb = bytearray(63)\nb[62] = 9\nshape(3, b)\nprint(peek(832), peek(834), peek(835), peek(766), peek(704))\n", ["1 3 0 9 0"]),
    ("sprite(2, 300, 100, 3, 7)\nprint(peek(0xd015), peek(0xd004), peek(0xd005), peek(0xd010), peek(0xd029) & 15, peek(2042))\n"
     "sprite(2, 20, 101)\nsprite(7, 1, 2)\nprint(peek(0xd015), peek(0xd004), peek(0xd010), peek(2042))\nsprite(2)\nprint(peek(0xd015))\n",
     ["4 44 100 4 7 11", "132 20 0 11", "128"]),
    # display modes: the registers and the screen that print writes to
    ("def regs(): print(peek(0xd018) & 254, peek(0xdd00) & 3, peek(0xd011) & 32, peek(0xd016) & 31, peek(0x288))\n" + PIC + "regs()\nv.hires()\nregs()\nv.multi()\nregs()\nv.text()\nregs()\n"
     "heap(0x7000)\nv.screen(0x6400)\nv.charset(0x6800)\nv.text()\nregs()\nv.charset()\nv.text()\nregs()\n",
     ["22 3 0 8 4", "128 2 32 8 4", "128 2 32 24 4", "22 3 0 8 4", "154 2 0 8 100", "22 3 0 8 4"]),
    # heap() restores text mode and forgets the selections, a failed heap() changes nothing
    ("v.bitmap(0x4000)\nv.screen(0x6000)\nv.hires()\ntry: heap(0xc300)\nexcept MemoryError: regs()\nheap(0x6400)\nregs()\ntry: v.hires()\nexcept ValueError: print('no bitmap')\n",
     ["128 2 32 8 4", "22 3 0 8 4", "no bitmap"]),
    # same bank, alignment, limit of the allocation, charset ROM of bank 2
    ("heap(0x9000)\nl = [(v.bitmap, 0x4000), (v.bitmap, 0x6000), (v.bitmap, 0x8000), (v.bitmap, 0x5000), (v.bitmap, 0xa000), (v.bitmap, 0), (v.bitmap, 0x2000), (v.screen, 0x3c00),\n (v.screen, 0x8800), (v.screen, 0xa400),\n"
     " (v.screen, 0x4200), (v.screen, 0x9000), (v.screen, 0x9c00), (v.screen, 0x8c00),\n (v.charset, 0x9800), (v.charset, 0x8800), (v.charset, 0x8400), (v.copyrom, 0xa000), (v.bitmap, -1), (v.bitmap, 'a')]\n"
     "t = ''\nfor f, a in l:\n  try:\n    f(a)\n    t += '1'\n  except ValueError: t += '0'\n  except TypeError: t += 'T'\nprint(t)\nl = 0\n"
     "for f in (v.hires, v.multi):\n  try: f()\n  except ValueError: print('other bank')\nv.text()\nregs()\ntry: v.bitmap()\nexcept TypeError: print('TypeError')\n",
     ["1100000010000101000T", "other bank", "other bank", "50 1 0 8 140", "TypeError"]),
    # the copy of the charset is the same as in ROM; clearing does not touch the tail of the bitmap or the sprite pointers
    ("v.copyrom(0x7800)\nprint([peek(0x7800 + i) for i in (0, 8, 9, 2047)])\nv.bitmap(0x6000)\nv.screen(0x4000)\nfor a in (0x5fff, 0x6000, 0x7f3f, 0x7f40, 0x3fff + 1, 0x43e7, 0x43e8, 0x43f8): poke(a, 77)\ncolor(1, 6)\nv.clear()\n"
     "print([peek(a) for a in (0x5fff, 0x6000, 0x7f3f, 0x7f40, 0x4000, 0x43e7, 0x43e8, 0x43f8)])\nload('hires').plot(9, 199)\nprint(peek(0x7e0f), peek(0x43c1), peek(0x43c0))\n"
     "heap(0x3000)\ndel regs\n", [str([(run.ROMS / "chargen-901225-01.bin").read_bytes()[2048 + i] for i in (0, 8, 9, 2047)]), "[77, 0, 0, 77, 22, 22, 77, 77]", "64 22 22"]),
    # sprite shape in the reserved area: the pointer goes to the selected screen
    (PIC + "s = load('sprites')\nshape, sprite = s.shape, s.sprite\nshape(0x5f40, [5, 6])\nsprite(3, 100, 100, 0x5f40, 1)\nprint(peek(0x5f40), peek(0x5f41), peek(0x5f7e), peek(0x63fb), peek(0xd015))\n"
     "for a in (0x5f41, 0x3f40, 0x6400, 4):\n  try: shape(a, [1])\n  except ValueError: print('ValueError')\nheap(0x8840)\nv.screen(0x6000)\ntry: sprite(3, 1, 1, 0x8800)\nexcept ValueError: print('other bank')\nsprite(3)\nheap(0x3000)\n",
     ["5 6 0 125 136"] + ["ValueError"] * 4 + ["other bank"]),
    ("sound = load('sound').sound\nsound(1, 440)\nsound(3, 0)\nsound(2, 3847, 4, 1, 2)\nsound(1)\nprint('ok')\n", ["ok"]),
    ("print(joy(), joy(1), joy(2), key() == '', len(key()))\nif 1:\n  t = ticks()\n  wait(20)\n  print(ticks() - t in (20, 21))\nwait()\n", ["0 0 0 True 0", "True"]),
    ("m = 0\nfor i in range(50):\n  poke(56320, 104)\n  m = max(m, joy())\nprint(m)\n", ["23"]),
    ("color(3, 0, 5)\nprint(peek(646), peek(0xd021) & 15, peek(0xd020) & 15)\ncolor(None, 6)\nprint(peek(646), peek(0xd021) & 15)\n", ["3 0 5", "3 6"]),
    # errors; the functions of the libraries stay in the names
    ("s = load('hires')\nplot, line = s.plot, s.line\ndel s\ntry: plot(1, 2)\nexcept Exception as e: print(e)\n", ["ValueError"]),
    (PIC + "".join(f"try: {x}\nexcept Exception as e: print(e)\n" for x in ("plot(1)", "plot(1, 2, 2)", "line(1, 2, 3)", "line(1, 2, 3, 4096)", "line(1, 2, 3, 'a')", "plot('a', 1)")) + OFF,
     ["TypeError", "ValueError", "TypeError", "ValueError", "TypeError", "TypeError"]),
    # hires: x is 0-511 and y 0-255
    (PIC + "m = load('hires')\n" + "".join(f"try: m.{s}\nexcept Exception as e: print(e)\n" for s in ("line(-1, 0, 5, 5)", "line(511, 0, 5, 256)", "line(0, 1.5, 511, 5)", "line(0, 0, 512, 5)", "plot(-1, 5)", "plot(512, 5)", "plot(300, 256)", "plot('a', 5)", "plot(511, 255)", "box(0, 0, 511, 300)", "box(500, 0, 511, 255)")) + OFF,
     ["ValueError"] * 6 + ["TypeError", "ValueError"]),
    # mc: coordinates are 0-255, a fraction is rounded down
    (PIC + "m = load('mc')\n" + "".join(f"try: m.{s}\nexcept Exception as e: print(e)\n" for s in ("line(-1, 0, 5, 5)", "line(0, 0, 5, 256)", "line(0, 1.5, 5, 5)", "plot(-1, 5)", "plot(5, 256)", "plot('a', 5)", "box(0, 0, 300, 9, 1)", "line(200, 0, 255, 255)")) + OFF,
     ["ValueError"] * 4 + ["TypeError", "ValueError"]),
    *[(s + "\n", [e]) for s, e in (("plot(1, 2)", "ValueError"), ("line(1, 2, 3)", "ValueError"), ("color(16)", "ValueError"), ("sprite(8)", "ValueError"),
      ("sprite(1, 2)", "TypeError"), ("shape(0, 5)", "TypeError"), ("shape(4, [])", "ValueError"), ("shape(0, [256])", "ValueError"),
      ("shape(0, bytearray(64))", "ValueError"), ("at(40, 0)", "ValueError"), ("sound(1, 3848)", "ValueError"), ("sound(0, 5)", "ValueError"),
      ("wait('a')", "TypeError"), ("joy(3)", "ValueError"), ("cls(1)", "TypeError"), ("heap()", "TypeError"), ("mode(1)", "NameError: mode"), ("key", "NameError: key"))],
    # ^x = ~x
    ("a = 5\nprint(^a, ^0, ^-1, 3 ^ ^a, ^a & 255, -^a, a ^ 1, ^^a, 2 * ^a)\nif a & ^4 == 1: print('ok')\na ^= ^a\nprint(a, ^a)\n",
     [" ".join(map(str, (~5, ~0, ~-1, 3 ^ ~5, ~5 & 255, -~5, 5 ^ 1, 5, 2 * ~5))), *(["ok"] if 5 & ~4 == 1 else []), f"{5 ^ ~5} {~(5 ^ ~5)}"]),
    # names
    ("at = 'x'\njoy, color = 1, [2]\nprint(at, joy, color, len(at))\nkey = 5\nprint(key + 1)\ndel at\ndel joy\ndel color\ndel key\n", ["x 1 [2] 1", "6"]),
    ("def joy(n):\n  if n == 0: return 'own'\n  return joy(n - 1)\nprint(joy(3))\ndef g(list, str): return list + str\nprint(g(1, 2), list((1, 2)), str(5))\ndel joy\n", ["own", "3 [1, 2] 5"]),
    # drawing mode and memory: garbage collection and a long block during drawing mode
    (PIC + "v.clear()\nload('hires').plot(8, 0)\nl = []\nfor i in range(200): l.append(str(i) + 'abcdefghij')\nfor j in range(30):\n  x = [str(k) for k in range(40)]\n"
     "print(l[0], l[199], x[39], peek(0x4008), peek(0x4009), peek(0x5f3f))\nl = 0\nheap(0x3000)\n", ["0abcdefghij 199abcdefghij 39 128 0 0"]),
    ("l = 0\nl = bytearray(22000)\nheap(0x6400)\nl = 0\n", ["MemoryError"]),
    (PIC + "v.clear()\nl = 0\ntry:\n  l = []\n  while True: l.append('x' + str(1))\nexcept MemoryError:\n  l = 0\n  print('filled', peek(0x4000), peek(0x5f3f))\nheap(0x3000)\n", ["filled 0 0"]),
    # lower limit of the heap: the reserved area is kept, memory shrinks and comes back
    (ROOM + "a = 0; b = 0; l = 0\na = room()\nheap(0x6000)\nfor i in range(0, 8192, 97): poke(0x4000 + i, 77)\ni = 0\nl = []\ntry:\n  while True: l.append(str(len(l)) + 'x')\nexcept MemoryError: l = 0\n"
     "b = room()\nprint(a - b, kept())\nheap(0x3000)\nb = room()\nprint(b == a)\n", ["12288 ok", "True"]),
    ("for a in (0x2f00, 0, -1, 0xc400, 0xc380, 65535, 'a', 1.5):\n  try:\n    heap(a)\n    print('no error', a)\n  except Exception as e: print(e)\nprint(peek(0x1000) == 0x30)\n",
     ["ValueError"] * 3 + ["MemoryError"] * 3 + ["TypeError", "ValueError", "True"]),
    (ROOM + "a = 0; b = 0; c = 0\na = room()\nheap(0x5001)\nb = room()\nheap(0x7000)\nc = room()\nprint(a - b, b - c)\nheap(0x3000)\nb = room()\nprint(b == a)\ndel room\ndel kept\n", ["8448 7936", "True"]),
]


# same result when every allocation moves the libraries
MOVE = PIC + """v.clear()
h = load('hires')
def s(a, n):
  t = 0
  for i in range(n): t = (t * 3 + peek(a + i)) % 9973
  return t
v.hires()
q = []
for i in range(6):
  q.append([i])
  h.line(i, i, 60 - i, 50 + i)
  h.line(400, i * 3, 60, 7)
  h.plot(i, 60)
h.text(2, 5, 'ab' + str(4))
print(s(0x4000, 64), s(0x4000 + 1600, 64), s(0x4140, 64), s(0x6000, 80))
b = load('mc')
v.clear()
v.multi()
b.color(1, 2, 3, 4)
for i in range(5):
  q.append([i])
  b.line(i, i, 60 - i, 50 + i, i % 4)
b.text(2, 5, 'ab' + str(4), 3)
print(s(0x4000, 64), s(0x4000 + 1600, 64), s(0x4140, 64), s(0xd800, 1) & 15)
v.text()
p = load('sprites')
p.shape(0, [1, 2, 3])
q = [str(i) for i in range(9)]
p.sprite(1, 300, 90, 0, 5)
q.append([4])
print(peek(832), peek(834), peek(0xd002), peek(0xd010), peek(2041))
"""


def main(prg):
    tail = DUMP + "dump(0x4000, 8000)\nprint(8999, peek(0x6000), peek(0x6000 + 999), peek(0xd800) & 15, peek(0xd021) & 15)\n"
    cases = "".join(f"{s}print({9000 + i})\n" for i, (s, _) in enumerate(CASES))
    import concurrent.futures as cf
    def go(t, prg=prg):
        with tempfile.TemporaryDirectory() as d:
            p = pathlib.Path(d) / "gfx.py"; p.write_text(t); return run.run(p, prg=prg, files=makelib.files(), cycles=8_000_000_000)
    with cf.ThreadPoolExecutor(3) as ex: img, mc, got = ex.map(go, (DRAW + tail, MDRAW + tail, cases))
    bad = []; n = 0
    for name, want, img, end in (("hires", bitmap(), img, "8999 22 22"), ("mc", mcmap(), mc, "8999 37 37 7 0")):
        mem = bytes(8) + bytes(want); exp = [f"{i} {b}" for i, b in enumerate(want) if i >= 8 and b != mem[i]]; n += len(exp)
        img = [x for x in img if not (x.split()[0].isdigit() and int(x.split()[0]) < 8)]
        if img[:-1] != exp or not img[-1].startswith(end):
            bad.append((name, len(exp), len(img), [(a, b) for a, b in zip(exp + [end], img + [""] * 9999) if a != b][:5], img[-2:]))
    a = 0
    for i, (s, w) in enumerate(CASES):
        if str(9000 + i) not in got: bad.append((s, "did not continue", got[a:])); break
        b = got.index(str(9000 + i)); part = got[a:b]; a = b + 1
        if part != w: bad.append((s, w, part))
    img = []
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "gfx.py"
        for t in (MRAND, HRAND):
            p.write_text(t); img.append(run.run(p, prg=prg, files={**makelib.files(), "r": run.graph(MANY)}, cycles=8_000_000_000, after=lambda d: img.append((d.parent / "dump").read_bytes())))
    safe = lambda m: m[0x5F40:0x6000] == b"\xa5" * 192 and m[0x63E8:0x6400] == b"\xa5" * 24
    if img[1] != ["ok"] or not safe(img[0]) or img[0][0x4000:0x5F40] != manymap(): bad.append(("mc, random lines and boxes", img[1][-2:]))
    m, cells = hmap()
    if img[3] != ["ok"] or not safe(img[2]) or img[2][0x4000:0x5F40] != m or img[2][0x3C00:0x3FE8] != cells: bad.append(("hires, random lines and boxes", img[3][-2:]))
    a, b = (go(MOVE, run.build.build(test=True, stress=s)[0]) for s in (False, True))
    if a != b or len(a) != 3: bad.append(("moving", a, b))
    return not bad, f"bitmaps have {n} points of change, {len(CASES)} cases, wrong: {bad}"
