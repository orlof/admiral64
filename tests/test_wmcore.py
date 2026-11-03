"""src/wmcore.asm — the kernel-resident window-manager core: root slots,
their GC marking, payload re-deref after compaction, and the task-exit hook.
Tests drive the kernel routines directly; the desktop itself is exercised in
test_wm.py through the WM library."""
from __future__ import annotations

from conftest import RV, NEXT_HANDLE_ZP
from test_str import place_str
from test_wm import scr, run, LOADW

W0 = 0x10
H_FLAGS = 7
FLAG_MARKED = 0x80


def _slot(h, n):
    return h.sym["KROOTS_BASE"] + 2 * n


def test_root_slots_are_fixed_ram_and_zeroed_at_boot(h):
    assert h.sym["KROOTS_BASE"] == 0x02D0
    for n in range(8):
        h.write_word(_slot(h, n), 0xBEEF)
    h.call("task_init")
    assert all(h.read_word(_slot(h, n)) == 0 for n in range(8))


def _free_list(h) -> list[int]:
    from conftest import FREE_HEAD_ZP
    out, node = [], h.read_word(FREE_HEAD_ZP)
    while node:
        out.append(node)
        node = h.read_word(node + 4)                # H_NEXT
    return out


def test_root_slot_keeps_object_alive_and_clearing_frees_it(h):
    # An object reachable only from a root slot survives a collection; once
    # the slot is cleared the next collection reclaims it (free list).
    from conftest import NEXT_DATA_ZP
    hnd = h.alloc_str(16)
    h.write_word(_slot(h, 6), hnd)
    h.call("gc_collect")
    assert hnd not in _free_list(h)
    assert h.read_word(NEXT_DATA_ZP) > h.heap_base  # payload kept
    h.write_word(_slot(h, 6), 0)
    h.call("gc_collect")
    assert hnd in _free_list(h)
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base # payload reclaimed


def test_kroots_mark_grays_slots_and_current_window(h):
    a = h.alloc_str(4)
    b = h.alloc_str(4)
    h.write_word(_slot(h, 0), a)
    h.write_word(h.sym["wm_cur_h"], b)
    h.mpu.memory[a + H_FLAGS] = 0
    h.mpu.memory[b + H_FLAGS] = 0
    h.call("kroots_mark")
    assert h.mpu.memory[a + H_FLAGS] & FLAG_MARKED
    assert h.mpu.memory[b + H_FLAGS] & FLAG_MARKED


def test_reactivate_keeps_rv_and_w_file(hw):
    # The task switch calls wm_reactivate right after restoring the target's
    # ZP file: RV and W0-W3 must come out as they went in, although the
    # windowed path runs dict_get (which returns through RV).
    run(hw, 'P = WM.WINDOW(X=2, Y=2, W=10, H=5, T="A")')
    RV_ZP = 0x0E
    for i in range(10):
        hw.mpu.memory[RV_ZP + i] = 0xA0 + i            # RV, W0..W3
    hw.call("wm_reactivate")
    assert [hw.mpu.memory[RV_ZP + i] for i in range(10)] == [0xA0 + i for i in range(10)]
    assert hw.read_word(hw.sym["wm_buf"]) != 0x0400    # ...and it did reattach


def test_rederef_refreshes_raw_pointers_from_slots(h):
    m = h.alloc_str(40)
    buf = h.alloc_str(40)
    h.write_word(_slot(h, 0), m)                    # KROOT_MAP
    h.write_word(_slot(h, 1), buf)                  # KROOT_CURBUF
    h.write_word(h.sym["wm_map_base"], 0)
    h.write_word(h.sym["wm_buf"], 0)
    h.mpu.memory[0x50] = 0                          # WM_FLAGS off: no-op
    h.call("wm_gc_rederef")
    assert h.read_word(h.sym["wm_map_base"]) == 0
    h.mpu.memory[0x50] = 1
    h.call("wm_gc_rederef")
    assert h.read_word(h.sym["wm_map_base"]) == h.read_word(m) + 2
    assert h.read_word(h.sym["wm_buf"]) == h.read_word(buf) + 2
    # A null CURBUF slot leaves wm_buf alone.
    h.write_word(_slot(h, 1), 0)
    h.write_word(h.sym["wm_buf"], 0x1234)
    h.call("wm_gc_rederef")
    assert h.read_word(h.sym["wm_buf"]) == 0x1234


def test_compaction_keeps_window_output_live(hw):
    """Open a window, drop garbage below its buffer, force a full GC with
    compaction (MEM()), then print: the kernel re-derives MAP/BUF from the
    root slots, so the text still lands on screen."""
    src = ('J = "x" * 300\n'
           'P = WM.WINDOW(X=5, Y=3, W=12, H=5, T="T")\n'
           'J = 0\n'
           'MEM()\n'
           'PRINT "OK"')
    run(hw, src, max_steps=60_000_000)
    assert scr(hw, 6, 4) == 0x0F
    assert scr(hw, 7, 4) == 0x0B


def test_wm_on_requires_slots(h):
    # SYS_WM_ON with the slots empty is a type panic, not a crash.
    h.call("wm_on", expect_panic=True)
