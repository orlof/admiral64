# sine wave and axes; press any key to exit
heap(0x6400)
v = load("vic")
v.bitmap(0x4000)
v.screen(0x6000)
line = load("hires").line
color(1, 0, 0)
v.clear()
v.hires()
line(0, 100, 319, 100)
line(160, 0, 160, 199)
color(7, 0)
y0 = 100
for x in range(0, 320, 4):
    y = 100 - 80 * sin((x - 160) / 25)
    if x: line(x - 4, y0, x, y)
    y0 = int(y)
color(5, 0)
for i in range(0, 90, 6):
    line(0, 110 + i, i * 2, 199)
while key() == "": pass
heap(0x3000)
