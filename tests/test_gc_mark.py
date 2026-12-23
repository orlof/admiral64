"""Tests for the GC mark phase: FLAG_MARKED on everything reachable from the
roots, by a pointer-reversal walk (gc.asm) that borrows a slot and O_LEN of
every container on the way down and must give them back."""

from __future__ import annotations

import random

import pytest

from conftest import (
    FSP_ZP,
    RSP_ZP,
    TYPE_DICT,
    TYPE_FLOAT,
    TYPE_INT,
    TYPE_LIST,
    TYPE_REF,
    TYPE_STR,
    TYPE_SUB,
    TYPE_TUPLE,
    run_src,
    screen_rows,
)

FLAG_MARKED = 0x80
FLAG_RENDERING = 0x10
H_FLAGS = 7


def _flags(h, handle: int) -> int:
    return h.mpu.memory[handle + H_FLAGS]


# --- trivial cases -----------------------------------------------------------

def test_empty_rs_is_noop(h):
    rsp_before = h.rsp
    fsp_before = h.read_word(FSP_ZP)
    h.call("gc_mark")
    assert h.rsp == rsp_before
    assert h.read_word(FSP_ZP) == fsp_before


# --- single root -------------------------------------------------------------

def test_single_rooted_handle_gets_marked(h):
    handle = h.alloc_int(4)
    assert _flags(h, handle) == 0           # fresh
    h.rs_push(handle)
    h.call("gc_mark")
    assert _flags(h, handle) == FLAG_MARKED


# --- many roots --------------------------------------------------------------

def test_multiple_roots_all_marked(h):
    handles = [h.alloc_int(n) for n in (2, 4, 6, 8)]
    for hdl in handles:
        h.rs_push(hdl)
    h.call("gc_mark")
    for hdl in handles:
        assert _flags(h, hdl) == FLAG_MARKED


# --- unrooted handles -------------------------------------------------------

def test_unrooted_handle_stays_unmarked(h):
    rooted = h.alloc_int(4)
    garbage = h.alloc_int(4)
    h.rs_push(rooted)                       # only root `rooted`
    h.call("gc_mark")
    assert _flags(h, rooted) == FLAG_MARKED
    assert _flags(h, garbage) == 0


# --- idempotence / flag preservation ----------------------------------------

def test_mark_is_idempotent(h):
    handle = h.alloc_int(4)
    h.rs_push(handle)
    h.call("gc_mark")
    h.call("gc_mark")
    assert _flags(h, handle) == FLAG_MARKED


def test_mark_preserves_other_flag_bits(h):
    """gc_mark must OR in FLAG_MARKED without clobbering unrelated flags
    (e.g. FLAG_RENDERING set by an in-progress print when an alloc inside
    array_merge triggers a collection)."""
    handle = h.alloc_int(4)
    h.mpu.memory[handle + H_FLAGS] = FLAG_RENDERING
    h.rs_push(handle)
    h.call("gc_mark")
    assert _flags(h, handle) == (FLAG_RENDERING | FLAG_MARKED)


# --- stack state -------------------------------------------------------------

def test_gc_mark_does_not_touch_rsp_fsp(h):
    handle = h.alloc_int(4)
    h.rs_push(handle)
    rsp_before = h.rsp
    fsp_before = h.read_word(FSP_ZP)
    h.call("gc_mark")
    assert h.rsp == rsp_before
    assert h.read_word(FSP_ZP) == fsp_before


def test_same_handle_rooted_twice_marked_once(h):
    # If a handle is on RS more than once (shared scope), mark still produces
    # the same end state — FLAG_MARKED set, nothing corrupted.
    handle = h.alloc_int(4)
    h.rs_push(handle)
    h.rs_push(handle)
    h.call("gc_mark")
    assert _flags(h, handle) == FLAG_MARKED


# --- the walk: hand-placed graphs --------------------------------------------
#
# Objects are placed in the scratch window (not on RESERVED: gc_mark follows
# any handle it is given). A container is (type, children, capacity); a child
# is an index into the graph, None (an empty slot) or a leaf.

H_PTR, H_SIZE, H_TYPE = 0, 2, 6
O_HEADER = 2
CONTAINERS = (TYPE_TUPLE, TYPE_LIST, TYPE_DICT, TYPE_REF, TYPE_SUB)


class Graph:
    """Handles from `h.scratch` up, blocks after them (`pad` bytes in front of
    the blocks moves them against the page boundaries)."""

    def __init__(self, h, pad=0):
        self.h, self.handles, self.spec = h, [], []
        self.next_handle = h.scratch
        self.next_block = h.scratch + 0x400 + pad

    def add(self, type_, children=(), cap=None, payload=None):
        """Reserve a node; children may be set later (`link`). Returns its index."""
        h = self.h
        n = len(children) if cap is None else cap
        size = O_HEADER + (2 * n if payload is None else len(payload))
        handle, block = self.next_handle, self.next_block
        self.next_handle += 8
        self.next_block += size
        assert self.next_handle <= h.scratch + 0x400 and self.next_block < h.scratch + 0xF00
        h.write_word(handle + H_PTR, block)
        h.write_word(handle + H_SIZE, size)
        h.write_word(handle + 4, 0)
        h.mpu.memory[handle + H_TYPE] = type_
        h.mpu.memory[handle + H_FLAGS] = 0
        for i in range(size):
            h.mpu.memory[block + i] = 0
        if payload is not None:
            h.write_word(block, len(payload))
            for i, b in enumerate(payload):
                h.mpu.memory[block + O_HEADER + i] = b
        self.handles.append(handle)
        self.spec.append([type_, list(children)])
        if payload is None:
            self.link(len(self.handles) - 1, children)
        return len(self.handles) - 1

    def link(self, node, children):
        h = self.h
        self.spec[node][1] = list(children)
        block = h.read_word(self.handles[node] + H_PTR)
        assert O_HEADER + 2 * len(children) <= h.read_word(self.handles[node] + H_SIZE)
        h.write_word(block, len(children))
        for i, c in enumerate(children):
            h.write_word(block + O_HEADER + 2 * i, 0 if c is None else self.handles[c])

    def used(self, node):
        """The bytes of the block that mean something: O_LEN and the slots in use."""
        h = self.h
        block = h.read_word(self.handles[node] + H_PTR)
        type_, children = self.spec[node]
        n = O_HEADER + 2 * len(children) if type_ in CONTAINERS else h.read_word(self.handles[node] + H_SIZE)
        return h.read_bytes(block, n)

    def reachable(self, roots):
        seen, todo = set(), list(roots)
        while todo:
            n = todo.pop()
            if n is None or n in seen:
                continue
            seen.add(n)
            if self.spec[n][0] in CONTAINERS:
                todo.extend(self.spec[n][1])
        return seen

    def check(self, roots, max_steps=3_000_000):
        """Root `roots`, run gc_mark: exactly the reachable nodes are marked
        and every block reads as before."""
        h = self.h
        before = [self.used(n) for n in range(len(self.handles))]
        heads = [h.read_bytes(x, 7) for x in self.handles]
        for r in roots:
            h.rs_push(self.handles[r])
        h.call("gc_mark", max_steps=max_steps)
        want = self.reachable(roots)
        got = {n for n, x in enumerate(self.handles) if _flags(h, x) & FLAG_MARKED}
        assert got == want
        assert [self.used(n) for n in range(len(self.handles))] == before
        assert [h.read_bytes(x, 7) for x in self.handles] == heads
        assert all(_flags(h, x) & 0x7F == 0 for x in self.handles)


def _leaf(g):
    return g.add(TYPE_STR, payload=[0x41])


@pytest.mark.parametrize("type_", CONTAINERS)
def test_every_container_type_is_followed(h, type_):
    g = Graph(h)
    a, b = _leaf(g), _leaf(g)
    inner = g.add(TYPE_TUPLE, [b])
    g.add(type_, [a, inner])
    _leaf(g)                                    # garbage
    g.check([3])


def test_a_leaf_payload_is_not_read_as_handles(h):
    """A string or float whose bytes look like a handle leads nowhere."""
    g = Graph(h)
    victim = _leaf(g)
    x = g.handles[victim]
    s = g.add(TYPE_STR, payload=[x & 0xFF, x >> 8])
    f = g.add(TYPE_FLOAT, payload=[x & 0xFF, x >> 8, 0, 0, 0])
    g.add(TYPE_LIST, [s, f])
    g.check([3])


@pytest.mark.parametrize("depth", [1, 2, 40])
@pytest.mark.parametrize("order", ["children first", "parents first"])
def test_a_chain_of_any_depth(h, depth, order):
    """The old marker needed one pass over the handle list per level when the
    children came before their parents; the walk has no depth to run out of."""
    g = Graph(h)
    if order == "children first":
        node = g.add(TYPE_TUPLE, [_leaf(g)])
        for _ in range(depth):
            node = g.add(TYPE_TUPLE, [_leaf(g), node])
        g.check([node])
    else:
        nodes = [g.add(TYPE_LIST, cap=2) for _ in range(depth + 1)]
        for a, b in zip(nodes, nodes[1:]):
            g.link(a, [_leaf(g), b])
        g.check([nodes[0]])


@pytest.mark.parametrize("slack", [0, 1, 5])
@pytest.mark.parametrize("n", [1, 2, 7])
def test_the_length_survives_with_and_without_slack(h, slack, n):
    """A full block's length is its capacity; with slack it waits in the last
    capacity slot. Either way O_LEN is back afterwards."""
    g = Graph(h)
    kids = [g.add(TYPE_LIST, [_leaf(g)], cap=1 + slack) for _ in range(n)]
    g.add(TYPE_LIST, kids, cap=n + slack)
    g.check([len(g.handles) - 1])


@pytest.mark.parametrize("pad", [0, 1, 0xF3, 0xFE, 0xFF])
def test_a_long_list_across_page_boundaries(h, pad):
    """Slot offsets past 255, containers at both ends and around the page
    steps, the block at five alignments."""
    g = Graph(h, pad=pad)
    n = 300
    at = {0, 1, 126, 127, 128, 129, 254, 255, 256, 299}
    kids = [g.add(TYPE_TUPLE, [_leaf(g)]) if i in at else None for i in range(n)]
    shared = _leaf(g)
    kids = [shared if k is None and i % 3 else k for i, k in enumerate(kids)]
    g.add(TYPE_LIST, kids, cap=n + (pad & 1))
    g.check([len(g.handles) - 1])


def test_cycles_and_shared_children(h):
    g = Graph(h)
    leaf = _leaf(g)
    a = g.add(TYPE_LIST, cap=4)
    b = g.add(TYPE_DICT, cap=3)
    c = g.add(TYPE_TUPLE, cap=2)
    g.link(a, [b, a, leaf, c])                  # a holds itself
    g.link(b, [c, a, b])                        # … b holds a and itself
    g.link(c, [leaf, a])                        # … and c closes the ring
    _leaf(g)
    g.check([a])


def test_empty_slots_and_empty_containers(h):
    g = Graph(h)
    e1 = g.add(TYPE_LIST, cap=4)
    e2 = g.add(TYPE_TUPLE)
    g.add(TYPE_LIST, [None, e1, None, e2, None], cap=6)
    g.check([2])
    g2 = Graph(h)
    g2.add(TYPE_DICT, cap=4)
    g2.check([0])


def test_several_roots_share_a_subgraph(h):
    g = Graph(h)
    shared = g.add(TYPE_TUPLE, [_leaf(g), _leaf(g)])
    r1 = g.add(TYPE_LIST, [shared], cap=3)
    r2 = g.add(TYPE_LIST, [_leaf(g), shared])
    _leaf(g)
    g.check([r1, r2, r1, shared])


def test_an_already_marked_container_is_not_entered(h):
    """FLAG_MARKED means "seen": the walk stops there (that is what ends a
    cycle), so a child of a pre-marked container stays as it is."""
    g = Graph(h)
    hidden = _leaf(g)
    inner = g.add(TYPE_LIST, [hidden])
    root = g.add(TYPE_LIST, [inner])
    h.mpu.memory[g.handles[inner] + H_FLAGS] = FLAG_MARKED
    h.rs_push(g.handles[root])
    h.call("gc_mark")
    assert _flags(h, g.handles[root]) == FLAG_MARKED
    assert _flags(h, g.handles[hidden]) == 0


@pytest.mark.parametrize("seed", range(25))
def test_random_graphs(h, seed):
    """Random containers (slack or none), random edges with cycles, shared
    children and empty slots: the marked set is the reachable set and no block
    changed."""
    rnd = random.Random(seed)
    g = Graph(h, pad=rnd.randrange(256))
    n = rnd.randrange(2, 45)
    nodes = []
    for _ in range(n):
        if rnd.random() < 0.3:
            nodes.append(_leaf(g))
        else:
            nodes.append(g.add(rnd.choice(CONTAINERS), cap=rnd.choice([0, 1, 2, 2, 3, 5, 9])))
    for node in nodes:
        type_, _ = g.spec[node]
        if type_ not in CONTAINERS:
            continue
        cap = (h.read_word(g.handles[node] + H_SIZE) - O_HEADER) // 2
        k = rnd.randrange(cap + 1) if rnd.random() < 0.5 else cap
        g.link(node, [None if rnd.random() < 0.15 else rnd.choice(nodes) for _ in range(k)])
    g.check(rnd.sample(nodes, rnd.randrange(1, 4)))


def test_marking_costs_the_live_graph_not_its_depth(h):
    """60 levels, children allocated before their parents — the shape that
    cost the old marker a pass over every handle per level. Linear now."""
    def cycles(depth):
        g = Graph(h)
        node = g.add(TYPE_TUPLE, [_leaf(g)])
        for _ in range(depth):
            node = g.add(TYPE_TUPLE, [_leaf(g), node])
        h.rs_push(g.handles[node])
        c0 = h.mpu.processorCycles
        h.call("gc_mark", max_steps=3_000_000)
        h.rs_pop()
        return h.mpu.processorCycles - c0
    c20, c60 = cycles(20), cycles(60)
    assert c60 < 3.3 * c20
    assert c60 < 60 * 1200


# --- the walk, through the language ------------------------------------------

@pytest.mark.parametrize("src, want", [
    # a chain built inside out, collected twice, then read back
    ("L=[]\nFOR I IN RANGE(120):\n L=[I,L]\nX=MEM()\nX=MEM()\nN=0\nWHILE LEN(L)>0:\n N+=L[0]\n L=L[1]\nPRINT N\n",
     "7140"),
    # dicts in a list, lists in the dicts
    ("L=[]\nFOR I IN RANGE(40):\n L.APPEND(<\"A\":I,\"B\":[I,I]>)\nX=MEM()\nN=0\nFOR E IN L:\n N+=E.A+E.B[1]\nPRINT N,LEN(L)\n",
     "1560 40"),
    # cycles through a list, a dict and an attribute
    ("A=[1,2]\nB=<\"A\":A,\"N\":3>\nA.APPEND(B)\nA.APPEND(A)\nB.S=B\nX=MEM()\nX=MEM()\nPRINT LEN(A),A[2].N,A[3][0],B.S.S.N,A[2].A[1]\n",
     "4 3 1 3 2"),
    # appending after a collection: the slack slot the length waited in is free again
    ("L=[[1]]\nL.APPEND([2])\nX=MEM()\nFOR I IN RANGE(6):\n L.APPEND([I])\n X=MEM()\nPRINT LEN(L),L[1][0],L[7][0],L\n",
     "8 2 5 [[1],[2],[0],[1],[2],[3],[4],[5]]"),
])
def test_structures_survive_collections(h, src, want):
    run_src(h, src, max_steps=60_000_000)
    row = "".join(chr(c + 0x40 if 0 < c < 0x20 else c or 0x20) for c in screen_rows(h)[0])
    assert row.rstrip() == want
