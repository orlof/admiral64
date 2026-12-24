"""RAM-level tests for the graphics extensions (examples/{hires,mc,text}.admiral).

These run the library sources, which LOAD() their TYPE_CODE primitives
(plugins/gfx/*.asm) from the mocked 1541, and check the primitives' memory
effects in py65. py65 has no VIC and no $01 banking, but the routines write
plain RAM, so CLS/COLOR/PLOT are all verifiable. SHOW writes no VIC register:
it describes the bitmap view (GFX_MODE, GFX_VIS — sys.inc) and the kernel's
con_service applies it, registers that are just RAM here. Actual on-screen rendering is
confirmed under VICE.

Each test runs in the graphics heap config (handle ceiling $DC00) so the heap
never collides with the bitmap ($E000), matrix ($DC00) or row table ($FF40).
"""

from __future__ import annotations

import os

import pytest

from conftest import CON_VIS_ZP, run_src, seed_gfx

_EX = os.path.join(os.path.dirname(__file__), "..", "examples")


def _body(fname: str, var: str) -> str:
    """Load an extension file, dropping the trailing `RETURN <var>` so the dict
    stays in scope for appended method calls."""
    return open(os.path.join(_EX, fname)).read().rsplit("RETURN " + var, 1)[0]


def _run(h, source: str, max_steps: int = 30_000_000):
    """Re-init into the graphics heap config, then evaluate `source`."""
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 1
    h.call("_heap_apply")
    h.call("alloc_init")
    h.call("task_boot0")          # task 0's block under the GFX ceiling
    payload = list(source.encode("ascii"))
    handle = h.alloc_str(len(payload))
    h.write_bytes(h.read_word(handle) + 2, payload)
    h.rs_push(handle)
    h.call("parser_eval", max_steps=max_steps)


def _byte(h, addr: int) -> int:
    return h.mpu.memory[addr]


@pytest.fixture
def h(hd, gfx_records):
    """Overrides conftest's plain `h`: the library sources LOAD() their
    primitives, so every test here runs on the disk-mocked harness with the
    plugins/gfx records seeded."""
    return seed_gfx(hd, gfx_records)


HIRES = _body("hires.admiral", "H")


def _cell(h, name: str) -> int:
    return h.mpu.memory[h.sym[name]]


def _vic(h):
    m = h.mpu.memory
    return m[0xD018], m[0xD011], m[0xD016], m[0xDD00] & 0x03


def _serve(h):
    """The caller's next yield point: con_service applies the view. (Its
    colour-RAM fill lands on task 0's — by now empty — stacks in py65.)"""
    h.call("con_service", max_steps=200_000)


def test_hires_show_asks_for_the_bitmap_view(h):
    h.mpu.memory[0xD011] = 0x1B
    _run(h, HIRES + "\nH.SHOW()\n0")
    assert _cell(h, "GFX_MODE") == 0xC8      # 40-col, mono
    assert _cell(h, "GFX_VIS") == 1
    assert h.mpu.memory[0xD011] == 0x1B      # the plugin wrote no VIC register
    _serve(h)
    assert _vic(h) == (0x78, 0x3B, 0xC8, 0x00)   # matrix $DC00, bitmap $E000, BMM, bank 3
    assert _cell(h, "VIC_ON") == 1
    # Row table: $FF40[0] = $E000, $FF40[24] = $E000 + 24*320 = $FE00.
    assert h.read_word(0xFF40) == 0xE000
    assert h.read_word(0xFF40 + 48) == 0xE000 + 24 * 320


def test_show_from_the_other_shell_sets_the_mode_only(h):
    """Only the task with the keyboard changes what the user looks at."""
    h.mpu.memory[CON_VIS_ZP] = 1             # console 1 has the keyboard; task 0 runs
    _run(h, MC + "\nM.SHOW()\n0")
    assert _cell(h, "GFX_MODE") == 0xD8 and _cell(h, "GFX_VIS") == 0


def test_show_does_nothing_in_the_text_config(hd, gfx_records):
    seed_gfx(hd, gfx_records)
    run_src(hd, MC + "\nM.SHOW()\n0", max_steps=30_000_000)
    assert _cell(hd, "GFX_VIS") == 0 and _cell(hd, "VIC_ON") == 0
    assert _cell(hd, "GFX_MODE") == 0        # untouched


def test_hires_color_fills_matrix(h):
    _run(h, HIRES + "\nH.COLOR(FG=7, BG=6)\n0")
    assert _byte(h, 0xDC00) == 0x76          # (7<<4)|6
    assert _byte(h, 0xDFE7) == 0x76          # last matrix cell


def test_hires_clear_clears_bitmap(h):
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\n0")
    assert _byte(h, 0xE000) == 0x00
    assert _byte(h, 0xFF3F) == 0x00          # last bitmap byte


def test_hires_plot_sets_pixel_bits(h):
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.PLOT(X=0, Y=0, MODE=1)\nH.PLOT(X=8, Y=0, MODE=1)\nH.PLOT(X=7, Y=0, MODE=1)\n0")
    # (0,0): byte $E000, bit 7.  (8,0): next cell byte $E008, bit 7.
    # (7,0): same byte as (0,0), bit 0 -> $E000 becomes $80|$01 = $81.
    assert _byte(h, 0xE000) == 0x81
    assert _byte(h, 0xE008) == 0x80


def test_hires_plot_uses_row_table_for_y(h):
    # (0,8) is char row 1, in-cell row 0 -> byte = ytbl[1] = $E140.
    # (0,1) is char row 0, in-cell row 1 -> byte = $E000 + 1.
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.PLOT(X=0, Y=8, MODE=1)\nH.PLOT(X=0, Y=1, MODE=1)\n0")
    assert _byte(h, 0xE140) == 0x80
    assert _byte(h, 0xE001) == 0x80


# --- MODE: how PLOT and DRAW write (1 set, 0 clear, -1 flip) -----------------

def _bitmap(h) -> bytes:
    return bytes(h.mpu.memory[0xE000:0xFF40])


def test_hires_plot_mode_clear(h):
    # (0,0) and (7,0) set, then (0,0) cleared: only bit 0 is left. Clearing a
    # dark pixel leaves it dark and its byte alone.
    _run(h, HIRES + "\nH.CLEAR()\nH.PLOT(X=0, Y=0, MODE=1)\nH.PLOT(X=7, Y=0, MODE=1)\n"
                    "H.PLOT(X=9, Y=0, MODE=1)\nH.PLOT(X=0, Y=0, MODE=0)\nH.PLOT(X=8, Y=0, MODE=0)\n0")
    assert _byte(h, 0xE000) == 0x01
    assert _byte(h, 0xE008) == 0x40


def test_hires_plot_mode_flip(h):
    # (3,0) dark -> lit; (0,0) lit -> dark; (5,1) flipped twice -> as it was.
    _run(h, HIRES + "\nH.CLEAR()\nH.PLOT(X=0, Y=0, MODE=1)\nH.PLOT(X=7, Y=0, MODE=1)\n"
                    "H.PLOT(X=3, Y=0, MODE=-1)\nH.PLOT(X=0, Y=0, MODE=-1)\n"
                    "H.PLOT(X=5, Y=1, MODE=-1)\nH.PLOT(X=5, Y=1, MODE=-1)\n0")
    assert _byte(h, 0xE000) == 0x11
    assert _byte(h, 0xE001) == 0x00


@pytest.mark.parametrize("call", [
    "H.PLOT(X=0, Y=0)",
    "H.DRAW(X0=0, Y0=0, X1=3, Y1=0)",
    "H.TEXT(COL=0, ROW=0, S=\"0\")",
    "H.TEXT(COL=0, ROW=0, S=\"0\", MODE=1)",
])
def test_hires_mode_is_not_optional(h, call):
    # No default and no attribute behind it: a name that is not bound.
    with pytest.raises(AssertionError, match=r"ERROR_CODE=\$0B"):
        _run(h, HIRES + "\nH.CLEAR()\n" + call + "\n0")
    assert not any(_bitmap(h))


def test_hires_native_slots_take_the_mode_last(h):
    _run(h, HIRES + "\nH.CLEAR()\nH._PLOT(0, 0, 1)\nH._PLOT(1, 0, 1)\nH._PLOT(1, 0, 0)\n"
                    "H._PLOT(2, 0, -1)\nH._DRAW(0, 1, 7, 1, 1)\nH._DRAW(2, 1, 5, 1, 0)\n"
                    "H._DRAW(0, 2, 0, 5, 1)\nH._DRAW(0, 3, 0, 4, -1)\n0")
    assert _byte(h, 0xE000) == 0xA0
    assert _byte(h, 0xE001) == 0xC3
    assert [_byte(h, 0xE002 + i) for i in range(4)] == [0x80, 0x00, 0x00, 0x80]


# A picture for the lines below to cross: a diagonal, a cross, a row near the
# top. Every line takes the first point, the x-major loop or the y-major loop
# (or two of them) through pixels that are lit and pixels that are dark.
_GROUND = ("H.DRAW(X0=0, Y0=0, X1=319, Y1=199, MODE=1)\nH.DRAW(X0=160, Y0=0, X1=160, Y1=199, MODE=1)\n"
           "H.DRAW(X0=0, Y0=100, X1=319, Y1=100, MODE=1)\nH.DRAW(X0=0, Y0=3, X1=319, Y1=3, MODE=1)\n")
_LINES = [
    (10, 3, 300, 3),          # along a lit row: all lit
    (0, 90, 319, 110),        # x-major, right and down
    (319, 5, 2, 150),         # x-major, left and down
    (300, 180, 20, 60),       # x-major, left and up
    (150, 0, 170, 199),       # y-major, down and right
    (170, 199, 150, 0),       # y-major, up and left
    (200, 190, 120, 2),       # y-major, up and left, steep
    (160, 100, 160, 100),     # one point, lit
    (17, 77, 17, 77),         # one point, dark
    (0, 199, 319, 0),         # corner to corner, up
]


@pytest.mark.parametrize("line", _LINES)
def test_hires_draw_modes_against_set(h, line):
    """Mode 1 is the line itself; the other two are that line taken out of,
    or flipped in, whatever was there — byte for byte over the bitmap."""
    def draw(mode):
        return "H.DRAW(X0=%d, Y0=%d, X1=%d, Y1=%d, MODE=%d)\n" % (line + (mode,))

    def picture(body):
        _run(h, HIRES + "\nH.CLEAR()\n" + body + "0", max_steps=60_000_000)
        return _bitmap(h)

    ground = picture(_GROUND)
    alone = picture(draw(1))
    assert any(alone)
    assert picture(_GROUND + draw(1)) == bytes(g | a for g, a in zip(ground, alone))
    assert picture(_GROUND + draw(0)) == bytes(g & ~a & 0xFF for g, a in zip(ground, alone))
    assert picture(_GROUND + draw(-1)) == bytes(g ^ a for g, a in zip(ground, alone))
    assert picture(_GROUND + draw(-1) + draw(-1)) == ground


def test_hires_draw_flip_on_an_empty_bitmap_is_the_line(h):
    _run(h, HIRES + "\nH.CLEAR()\nH.DRAW(X0=5, Y0=9, X1=77, Y1=140, MODE=1)\n0")
    line = _bitmap(h)
    _run(h, HIRES + "\nH.CLEAR()\nH.DRAW(X0=5, Y0=9, X1=77, Y1=140, MODE=-1)\n0")
    assert _bitmap(h) == line
    assert sum(bin(b).count("1") for b in line) == 132       # dy + 1 pixels


TEXT = _body("text.admiral", "T")
MC = _body("mc.admiral", "M")


def test_text_show_leaves_the_bitmap_view(h):
    _run(h, HIRES + "\nH.SHOW()\n0")
    _serve(h)
    _run(h, TEXT + "\nT.SHOW()\n0")
    assert _cell(h, "GFX_VIS") == 0 and _cell(h, "VIC_ON") == 1    # asked, not applied yet
    _serve(h)
    assert _vic(h) == (0x15, 0x1B, 0xC8, 0x03)   # screen $0400, charset ROM, text, bank 0
    assert h.mpu.memory[0xD021] == 0x05          # the text background is back


def test_text_show_from_the_other_shell_does_nothing(h):
    h.mpu.memory[h.sym["GFX_VIS"]] = 1
    h.mpu.memory[CON_VIS_ZP] = 1
    _run(h, TEXT + "\nT.SHOW()\n0")
    assert _cell(h, "GFX_VIS") == 1


def test_mc_show_sets_multicolor(h):
    _run(h, MC + "\nM.SHOW()\n0")
    assert _cell(h, "GFX_MODE") == 0xD8 and _cell(h, "GFX_VIS") == 1
    _serve(h)
    assert _vic(h) == (0x78, 0x3B, 0xD8, 0x00)   # BMM+DEN+RSEL, MCM=1, bank 3
    assert h.mpu.memory[0xD021] == 0x06          # ink 0: GFX_BG, blue from boot
    assert h.read_word(0xFF40) == 0xE000


def test_show_changes_the_mode_of_a_shown_bitmap(h):
    _run(h, HIRES + "\nH.SHOW()\n0")
    _serve(h)
    assert h.mpu.memory[0xD016] == 0xC8
    _run(h, MC + "\nM.SHOW()\n0")
    assert _cell(h, "VIC_ON") == 0xFF            # stale: applied again
    _serve(h)
    assert h.mpu.memory[0xD016] == 0xD8 and _cell(h, "VIC_ON") == 1


def test_mc_color_fills_matrix_and_leaves_ink3_to_the_kernel(h):
    # py65: colour RAM is plain RAM, and under the graphics ceiling it is
    # where task 0's stacks are — check two cells neither stack gets down to.
    m = h.mpu.memory
    for a in (0xD800, 0xDA10):
        m[a] = 0xEE
    _run(h, MC + "\nM.COLOR(C00=11, C01=1, C10=2, C11=3)\n0")
    assert _byte(h, 0xDC00) == 0x12          # (1<<4)|2
    assert _byte(h, 0xDFE7) == 0x12
    assert _cell(h, "GFX_INK3") == 0x03
    assert _cell(h, "GFX_BG") == 0x0B        # ink 0: the background
    assert (m[0xD800], m[0xDA10]) == (0xEE, 0xEE)    # colour RAM is the text view's now
    assert _cell(h, "VIC_ON") == 0xFF


def test_mc_color_reaches_colour_ram_when_the_bitmap_shows(h):
    _run(h, MC + "\nM.SHOW()\nM.COLOR(C00=11, C01=1, C10=2, C11=3)\n0")
    _serve(h)
    assert (_byte(h, 0xD800) & 0x0F) == 0x03  # color RAM low nibble
    assert (_byte(h, 0xDBE7) & 0x0F) == 0x03
    assert _byte(h, 0xD021) == 0x0B           # and the background with it


def test_mc_color_keeps_each_colour_to_four_bits(h):
    _run(h, MC + "\nM.COLOR(C00=22, C01=1, C10=2, C11=19)\n0")
    assert _cell(h, "GFX_BG") == 0x06
    assert _cell(h, "GFX_INK3") == 0x03


def test_mc_plot_keeps_the_ink_to_its_own_pixel(h):
    # Ink 7 is ink 3: nothing spills into the pixel on the left.
    _run(h, MC + "\nM.CLEAR()\nM.PLOT(X=1, Y=0, INK=7)\nM.PLOT(X=3, Y=1, INK=5)\n0")
    assert _byte(h, 0xE000) == 0x30
    assert _byte(h, 0xE001) == 0x01


def test_mc_plot_sets_2bit_field(h):
    # x=0 ink=2 -> byte $E000 field0 (shift 6): 2<<6 = $80.
    # x=1 ink=1 -> field1 (shift 4): 1<<4 = $10 -> $90.
    # x=4 ink=3 -> byte $E008 field0 (shift 6): 3<<6 = $C0.
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.PLOT(X=0, Y=0, INK=2)\nM.PLOT(X=1, Y=0, INK=1)\nM.PLOT(X=4, Y=0, INK=3)\n0")
    assert _byte(h, 0xE000) == 0x90
    assert _byte(h, 0xE008) == 0xC0


def test_mc_plot_high_x_addresses_correctly(h):
    # Regression: x_mc >= 128 used to write to the wrong row. The byte offset
    # within a row is (x & $FC) * 2, which exceeds 255 once x >= 128 — earlier
    # MC_PLOT computed it via `lsr;lsr;asl;asl;asl` and lost the carry, writing
    # to $E000 instead of $E100. Now: x_mc=128, y=0 -> byte $E000+(128/4)*8 =
    # $E100, field 0 (shift 6) -> ink 3 lands as $C0.
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.PLOT(X=128, Y=0, INK=3)\n0")
    assert _byte(h, 0xE100) == 0xC0
    assert _byte(h, 0xE000) == 0x00          # must NOT have been touched


def test_mc_plot_far_corner(h):
    # x=156 (the last 4-column at byte_addr $E000 + (156/4)*8 = $E138; the very
    # last full MC byte on the top char-row).
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.PLOT(X=156, Y=0, INK=3)\n0")
    assert _byte(h, 0xE138) == 0xC0


def test_hires_draw_horizontal(h):
    # (0..3, 0) -> byte $E000, bits 7,6,5,4 -> $F0.
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.DRAW(X0=0, Y0=0, X1=3, Y1=0, MODE=1)\n0", max_steps=80_000_000)
    assert _byte(h, 0xE000) == 0xF0


def test_hires_draw_diagonal(h):
    # (0,0)(1,1)(2,2) -> $E000 bit7, $E001 bit6, $E002 bit5.
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.DRAW(X0=0, Y0=0, X1=2, Y1=2, MODE=1)\n0")
    assert _byte(h, 0xE000) == 0x80
    assert _byte(h, 0xE001) == 0x40
    assert _byte(h, 0xE002) == 0x20


def test_hires_draw_long_horizontal(h):
    # 16-pixel horizontal at y=4: spans cells 0 and 1 (bytes $E004 and $E00C).
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.DRAW(X0=0, Y0=4, X1=15, Y1=4, MODE=1)\n0")
    assert _byte(h, 0xE004) == 0xFF
    assert _byte(h, 0xE00C) == 0xFF


def test_hires_draw_reversed(h):
    # Reverse direction (x1 < x0): (3,0)->(0,0) should plot the same 4 pixels.
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.DRAW(X0=3, Y0=0, X1=0, Y1=0, MODE=1)\n0")
    assert _byte(h, 0xE000) == 0xF0


def test_hires_draw_vertical(h):
    # Vertical line at x=0, y=0..3: $E000..$E003 all bit7.
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.DRAW(X0=0, Y0=0, X1=0, Y1=3, MODE=1)\n0")
    for off in range(4):
        assert _byte(h, 0xE000 + off) == 0x80, f"byte $E00{off}"


def test_hires_draw_crosses_charrow(h):
    # Diagonal (0,7)->(1,8): jumps from char row 0 (byte $E007) to char row 1
    # (byte $E140, since (y&7)=0 at y=8) — exercises the row-table lookup.
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.DRAW(X0=0, Y0=7, X1=1, Y1=8, MODE=1)\n0")
    assert _byte(h, 0xE007) == 0x80
    assert _byte(h, 0xE140) == 0x40


def test_hires_draw_fullscreen_diagonal(h):
    # Regression: (0,0)->(319,199) used to hang. The DDY computation was
    # treating y1-y0 as signed-byte, but for y up to 199 the diff exceeds 127
    # and bit 7 wrongly read as the sign — DSY/DDY came out inverted, y
    # under-ran, charrow indexed past the row table into DLOOP, JMP (DLOOP)
    # jumped to a wild address.
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.DRAW(X0=0, Y0=0, X1=319, Y1=199, MODE=1)\n0", max_steps=30_000_000)
    assert _byte(h, 0xE000) == 0x80                   # (0,0) plotted
    assert _byte(h, 0xFF3F) != 0                      # last bitmap byte touched (endpoint area)


def test_mc_draw_horizontal(h):
    # (0..3, 0) ink 3 -> byte $E000 all four fields = $FF.
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.DRAW(X0=0, Y0=0, X1=3, Y1=0, INK=3)\n0")
    assert _byte(h, 0xE000) == 0xFF


def test_mc_draw_diagonal(h):
    # (0,0)(1,1)(2,2) ink 2 -> $E000 field0 ($80), $E001 field1 ($20), $E002 field2 ($08).
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.DRAW(X0=0, Y0=0, X1=2, Y1=2, INK=2)\n0")
    assert _byte(h, 0xE000) == 0x80
    assert _byte(h, 0xE001) == 0x20
    assert _byte(h, 0xE002) == 0x08


def test_mc_draw_vertical(h):
    # Vertical at x=0, y=0..3, ink=1 -> $E000..$E003 each field0 ($40).
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.DRAW(X0=0, Y0=0, X1=0, Y1=3, INK=1)\n0")
    for off in range(4):
        assert _byte(h, 0xE000 + off) == 0x40, f"byte $E00{off}"


def test_mc_draw_reversed(h):
    # Reversed direction: (3,0)->(0,0) ink 3 -> same as forward.
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.DRAW(X0=3, Y0=0, X1=0, Y1=0, INK=3)\n0")
    assert _byte(h, 0xE000) == 0xFF


def test_mc_draw_long_horizontal_crosses_byte(h):
    # 8-pixel horizontal at y=4 ink=3: spans bytes $E004 ($00 cell 0) and $E00C
    # (cell 1), each becomes $FF.
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.DRAW(X0=0, Y0=4, X1=7, Y1=4, INK=3)\n0")
    assert _byte(h, 0xE004) == 0xFF
    assert _byte(h, 0xE00C) == 0xFF


def test_mc_draw_crosses_charrow(h):
    # (0,7)->(1,8) ink=3: jumps from char row 0 (byte $E007 field0=$C0) to
    # char row 1 ((1,8) -> byte $E140, field1=$30).
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.DRAW(X0=0, Y0=7, X1=1, Y1=8, INK=3)\n0")
    assert _byte(h, 0xE007) == 0xC0
    assert _byte(h, 0xE140) == 0x30


def test_mc_draw_high_x(h):
    # Regression: x_mc range crosses the 128 boundary. Horizontal at y=0,
    # x=120..159 ink=3 -> bytes $E0F0..$E138 all $FF (10 bytes, 4 px each).
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.DRAW(X0=120, Y0=0, X1=159, Y1=0, INK=3)\n0")
    for off in (0xF0, 0xF8, 0x100, 0x108, 0x110, 0x118, 0x120, 0x128, 0x130, 0x138):
        assert _byte(h, 0xE000 + off) == 0xFF, f"byte $E0{off:02X}"


def test_mc_draw_fullscreen_diagonal(h):
    # (0,0)->(159,199) ink=3 — biggest line case. Should terminate and plot
    # both endpoints.
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.DRAW(X0=0, Y0=0, X1=159, Y1=199, INK=3)\n0", max_steps=20_000_000)
    assert _byte(h, 0xE000) != 0                # (0,0) plotted (field 0)
    # endpoint (159,199): charrow=24, y&7=7, x&3=3 -> byte ytbl[24]+($9C*2)+7
    # ytbl[24] = $E000 + 24*$140 = $FE00; + (156*2)=$138; +7 = $FF3F.
    assert _byte(h, 0xFF3F) & 0x03 != 0         # field 3 set somewhere in that byte


# --- H.TEXT / M.TEXT ---------------------------------------------------------
# py65 doesn't simulate $01 banking, so $D000-$DFFF reads/writes the same RAM
# regardless of what the extension does to $01. We stub "char ROM" by writing
# known glyph bytes directly into that RAM range before invoking TEXT.
#
# Constraint: H.SHOW / M.SHOW poke VIC registers in $D011-$D02E, which in py65
# are just RAM at the same addresses where char ROM lives. So we can only
# safely stub glyphs whose font slot lies at $D030 or higher — i.e. screen
# codes >= $06. PETSCII digits '0'-'9' map to screen codes $30-$39 (font
# slots $D180-$D1CF), safely past all VIC / CIA register ranges.

def _stub_glyph(h, screen_code: int, pattern: list[int]) -> None:
    """Write an 8-byte glyph for `screen_code` into the char-ROM-mapped RAM."""
    base = 0xD000 + screen_code * 8
    for i, b in enumerate(pattern):
        h.mpu.memory[base + i] = b


# Distinctive 8-byte patterns — easy to tell which char rendered at which cell.
_GLYPH_0 = [0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88]    # PETSCII '0' -> $D180
_GLYPH_1 = [0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10]    # PETSCII '1' -> $D188


def test_hires_text_one_char_at_origin(h):
    # PETSCII '0' = $30 -> screen code $30 -> font at $D000 + $30*8 = $D180.
    _stub_glyph(h, 0x30, _GLYPH_0)
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.TEXT(COL=0, ROW=0, S=\"0\", MODE=1, BGMODE=0)\n0")
    for i, b in enumerate(_GLYPH_0):
        assert _byte(h, 0xE000 + i) == b, f"byte $E00{i}"


def test_hires_text_advances_per_char(h):
    # "01" -> cells (0,0) and (1,0): bytes $E000-$E007 and $E008-$E00F.
    _stub_glyph(h, 0x30, _GLYPH_0)              # '0'
    _stub_glyph(h, 0x31, _GLYPH_1)              # '1'
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.TEXT(COL=0, ROW=0, S=\"01\", MODE=1, BGMODE=0)\n0")
    for i, b in enumerate(_GLYPH_0):
        assert _byte(h, 0xE000 + i) == b
    for i, b in enumerate(_GLYPH_1):
        assert _byte(h, 0xE008 + i) == b


def test_hires_text_at_nonzero_col_row(h):
    # '0' at (col=2, row=1): bitmap = ytbl[1] + 2*8 = $E140 + 16 = $E150.
    _stub_glyph(h, 0x30, _GLYPH_0)
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.TEXT(COL=2, ROW=1, S=\"0\", MODE=1, BGMODE=0)\n0")
    for i, b in enumerate(_GLYPH_0):
        assert _byte(h, 0xE150 + i) == b


# --- MODE / BGMODE in TEXT: pen and paper, each set / clear / transparent -----

_UNDER = [0xFF, 0x00, 0xA5, 0x5A, 0x0F, 0xF0, 0x3C, 0xC3]     # what the cell held
_UNDER_SRC = "".join("POKE(%d, %d)\n" % (0xE000 + i, b) for i, b in enumerate(_UNDER))


def _text_part(mode: int, bits: int, old: int) -> int:
    """What a mode makes of the pixels `bits` selects, over the byte `old`."""
    return {1: bits, 0: 0, -1: bits & old}[mode]


@pytest.mark.parametrize("mode", [1, 0, -1])
@pytest.mark.parametrize("bgmode", [1, 0, -1])
def test_hires_text_pen_and_paper_modes(h, mode, bgmode):
    _stub_glyph(h, 0x30, _GLYPH_0)
    _run(h, HIRES + "\nH.CLEAR()\n" + _UNDER_SRC +
         "H.TEXT(COL=0, ROW=0, S=\"0\", MODE=%d, BGMODE=%d)\n0" % (mode, bgmode))
    want = [_text_part(mode, g, old) | _text_part(bgmode, g ^ 0xFF, old)
            for g, old in zip(_GLYPH_0, _UNDER)]
    assert [_byte(h, 0xE000 + i) for i in range(8)] == want
    assert _byte(h, 0xE008) == 0                       # the next cell is not touched


def test_hires_text_both_transparent_changes_nothing(h):
    _stub_glyph(h, 0x30, _GLYPH_0)
    _run(h, HIRES + "\nH.CLEAR()\n" + _UNDER_SRC +
         "H.TEXT(COL=0, ROW=0, S=\"0\", MODE=-1, BGMODE=-1)\n0")
    assert [_byte(h, 0xE000 + i) for i in range(8)] == _UNDER


def test_hires_text_modes_hold_for_every_char_of_the_string(h):
    # An overlay ("01", pen set, paper transparent) on two cells.
    _stub_glyph(h, 0x30, _GLYPH_0)
    _stub_glyph(h, 0x31, _GLYPH_1)
    under = "".join("POKE(%d, 129)\n" % (0xE000 + i) for i in range(16))
    _run(h, HIRES + "\nH.CLEAR()\n" + under + "H.TEXT(COL=0, ROW=0, S=\"01\", MODE=1, BGMODE=-1)\n0")
    assert [_byte(h, 0xE000 + i) for i in range(8)] == [g | 0x81 for g in _GLYPH_0]
    assert [_byte(h, 0xE008 + i) for i in range(8)] == [g | 0x81 for g in _GLYPH_1]


def test_hires_native_text_takes_the_modes_last(h):
    _stub_glyph(h, 0x30, _GLYPH_0)
    under = "".join("POKE(%d, 60)\n" % (0xE000 + i) for i in range(24))
    _run(h, HIRES + "\nH.CLEAR()\n" + under +
         "H._TEXT(0, 0, \"0\", 1, 0)\nH._TEXT(1, 0, \"0\", 0, 0)\nH._TEXT(2, 0, \"0\", 1, -1)\n0")
    assert [_byte(h, 0xE000 + i) for i in range(8)] == _GLYPH_0
    assert [_byte(h, 0xE008 + i) for i in range(8)] == [0] * 8
    assert [_byte(h, 0xE010 + i) for i in range(8)] == [g | (60 & ~g & 0xFF) for g in _GLYPH_0]


def test_hires_text_empty_string_is_noop(h):
    _stub_glyph(h, 0x30, _GLYPH_0)
    _run(h, HIRES + "\nH.SHOW()\nH.CLEAR()\nH.TEXT(COL=0, ROW=0, S=\"\", MODE=1, BGMODE=0)\n0")
    # Bitmap should be all zeros — TEXT must not have written anything.
    for i in range(8):
        assert _byte(h, 0xE000 + i) == 0


def test_mc_text_shrink_bit_pairs(h):
    # MC_TEXT samples font bit pairs (6,5)/(4,3)/(2,1) and maps each pair to
    # MC fields 1/2/3 (field 0 is always bg pad). Pattern $66 = 01100110:
    #   bits 6,5 set     -> field 1 = ink  ($30 in mask byte)
    #   bits 4,3 clear   -> field 2 = bg   ($00)
    #   bits 2,1 set     -> field 3 = ink  ($03)
    # ink=3 / bg=0 -> ink pattern $FF / bg pattern $00 -> output $33.
    _stub_glyph(h, 0x30, [0x66] * 8)
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.TEXT(COL=0, ROW=0, S=\"0\", INK=3, BG=0)\n0")
    for i in range(8):
        assert _byte(h, 0xE000 + i) == 0x33, f"row {i}"


def test_mc_text_ink_and_bg_colours(h):
    # Same pattern $66 but ink=2 (10) / bg=1 (01).
    # ink pattern = $AA, bg pattern = $55.
    # mask = $33 (fields 1 and 3 active).
    # output = ($33 & $AA) | (~$33 & $55) = $22 | ($CC & $55) = $22 | $44 = $66.
    _stub_glyph(h, 0x30, [0x66] * 8)
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.TEXT(COL=0, ROW=0, S=\"0\", INK=2, BG=1)\n0")
    for i in range(8):
        assert _byte(h, 0xE000 + i) == 0x66, f"row {i}"


def test_mc_text_advances_per_char(h):
    # "01" -> two cells.  Each row of cell 0 = $33 (from pattern $66 ink=3 bg=0);
    # cell 1 uses pattern $00 in our stub.
    _stub_glyph(h, 0x30, [0x66] * 8)
    _stub_glyph(h, 0x31, [0x00] * 8)
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.TEXT(COL=0, ROW=0, S=\"01\", INK=3, BG=0)\n0")
    for i in range(8):
        assert _byte(h, 0xE000 + i) == 0x33, f"cell 0 row {i}"
        assert _byte(h, 0xE008 + i) == 0x00, f"cell 1 row {i}"


def test_mc_text_at_nonzero_position(h):
    # Cell (1, 2): byte base = ytbl[2] + 8 = $E280 + 8 = $E288.
    # Glyph $FF = all bits set; all three sampled pairs (6,5)/(4,3)/(2,1) are
    # active so fields 1, 2 AND 3 are ink. ink=3/bg=0 -> output $3F per row.
    _stub_glyph(h, 0x30, [0xFF] * 8)
    _run(h, MC + "\nM.SHOW()\nM.CLEAR()\nM.TEXT(COL=1, ROW=2, S=\"0\", INK=3, BG=0)\n0")
    for i in range(8):
        assert _byte(h, 0xE288 + i) == 0x3F, f"row {i}"
