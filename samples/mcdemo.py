# multicolor demo from the Admiral64 program mcdemo; any key exits
heap(0x6400)
v = load("vic")
m = load("mc")
v.bitmap(0x4000)
v.screen(0x6000)
v.clear()
m.color(6, 7, 10, 1)            # blue, yellow, light red, white
v.multi()
line = m.line
m.box(0, 0, 159, 199, 3)
m.box(3, 3, 156, 196, 2)
line(3, 3, 156, 196, 1)
line(156, 3, 3, 196, 1)
for x in range(8, 153, 8): line(3, 3, x, 196, 1)
for x in range(8, 153, 8): line(156, 3, x, 196, 2)
for y in range(80, 106, 25):
    for x in range(50, 111, 30): m.plot(x, y, 3)
line(10, 100, 149, 100, 2)
for x in range(10, 141, 10): line(x, 97, x, 103, 3)
m.text(7, 1, "MULTICOLOR DEMO", 3, 0)
m.text(10, 23, "ADMIRAL64", 1, 0)
while key() == "": pass
heap(0x3000)
