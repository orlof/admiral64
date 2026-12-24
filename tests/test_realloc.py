"""Tests for heap_realloc — resize a boxed object's payload: grown in place
when it is the topmost heap block, else by carve + copy (+ relink to the
RESERVED tail); cut where it is.

Contract (src/alloc.asm): RS top = handle (consumed), ALLOC_SIZE = new
payload byte count. Returns A = 1 on success, A = 0 when the heap cannot
supply the bytes — no panic, nothing changed. O_LEN and the payload bytes
that still fit are preserved; a smaller size only lowers H_SIZE (the tail
is free at the next compaction) and cannot fail.
"""
from __future__ import annotations

from conftest import (
    ALLOC_SIZE_ZP,
    ERROR_CODE_ZP,
    NEXT_DATA_ZP,
    NEXT_HANDLE_ZP,
    RESERVED_TAIL_ZP,
)

H_PTR = 0
H_SIZE = 2
H_NEXT = 4
O_LEN = 0
O_HEADER = 2


def _realloc(h, handle: int, size: int) -> int:
    """rs_push(handle); ALLOC_SIZE = size; heap_realloc. Returns A, asserts
    the RS is balanced (the arg was consumed) and nothing panicked."""
    rsp = h.rsp
    h.rs_push(handle)
    h.write_word(ALLOC_SIZE_ZP, size)
    h.call("heap_realloc", max_steps=5_000_000)
    assert h.rsp == rsp
    assert h.mpu.memory[ERROR_CODE_ZP] == 0
    return h.mpu.a


def _payload(h, handle: int) -> int:
    return h.read_word(handle + H_PTR) + O_HEADER


def _fill(h, handle: int, n: int) -> list[int]:
    data = [(i * 7 + 3) & 0xFF for i in range(n)]
    h.write_bytes(_payload(h, handle), data)
    return data


# --- fast path: topmost block grows in place --------------------------------

def test_topmost_grows_in_place(h):
    s = h.alloc_str(10)
    data = _fill(h, s, 10)
    h.write_word(h.read_word(s + H_PTR) + O_LEN, 7)      # logical length 7
    ptr = h.read_word(s + H_PTR)
    nd = h.read_word(NEXT_DATA_ZP)

    assert _realloc(h, s, 50) == 1
    assert h.read_word(s + H_PTR) == ptr                  # did not move
    assert h.read_word(s + H_SIZE) == 50 + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == nd + 40           # only the delta
    assert h.read_bytes(_payload(h, s), 10) == data
    assert h.read_word(ptr + O_LEN) == 7                  # O_LEN untouched
    assert h.read_word(RESERVED_TAIL_ZP) == s


def test_in_place_growth_can_repeat(h):
    s = h.alloc_str(4)
    data = _fill(h, s, 4)
    ptr = h.read_word(s + H_PTR)
    for size in (8, 16, 1000, 2000):
        assert _realloc(h, s, size) == 1
        assert h.read_word(s + H_PTR) == ptr
        assert h.read_word(s + H_SIZE) == size + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == ptr + 2000 + O_HEADER
    assert h.read_bytes(_payload(h, s), 4) == data


# --- slow path: something above the block → carve + copy + relink -----------

def test_buried_block_is_copied_above_and_relinked(h):
    s = h.alloc_str(10)
    data = _fill(h, s, 10)
    h.write_word(h.read_word(s + H_PTR) + O_LEN, 9)
    blocker = h.alloc_str(5)
    bdata = _fill(h, blocker, 5)
    bptr = h.read_word(blocker + H_PTR)
    old_ptr = h.read_word(s + H_PTR)
    nd = h.read_word(NEXT_DATA_ZP)

    assert _realloc(h, s, 50) == 1
    new_ptr = h.read_word(s + H_PTR)
    assert new_ptr == nd                                  # carved at NEXT_DATA
    assert new_ptr > bptr
    assert h.read_word(s + H_SIZE) == 50 + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == nd + 50 + O_HEADER
    assert h.read_bytes(_payload(h, s), 10) == data       # bytes copied
    assert h.read_word(new_ptr + O_LEN) == 9              # header copied
    # blocker untouched, old area orphaned (still holds the bytes).
    assert h.read_word(blocker + H_PTR) == bptr
    assert h.read_bytes(bptr + O_HEADER, 5) == bdata
    assert h.read_bytes(old_ptr + O_HEADER, 10) == data
    # Ascending-H_PTR invariant: s is now the RESERVED tail, after blocker.
    assert h.read_word(RESERVED_TAIL_ZP) == s
    assert h.read_word(blocker + H_NEXT) == s
    assert h.read_word(s + H_NEXT) == 0


def test_copy_then_compact_squeezes_out_the_orphan(h):
    """After a copying realloc, a gc_collect must close the hole left behind
    and keep the regrown block last (list order == address order)."""
    s = h.alloc_str(10)
    data = _fill(h, s, 10)
    blocker = h.alloc_str(5)
    h.rs_push(s)
    h.rs_push(blocker)
    assert _realloc(h, s, 50) == 1
    h.call("gc_collect", max_steps=2_000_000)
    assert h.read_word(blocker + H_PTR) == h.heap_base
    assert h.read_word(s + H_PTR) == h.heap_base + 5 + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base + 5 + O_HEADER + 50 + O_HEADER
    assert h.read_bytes(_payload(h, s), 10) == data


# --- no-ops -------------------------------------------------------------------

def test_same_size_is_a_successful_noop(h):
    s = h.alloc_str(10)
    data = _fill(h, s, 10)
    blocker = h.alloc_str(5)
    ptr = h.read_word(s + H_PTR)
    nd = h.read_word(NEXT_DATA_ZP)
    assert _realloc(h, s, 10) == 1
    assert h.read_word(s + H_PTR) == ptr
    assert h.read_word(s + H_SIZE) == 10 + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == nd
    assert h.read_bytes(_payload(h, s), 10) == data
    assert h.read_word(RESERVED_TAIL_ZP) == blocker


def test_smaller_size_cuts_the_block_where_it_is(h):
    """Nothing moves and nothing is allocated: H_SIZE alone says the block
    is shorter. O_LEN is the caller's business."""
    s = h.alloc_str(10)
    data = _fill(h, s, 10)
    blocker = h.alloc_str(5)
    ptr = h.read_word(s + H_PTR)
    nd = h.read_word(NEXT_DATA_ZP)
    for size in (7, 3, 0):
        assert _realloc(h, s, size) == 1
        assert h.read_word(s + H_PTR) == ptr
        assert h.read_word(s + H_SIZE) == size + O_HEADER
        assert h.read_word(ptr + O_LEN) == 10
        assert h.read_word(NEXT_DATA_ZP) == nd
    assert h.read_bytes(_payload(h, s), 10) == data      # the bytes are still there
    assert h.read_word(RESERVED_TAIL_ZP) == blocker       # list order untouched


def test_cut_tail_is_free_after_the_next_collection(h):
    """What EDIT relies on when it returns its buffer as the text: the cut
    tail costs nothing once the heap is compacted."""
    s = h.alloc_str(1000)
    data = _fill(h, s, 10)
    blocker = h.alloc_str(5)
    h.write_bytes(_payload(h, blocker), [1, 2, 3, 4, 5])
    h.rs_push(s)
    h.rs_push(blocker)
    h.write_word(h.read_word(s + H_PTR) + O_LEN, 10)
    assert _realloc(h, s, 10) == 1
    h.call("gc_collect", max_steps=2_000_000)
    assert h.read_word(s + H_PTR) == h.heap_base
    assert h.read_word(blocker + H_PTR) == h.heap_base + 10 + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base + 10 + O_HEADER + 5 + O_HEADER
    assert h.read_bytes(_payload(h, s), 10) == data
    assert h.read_bytes(_payload(h, blocker), 5) == [1, 2, 3, 4, 5]


def test_cut_topmost_block_gives_its_tail_back_at_once(h):
    """The topmost block's tail is free memory the moment it is cut:
    NEXT_DATA comes down with H_SIZE, no collection needed."""
    s = h.alloc_str(100)
    ptr = h.read_word(s + H_PTR)
    data = _fill(h, s, 10)
    for size in (60, 10, 0):
        assert _realloc(h, s, size) == 1
        assert h.read_word(s + H_PTR) == ptr
        assert h.read_word(s + H_SIZE) == size + O_HEADER
        assert h.read_word(NEXT_DATA_ZP) == ptr + size + O_HEADER
    assert h.read_bytes(_payload(h, s), 10) == data      # the bytes are still there
    # The next object lands right behind the cut block.
    assert h.read_word(h.alloc_str(4) + H_PTR) == ptr + O_HEADER


def test_cut_topmost_block_can_grow_again(h):
    """A cut topmost block is still the topmost one (H_PTR + H_SIZE ==
    NEXT_DATA), so it grows again in place: nothing is copied."""
    s = h.alloc_str(100)
    ptr = h.read_word(s + H_PTR)
    data = _fill(h, s, 10)
    assert _realloc(h, s, 10) == 1
    assert _realloc(h, s, 60) == 1
    assert h.read_word(s + H_PTR) == ptr
    assert h.read_word(s + H_SIZE) == 60 + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == ptr + 60 + O_HEADER
    assert h.read_bytes(_payload(h, s), 10) == data


# --- GC retry -------------------------------------------------------------------

def test_gc_retry_makes_block_topmost_then_grows_in_place(h):
    """Dead data above the block: the first attempt finds no room, gc_collect
    frees and compacts it away, and the retry succeeds on the fast path with
    only the delta's worth of headroom."""
    s = h.alloc_str(10)
    data = _fill(h, s, 10)
    h.alloc_str(2000)                                     # unrooted → dead
    h.write_word(NEXT_DATA_ZP, h.read_word(NEXT_HANDLE_ZP) - 10)   # gap = 10

    assert _realloc(h, s, 100) == 1
    assert h.read_word(s + H_PTR) == h.heap_base      # never moved
    assert h.read_word(s + H_SIZE) == 100 + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == h.heap_base + 100 + O_HEADER
    assert h.read_bytes(_payload(h, s), 10) == data


def test_gc_retry_then_copy_when_still_buried(h):
    """Dead data between the block and a live one: after the GC the block is
    still not topmost, so the retry carves above the survivor and copies."""
    s = h.alloc_str(10)
    data = _fill(h, s, 10)
    h.alloc_str(2000)                                     # dead
    keep = h.alloc_str(5)
    h.rs_push(keep)
    h.write_word(NEXT_DATA_ZP, h.read_word(NEXT_HANDLE_ZP) - 10)

    assert _realloc(h, s, 100) == 1
    keep_ptr = h.read_word(keep + H_PTR)
    assert keep_ptr == h.heap_base + 10 + O_HEADER    # compacted down
    assert h.read_word(s + H_PTR) == keep_ptr + 5 + O_HEADER
    assert h.read_word(s + H_SIZE) == 100 + O_HEADER
    assert h.read_bytes(_payload(h, s), 10) == data
    assert h.read_word(RESERVED_TAIL_ZP) == s


def test_no_room_returns_zero_without_panic_or_change(h):
    """Heap filled by rooted data: neither path fits, the GC frees nothing,
    and realloc reports failure leaving the object exactly as it was."""
    s = h.alloc_str(10)
    data = _fill(h, s, 10)
    h.rs_push(s)                                          # keep s alive
    h.force_gap(10)                                       # rooted filler on top
    assert h.read_word(NEXT_HANDLE_ZP) - h.read_word(NEXT_DATA_ZP) == 10
    ptr = h.read_word(s + H_PTR)
    nd = h.read_word(NEXT_DATA_ZP)
    nh = h.read_word(NEXT_HANDLE_ZP)
    tail = h.read_word(RESERVED_TAIL_ZP)

    assert _realloc(h, s, 100) == 0
    assert h.read_word(s + H_PTR) == ptr
    assert h.read_word(s + H_SIZE) == 10 + O_HEADER
    assert h.read_word(NEXT_DATA_ZP) == nd
    assert h.read_word(NEXT_HANDLE_ZP) == nh
    assert h.read_word(RESERVED_TAIL_ZP) == tail
    assert h.read_bytes(_payload(h, s), 10) == data


def test_topmost_without_headroom_fails_cleanly(h):
    """Topmost block, but the gap is smaller than the delta and nothing is
    dead: fast path can't, carve can't, GC can't help → A = 0."""
    s = h.alloc_str(10)
    h.write_word(NEXT_HANDLE_ZP, h.read_word(NEXT_DATA_ZP) + 6)   # gap = 6
    nd = h.read_word(NEXT_DATA_ZP)
    assert _realloc(h, s, 100) == 0
    assert h.read_word(NEXT_DATA_ZP) == nd
    assert h.read_word(s + H_SIZE) == 10 + O_HEADER


def test_oversized_request_fails_cleanly(h):
    s = h.alloc_str(10)
    assert _realloc(h, s, 0xFFFF) == 0
    assert h.read_word(s + H_SIZE) == 10 + O_HEADER
