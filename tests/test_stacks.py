"""Tests for the root stack and frame stack infrastructure."""

from __future__ import annotations

import pytest

from conftest import ERROR_CODE_ZP, FP_ZP, FSP_ZP, NEXT_HANDLE_ZP, RSP_ZP, RV, W0, W1
from test_names import _fresh
from test_str import place_str

# Task 0's stacks are its block in the task area, carved from the handle end
# at boot (task_boot0): FS first, RS on top of it, RS end = block end = the
# handle ceiling before the carve. (The rest of the area: test_task.py.)
TASK_BLOCK_SIZE = 0xA00
TB_FS_SIZE = 0x800
FS_MARGIN = 0x40
FRAME_SIZE = 20
ERR_STACK = 0x0A


# --- Init --------------------------------------------------------------------

def test_boot_puts_task0s_stacks_at_the_top_of_the_task_area(h):
    blk = h.mpu.memory[h.sym["t_blk_lo"]] | (h.mpu.memory[h.sym["t_blk_hi"]] << 8)
    assert blk == 0xFFF8 - TASK_BLOCK_SIZE
    assert h.read_word(NEXT_HANDLE_ZP) < blk           # the other parts sit below it
    assert h.rs_end == blk + TASK_BLOCK_SIZE
    assert h.fs_end == blk + TB_FS_SIZE


def test_boot_sets_rsp_to_rs_end(h):
    assert h.read_word(RSP_ZP) == h.rs_end


def test_boot_sets_fsp_to_fs_end(h):
    assert h.read_word(FSP_ZP) == h.fs_end


# --- rs_push_w0 / rs_pop_w0 via asm wrappers --------------------------------

def test_rs_push_w0_decrements_rsp_and_writes(h):
    h.write_word(W0, 0xCAFE)
    h.call("rs_push_w0")
    assert h.read_word(RSP_ZP) == h.rs_end - 2
    assert h.read_word(h.rs_end - 2) == 0xCAFE


def test_rs_pop_w0_restores_pointer_and_reads(h):
    h.write_word(W0, 0xBABE)
    h.call("rs_push_w0")
    h.write_word(W0, 0x0000)
    h.call("rs_pop_w0")
    assert h.read_word(W0) == 0xBABE
    assert h.read_word(RSP_ZP) == h.rs_end


def test_rs_push_pop_roundtrip_multiple(h):
    h.write_word(W0, 0x1111)
    h.call("rs_push_w0")
    h.write_word(W0, 0x2222)
    h.call("rs_push_w0")
    h.write_word(W0, 0x3333)
    h.call("rs_push_w0")

    assert h.read_word(RSP_ZP) == h.rs_end - 6

    h.call("rs_pop_w0")
    assert h.read_word(W0) == 0x3333
    h.call("rs_pop_w0")
    assert h.read_word(W0) == 0x2222
    h.call("rs_pop_w0")
    assert h.read_word(W0) == 0x1111
    assert h.read_word(RSP_ZP) == h.rs_end


def test_rs_push_w0_w1_interleaved(h):
    h.write_word(W0, 0xAAAA)
    h.write_word(W1, 0xBBBB)
    h.call("rs_push_w0")
    h.call("rs_push_w1")

    h.write_word(W0, 0)
    h.write_word(W1, 0)

    h.call("rs_pop_w0")
    assert h.read_word(W0) == 0xBBBB
    h.call("rs_pop_w1")
    assert h.read_word(W1) == 0xAAAA


# --- Python-side helpers ----------------------------------------------------

def test_python_rs_push_pop_matches_asm(h):
    h.rs_push(0xDEAD)
    h.rs_push(0xBEEF)
    assert h.rsp == h.rs_end - 4
    assert h.rs_peek(0) == 0xBEEF
    assert h.rs_peek(1) == 0xDEAD
    assert h.rs_pop() == 0xBEEF
    assert h.rs_pop() == 0xDEAD
    assert h.rsp == h.rs_end


def test_python_rs_push_is_visible_to_asm_pop(h):
    h.rs_push(0x4242)
    h.write_word(W0, 0)
    h.call("rs_pop_w0")
    assert h.read_word(W0) == 0x4242
    assert h.rsp == h.rs_end


# --- the V4' frame ---------------------------------------------------------------
#
# 20 bytes: the caller's W0..W3 / B0..B7, the RSP to return with, the caller's
# FP. FSP at entry is FP + 20 and is not stored; there are no FS arguments.

def _step_call(h, label, *, a=0, x=0, y=0, max_steps=20_000):
    """h.call, but returns the lowest S seen (the sentinel's two bytes count)."""
    m = h.mpu
    sentinel = 0xFFFE
    for byte in (sentinel >> 8, sentinel & 0xFF):
        m.memory[0x0100 + m.sp] = byte
        m.sp = (m.sp - 1) & 0xFF
    m.a, m.x, m.y, m.pc = a, x, y, h.sym[label]
    low = m.sp
    for _ in range(max_steps):
        if m.pc == sentinel + 1:
            return low
        assert m.pc != h.sym["error_handler"], "panic %02X" % m.memory[ERROR_CODE_ZP]
        m.step()
        low = min(low, m.sp)
    raise TimeoutError(label)


def _regs(h, seed):
    for i in range(16):
        h.mpu.memory[0x10 + i] = (seed + 7 * i) & 0xFF
    return bytes(h.mpu.memory[0x10:0x20])


@pytest.mark.parametrize("nargs", [0, 1, 2, 3, 7])
def test_preamble_builds_the_frame_and_postamble_undoes_it(h, nargs):
    for i in range(nargs):
        h.rs_push(0x4000 + i)
    fsp, rsp, fp = h.read_word(FSP_ZP), h.read_word(RSP_ZP), 0xBEEF
    h.write_word(FP_ZP, fp)
    h.write_word(RV, 0x1234)
    saved = _regs(h, 0x31)
    s0 = h.mpu.sp
    low = _step_call(h, "preamble", a=0x5A, x=nargs, y=0xEE)      # Y means nothing
    frame = fsp - FRAME_SIZE
    assert h.read_word(FSP_ZP) == frame and h.read_word(FP_ZP) == frame
    assert bytes(h.mpu.memory[frame:frame + 16]) == saved
    assert h.read_word(frame + 16) == rsp + 2 * nargs             # the RSP to return with
    assert h.read_word(frame + 18) == fp                          # the caller's FP
    assert h.mpu.a == 0x5A and h.read_word(RV) == 0x1234          # a byte / a word argument
    assert h.read_word(RSP_ZP) == rsp                             # the args stay for the body
    assert s0 - low == 2 + 1 + 2                                  # sentinel, A, one jsr deep

    # A body: scrambles the registers, leaves words on both stacks.
    _regs(h, 0x99)
    h.rs_push(0x7777)
    h.write_word(FSP_ZP, frame - 9)
    h.mpu.memory[frame - 9:frame] = [0xEE] * 9
    h.write_word(RV, 0x4321)
    low = _step_call(h, "postamble", a=0xC3, x=0x3C)
    assert bytes(h.mpu.memory[0x10:0x20]) == saved
    assert h.read_word(RSP_ZP) == rsp + 2 * nargs                 # callee pops
    assert h.read_word(FSP_ZP) == fsp                             # whatever the body left is swept
    assert h.read_word(FP_ZP) == fp
    assert (h.mpu.a, h.mpu.x) == (0xC3, 0x3C)                     # results pass through
    assert h.read_word(RV) == 0x4321
    assert h.mpu.sp == s0


def test_frames_nest(h):
    """Two frames: the inner postamble returns to the outer frame, the outer
    one to the caller's — each restores the register file it saved."""
    fsp, fp = h.read_word(FSP_ZP), h.read_word(FP_ZP)
    outer = _regs(h, 1)
    h.call("preamble", x=0)
    f1 = h.read_word(FP_ZP)
    inner = _regs(h, 2)
    h.call("preamble", x=0)
    assert h.read_word(FP_ZP) == f1 - FRAME_SIZE
    _regs(h, 3)
    h.call("postamble")
    assert h.read_word(FP_ZP) == f1 and h.read_word(FSP_ZP) == f1
    assert bytes(h.mpu.memory[0x10:0x20]) == inner
    h.call("postamble")
    assert (h.read_word(FP_ZP), h.read_word(FSP_ZP)) == (fp, fsp)
    assert bytes(h.mpu.memory[0x10:0x20]) == outer


# --- fs_push / fs_pop ---------------------------------------------------------------

@pytest.mark.parametrize("zp", [W0, W1, 0x16, RV, 0x08])
def test_fs_push_zy_and_fs_pop_zy(h, zp):
    fsp = h.read_word(FSP_ZP)
    for lo in (0x00, 0x01, 0x02):                                 # across a page of FSP
        h.write_word(FSP_ZP, (fsp & 0xFF00) + lo)
        top = h.read_word(FSP_ZP)
        h.write_word(zp, 0xA1B2)
        h.call("fs_push_zy", y=zp, x=0x44)
        assert h.read_word(FSP_ZP) == top - 2 and h.read_word(top - 2) == 0xA1B2
        assert h.mpu.x == 0x44
        h.write_word(zp, 0)
        h.call("fs_pop_zy", y=zp, x=0x44)
        assert h.read_word(zp) == 0xA1B2 and h.read_word(FSP_ZP) == top
        assert h.mpu.x == 0x44


# --- the FS guard -------------------------------------------------------------------
#
# fs_floor is FS_MARGIN above the base of the task's block. Whatever takes FS
# in bulk — a frame, a lexer snapshot (one per loop and per call), the HW-stack
# spill of a call — takes it through fs_carve, which panics below the floor
# before a byte is written; the margin is for the unchecked fs_push words.
# What lies under the block is the OTHER task's RS (task 0) or the hidden
# console (task 1): nothing may ever be written there.

def _blk(h):
    return h.mpu.memory[h.sym["t_blk_lo"]] | (h.mpu.memory[h.sym["t_blk_hi"]] << 8)


def test_fs_floor_is_a_margin_above_the_block(h):
    assert h.read_word(h.sym["fs_floor"]) == _blk(h) + FS_MARGIN
    assert h.fs_end == _blk(h) + TB_FS_SIZE


@pytest.mark.parametrize("n", [0, 1, 2, 31, 200, 255])
def test_fs_carve_takes_n_bytes_and_writes_nothing(h, n):
    floor = h.read_word(h.sym["fs_floor"])
    for start in (floor + n, floor + n + 1, floor + 0x100, floor + 0x1FF, floor + 0x200):
        h.write_word(FSP_ZP, start)
        before = bytes(h.mpu.memory[floor - 16:start + 16])
        h.call("fs_carve", a=n, x=0x77)
        assert h.read_word(FSP_ZP) == start - n
        assert h.mpu.x == 0x77
        assert bytes(h.mpu.memory[floor - 16:start + 16]) == before


@pytest.mark.parametrize("n", [1, 2, 31, 200, 255])
def test_fs_carve_panics_below_the_floor(h, n):
    floor = h.read_word(h.sym["fs_floor"])
    for short in (1, 2, n):
        h.write_word(FSP_ZP, floor + n - short)
        h.call("fs_carve", a=n, expect_panic=True)
        assert h.mpu.memory[ERROR_CODE_ZP] == ERR_STACK


def test_preamble_panics_when_the_frame_does_not_fit(h):
    floor = h.read_word(h.sym["fs_floor"])
    h.write_word(FSP_ZP, floor + 200)                            # room for a few frames
    h.call("list_alloc")                                         # fits
    h.write_word(FSP_ZP, floor + FRAME_SIZE)                     # exactly one frame
    h.call("preamble", x=0)
    assert h.read_word(FSP_ZP) == floor
    h.write_word(FSP_ZP, floor + FRAME_SIZE - 1)
    h.call("preamble", x=0, expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == ERR_STACK


def _run_low(h, src, room, max_steps=3_000_000):
    """Run `src` with only `room` bytes of FS above the floor. Returns the
    error code (0 = none) and the lowest address written below the block."""
    blk = _blk(h)
    floor = h.read_word(h.sym["fs_floor"])
    guard = range(blk - 0x200, blk)
    for a in guard:
        h.mpu.memory[a] = 0xA5
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.mpu.memory[ERROR_CODE_ZP] = 0
    h.write_word(FSP_ZP, floor + room)
    h.write_word(FP_ZP, floor + room)
    h.rs_push(handle)
    try:
        h.call("parser_eval", max_steps=max_steps)
        code = 0
    except AssertionError:
        code = h.mpu.memory[ERROR_CODE_ZP]
    dirty = [a for a in guard if h.mpu.memory[a] != 0xA5]
    return code, (min(dirty) if dirty else None)


def _loops(n):
    """n nested loops, no frame among them: 31 bytes of FS each."""
    return ("".join(" " * i + "WHILE 1:\n" for i in range(n))
            + "".join(" " * (i + 1) + "BREAK\n" for i in reversed(range(n))))


@pytest.mark.parametrize("n", [1, 4, 8, 12])
def test_nested_loops_never_run_fs_under_its_block(built, n):
    """The snapshots of nested loops used to be carved with no check: twelve
    of them at the bottom of a recursion ran 179 bytes into the other task's
    RS and the program went on. Now every room either holds them or ends in
    ERR_STACK."""
    seen = set()
    for room in range(0, 31 * n + 160, 5):
        code, low = _run_low(_fresh(built), _loops(n), room)
        assert low is None, (room, hex(low))
        assert code in (0, ERR_STACK), (room, code)
        seen.add(code)
    assert seen == {0, ERR_STACK}                                # both sides of the edge


CALLS = [
    'F="RETURN 1"\nX=F()\n',
    'F="RETURN N"\nX=F(N=1)+F(N=2)\n',
    'F="IF N>0:\\n RETURN F(N=N-1)\\nRETURN 0"\nX=F(N=3)\n',
    # a call below a deep expression: the HW stack is spilled to FS
    'F="RETURN 1"\nX=' + "(" * 10 + "1+F()" + ")" * 10 + "\n",
    'X=[1,2,3]\nX.INSERT(1,9)\nDEL X[0]\nD=["A":1]\nDEL D["A"]\n',
    'X=STR([1,[2,(3,4)],"A"])\nFOR I=0 TO 3: X=X+STR(I)\n',
]


@pytest.mark.parametrize("src", CALLS)
def test_calls_never_run_fs_under_its_block(built, src):
    seen = set()
    for room in range(0, 420, 3):
        code, low = _run_low(_fresh(built), src, room)
        assert low is None, (room, hex(low))
        assert code in (0, ERR_STACK), (room, code)
        seen.add(code)
    assert seen == {0, ERR_STACK}


@pytest.mark.parametrize("depth", [4, 10, 16, 20, 24])
def test_unchecked_pushes_stay_inside_the_margin(built, depth):
    """A builtin call parks a word on FS while its arguments are parsed, with
    no check; the nesting is bounded by the HW stack (ERR_STACK from expr_a).
    However deep, with however little room: the margin holds it."""
    src = "X=" + "ABS(" * depth + "1" + ")" * depth + "\n"
    for room in range(0, 120, 4):
        code, low = _run_low(_fresh(built), src, room)
        assert low is None, (room, hex(low))
        assert code in (0, ERR_STACK), (room, code)


def test_a_code_payload_is_called_with_room_for_its_locals(built):
    """A TYPE_CODE payload carves its locals itself (locals_alloc, up to 255
    bytes, no check): the dispatcher refuses the call unless FSP is two pages
    above the floor's — 257 bytes or more."""
    # LDA #42 ; STA W0 ; LDA #0 ; STA W0+1 ; RTS
    src = 'F = CODE("\\xA9\\x2A\\x85\\x10\\xA9\\x00\\x85\\x11\\x60")\nX=F()\n'
    h = _fresh(built)
    floor = h.read_word(h.sym["fs_floor"])
    edge = ((floor >> 8) + 2) << 8                                # the first FSP that will do
    assert 257 <= edge - floor <= 512
    results = {}
    for room in range(0, 0x300, 8):                               # the room at the call:
        code, low = _run_low(_fresh(built), src, room)            # no frame is open by then
        assert low is None
        results[room] = code
    assert set(results.values()) == {0, ERR_STACK}
    ok = [room for room, code in results.items() if code == 0]
    assert min(ok) >= edge - floor                                # never with less than the edge
    assert all(results[room] == 0 for room in results if room >= min(ok))
