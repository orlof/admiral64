"""Tests for gc_compact — sliding compaction of live heap data."""

from __future__ import annotations

import pytest

from conftest import (
    FREE_HEAD_ZP,
    NEXT_DATA_ZP,
    RESERVED_HEAD_ZP,
    RESERVED_TAIL_ZP,
    TYPE_INT,
)

FLAG_MARKED = 0x80
O_HEADER = 2

H_PTR = 0
H_SIZE = 2
H_NEXT = 4
H_FLAGS = 7


def _h_ptr(h, handle: int) -> int:
    return h.read_word(handle + H_PTR)


def _h_size(h, handle: int) -> int:
    return h.read_word(handle + H_SIZE)


def _h_next(h, handle: int) -> int:
    return h.read_word(handle + H_NEXT)


def _flags(h, handle: int) -> int:
    return h.mpu.memory[handle + H_FLAGS]


def _reserved_list(h) -> list[int]:
    out = []
    node = h.read_word(RESERVED_HEAD_ZP)
    while node != 0:
        out.append(node)
        node = _h_next(h, node)
    return out


def _mark(h, handle: int) -> None:
    """Set FLAG_MARKED on a handle (simulating post-gc_mark state)."""
    h.mpu.memory[handle + H_FLAGS] |= FLAG_MARKED


# --- trivial cases -----------------------------------------------------------

def test_compact_empty_heap_is_noop(h):
    h.call("gc_compact")
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base


def test_compact_single_live_handle_stays_in_place(h):
    handle = h.alloc_str(4)                 # payload at $8500, 4+2=6 bytes
    ptr_before = _h_ptr(h, handle)
    h.call("gc_compact")
    assert _h_ptr(h, handle) == ptr_before
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base + 6


# --- packed live data → no moves --------------------------------------------

def test_compact_contiguous_live_handles_stay_put(h):
    handles = [h.alloc_str(n) for n in (4, 6, 8)]
    ptrs_before = [_h_ptr(h, x) for x in handles]
    next_data_before = h.read_word(NEXT_DATA_ZP)
    h.call("gc_compact")
    for hdl, p in zip(handles, ptrs_before):
        assert _h_ptr(h, hdl) == p          # nothing moved
    assert h.read_word(NEXT_DATA_ZP) == next_data_before


# --- holes get closed (via sweep-then-compact) -----------------------------

def test_compact_slides_survivor_over_freed_block(h):
    h.alloc_str(10)                         # garbage
    live = h.alloc_str(4)
    _mark(h, live)                          # simulate post-mark state
    h.call("gc_sweep")                      # garbage → free; live stays live
    h.call("gc_compact")
    assert _h_ptr(h, live) == h.heap_base
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base + 6


def test_compact_preserves_payload_bytes(h):
    h.alloc_str(10)                         # garbage
    live = h.alloc_str(4)
    live_payload = _h_ptr(h, live) + O_HEADER
    h.write_bytes(live_payload, [0xAA, 0xBB, 0xCC, 0xDD])
    _mark(h, live)
    h.call("gc_sweep")
    h.call("gc_compact")
    new_payload = h.heap_base + O_HEADER
    assert h.read_bytes(new_payload, 4) == [0xAA, 0xBB, 0xCC, 0xDD]
    # Length header moved too.
    assert h.read_word(h.heap_base) == 4


def test_compact_closes_multiple_holes(h):
    a = h.alloc_str(4)                      # $8500, 6 bytes
    b = h.alloc_str(4)                      # $8506, 6 bytes
    c = h.alloc_str(4)                      # $850C, 6 bytes
    d = h.alloc_str(4)                      # $8512, 6 bytes
    # b and d survive; a and c are garbage.
    _mark(h, b)
    _mark(h, d)
    h.call("gc_sweep")
    h.call("gc_compact")
    assert _h_ptr(h, b) == h.heap_base           # b slides to $8500
    assert _h_ptr(h, d) == h.heap_base + 6       # d slides to $8506
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base + 12


# --- compact only walks the reserved list -----------------------------------

def test_compact_ignores_free_list_handles(h):
    """Sweep moves a handle to the free list; compact must not touch it,
    even though FREE_HEAD is a distinct pointer from RESERVED_HEAD."""
    garbage = h.alloc_str(10)
    live = h.alloc_str(4)
    _mark(h, live)
    h.call("gc_sweep")
    # After sweep: garbage on free list, live on reserved list.
    garbage_ptr_before = _h_ptr(h, garbage)
    h.call("gc_compact")
    # Compact didn't rewrite the garbage handle's H_PTR.
    assert _h_ptr(h, garbage) == garbage_ptr_before
    # live is at the start of the heap.
    assert _h_ptr(h, live) == h.heap_base


# --- out-of-order handle addresses still work -------------------------------

def test_compact_handles_addresses_distinct_from_h_ptr_order(h):
    """After free-list reuse, handle addresses and H_PTRs can diverge. As
    long as the reserved list is in H_PTR-ascending order (alloc's invariant),
    compact works correctly."""
    h1 = h.alloc_str(4)                     # handle $CFF8, data $8800
    h2 = h.alloc_str(4)                     # handle $CFF0, data $8806
    h.call("gc_sweep")                      # both freed (no marks)
    reused2 = h.alloc_str(4)                # reuses h2 (LIFO pop)
    reused1 = h.alloc_str(4)                # reuses h1
    # Reserved list order = alloc order = H_PTR order ($880C, $8812).
    assert _reserved_list(h) == [reused2, reused1]
    assert _h_ptr(h, reused2) == h.heap_base + 12
    assert _h_ptr(h, reused1) == h.heap_base + 18
    h.call("gc_compact")
    assert _h_ptr(h, reused2) == h.heap_base
    assert _h_ptr(h, reused1) == h.heap_base + 6
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base + 12


# --- idempotence ------------------------------------------------------------

def test_compact_is_idempotent(h):
    handles = [h.alloc_str(n) for n in (4, 6, 8)]
    _mark(h, handles[0])
    _mark(h, handles[2])
    h.call("gc_sweep")                      # handles[1] moves to free
    h.call("gc_compact")
    first_ptrs = [_h_ptr(h, x) for x in (handles[0], handles[2])]
    first_next = h.read_word(NEXT_DATA_ZP)
    h.call("gc_compact")                    # second pass — nothing to do
    second_ptrs = [_h_ptr(h, x) for x in (handles[0], handles[2])]
    second_next = h.read_word(NEXT_DATA_ZP)
    assert first_ptrs == second_ptrs
    assert first_next == second_next


# --- full gc_collect cycle --------------------------------------------------

def test_gc_collect_compacts_after_sweep(h):
    a = h.alloc_str(100)
    b = h.alloc_str(50)
    c = h.alloc_str(30)
    h.rs_push(b)                            # only b is rooted
    h.call("gc_collect")                    # mark + sweep + compact
    assert _h_ptr(h, b) == h.heap_base
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base + 52
    assert _reserved_list(h) == [b]
    # a and c are on the free list.
    free = set()
    node = h.read_word(FREE_HEAD_ZP)
    while node != 0:
        free.add(node)
        node = _h_next(h, node)
    assert free == {a, c}


def test_compact_enables_large_alloc_after_freeing_live_data(h):
    """Stage-4 payoff: compaction reclaims data bytes, letting a subsequent
    alloc exceed what was possible before GC."""
    h.alloc_str(12000)                      # unrooted
    result = h.alloc_str(10_000)
    assert result != 0
    assert h.read_word(FREE_HEAD_ZP) == 0


# --- the data floor is a plain address -------------------------------------------

@pytest.mark.parametrize("odd", [0x01, 0x37, 0xCB, 0xFF])
def test_heap_base_need_not_be_on_a_page_boundary(h, odd):
    """HEAP_BASE is the first byte above the kernel (admiral.asm), wherever
    that falls in its page: allocation, growth in place, the sweep and the
    compactor take it as a plain word. A program that fills and empties the
    heap gives the same result on every floor, and the heap ends up packed
    from exactly that address."""
    from conftest import _boot, run_src, TEST_SCRATCH_SIZE
    base = h.scratch + TEST_SCRATCH_SIZE + odd
    _boot(h, heap_base=base)
    assert h.heap_base == base and h.read_word(NEXT_DATA_ZP) == base
    src = ('L = []\n'
           'FOR I = 0 TO 199:\n'
           '  L.APPEND(STR(I) * 3)\n'
           '  IF I % 3 == 0:\n'
           '    DEL L[0]\n'
           'S = 0\n'
           'FOR X IN L:\n'
           '  S += LEN(X)\n'
           'D = [:]\n'
           'FOR I = 0 TO 40:\n'
           '  D[STR(I)] = [I, I * 2]\n'
           'M = MEM()\n'
           'S * 1000 + LEN(D) + D["40"][1]\n')
    rv = run_src(h, src, max_steps=60_000_000)
    want = sum(len(str(i) * 3) for i in range(200)[67:]) * 1000 + 41 + 80
    assert (h.read_word(rv) | (h.read_word(rv + 2) << 16)) == want
    h.call("gc_collect", max_steps=5_000_000)
    # Packed from the floor: whatever is still live starts at it, and with
    # nothing live the heap is empty down to it.
    node, lowest = h.read_word(RESERVED_HEAD_ZP), None
    while node:
        if h.mpu.memory[node + 6] != TYPE_INT:          # (an INT has no block: H_TYPE)
            lowest = min(lowest or 0xFFFF, h.read_word(node))
        node = h.read_word(node + 4)
    assert (lowest or h.read_word(NEXT_DATA_ZP)) == base
    s = h.alloc_str(5)
    assert h.read_word(s) == (base if lowest is None else h.read_word(NEXT_DATA_ZP) - 7)
