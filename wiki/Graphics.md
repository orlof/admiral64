# Graphics, sound and joysticks

Bitmaps, sprites and sound are machine code libraries loaded from disk, so they take memory only when used. The text screen commands (`cls`, `at`,
`color`) and input (`key`, `joy`, `wait`) are always there, see [Functions](Functions.md#output-and-input).

| ![sine](images/sine.png) | ![mcdemo](images/mcdemo.png) |
|---|---|
| [`samples/sine.py`](../samples/sine.py), `hires` | [`samples/mcdemo.py`](../samples/mcdemo.py), `mc` |
| ![cube](images/cube.png) | ![balls](images/balls.png) |
| [`samples/cube.py`](../samples/cube.py), double buffering | [`samples/balls.py`](../samples/balls.py), sprites and a custom charset |

## The first picture
The program reserves memory itself with `heap`, and `vic` selects what part of it is shown:

```python
heap(0x6400)                # $3000-$63FF for the program, heap above it
v = load("vic")
v.bitmap(0x4000)            # bitmap 8 kB
v.screen(0x6000)            # colors of the bitmap 1 kB
v.clear()                   # empty bitmap, colors from color()
v.hires()                   # show it; v.text() returns to text
h = load("hires")
h.line(0, 0, 319, 199)
plot = h.plot               # faster in a loop: no dictionary lookup
for x in range(320): plot(x, 100)
while key() == "": pass     # the prompt restores the text mode
heap(0x3000)                # give the memory back
```

## Libraries

| Library | Functions | Memory |
|---|---|---:|
| `vic` | `bitmap(address)`, `screen(address)`, `charset(address)`, `copyrom(address)`, `clear()`, `hires()`, `multi()`, `text()` | 0.7 kB |
| `hires` | `plot(x, y, ink)`, `line(x0, y0, x1, y1, ink)`, `box(x0, y0, x1, y1, ink)`, `text(column, row, text, ink, background)` | 2.1 kB |
| `mc` | the same with four inks 0-3, and `color(c0, c1, c2, c3)`: the colors of the inks for the whole picture | 2.2 kB |
| `sprites` | `shape(shape, bytes)` (at most 63 bytes), `sprite(0-7, x, y, shape, color)`, `sprite(n)` off | 0.4 kB |
| `sound` | `sound(1-3, Hz, wave, ad, sr)`, `sound(n)` silences | 0.4 kB |
| `status` | `status()` turns on the [status display](Shell-and-editor.md#status-display). Text mode only | - |

## Reserving memory
- `heap(address)` moves the lower limit of the heap: from `$3000` to the address belongs to the program, and `heap(0x3000)` gives it back. The
  limit stays after the program ends. If there is not enough space, you get a `MemoryError`. A successful `heap` restores the text mode and
  forgets the selections of `vic`.
- `bitmap`, `screen` and `charset` only select a location; the change shows when `hires()`, `multi()` (160x200, four colors) or `text()` is
  called. That is why a picture can be drawn while hidden.
- The area must be reserved, at `$4000` or above, in the same 16 kB bank as the others, and aligned, otherwise you get a `ValueError`:

  | Selection | Size | The address is a multiple of |
  |---|---:|---:|
  | `bitmap` | 8 kB | `$2000` |
  | `screen` | 1 kB | `$400` |
  | `charset` | 2 kB | `$800` |

- The area `$9000-$9FFF` cannot be used, because the VIC sees the character ROM there. `vic` does not check for overlaps.

## Drawing
- The default ink is 1, and the default background of text is 0. In `hires` 1 draws and 0 erases. In both libraries -1 inverts the pixels, and in
  text it means transparent.
- `hires` takes its color from `color`: one pair of colors for each 8x8 pixel cell. Call `mc.color` before drawing.
- `plot`, `line` and `box` clip what goes over the right and bottom edges. A coordinate must be within limits (`hires`: x 0-511, y 0-255, `mc`:
  0-255), otherwise you get a `ValueError`. Negative numbers are not accepted.
- While a picture is shown, `print` writes to the normal text screen, which is kept (in an `mc` picture it also changes the color of ink 3).
  The prompt and errors always restore the text mode.

## Double buffering
Two bitmaps and their screens do not fit separately in one VIC bank, but a screen can overlap the three lowest character rows of a bitmap when the
colors of those rows are black: bitmaps `$4000` and `$6000`, screens `$5C00` and `$7C00`. That leaves 176 lines of the picture, and you must not draw
below them. `bitmap` and `screen` select the hidden picture, and `multi()` shows it. Example: [`samples/cube.py`](../samples/cube.py).

## Custom charset
`text()` shows the normal text screen. If a `charset` has been selected, it shows the `screen` with that charset, and `print` writes there.
`copyrom(address)` copies the characters of the ROM as a starting point, and `charset()` returns to the ROM charset. Example:
[`samples/balls.py`](../samples/balls.py).

## Sprites
```python
s = load("sprites")
s.shape(0, bytearray([255] * 63))       # shape 0: a solid block
s.sprite(0, 160, 140, 0, 7)             # sprite 0, yellow
s.sprite(0, 170, 140)                   # move it; shape and color stay
s.sprite(0)                             # off
```

- The visible area is x 24-343, y 50-249.
- A shape is a number 0-3 or an address in a reserved area, a multiple of 64. The numbers are visible only in the normal text mode, the addresses
  with a bitmap or a custom text screen. After a bitmap there is room for three: `s.shape(0x5f40, bytes)`, `s.sprite(0, x, y, 0x5f40)`.
- Changing the bank (a bitmap or a custom text screen) changes the shapes of all sprites, also those of other programs. A program that does so
  should therefore save the VIC registers (`v = peek(0xd000, 0xd02f)`), turn the sprites off (`poke(0xd015, 0)`) and finally restore everything
  after `heap(0x3000)` (`poke(0xd000, v)`), like `balls.py`. In the normal text mode it is enough to take care of your own sprites.

## Sound
```python
a = load("sound")
a.sound(1, 440)             # voice 1, 440 Hz
wait(30)
a.sound(1)                  # silence
```

The wave is 1 triangle, 2 sawtooth, 3 pulse (default) or 4 noise. The highest frequency is 3847 Hz. `ad` and `sr` are the envelope bytes of the SID:
attack and decay, sustain and release.

## Joysticks and timing
```python
while True:
  j = joy()                 # port 2
  if j & 4: print("left")
  if j & 16: break
  wait()                    # end of the frame, 50 times a second
```
