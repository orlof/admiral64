"""EDIT() as a disk-loaded PIC TYPE_CODE plugin — interpreter-level tests.

Moved from test_parser.py when EDIT left the kernel. Same GETIN key-queue
stubbing; the editor now arrives via LOAD("EDIT") from the KernalDiskMock.
"""
from __future__ import annotations

import pytest

from test_parser import _stub_getin_queue, _eval_to_str, place_str, KERNAL_GETIN
from conftest import RV, NEXT_HANDLE_ZP

pytestmark = []


@pytest.fixture
def he(hd, edit_plugin_record):
    hd.kernal_mock.files[b"EDIT"] = edit_plugin_record
    return hd


LOADE = 'E = LOAD("EDIT")\n'


def _stub_getin_queue_big_heap(h, bytes_in: bytes) -> None:
    """Historical name: the GETIN stub no longer shrinks the heap (its queue
    lives in the harness scratch window), so this is the plain stub."""
    _stub_getin_queue(h, bytes_in)

# --- edit() builtin --------------------------------------------------------

F1_SAVE = 0x85
F2_CANCEL = 0x89


def test_edit_no_arg_save_immediate(he):
    """edit() with F1 immediately → empty STR."""
    _stub_getin_queue(he, bytes([F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E()') == b''


def test_edit_with_text_save_unchanged(he):
    """edit("hello") + F1 → 'hello'."""
    _stub_getin_queue(he, bytes([F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("hello")') == b'hello'


def test_edit_with_long_text_preload(he):
    """edit(long_str) preserves the full string (was byte-truncated at 256)."""
    _stub_getin_queue(he, bytes([F1_SAVE]))
    src = LOADE + 'S = "k" * 400\nE(S)'
    assert _eval_to_str(he, src, max_steps=20_000_000) == b'k' * 400


def test_edit_grows_past_initial_buffer(he):
    """The editor buffer starts at 1 KB; seeding 1100 chars must grow it
    (via SYS_HEAP_REALLOC, in place — nothing else allocates during the
    preload) and F1 returns every one of them."""
    _stub_getin_queue_big_heap(he, bytes([F1_SAVE]))
    src = LOADE + 'S = "k" * 1100\nE(S)'
    assert _eval_to_str(he, src, max_steps=60_000_000) == b'k' * 1100


def test_edit_grows_while_typing(he):
    """Seed 1000 chars, then type past 1024: the grow happens inside the
    interactive loop, with screen redraws around it."""
    _stub_getin_queue_big_heap(he, b'A' * 30 + bytes([F1_SAVE]))
    src = LOADE + 'S = "k" * 1000\nE(S)'
    assert _eval_to_str(he, src, max_steps=100_000_000) == b'k' * 1000 + b'A' * 30


def test_edit_type_chars_then_save(he):
    """edit() + 'A' 'B' + F1 → 'AB'. Typed bytes pass through verbatim:
    PETSCII uppercase $41-$5A is the platform's native encoding."""
    _stub_getin_queue(he, b'AB' + bytes([F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E()') == b'AB'


def test_edit_bs_removes_last_char(he):
    """edit() + 'X' + BS + 'Y' + F1 → 'Y'."""
    _stub_getin_queue(he, b'X\x14Y' + bytes([F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E()') == b'Y'


def test_edit_cancel_returns_original(he):
    """edit('orig') + F2 → 'orig' (cancel returns the input arg)."""
    _stub_getin_queue(he, bytes([F2_CANCEL]))
    assert _eval_to_str(he, LOADE + 'E("orig")') == b'orig'


def test_edit_cancel_no_arg_returns_empty(he):
    """edit() + F2 → empty STR."""
    _stub_getin_queue(he, bytes([F2_CANCEL]))
    assert _eval_to_str(he, LOADE + 'E()') == b''


def test_edit_wrong_arg_type_panics(he):
    """edit(123) panics ERR_TYPE — a small INT (an odd value word, no handle),
    a wide one (a handle), anything that is no string."""
    from conftest import ERROR_CODE_ZP, ERR_TYPE
    for arg in ("123", "0", "1", "5", "-1", "70000", "NONE", "[1]"):
        he.mpu.memory[ERROR_CODE_ZP] = 0
        payload = list((LOADE + 'E(%s)' % arg).encode("ascii"))
        handle = place_str(he, he.scratch, payload)
        he.rs_push(handle)
        he.call("parser_eval", max_steps=2_000_000, expect_panic=True)
        assert he.mpu.memory[ERROR_CODE_ZP] == ERR_TYPE, arg


def test_edit_type_into_existing(he):
    """edit('AB') + cursor-left + 'X' + F1 → 'AXB'. Both seeded and typed
    bytes pass through verbatim post-charset migration."""
    CRSR_LEFT = 0x9D
    _stub_getin_queue(he, bytes([CRSR_LEFT, ord('X'), F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("AB")') == b'AXB'


# --- edit() Phase E: kill / yank -------------------------------------------

F3_KILL = 0x86
F4_YANK = 0x8A


def test_edit_kill_to_eol(he):
    """edit('hello') → cursor at end. Move left 5x → at start. F3 kills
    the whole line, save → ''."""
    CRSR_LEFT = 0x9D
    _stub_getin_queue(he, bytes([CRSR_LEFT] * 5 + [F3_KILL, F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("hello")') == b''


def test_edit_yank_after_kill(he):
    """edit('hello') + 5 left + F3 + F4 + F1 → 'hello' (killed text yanked
    back at the same cursor position)."""
    CRSR_LEFT = 0x9D
    _stub_getin_queue(he, bytes([CRSR_LEFT] * 5 + [F3_KILL, F4_YANK, F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("hello")') == b'hello'


def test_edit_yank_at_different_position(he):
    """edit('AB') + F3 (kill 'AB') + cursor-left + F4 → 'AB' inserted at start.
    But cursor-left at start is no-op, so still 'AB'."""
    CRSR_LEFT = 0x9D
    _stub_getin_queue(he, bytes([F3_KILL, CRSR_LEFT, F4_YANK, F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("AB")') == b'AB'


def test_edit_yank_with_no_clip_is_noop(he):
    """edit('X') + F4 (no kill yet) + F1 → 'X'."""
    _stub_getin_queue(he, bytes([F4_YANK, F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("X")') == b'X'




# --- the buffer is the result; the collector may move it ----------------------

H_PTR, H_SIZE, H_TYPE = 0, 2, 6
TYPE_STR = 0x21
SB_ZP = 0x08
NEXT_DATA_ZP = 0x22
LEFT = 0x9D


def _run(he, src, hook=None, max_steps=80_000_000):
    """parser_eval(src) step by step; hook(pc) sees every instruction.
    Returns the result's handle."""
    from conftest import ERROR_CODE_ZP
    he.rs_push(place_str(he, he.scratch, list(src.encode("ascii"))))
    sentinel = 0xFFFE
    for v in (sentinel >> 8, sentinel & 0xFF):
        he.mpu.memory[0x100 + he.mpu.sp] = v
        he.mpu.sp = (he.mpu.sp - 1) & 0xFF
    he.mpu.pc = he.sym["parser_eval"]
    panic = he.sym["error_handler"]
    for _ in range(max_steps):
        if he.kernal_mock.step_hook():
            continue
        pc = he.mpu.pc
        if pc == sentinel + 1:
            return he.read_word(RV)
        assert pc != panic, f"panic ${he.mpu.memory[ERROR_CODE_ZP]:02X}"
        if hook is not None:
            hook(pc)
        he.mpu.step()
    raise TimeoutError


def _str(he, handle) -> bytes:
    obj = he.read_word(handle + H_PTR)
    return bytes(he.mpu.memory[obj + 2:obj + 2 + he.read_word(obj)])


def _collect(he) -> None:
    """gc_collect in the middle of whatever is running, as the other task's
    allocation would: the interrupted code keeps its registers and its
    register file ($02-$1F, $31-$47); the allocator's cells keep the result."""
    m = he.mpu
    saved = (m.a, m.x, m.y, m.p, m.sp, m.pc,
             bytes(m.memory[0x02:0x20]), bytes(m.memory[0x31:0x48]))
    he.call("gc_collect", max_steps=5_000_000)
    m.a, m.x, m.y, m.p, m.sp, m.pc = saved[:6]
    m.memory[0x02:0x20] = list(saved[6])
    m.memory[0x31:0x48] = list(saved[7])


def test_edit_returns_its_buffer_cut_to_the_text(he, edit_plugin_image):
    """F1 makes no copy: the result is the buffer's own handle, and the
    block is as long as the text — not the kilobyte of gap it was edited in."""
    lv_handle = edit_plugin_image[1]["lv_handle"]
    seen = {}

    def hook(pc):
        if pc == KERNAL_GETIN and "buf" not in seen:
            seen["buf"] = he.read_word(he.read_word(SB_ZP) + lv_handle)
            seen["size"] = he.read_word(seen["buf"] + H_SIZE)

    _stub_getin_queue(he, b"X" + bytes([F1_SAVE]))
    rv = _run(he, LOADE + 'E("hello")', hook)
    assert seen["size"] == 5 + 1024 + 2
    assert rv == seen["buf"]
    assert _str(he, rv) == b"helloX"
    assert he.type_of(rv) == TYPE_STR
    assert he.read_word(rv + H_SIZE) == 6 + 2


def test_edit_cut_buffer_gives_the_gap_back_at_the_next_collection(he):
    """The heap holds the text and nothing of the gap once it is compacted."""
    _stub_getin_queue(he, b"X" + bytes([F1_SAVE]))
    rv = _run(he, LOADE + 'S = E("hello")\nS')
    he.rs_push(rv)
    he.call("gc_collect", max_steps=5_000_000)
    nd = he.read_word(NEXT_DATA_ZP)
    he.call("gc_collect", max_steps=5_000_000)
    assert _str(he, rv) == b"helloX"
    assert he.read_word(rv + H_PTR) + 6 + 2 <= nd           # the block ends where the text does
    assert he.read_word(NEXT_DATA_ZP) == nd


def test_edit_save_needs_no_memory(he):
    """F1 with not a byte of heap left: the old editor allocated a copy of
    the text there and lost the session to ERR 01."""
    polls = [0]
    saved = {}

    def hook(pc):
        if pc == KERNAL_GETIN:
            polls[0] += 1
            if polls[0] == 3:                               # the poll that gets F1
                saved["nh"] = he.read_word(NEXT_HANDLE_ZP)
                he.write_word(NEXT_HANDLE_ZP, he.read_word(NEXT_DATA_ZP))
        elif pc == he.sym["_llcc_jsr"] + 3 and "nh" in saved:
            he.write_word(NEXT_HANDLE_ZP, saved.pop("nh"))  # the plugin is back

    _stub_getin_queue(he, b"AB" + bytes([F1_SAVE]))
    rv = _run(he, LOADE + 'E("hello")', hook)
    assert polls[0] == 3
    assert _str(he, rv) == b"helloAB"


def test_edit_cancel_without_a_seed_returns_an_empty_block(he):
    _stub_getin_queue(he, b"AB" + bytes([F2_CANCEL]))
    rv = _run(he, LOADE + 'E()')
    assert _str(he, rv) == b""
    assert he.read_word(rv + H_SIZE) == 2


def test_edit_load_survives_a_collection_that_moves_the_seed(he):
    """The buffer's allocation has to collect, and the collection moves the
    seed (there is garbage below it). The old editor went on reading the
    seed where it had been: the text came out wrong from byte 2049 on."""
    text = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ" * 75           # 2700 bytes
    src = (LOADE + 'G = "G" * 4000\n'
           'S = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ" * 75\n'
           'F = "F" * (MEM() - 2600)\n'
           'G = 0\n'
           'E(S)')
    state = {"in": False, "gcs": 0}

    def hook(pc):
        if pc == he.sym["_llcc_jsr"]:
            state["in"] = True
        elif pc == KERNAL_GETIN:
            state["in"] = False
        elif state["in"] and pc == he.sym["gc_collect"]:
            state["gcs"] += 1

    _stub_getin_queue(he, bytes([F1_SAVE]))
    rv = _run(he, src, hook, max_steps=200_000_000)
    assert state["gcs"] >= 1                                 # the setup did collect
    assert _str(he, rv) == text.encode("ascii")


def test_edit_follows_its_buffer_when_a_collection_moves_it(he, edit_plugin_image):
    """The other task may collect while EDIT waits for a key: the buffer
    moves (there is garbage below it) and every pointer EDIT holds in zero
    page is stale when the key arrives. It rebases them from the handle."""
    lv_handle = edit_plugin_image[1]["lv_handle"]
    text = "0123456789" * 40
    polls = [0]
    moved = {}

    def hook(pc):
        if pc != KERNAL_GETIN:
            return
        polls[0] += 1
        if polls[0] != 2:
            return
        buf = he.read_word(he.read_word(SB_ZP) + lv_handle)
        old, size = he.read_word(buf + H_PTR), he.read_word(buf + H_SIZE)
        _collect(he)
        new = he.read_word(buf + H_PTR)
        moved["by"] = old - new
        for a in range(max(old, new + size), old + size):   # what it left behind
            he.mpu.memory[a] = 0xEE

    _stub_getin_queue(he, bytes([LEFT]) + b"Q" + bytes([F1_SAVE]))
    src = LOADE + 'J = "x" * 600\nJ = 0\nS = "' + text + '"\nE(S)'
    rv = _run(he, src, hook)
    assert moved["by"] > 0                                   # the setup did move it
    assert _str(he, rv) == (text[:-1] + "Q" + text[-1]).encode("ascii")


def test_edit_kill_longer_than_the_clipboard_keeps_the_rest(he):
    """F3 on a 100-byte line with an 80-byte clipboard: the old editor
    deleted all 100 and kept 80."""
    _stub_getin_queue(he, bytes([LEFT] * 100 + [F3_KILL, F1_SAVE]))
    rv = _run(he, LOADE + 'E("A" * 100)')
    assert _str(he, rv) == b"A" * 20


def test_edit_opens_a_long_text_in_reasonable_time(he):
    """100 lines / 3 KB: load, the first screen and F1. The old editor put
    the seed in a byte at a time and walked the view down to the cursor
    line by line: 8 million cycles (8 seconds)."""
    src = LOADE + 'S = "ABCDEFGHIJKLMNOPQRSTUVWXYZ012\\R" * 100\n'
    _stub_getin_queue(he, bytes([F1_SAVE]))
    c0 = he.mpu.processorCycles
    _run(he, src + "LEN(S)")
    base = he.mpu.processorCycles - c0
    he.mpu.memory[0x27] = 0
    c0 = he.mpu.processorCycles
    rv = _run(he, src + "E(S)")
    cost = he.mpu.processorCycles - c0 - base
    assert _str(he, rv) == b"ABCDEFGHIJKLMNOPQRSTUVWXYZ012\r" * 100
    assert cost < 700_000, cost
