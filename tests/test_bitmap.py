"""Tests for BITMAP(graphics_capable) + the dynamic heap ceiling.

BITMAP warm-restarts into one of two memory configs by setting GFX_CONFIG and
re-entering `boot`; boot's `_heap_apply` turns that into HEAP_TOP, which
`alloc_init` uses as the handle-table ceiling. Two angles:
  - the heap-config selection (`_heap_apply` + `alloc_init`) lands NEXT_HANDLE
    at $FFF8 (text) or $DC00 (graphics);
  - `builtin_bitmap` maps its arg's truthiness to GFX_CONFIG, then JMPs to boot
    (it never RTSes, so we run until PC reaches `boot` and inspect the flag).

The VIC bitmap / banking itself is not testable in py65 (CPU+RAM only, no VIC,
$01 writes are no-ops) — that's verified under VICE. The registers the kernel
writes are plain RAM here and are checked as such.
"""

from __future__ import annotations

import pytest

from conftest import NEXT_HANDLE_ZP, irq

TEXT_CEIL = 0xFFF8
GFX_CEIL = 0xDC00


def _select(h, cfg: int) -> int:
    """Apply config `cfg` via the real boot path pieces; return the handle
    ceiling (NEXT_HANDLE before task 0's block is carved from it)."""
    h.mpu.memory[h.sym["GFX_CONFIG"]] = cfg
    h.call("_heap_apply")
    h.call("alloc_init")
    ceiling = h.read_word(NEXT_HANDLE_ZP)
    h.call("task_boot0")          # task 0's block under the ceiling
    assert h.read_word(NEXT_HANDLE_ZP) < ceiling
    return ceiling


def test_text_config_ceiling(h):
    assert _select(h, 0) == TEXT_CEIL


def test_graphics_config_ceiling(h):
    assert _select(h, 1) == GFX_CEIL


def test_heap_top_word_set(h):
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 1
    h.call("_heap_apply")
    assert h.read_word(h.sym["HEAP_TOP"]) == GFX_CEIL
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 0
    h.call("_heap_apply")
    assert h.read_word(h.sym["HEAP_TOP"]) == TEXT_CEIL


def _bitmap_via_eval(h, source: str) -> int:
    """Evaluate `source` (a BITMAP(...) call); run until PC reaches boot and
    return GFX_CONFIG. builtin_bitmap JMPs to boot and never returns."""
    payload = list(source.encode("ascii"))
    handle = h.alloc_str(len(payload))
    h.write_bytes(h.read_word(handle) + 2, payload)
    h.rs_push(handle)

    sentinel = 0xFFFE
    h.mpu.memory[0x0100 + h.mpu.sp] = (sentinel >> 8) & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = sentinel & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["parser_eval"]

    boot = h.sym["boot"]
    for _ in range(5_000_000):
        if h.mpu.pc == boot:
            return h.mpu.memory[h.sym["GFX_CONFIG"]]
        if h.mpu.pc == sentinel + 1:
            raise AssertionError("parser_eval returned without bitmaping")
        h.mpu.step()
    raise TimeoutError("did not reach boot")


def test_bitmap_true_selects_graphics(h):
    assert _bitmap_via_eval(h, "BITMAP(TRUE)") == 1


def test_bitmap_false_selects_text(h):
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 1   # prove it gets cleared
    assert _bitmap_via_eval(h, "BITMAP(FALSE)") == 0


def test_bitmap_truthy_int_selects_graphics(h):
    assert _bitmap_via_eval(h, "BITMAP(5)") == 1


def test_bitmap_zero_int_selects_text(h):
    h.mpu.memory[h.sym["GFX_CONFIG"]] = 1
    assert _bitmap_via_eval(h, "BITMAP(0)") == 0


# -----------------------------------------------------------------------------
# What a graphics boot leaves behind, and F5. The view itself — the VIC
# registers, colour RAM — is view_apply's: tests/test_console.py.
# -----------------------------------------------------------------------------

BITMAP = 0xE000
MATRIX = 0xDC00
YTBL = 0xFF40


def _gfx(h, name: str) -> int:
    return h.mpu.memory[h.sym[name]]


def _f5(h) -> None:
    """F5 as the IRQ finds it: one PETSCII byte in the KERNAL key buffer."""
    h.mpu.memory[0x0277] = 0x87
    h.mpu.memory[0xC6] = 1
    irq(h)


def test_graphics_boot_clears_the_bitmap_and_describes_the_view(h):
    m = h.mpu.memory
    for a in range(MATRIX, 0x10000):
        m[a] = 0xAA                                # what the heap left there
    m[h.sym["GFX_CONFIG"]] = 1
    h.call("_heap_apply", max_steps=200_000)
    assert bytes(m[BITMAP:BITMAP + 8000]) == bytes(8000)
    assert bytes(m[MATRIX:MATRIX + 1000]) == bytes([0x16]) * 1000
    assert h.read_word(YTBL) == BITMAP and h.read_word(YTBL + 48) == BITMAP + 24 * 320
    assert bytes(m[YTBL + 50:0x10000]) == bytes([0xAA]) * (0x10000 - YTBL - 50)   # scratch, vectors
    assert _gfx(h, "GFX_MODE") == 0xC8             # mono hi-res
    assert _gfx(h, "GFX_BG") == 0x06
    assert _gfx(h, "GFX_INK3") == 0x0D             # COLOR_FG


def test_text_boot_leaves_the_bitmap_memory_to_the_heap(h):
    m = h.mpu.memory
    before = bytes(m[MATRIX:0x10000])
    h.call("_heap_apply")
    assert bytes(m[MATRIX:0x10000]) == before


def test_task_init_starts_on_the_text_view_and_keeps_the_config(h):
    m = h.mpu.memory
    m[h.sym["GFX_CONFIG"]] = 1
    m[h.sym["GFX_VIS"]] = 1
    m[h.sym["VIC_ON"]] = 1
    h.call("task_init")
    assert (_gfx(h, "GFX_VIS"), _gfx(h, "VIC_ON"), _gfx(h, "GFX_CONFIG")) == (0, 0, 1)


def test_screen_init_applies_the_text_view(h):
    """A warm boot out of the bitmap view: BITMAP() while the bitmap shows."""
    m = h.mpu.memory
    m[0xD018], m[0xD011], m[0xD016], m[0xDD00], m[0xD021] = 0x78, 0x3B, 0xD8, 0x94, 0x06
    h.call("screen_init", max_steps=200_000)
    assert (m[0xD018], m[0xD011], m[0xD016], m[0xDD00], m[0xD021]) == (0x15, 0x1B, 0xC8, 0x97, 0x05)
    assert _gfx(h, "VIC_ON") == 0


def test_f5_toggles_the_bitmap_view_in_the_graphics_config(h):
    m = h.mpu.memory
    m[h.sym["GFX_CONFIG"]] = 1
    m[0xD011] = 0x1B
    _f5(h)
    assert _gfx(h, "GFX_VIS") == 1 and m[0xC6] == 0     # consumed
    assert m[0xD011] == 0x1B and _gfx(h, "VIC_ON") == 0  # the IRQ writes no register
    assert _gfx(h, "TASK_SWITCH_PENDING") != 0          # ... and ends the slice: the
    m[h.sym["TASK_SWITCH_PENDING"]] = 0                 # view follows at the next statement
    _f5(h)
    assert _gfx(h, "GFX_VIS") == 0


def test_f5_is_eaten_in_the_text_config(h):
    _f5(h)
    assert _gfx(h, "GFX_VIS") == 0 and h.mpu.memory[0xC6] == 0
    assert _gfx(h, "TASK_SWITCH_PENDING") == 0          # nothing to serve


def test_f5_leaves_what_was_typed_before_it(h):
    """SCNKEY appends one key per scan and the IRQ looks after every scan,
    so a new F5 is the buffer's last byte: it alone is taken out — the keys
    typed ahead of it stay for the program."""
    m = h.mpu.memory
    m[h.sym["GFX_CONFIG"]] = 1
    for i, k in enumerate((0x41, 0x42, 0x87)):
        m[0x0277 + i] = k
    m[0xC6] = 3
    irq(h)
    assert _gfx(h, "GFX_VIS") == 1
    assert m[0xC6] == 2 and (m[0x0277], m[0x0278]) == (0x41, 0x42)
    irq(h)                                                  # nothing new: no toggle
    assert _gfx(h, "GFX_VIS") == 1 and m[0xC6] == 2


@pytest.mark.parametrize("key", [0x41, 0x8C, 0x86, 0x8B])
def test_other_keys_stay_in_the_buffer(h, key):
    """F8 — the view's key before F5 — is an ordinary key again."""
    m = h.mpu.memory
    m[h.sym["GFX_CONFIG"]] = 1
    m[0x0277] = key
    m[0xC6] = 1
    irq(h)
    assert _gfx(h, "GFX_VIS") == 0 and m[0xC6] == 1 and m[0x0277] == key
    assert _gfx(h, "TASK_SWITCH_PENDING") == 0
