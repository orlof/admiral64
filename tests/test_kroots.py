"""Kernel root slots (KROOTS, sys.inc): 4 handle words in fixed RAM that the
GC marks on behalf of the kernel (SYS) and plugins (task_gc_mark_all)."""
from __future__ import annotations

from conftest import free_list

KROOTS = 0x02D0                  # sys.inc (a .const: not in the symbol file)


def _slot(h, n):
    return KROOTS + 2 * n


def test_root_slots_are_fixed_ram_and_zeroed_at_boot(h):
    for n in range(4):
        h.write_word(_slot(h, n), 0xBEEF)
    h.call("task_init")
    assert all(h.read_word(_slot(h, n)) == 0 for n in range(4))


def test_root_slot_keeps_object_alive_and_clearing_frees_it(h):
    # An object reachable only from a root slot survives a collection; once
    # the slot is cleared the next collection reclaims it (free list).
    from conftest import NEXT_DATA_ZP
    hnd = h.alloc_str(16)
    h.write_word(_slot(h, 3), hnd)
    h.call("gc_collect")
    assert hnd not in free_list(h)
    assert h.read_word(NEXT_DATA_ZP) > h.heap_base  # payload kept
    h.write_word(_slot(h, 3), 0)
    h.call("gc_collect")
    assert hnd in free_list(h)
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base # payload reclaimed
