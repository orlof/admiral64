"""Areas free for programs, $02a7-$02ff and $0334-$03ff, and an interrupt routine of one's own with the example of wiki/Machine-code.md."""
import pathlib, re, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import makedisk, makelib, run

AREAS = [*range(0x2a7, 0x300), *range(0x334, 0x400)]
DEMO = next(b for b in re.findall(r"```python\n(.*?)```", (run.ROOT / "wiki/Machine-code.md").read_text(), re.S) if "0x314" in b)
OFF = "poke(0x315, 0xea)\npoke(0x314, 0x31)\n"
FILL = "for r in [range(0x2a7,0x300),range(0x334,0x400)]:\n  for i in r: poke(i,i*7&255)\n"
# all parts of the system: scrolling, collection, disk, editor, bitmap, error, input, compilation
LOAD = """for i in range(60): print(i)

x=[str(i) for i in range(900)]
for i in range(300): s='b'*200

save('t',x)
x=load('t')
len(files())
dos('i')
v=load('vic')
heap(0x6400)
v.bitmap(0x4000)
v.screen(0x6000)
v.hires()
heap(0x4000)
1/0
y=input()
abc
load('edit')('a')
~load('f')()
sin(1.5)+len(x)
"""


def go(keys, files={}, cycles=1_500_000_000):
    """-> (memory, screen)"""
    with tempfile.TemporaryDirectory() as t:
        d = pathlib.Path(t); (d / "8").mkdir(); (d / "9").mkdir()
        for n in ("vic", "status", "sprites", "sound", "edit"): (d / f"8/{n}.s").write_bytes(makelib.files()[n])
        for n, s in files.items(): (d / f"8/{n}.s").write_bytes(run.graph(run.petscii(s)))
        run.machine(run.build.build()[0], d, cycles, b"".join(b"\x85" if c == "~" else run.petscii(c) for c in keys))
        return (d / "dump").read_bytes(), [x for x in run.screen(d) if x]


def main():
    bad = []
    files = {"demo": DEMO, "off": OFF, "fill": FILL, "f": "".join(f"def f{i}(a): return a+{i}\n" for i in range(40)),
             "shell": makedisk.compact((run.ROOT / "samples/shell.py").read_text())}
    m, s = go("load('fill')()\n" + LOAD, files)
    if any(m[i] != i * 7 & 255 for i in AREAS) or s[-2:] != ["900.997495", ">>>"]: bad.append(("area changed", s[-6:]))
    # example: the counter keeps running over a run, disk access and an error; when switched off it stands still
    look = "def g():\n  a=peek(0x3ff)\n  wait(30)\n  return (peek(0x3ff)-a)&255\n\n"
    m, s = go("load('demo')()\n" + look + "g()\nlen(files())\n1/0\ng()\nload('off')()\ng()\n", files)
    if [x for x in s if x.isdigit()] != ["30", "11", "30", "0"] or m[0x314:0x316] != b"\x31\xea": bad.append(("example", s))
    # a routine of one's own in place of the status display, and the other way round
    m, _ = go("load('shell')()\nload('demo')()\n", files)
    if m[0x334:0x33a] != bytes([0xee, 0xff, 3, 0x4c, 0x31, 0xea]) or m[0x314:0x316] != b"\x34\x03": bad.append("own routine in place of the status display")
    # the shell keeps the display in memory: the second time needs no disk, and the routine is copied intact
    m, s = go("load('shell')()\n~dos('s0:status')\nload('fill')()\n~", files)
    if m[0x314:0x316] != b"\x34\x03" or m[0x334:0x338] != b"\xa2\0\xa5\xb2" or m[66560 + 0x15] < 128: bad.append(("second F1", s[-4:]))
    # a sprite program with the display: every shape is in the place of the display, so shape turns it off and does not crash
    for k in range(4):
        m, s = go(f"load('shell')()\ns=load('sprites')\ns.shape({k},[255]*63)\n6*7\n", files)
        if "42" not in s or m[0x314:0x316] != b"\x31\xea" or m[66560 + 0x15] >> 7 or m[66560 + 0x1d] or m[[0x340, 0x380, 0x3c0, 0x2c0][k]:][:63] != b"\xff" * 63: bad.append(("shape", k, s[-4:]))
    # samples/balls.py in bank 1: played to the end and with RUN/STOP the screen, lower limit of the heap, sprites and status display are restored
    game = (run.ROOT / "samples/balls.py").read_text(); assert game.count("j = joy()") == 1
    auto = "(1 if y > by else 2) | (4 if x > bx else 8)"
    m, _ = go("load('balls')()\n", files | {"balls": game.replace("j = joy()", "j = " + auto)}, 600_000_000)     # the final picture waits
    if run.petscii("done! press")[0] & 31 != m[0x400c] or m[0xc] < 0x50: bad.append(("final picture", bytes(m[0x4000:0x4028])))
    # x stays in the queue during loading and only the game reads it, so RUN/STOP hits the game and not the loading
    for joy, keys, want in ((auto, "  ", "score 10"), ("len(key()) * 0", "x" + "\x03" * 3, "score 0")):
        m, s = go("load('shell')()\nload('balls')()\n" + keys + "6*7\n", files | {"balls": game.replace("j = joy()", "j = " + joy)})
        if s[0] != want or s[-3:] != ["py> 6*7", "42", "py>"] or m[0x314:0x316] != b"\x34\x03" or m[66560 + 0x15] != 128 or m[66560 + 0x18] & 0xfe != 0x16 or m[0xc] >= 0x50: bad.append(("game", s))
    # in bitmap mode and on a text screen of one's own the shape of the display would be garbage: hidden (y = 0), back in text mode
    pic = "heap(0x6400)\nv=load('vic')\nv.bitmap(0x4000)\nv.screen(0x6000)\ndef g(f):\nf()\nwhile True: pass\n\n\n"
    own = "heap(0x5000)\nv=load('vic')\nv.screen(0x4000)\nv.charset(0x4800)\ndef g(f):\nf()\nwhile True: pass\n\n\n"
    for keys, y in ((pic + "g(v.hires)\n", 0), (own + "g(v.text)\n", 0), (pic + "v.hires()\n", 229), (pic + "def h():\nv.hires()\nv.text()\n\ng(h)\n", 229)):
        m, s = go("load('shell')()\n" + keys, files)
        if m[66560 + 0x15] != 128 or m[66560 + 0xf] != y or m[0x314:0x316] != b"\x34\x03": bad.append(("bitmap mode", y, m[66560 + 0xf], s[-4:]))
    # sprite 7 belongs to a program that uses it; the others fit together with the display
    for n, irq, wide in ((7, b"\x31\xea", 0), (6, b"\x34\x03", 128)):
        m, s = go("load('shell')()\n" + pic + f"s=load('sprites')\ns.shape(0x5f40,[255])\ns.sprite({n},100,100,0x5f40,1)\n6*7\n", files)
        if "42" not in s or m[0x314:0x316] != irq or m[66560 + 0x1d] != wide or m[66560 + 2 * n:66560 + 2 * n + 2] != b"dd": bad.append(("sprite", n, s[-4:]))
    # a routine of one's own installed before the shell stays in place, and the shell works without the file
    m, s = go("load('demo')()\nload('shell')()\n6*7\n", files)
    if "42" not in s or m[0x334:0x33a] != bytes([0xee, 0xff, 3, 0x4c, 0x31, 0xea]) or m[66560 + 0x15]: bad.append(("own routine before the shell", s[-4:]))
    m, s = go("dos('s0:status')\nload('shell')()\n6*7\n", files)
    if s[-3:] != ["py> 6*7", "42", "py>"] or m[0x314:0x316] != b"\x31\xea" or m[66560 + 0x15]: bad.append(("without the file", s[-4:]))
    m, _ = go("load('shell')()\nquit\n", files)
    if m[0x314:0x316] != b"\x31\xea": bad.append("quit left the routine")
    return not bad, f"20 runs, wrong: {bad}"


if __name__ == "__main__": print(main())
