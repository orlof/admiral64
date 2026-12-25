"""The allocator / collector round (2026-12): what the review of alloc.asm and
gc.asm changed.

  - the periodic mark + sweep runs when it is due (256 allocations after the
    last) AND the free list is empty — not while handles are left to take;
  - RESERVED is linked through RES_ANCHOR: no empty-list case in the append,
    the relink or the sweep;
  - gc_sweep against a model (order, links, flags, the free list's order);
  - _relink_to_tail from every place in the list.

The cut of the topmost block (NEXT_DATA comes down) is in test_realloc.py,
the anchor as the empty list's tail in test_reserved_list.py.
"""

from __future__ import annotations

import random

import pytest

from conftest import (FREE_HEAD_ZP, NEXT_HANDLE_ZP, RESERVED_HEAD_ZP, RESERVED_TAIL_ZP, W0,
                      free_list)
from test_names import _count, _fresh

GC_COUNTER = 0x48
H_NEXT, H_FLAGS = 4, 7
FLAG_MARKED, FLAG_LAZY, FLAG_RENDERING = 0x80, 0x20, 0x10
RES_ANCHOR = RESERVED_HEAD_ZP - H_NEXT


def reserved(h) -> list[int]:
    out, node = [], h.read_word(RESERVED_HEAD_ZP)
    while node:
        out.append(node)
        node = h.read_word(node + H_NEXT)
    return out


def collect(h) -> None:
    h.call("gc_mark", max_steps=1_000_000)
    h.call("gc_sweep", max_steps=1_000_000)


def _int(h):
    return h.make_int(7)


def _str(h):
    return h.alloc_str(3)


# --- the periodic collection: due AND no free handle ---------------------------

@pytest.mark.parametrize("make", [_int, _str])
def test_a_due_collection_waits_until_the_free_list_is_empty(h, make):
    for i in range(6):
        h.make_int(i)                                     # garbage
    collect(h)
    late = make(h)                                        # garbage on RESERVED
    free = free_list(h)
    assert len(free) >= 5
    h.mpu.memory[GC_COUNTER] = 1                          # due at the next allocation
    for want in free:
        assert make(h) == want                            # taken from the list ...
        assert h.mpu.memory[GC_COUNTER] == 1              # ... still due ...
        assert late in reserved(h)                        # ... and nothing was swept
    assert free_list(h) == []
    table = h.read_word(NEXT_HANDLE_ZP)
    got = make(h)                                         # now it runs
    assert h.mpu.memory[GC_COUNTER] == 0
    assert h.read_word(NEXT_HANDLE_ZP) == table           # no handle carved
    assert set(reserved(h)) & (set(free) | {late}) == {got}


def test_before_it_is_due_an_empty_free_list_carves(h):
    while free_list(h):
        h.make_int(0)
    garbage = h.make_int(1)
    h.mpu.memory[GC_COUNTER] = 3
    table = h.read_word(NEXT_HANDLE_ZP)
    assert h.make_int(2) == table - 8
    assert h.mpu.memory[GC_COUNTER] == 2
    assert garbage in reserved(h)


def test_the_next_collection_is_due_256_allocations_later(h):
    while free_list(h):
        h.make_int(0)
    h.mpu.memory[GC_COUNTER] = 1
    h.make_int(0)                                         # collects
    assert h.mpu.memory[GC_COUNTER] == 0
    late = h.make_int(1)                                  # allocation 1 after it
    for _ in range(254):
        h.make_int(2)
    assert h.mpu.memory[GC_COUNTER] == 1                  # 255 done: not yet due
    assert late in reserved(h)
    while free_list(h):                                   # due from here on; the
        h.make_int(3)                                     # list is used up first
        assert late in reserved(h)
    h.make_int(4)
    assert h.mpu.memory[GC_COUNTER] == 0
    assert late not in reserved(h) or h.read_word(RESERVED_TAIL_ZP) == late


# (Integers past the small range: a small INT is no object and no garbage.)
_TEMPS = "S=100000\nFOR I=0 TO 399:\n    S=S+I*2-1\n"


def test_steady_garbage_collects_every_256_allocations(h, built):
    """A live set that does not shrink: the free list is empty whenever a
    collection is due, so the rule changes nothing."""
    n = _count(_fresh(built), _TEMPS, ["_alloc_tick", "gc_sweep"], max_steps=20_000_000)
    assert n["_alloc_tick"] // 256 - 1 <= n["gc_sweep"] <= n["_alloc_tick"] // 256


def test_a_table_bigger_than_the_live_set_spaces_the_collections_out(h, built):
    """700 integers die; their handles are the free list of every collection
    after that, so the next one is that many allocations away — and the table
    is no bigger for it."""
    src = "L=[]\nFOR I=0 TO 699: L.APPEND(I+100000)\nL=0\n" + _TEMPS.replace("399", "2099")
    hh = _fresh(built)
    table0 = hh.read_word(NEXT_HANDLE_ZP)
    n = _count(hh, src, ["_alloc_tick", "gc_sweep"], max_steps=120_000_000)
    every_256 = n["_alloc_tick"] // 256
    assert n["gc_sweep"] <= every_256 - 8
    carved = (table0 - hh.read_word(NEXT_HANDLE_ZP)) // 8
    assert carved <= 700 + 2 * 256                        # the peak + one period (+ boot)


# --- gc_sweep against a model ----------------------------------------------------

@pytest.mark.parametrize("pattern", ["random"] * 12 + ["all", "none", "first", "last",
                                                        "but first", "but last", "odd", "even"])
def test_sweep_matches_a_model(h, pattern, request):
    rnd = random.Random(request.node.name)
    for i in range(rnd.randrange(1, 40)):
        (h.make_int(i) if rnd.random() < 0.6 else h.alloc_str(rnd.randrange(5)))
    for i in range(3):
        h.make_int(i)
    h.call("gc_sweep")                                    # a free list to start with
    for i in range(rnd.randrange(2, 40)):
        (h.make_int(i) if rnd.random() < 0.6 else h.alloc_str(rnd.randrange(5)))
    before = reserved(h)
    free_before = free_list(h)
    n = len(before)
    keep = {"random": [rnd.random() < 0.5 for _ in before],
            "all": [True] * n, "none": [False] * n,
            "first": [i == 0 for i in range(n)], "last": [i == n - 1 for i in range(n)],
            "but first": [i != 0 for i in range(n)], "but last": [i != n - 1 for i in range(n)],
            "odd": [i % 2 == 1 for i in range(n)], "even": [i % 2 == 0 for i in range(n)]}[pattern]
    other = {}
    for hd, k in zip(before, keep):
        other[hd] = rnd.choice([0, FLAG_LAZY, FLAG_RENDERING, FLAG_LAZY | FLAG_RENDERING])
        h.mpu.memory[hd + H_FLAGS] = other[hd] | (FLAG_MARKED if k else 0)

    h.call("gc_sweep")

    live = [hd for hd, k in zip(before, keep) if k]
    dead = [hd for hd, k in zip(before, keep) if not k]
    assert reserved(h) == live                            # the order they had
    assert h.read_word(RESERVED_TAIL_ZP) == (live[-1] if live else RES_ANCHOR)
    assert h.read_word(RESERVED_HEAD_ZP) == (live[0] if live else 0)
    for hd in live:
        assert h.mpu.memory[hd + H_FLAGS] == other[hd]    # the mark alone is cleared
    assert free_list(h) == dead[::-1] + free_before       # prepended, one by one
    # ... and the list still takes a new handle at its end.
    new = h.make_int(1)
    assert reserved(h) == live + [new]


def test_sweep_does_not_rewrite_a_link_that_is_right(h):
    """Survivors in a row are linked already: only the handle before a run of
    garbage gets a new H_NEXT. (What is seen is an H_NEXT word that changes;
    the last survivor's is 0 before and after.)"""
    hs = [h.make_int(i) for i in range(8)]
    garbage = {hs[2], hs[5], hs[6]}
    for hd in hs:
        if hd not in garbage:
            h.mpu.memory[hd + H_FLAGS] |= FLAG_MARKED
    for hd in reserved(h):
        if hd not in hs:
            h.mpu.memory[hd + H_FLAGS] |= FLAG_MARKED     # what the boot left
    links = {hd + H_NEXT + i: hd for hd in hs if hd not in garbage for i in (0, 1)}
    written = set()
    m = h.mpu
    m.memory[0x100 + m.sp] = 0xFF; m.sp -= 1
    m.memory[0x100 + m.sp] = 0xFE; m.sp -= 1
    m.pc = h.sym["gc_sweep"]
    for _ in range(100_000):
        if m.pc == 0xFFFF:
            break
        snap = {a: m.memory[a] for a in links}
        m.step()
        written |= {links[a] for a in links if m.memory[a] != snap[a]}
    else:
        raise TimeoutError
    assert written == {hs[1], hs[4]}                      # the one before each gap
    assert reserved(h)[-5:] == [hs[0], hs[1], hs[3], hs[4], hs[7]]


# --- _relink_to_tail -------------------------------------------------------------

@pytest.mark.parametrize("n, at", [(1, 0), (2, 0), (2, 1), (5, 0), (5, 2), (5, 3), (5, 4)])
def test_relink_moves_a_handle_to_the_tail_from_anywhere(h, n, at):
    h.call("gc_sweep")                                    # an empty list: `at` 0 is the head
    hs = [h.alloc_str(2) for _ in range(n)]
    assert reserved(h) == hs
    x = hs[at]
    h.mpu.memory[x + H_FLAGS] = FLAG_LAZY                 # not the allocator's to clear
    h.write_word(W0, x)
    h.call("_relink_to_tail")
    assert h.read_word(W0) == x
    assert reserved(h) == hs[:at] + hs[at + 1:] + [x]
    assert h.read_word(RESERVED_TAIL_ZP) == x
    assert h.read_word(x + H_NEXT) == 0
    assert h.mpu.memory[x + H_FLAGS] == FLAG_LAZY
    assert h.read_word(FREE_HEAD_ZP) not in hs
