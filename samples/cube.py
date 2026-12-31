# rotating cube that moves closer and farther away; press any key to exit
# Two bitmaps, $4000 and $6000: one is shown while the other is drawn. The bank has no room for their
# colors ($5c00, $7c00), so these overlap the three lowest character rows. Those rows are black, and
# the drawing area is 160x176.

# visible edges in inks p, q and r. Corners x[0-7], y[0-7], f = visible faces (bits)
def edges(line, x, y, f, p, q, r):
  a, b, c, d, e, g, h, i = x
  j, k, l, m, n, o, s, t = y
  if f & 17: line(a, j, b, k, p)
  if f & 33: line(c, l, d, m, p)
  if f & 18: line(e, n, g, o, p)
  if f & 34: line(h, s, i, t, p)
  if f & 5: line(a, j, c, l, q)
  if f & 9: line(b, k, d, m, q)
  if f & 6: line(e, n, h, s, q)
  if f & 10: line(g, o, i, t, q)
  if f & 20: line(a, j, e, n, r)
  if f & 24: line(b, k, g, o, r)
  if f & 36: line(c, l, h, s, r)
  if f & 40: line(d, m, i, t, r)

def spin():
  ink = peek(646)
  old = peek(0xd000, 0xd02f)    # VIC registers: sprites, colors, display mode
  v = load("vic")
  m = load("mc")
  line, bitmap, screen, multi = m.line, v.bitmap, v.screen, v.multi
  # sine, 128 steps per turn, 128 = 1.0; cosine is 32 steps ahead
  q = [int(sin(i * 0.04908739) * 128 + 0.5) for i in range(33)]
  q = q[:32] + [q[32 - i] for i in range(32)]
  s = q + [-i for i in q] + q
  # corners: new, previous and the one before, which is still in the hidden bitmap
  x, x1, x0 = bytearray(8), bytearray(8), bytearray(8)
  y, y1, y0 = bytearray(8), bytearray(8), bytearray(8)
  a = b = c = f0 = f1 = 0
  g = 0x4000
  w = False                     # error
  heap(0x8000)
  try:
    poke(0xd015, 0)             # changing the bank loses all sprite shapes
    poke(0xd020, 0)
    for i in (0x6000, 0x4000):
      bitmap(i)
      screen(i + 0x1c00)
      v.clear()
      m.color(0, 1, 7, 14)
      poke(i + 0x1f70, bytearray(120))
    poke(0xdb70, bytearray(120))
    while key() == "":
      # cube axes after two rotations: (j, r1, -t1), (0, n, k), (i, -r3, t3)
      i, j, k, n = s[a], s[a + 32], s[b], s[b + 32]
      r1, t1 = i * k >> 7, i * n >> 7
      r3, t3 = j * k >> 7, j * n >> 7
      d = 900 + s[c] * 3        # distance
      # four corners and their opposites in perspective, center 80, 88. No tuples or lists,
      # so that garbage collection does not stop the motion
      for e in range(4):
        if e < 2: p, r, t = j + i, r1 - r3, t3 - t1
        else: p, r, t = j - i, r1 + r3, -t1 - t3
        if e & 1:
          r -= n
          t -= k
        else:
          r += n
          t += k
        h = 46000 // (d + t)
        x[e] = 41216 + p * h >> 9
        y[e] = 22656 + r * h >> 8
        h = 46000 // (d - t)
        x[7 - e] = 41216 - p * h >> 9
        y[7 - e] = 22656 - r * h >> 8
      # faces towards the viewer; f = 63 would show all edges
      t = 16384 // d
      f = 0
      if t1 > t: f = 1
      elif t1 < -t: f = 2
      if k < -t: f += 4
      elif k > t: f += 8
      if t3 < -t: f += 16
      elif t3 > t: f += 32
      bitmap(g)
      screen(g + 0x1c00)
      edges(line, x0, y0, f0, 0, 0, 0)
      edges(line, x, y, f, 1, 2, 3)
      wait()
      multi()                   # show the finished picture
      g ^= 0x2000
      x0, x1, x = x1, x, x0
      y0, y1, y = y1, y, y0
      f0, f1 = f1, f
      a = a + 3 & 127
      b = b + 2 & 127
      c = c + 2 & 127
  except KeyboardInterrupt: pass
  except Exception: w = True    # e.g. MemoryError: restore memory and screen first
  heap(0x3000)
  poke(0xd000, old)
  color(ink)
  cls()
  if w: print(err())
spin()
