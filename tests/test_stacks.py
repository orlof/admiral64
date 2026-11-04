"""Tests for the root stack and frame stack infrastructure."""

from __future__ import annotations

from conftest import W0, W1, FSP_ZP, RSP_ZP, NEXT_HANDLE_ZP

# Task 0's stacks live in its task block, carved from the handle end at boot
# (task_boot0): FS first, RS on top of it, RS end = block end = the handle
# ceiling before the carve.
TASK0_BLOCK_SIZE = 0xD9C
TB_STACKS = 0x19C
TASK0_FS_SIZE = 0x800


# --- Init --------------------------------------------------------------------

def test_boot_carves_task0_block_below_handle_ceiling(h):
    blk = h.mpu.memory[h.sym["t_blk_lo"]] | (h.mpu.memory[h.sym["t_blk_hi"]] << 8)
    assert blk == 0xFFF8 - TASK0_BLOCK_SIZE
    assert h.read_word(NEXT_HANDLE_ZP) == blk          # handles start below it
    assert h.rs_end == blk + TASK0_BLOCK_SIZE
    assert h.fs_end == blk + TB_STACKS + TASK0_FS_SIZE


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


# --- FS overflow guard --------------------------------------------------------

def test_preamble_panics_when_fs_runs_below_the_block_floor(h):
    """A V4' call whose frame would land under this task's FS floor (the
    switch images and the handle table live there) panics ERR_STACK."""
    from conftest import ERROR_CODE_ZP
    floor = h.read_word(h.sym["fs_floor"])
    assert floor == h.fs_end - TASK0_FS_SIZE
    h.write_word(FSP_ZP, floor + 200)                            # room for a few frames
    h.call("dict_alloc")                                        # fits
    h.write_word(FSP_ZP, floor + 10)
    h.call("dict_alloc", expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == 0x0A                    # ERR_STACK
