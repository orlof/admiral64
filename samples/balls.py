# collect the balls with the joystick (port 2), RUN/STOP exits
# $4000 screen, $4400 sprite shape, $4800 charset: VIC bank 1
def balls():
  v = load("vic")
  s = load("sprites")
  sprite, shape = s.sprite, s.shape
  sound = load("sound").sound
  ink = peek(646)
  old = peek(0xd000, 0xd02f)    # VIC registers: sprites, colors, display mode
  points = 0
  heap(0x5000)                  # the heap starts here
  try:
    v.screen(0x4000)
    v.charset(0x4800)
    v.copyrom(0x4800)
    # grid: characters 97-100 form a 16x16 pixel tile
    for y in range(16):
      w = 32768 >> y | 1 << y
      a = 0x4800 + 8 * (97 + y // 8 * 2) + y % 8
      poke(a, w >> 8)
      poke(a + 8, w & 255)
    poke(0xd015, 0)             # changing the bank loses all sprite shapes
    color(6, 0, 0)
    v.text()
    cls()
    a = (chr(161) + chr(162)) * 20
    b = (chr(163) + chr(164)) * 20
    for y in range(1, 24):
      at(0, y)
      print(a if y & 1 else b, end="")
    color(1)
    at(0, 0)
    print("score 0", end="")
    ball = bytearray(63)
    for y in range(21):
      w = (y * (20 - y)) // 9
      for x in range(12 - w, 12 + w):
        ball[y * 3 + x // 8] |= 128 >> x % 8
    shape(0x4400, ball)
    x, y = 160, 140
    bx, by = 100, 100
    sprite(1, bx, by, 0x4400, 2)
    while points < 10:
      j = joy()
      if j & 1 and y > 60: y -= 3
      if j & 2 and y < 219: y += 3
      if j & 4 and x > 26: x -= 3
      if j & 8 and x < 318: x += 3
      sprite(0, x, y, 0x4400, 7)
      if abs(x - bx) < 16 and abs(y - by) < 16:
        points += 1
        at(6, 0)
        print(points, end="")
        sound(1, 400 + points * 80)
        bx = 30 + int(random() * 280)
        by = 70 + int(random() * 140)
        sprite(1, bx, by, 0x4400, 2)
        sound(1)
      wait()
    at(12, 0)
    print("done! press fire", end="")
    poke(198, 0)                # drop keys pressed during the game
    while joy() < 16 and key() == "": wait()
  except KeyboardInterrupt: pass
  # normal text screen, heap, sprites and colors as before the game
  sound(1)
  heap(0x3000)
  poke(0xd000, old)
  color(ink)
  cls()
  print("score", points)
balls()
