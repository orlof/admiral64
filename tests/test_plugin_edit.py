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
    """Same GETIN stub as test_parser's, but with the key queue at $FD00
    (cursor $FCFF) and NEXT_HANDLE at $FC00, so the heap runs $A470-$FC00
    (~22 KB) instead of ending at $C000. The growth tests need the room: the
    3 KB plugin, a >1 KB seed string, the buffer grown to 2 KB and the
    result string do not fit in 7 KB."""
    h.write_word(NEXT_HANDLE_ZP, 0xFC00)
    assert len(bytes_in) <= 255
    h.mpu.memory[0xFCFF] = 0
    for i, b in enumerate(bytes_in):
        h.mpu.memory[0xFD00 + i] = b
    stub = [
        0xAE, 0xFF, 0xFC,   # ldx $FCFF
        0xBD, 0x00, 0xFD,   # lda $FD00,x
        0x48,               # pha
        0xE8,               # inx
        0xE0, len(bytes_in),  # cpx #queue_len
        0xD0, 0x02,         # bne +2
        0xA2, 0x00,         # ldx #0
        0x8E, 0xFF, 0xFC,   # stx $FCFF
        0x68,               # pla — Z/N from the byte
        0x60,               # rts
    ]
    for i, b in enumerate(stub):
        h.mpu.memory[KERNAL_GETIN + i] = b

# --- edit() builtin --------------------------------------------------------

F1_SAVE = 0x85
F3_CANCEL = 0x86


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
    src = LOADE + 's = "k" * 400\nE(s)'
    assert _eval_to_str(he, src, max_steps=20_000_000) == b'k' * 400


def test_edit_grows_past_initial_buffer(he):
    """The editor buffer starts at 1 KB; seeding 1100 chars must grow it
    (via SYS_HEAP_REALLOC, in place — nothing else allocates during the
    preload) and F1 returns every one of them."""
    _stub_getin_queue_big_heap(he, bytes([F1_SAVE]))
    src = LOADE + 's = "k" * 1100\nE(s)'
    assert _eval_to_str(he, src, max_steps=60_000_000) == b'k' * 1100


def test_edit_grows_while_typing(he):
    """Seed 1000 chars, then type past 1024: the grow happens inside the
    interactive loop, with screen redraws around it."""
    _stub_getin_queue_big_heap(he, b'A' * 30 + bytes([F1_SAVE]))
    src = LOADE + 's = "k" * 1000\nE(s)'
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
    """edit('orig') + F3 → 'orig' (cancel returns the input arg)."""
    _stub_getin_queue(he, bytes([F3_CANCEL]))
    assert _eval_to_str(he, LOADE + 'E("orig")') == b'orig'


def test_edit_cancel_no_arg_returns_empty(he):
    """edit() + F3 → empty STR."""
    _stub_getin_queue(he, bytes([F3_CANCEL]))
    assert _eval_to_str(he, LOADE + 'E()') == b''


def test_edit_wrong_arg_type_panics(he):
    """edit(123) panics ERR_TYPE."""
    from conftest import ERROR_CODE_ZP, ERR_TYPE
    payload = list((LOADE + 'E(123)').encode("ascii"))
    handle = place_str(he, 0x8C00, payload)
    he.rs_push(handle)
    with pytest.raises(Exception):
        he.call("parser_eval", max_steps=2_000_000)
    assert he.mpu.memory[ERROR_CODE_ZP] == ERR_TYPE


def test_edit_type_into_existing(he):
    """edit('AB') + cursor-left + 'X' + F1 → 'AXB'. Both seeded and typed
    bytes pass through verbatim post-charset migration."""
    CRSR_LEFT = 0x9D
    _stub_getin_queue(he, bytes([CRSR_LEFT, ord('X'), F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("AB")') == b'AXB'


# --- edit() Phase E: kill / yank -------------------------------------------

F5_KILL = 0x87
F7_YANK = 0x88


def test_edit_kill_to_eol(he):
    """edit('hello') → cursor at end. Move left 5x → at start. F5 kills
    the whole line, save → ''."""
    CRSR_LEFT = 0x9D
    _stub_getin_queue(he, bytes([CRSR_LEFT] * 5 + [F5_KILL, F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("hello")') == b''


def test_edit_yank_after_kill(he):
    """edit('hello') + 5 left + F5 + F7 + F1 → 'hello' (killed text yanked
    back at the same cursor position)."""
    CRSR_LEFT = 0x9D
    _stub_getin_queue(he, bytes([CRSR_LEFT] * 5 + [F5_KILL, F7_YANK, F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("hello")') == b'hello'


def test_edit_yank_at_different_position(he):
    """edit('AB') + F5 (kill 'AB') + cursor-left + F7 → 'AB' inserted at start.
    But cursor-left at start is no-op, so still 'AB'."""
    CRSR_LEFT = 0x9D
    _stub_getin_queue(he, bytes([F5_KILL, CRSR_LEFT, F7_YANK, F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("AB")') == b'AB'


def test_edit_yank_with_no_clip_is_noop(he):
    """edit('X') + F7 (no kill yet) + F1 → 'X'."""
    _stub_getin_queue(he, bytes([F7_YANK, F1_SAVE]))
    assert _eval_to_str(he, LOADE + 'E("X")') == b'X'




# --- GC compaction between the result alloc and the save copy ----------------

def test_edit_save_survives_buffer_move(he):
    """F1 allocates the result string; if that alloc has to run a GC, the
    compaction can move the editor buffer (there is dead data below it),
    and the save copy must read from the NEW location. Simulate the OOM-
    path GC exactly at the result alloc: at str_alloc entry run gc_collect,
    check the buffer moved, poison the vacated bytes, and let EDIT go on."""
    from test_str import place_str, read_str
    from conftest import RV
    _stub_getin_queue(he, bytes([F1_SAVE]))
    text = "0123456789" * 40                       # 400 chars, 10-periodic
    src = LOADE + 'J = "x" * 600\nJ = 0\nS = "' + text + '"\nE(S)'
    handle = place_str(he, 0x8C00, list(src.encode("ascii")))
    he.rs_push(handle)
    sentinel = 0xFFFE
    he.mpu.memory[0x0100 + he.mpu.sp] = (sentinel >> 8) & 0xFF
    he.mpu.sp = (he.mpu.sp - 1) & 0xFF
    he.mpu.memory[0x0100 + he.mpu.sp] = sentinel & 0xFF
    he.mpu.sp = (he.mpu.sp - 1) & 0xFF
    he.mpu.pc = he.sym["parser_eval"]
    in_plugin = False
    allocs = 0
    moved = False
    for _ in range(40_000_000):
        if he.kernal_mock.step_hook():
            continue
        pc = he.mpu.pc
        if pc == sentinel + 1:
            break
        if pc == he.sym["_llcc_jsr"]:
            in_plugin = True
        if in_plugin and pc == he.sym["str_alloc"]:
            allocs += 1
            if allocs == 2:                     # the F1 result alloc
                # find the 1024-byte editor buffer on the reserved list
                hd = he.read_word(0x2B)         # RESERVED_HEAD
                buf = None
                while hd:
                    if he.mpu.memory[hd + 6] == 0x21 and he.read_word(hd + 2) == 1026:
                        buf = hd
                    hd = he.read_word(hd + 4)   # H_NEXT
                assert buf is not None
                old = he.read_word(buf)         # H_PTR
                m = he.mpu
                # keep the register file ($02-$1F, $31-$47) as the interrupted
                # code left it; the allocator state ($20-$30) must keep the
                # GC's results.
                saved = (m.a, m.x, m.y, m.p, m.sp, m.pc,
                         bytes(m.memory[0x02:0x20]), bytes(m.memory[0x31:0x48]))
                he.call("gc_collect", max_steps=2_000_000)
                m.a, m.x, m.y, m.p, m.sp, m.pc = saved[:6]
                m.memory[0x02:0x20] = list(saved[6])
                m.memory[0x31:0x48] = list(saved[7])
                new = he.read_word(buf)
                moved = new < old
                # poison the vacated tail of the old block (beyond the new one)
                for a in range(max(old, new + 1026), old + 1026):
                    m.memory[a] = 0xEE
        he.mpu.step()
    else:
        raise TimeoutError
    assert moved                                # the setup did move the buffer
    assert bytes(read_str(he, he.read_word(RV))) == text.encode("ascii")
