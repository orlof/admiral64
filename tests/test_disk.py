"""The 1541 layer (src/disk.asm) against the virtual drive of the `hd` fixture.

  - the channel layer: disk_file / disk_open / disk_byte_* / disk_rd /
    disk_close_*, the name in DISK_BUF, PAUSE_BLOCKED, the device number
  - FORMAT, RM, DOS
  - SAVE: the stream it writes (the format is described in disk.asm)
  - LOAD: round trips, streams that are cut short or wrong
  - DIR
  - what a drive that is not there, or sends nothing, leads to
"""

from __future__ import annotations

import pytest

from conftest import short, B0, ERROR_CODE_ZP, RV, W0, run_src
from test_int_parse import _read_int
from test_str import place_str
from test_int_add import H_PTR, H_TYPE, O_HEADER, O_LEN, SIZEOF_HANDLE
from test_regressions import out, err

ERR_OOM = 0x01
ERR_TYPE = 0x05
ERR_DISK = 0x07

# Record type tags (must stay in sync with src/defs.asm).
SS_TYPE_INT = 0x20
SS_TYPE_STR = 0x21
SS_TYPE_BOOL = 0x22
SS_TYPE_NONE = 0x23
SS_TYPE_TUPLE = 0x24
SS_TYPE_LIST = 0x25
SS_TYPE_DICT = 0x26
SS_TYPE_FLOAT = 0x27
SS_TYPE_CODE = 0x2D
CONTAINERS = (SS_TYPE_TUPLE, SS_TYPE_LIST, SS_TYPE_DICT)

# A REF: 0 = the next record's object, an odd word = a small INT (the value
# word itself, 2n + 1), 2 / 4 / 6 = the singletons, 8 + 2k = record k.
REF_NEW, REF_NONE, REF_FALSE, REF_TRUE = 0, 2, 4, 6
REF_FIRST = 8


def SMALL(n: int) -> int:
    return (4 * n + 3) & 0xFFFF

DISK_BUF = 0x0200
KERNAL_ST = 0x90
KERNAL_FA = 0xBA
PAUSE_BLOCKED = 0x49             # defs.asm
MEM_NORMAL = 0x34
NO_DRIVE = 255


def _word(data: bytes, i: int) -> int:
    return data[i] | (data[i + 1] << 8)


def parse_stream(data: bytes) -> tuple[int, list[dict]]:
    """A stream as (the REF of the object saved, the records). A record is
    {"TYPE", "data"} for INT / FLOAT / STR / CODE and {"TYPE", "refs"} for a
    container: its children's REFs in stream order, which is last to first.
    Asserts the stream ends with its terminator and nothing follows it."""
    root = _word(data, 0)
    i = 2
    records: list[dict] = []
    while True:
        assert i < len(data), "no terminator"
        t = data[i]
        i += 1
        if t == 0:
            break
        if t == SS_TYPE_INT:
            n = 4
        elif t == SS_TYPE_FLOAT:
            n = 5
        else:
            assert t in (SS_TYPE_STR, SS_TYPE_CODE) + CONTAINERS, f"type ${t:02X}"
            n = _word(data, i)
            i += 2
        if t in CONTAINERS:
            assert i + 2 * n <= len(data)
            records.append({"TYPE": t, "refs": [_word(data, i + 2 * k) for k in range(n)]})
            i += 2 * n
        else:
            assert i + n <= len(data)
            records.append({"TYPE": t, "data": data[i:i + n]})
            i += n
    assert i == len(data), "bytes after the terminator"
    return root, records


def resolve(data: bytes) -> tuple[int, list[dict]]:
    """parse_stream with every REF 0 replaced by the number it stands for and
    the children put back in their own order: (root REF, records), where
    record k is the object of REF 8 + 2k. A small INT's REF (odd) stays."""
    root, records = parse_stream(data)
    nxt = REF_FIRST

    def number(ref: int) -> int:
        nonlocal nxt
        if ref & 1:
            return ref
        if ref == REF_NEW:
            nxt += 2
            return nxt - 2
        assert ref < nxt, f"REF {ref} before its first REF"
        return ref

    root = number(root)
    for rec in records:
        if "refs" in rec:
            rec["refs"] = [number(r) for r in rec["refs"]][::-1]
    assert nxt == REF_FIRST + 2 * len(records), "a REF without a record, or a record without one"
    return root, records


NAME_OFF = 0xE00                  # in the scratch window: the name's string


def _name(h, name: bytes) -> None:
    """W0 = a string handle holding `name`."""
    h.write_word(W0, place_str(h, h.scratch + NAME_OFF, list(name)))


def _open_r(h, name: bytes) -> None:
    _name(h, name)
    h.call("disk_file", a=ord("R"))
    h.call("disk_open", a=h.mpu.a - 1, x=1, y=2)


def _open_w(h, name: bytes) -> None:
    _name(h, name)
    h.call("disk_file", a=ord("W"))
    h.call("disk_open", a=h.mpu.a, x=0, y=3)


def _write_file(h, name: bytes, data: bytes) -> None:
    _open_w(h, name)
    for byte in data:
        h.call("disk_byte_w", a=byte)
    h.call("disk_close_data")


def _read_file(h, name: bytes) -> bytes:
    _open_r(h, name)
    out_ = bytearray()
    for _ in range(8192):
        h.call("disk_byte_r")
        out_.append(h.mpu.a)
        if h.mpu.memory[KERNAL_ST]:
            break
    else:
        raise AssertionError("the status byte never said EOI")
    h.call("disk_close_data")
    return bytes(out_)


# ---------------------------------------------------------------------------
# The channel layer.
# ---------------------------------------------------------------------------


def test_open_write_close_creates_file(hd):
    _write_file(hd, b"FOO", b"HELLO")
    assert hd.kernal_mock.files == {b"FOO": b"HELLO"}


def test_name_for_write(hd):
    """'@0:NAME,S,W': save and replace, a SEQ file, written. Built in
    DISK_BUF — low RAM the KERNAL can read with its ROM banked in."""
    _name(hd, b"FOO")
    hd.call("disk_file", a=ord("W"))
    assert hd.mpu.a == 10
    assert bytes(hd.read_bytes(DISK_BUF, 10)) == b"@0:FOO,S,W"


def test_name_for_read(hd):
    """The same text without its '@': the name starts at DISK_BUF + 1."""
    hd.kernal_mock.files[b"FOO"] = b"x"
    _open_r(hd, b"FOO")
    assert bytes(hd.read_bytes(DISK_BUF + 1, 9)) == b"0:FOO,S,R"
    assert hd.kernal_mock._setnam_ptr == DISK_BUF + 1
    assert hd.kernal_mock._setnam_len == 9
    hd.call("disk_close_data")


@pytest.mark.parametrize("n", [1, 12, 16])
def test_name_lengths(hd, n):
    """A CBM file name: 1..16 bytes."""
    name = b"ABCDEFGHIJKLMNOP"[:n]
    _write_file(hd, name, b"x")
    assert hd.kernal_mock.files == {name: b"x"}
    assert _read_file(hd, name) == b"x"


@pytest.mark.parametrize("name", [b"", b"ABCDEFGHIJKLMNOPQ", b"X" * 300])
def test_bad_name_is_type_error(hd, name):
    _name(hd, name)
    hd.call("disk_file", a=ord("W"), expect_panic=True)
    assert hd.mpu.memory[ERROR_CODE_ZP] == ERR_TYPE


def test_round_trip_short_payload(hd):
    _write_file(hd, b"BAR", b"hello, world")
    assert _read_file(hd, b"BAR") == b"hello, world"


def test_round_trip_full_byte_range(hd):
    """Every byte value 0..255 round-trips intact — KERNAL CHRIN/CHROUT
    are 8-bit transparent (no PETSCII translation, no $03/$0D specials)."""
    data = bytes(range(256))
    _write_file(hd, b"BLOB", data)
    assert _read_file(hd, b"BLOB") == data


def test_save_replace_overwrites_existing(hd):
    """`@` is save-and-replace: no 63,FILE EXISTS."""
    hd.kernal_mock.files[b"OLD"] = b"original"
    _write_file(hd, b"OLD", b"new")
    assert hd.kernal_mock.files[b"OLD"] == b"new"


def test_status_byte_on_the_last_byte(hd):
    """EOI comes with the last byte, not after it."""
    hd.kernal_mock.files[b"TWO"] = b"XY"
    _open_r(hd, b"TWO")
    hd.call("disk_byte_r")
    assert (hd.mpu.a, hd.mpu.memory[KERNAL_ST]) == (ord("X"), 0)
    hd.call("disk_byte_r")
    assert (hd.mpu.a, hd.mpu.memory[KERNAL_ST]) == (ord("Y"), 0x40)
    hd.call("disk_close_data")


def test_nothing_to_read_is_a_timeout(hd):
    """An empty or missing file: the drive sends nothing, the KERNAL answers
    $0D with EOI + timeout — and goes on answering $0D for ever."""
    hd.kernal_mock.files[b"EMPTY"] = b""
    _open_r(hd, b"EMPTY")
    for _ in range(3):
        hd.call("disk_byte_r")
        assert (hd.mpu.a, hd.mpu.memory[KERNAL_ST]) == (0x0D, 0x42)
    hd.call("disk_close_data")


def test_disk_rd_reads_up_to_the_end_only(hd):
    """disk_rd is the checked reader: the bytes, Z from each, then ERR_DISK
    instead of the KERNAL's endless $0D — with the drive's status fetched."""
    hd.kernal_mock.files[b"F"] = b"\x07\x00"
    _open_r(hd, b"F")
    hd.call("disk_rd")
    assert hd.mpu.a == 7 and not hd.mpu.p & 0x02
    hd.call("disk_rd")
    assert hd.mpu.a == 0 and hd.mpu.p & 0x02
    hd.kernal_mock.last_dos_error = (74, b"DRIVE NOT READY", 0, 0)
    hd.call("disk_rd", expect_panic=True)
    assert hd.mpu.memory[ERROR_CODE_ZP] == ERR_DISK
    assert hd.mpu.memory[hd.sym["disk_status"]] == 74
    assert hd.kernal_mock._channels == {}


def test_every_call_leaves_the_kernal_banked_out(hd):
    hd.kernal_mock.files[b"F"] = b"x"
    _open_r(hd, b"F")
    assert hd.mpu.memory[1] == MEM_NORMAL
    hd.call("disk_byte_r")
    assert hd.mpu.memory[1] == MEM_NORMAL
    hd.call("disk_close_data")
    assert hd.mpu.memory[1] == MEM_NORMAL
    hd.call("disk_cmd", a=0)
    assert hd.mpu.memory[1] == MEM_NORMAL


def test_pause_is_blocked_while_a_channel_is_open(hd):
    """RESTORE must not pause the machine in mid-transfer: the flag is the
    open / close pair's, so every disk operation has it."""
    blocked = lambda: hd.mpu.memory[PAUSE_BLOCKED]
    hd.kernal_mock.files[b"F"] = b"x"
    assert blocked() == 0
    _open_r(hd, b"F")
    assert blocked() == 1
    hd.call("disk_close_data")
    assert blocked() == 0
    hd.call("disk_close_data")           # error_handler closes what is not open
    hd.call("disk_close_cmd")
    assert blocked() == 0
    seen = []
    orig = hd.kernal_mock._do_chrin
    hd.kernal_mock._do_chrin = lambda: (seen.append(blocked()), orig())[1]
    run_src(hd, "DIR()\nDOS(\"\")\n")
    assert seen and set(seen) == {1}
    assert blocked() == 0


def test_status_code_is_decoded(hd):
    hd.kernal_mock.last_dos_error = (73, b"CBM DOS V2.6 1541", 0, 0)
    hd.call("disk_cmd", a=0)
    assert hd.mpu.a == 73 == hd.mpu.memory[hd.sym["disk_status"]]
    assert hd.kernal_mock._channels == {}


@pytest.mark.parametrize("fa, dev", [(8, 8), (9, 9), (11, 11), (1, 8), (0, 8), (4, 8)])
def test_device_is_the_one_we_came_from(hd, fa, dev):
    """disk_init (boot): the device the KERNAL used last, when it is a drive."""
    hd.mpu.memory[KERNAL_FA] = fa
    hd.call("disk_init")
    assert hd.mpu.memory[hd.sym["disk_dev"]] == dev
    hd.kernal_mock.device = dev
    _write_file(hd, b"F", b"x")
    assert hd.kernal_mock._setlfs_dev == dev
    assert hd.kernal_mock.files == {b"F": b"x"}


# ---------------------------------------------------------------------------
# FORMAT, RM, DOS.
# ---------------------------------------------------------------------------


def _eval_no_result(h, source: str) -> None:
    """Evaluate Admiral source for side effects only (matches test_parser)."""
    payload = list(source.encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    h.call("parser_eval", max_steps=2_000_000)


def _eval_panics_with(h, source: str, expected: int) -> None:
    payload = list(source.encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    h.call("parser_eval", max_steps=2_000_000, expect_panic=True)
    assert h.mpu.memory[ERROR_CODE_ZP] == expected, (
        f"got ERROR_CODE=${h.mpu.memory[ERROR_CODE_ZP]:02X}, "
        f"expected ${expected:02X}"
    )


def test_format_clears_files(hd):
    hd.kernal_mock.add_file(b"FOO", b"hello")
    hd.kernal_mock.add_file(b"BAR", b"world")
    _eval_no_result(hd, "FORMAT()")
    assert hd.kernal_mock.files == {}


def test_format_sets_disk_name_and_id(hd):
    hd.kernal_mock.disk_name = b"OLD"
    hd.kernal_mock.disk_id = b"ZZ"
    _eval_no_result(hd, "FORMAT()")
    assert hd.kernal_mock.disk_name == b"ADMIRAL"
    assert hd.kernal_mock.disk_id == b"01"
    assert hd.kernal_mock.formatted is True


def test_format_succeeds_when_dos_status_zero(hd):
    """N0:ADMIRAL,01 always returns 00,OK from the mock — no panic."""
    _eval_no_result(hd, "FORMAT()")
    # Check no error code was left behind from a panic that didn't abort.
    assert hd.mpu.memory[ERROR_CODE_ZP] == 0


def test_rm_removes_file(hd):
    hd.kernal_mock.add_file(b"FOO", b"x")
    hd.kernal_mock.add_file(b"BAR", b"y")
    _eval_no_result(hd, 'RM("FOO")')
    assert b"FOO" not in hd.kernal_mock.files
    assert hd.kernal_mock.files[b"BAR"] == b"y"


def test_rm_missing_file_raises_disk_err(hd):
    """DOS reports 62 FILE NOT FOUND → builtin raises ERR_DISK."""
    _eval_panics_with(hd, 'RM("MISSING")', ERR_DISK)


def test_rm_non_string_arg_raises_type_err(hd):
    _eval_panics_with(hd, "RM(42)", ERR_TYPE)


def test_rm_empty_name_raises_type_err(hd):
    _eval_panics_with(hd, 'RM("")', ERR_TYPE)


def test_rm_oversized_name_raises_type_err(hd):
    _eval_panics_with(hd, 'RM("0123456789ABCDEFG")', ERR_TYPE)  # 17 chars


def test_rm_max_length_name_works(hd):
    name = b"A" * 16
    hd.kernal_mock.add_file(name, b"x")
    _eval_no_result(hd, 'RM("AAAAAAAAAAAAAAAA")')
    assert name not in hd.kernal_mock.files


def test_rm_sends_scratch_with_the_drive_number(hd):
    hd.kernal_mock.add_file(b"FOO", b"x")
    _eval_no_result(hd, 'RM("FOO")')
    assert bytes(hd.read_bytes(DISK_BUF, 6)) == b"S0:FOO"
    assert hd.kernal_mock._setnam_len == 6


@pytest.mark.parametrize("src, want", [
    ('PRINT DOS("S0:FOO"),\nPRINT DOS()\n', "11"),            # 01,FILES SCRATCHED
    ('PRINT DOS("S0:NOPE")\n', "62"),                         # an error code is a value
    ('PRINT DOS("XYZ")\n', "31"),
    ('PRINT DOS("R0:NEW=FOO"),\nPRINT LEN(DIR()),\nPRINT DIR()["NEW"]\n', "011"),
    ('X=DOS("S0:NOPE")\nPRINT DOS(""),\nPRINT DOS()\n', "6262"),  # "" only reads
    ('PRINT DOS("' + "X" * 40 + '")\n', "31"),                 # the longest command
])
def test_dos(hd, src, want):
    hd.kernal_mock.add_file(b"FOO", b"x")
    assert out(hd, src) == [want]


def test_dos_without_argument_does_not_touch_the_drive(hd):
    calls = []
    hd.kernal_mock._do_open = lambda: calls.append(1)
    hd.mpu.memory[hd.sym["disk_status"]] = 26
    assert out(hd, "PRINT DOS()\n") == ["26"]
    assert calls == []


@pytest.mark.parametrize("src, code", [
    ("X=DOS(5)\n", ERR_TYPE), ('X=DOS("' + "X" * 41 + '")\n', ERR_TYPE),
    ('X=DOS("A","B")\n', 0x06),
])
def test_dos_errors(hd, src, code):
    assert err(hd, src) == code


# ---------------------------------------------------------------------------
# SAVE: the stream.
# ---------------------------------------------------------------------------


def _saved(hd, source: str, fname: bytes = b"FILE") -> bytes:
    _eval_no_result(hd, source)
    return hd.kernal_mock.files[fname]


def _save_and_parse(hd, source: str, fname: bytes = b"FILE"):
    return resolve(_saved(hd, source, fname))


def _int_payload(data: bytes) -> int:
    assert len(data) == 4
    return int.from_bytes(data, "little", signed=True)


def test_save_flat_int(hd):
    """A small INT is its REF — the value word — and no record. A wide one:
    REF 0 (the next record), TYPE, the 4 value bytes, the end: no number, no
    length."""
    assert _saved(hd, 'SAVE("FILE", 42)') == bytes([171, 0, 0])
    assert _saved(hd, 'SAVE("FILE", 0)') == bytes([3, 0, 0])
    assert _saved(hd, 'SAVE("FILE", -2)') == bytes([0xFB, 0xFF, 0])
    assert _saved(hd, 'SAVE("FILE", 8191)') == bytes([0xFF, 0x7F, 0])
    assert _saved(hd, 'SAVE("FILE", -8192)') == bytes([0x03, 0x80, 0])
    assert _saved(hd, 'SAVE("FILE", 8192)') == bytes([0, 0, SS_TYPE_INT, 0, 0x20, 0, 0, 0])
    assert _saved(hd, 'SAVE("FILE", -8193)') == bytes([0, 0, SS_TYPE_INT, 0xFF, 0xDF, 0xFF, 0xFF, 0])
    assert _saved(hd, 'SAVE("FILE", 100000)') == bytes([0, 0, SS_TYPE_INT, 0xA0, 0x86, 1, 0, 0])


def test_save_flat_string(hd):
    blob = _saved(hd, 'SAVE("FILE", "abc")')
    assert blob == bytes([0, 0, SS_TYPE_STR, 3, 0]) + b"abc" + b"\x00"
    # Up to two 7-bit characters: the value word, no record.
    assert _saved(hd, 'SAVE("FILE", "")') == bytes([1, 0, 0])
    assert _saved(hd, 'SAVE("FILE", "AB")') == short("AB").to_bytes(2, "little") + bytes(1)
    assert _saved(hd, 'SAVE("FILE", CHR(200))') == bytes([0, 0, SS_TYPE_STR, 1, 0, 200, 0])


@pytest.mark.parametrize("value, ref", [("NONE", REF_NONE), ("FALSE", REF_FALSE), ("TRUE", REF_TRUE)])
def test_save_singleton_is_a_ref_and_no_record(hd, value, ref):
    assert _saved(hd, f'SAVE("FILE", {value})') == bytes([ref, 0, 0])


def test_save_empty_list(hd):
    assert _saved(hd, 'SAVE("FILE", [])') == bytes([0, 0, SS_TYPE_LIST, 0, 0, 0])


def test_save_list_of_ints(hd):
    """A container: LEN = its children, then their REFs last to first — and
    the records come in the order of the first REFs."""
    src = 'SAVE("FILE", [100000, 200000, 300000])'
    root, records = parse_stream(_saved(hd, src))
    assert root == REF_NEW
    assert records[0] == {"TYPE": SS_TYPE_LIST, "refs": [0, 0, 0]}
    assert [_int_payload(r["data"]) for r in records[1:]] == [300000, 200000, 100000]
    root, records = _save_and_parse(hd, src)
    assert (root, records[0]["refs"]) == (8, [14, 12, 10])


def test_save_list_of_small_ints(hd):
    """Small INTs are REFs of their own — the value words — and the list's
    record is the whole stream."""
    root, records = parse_stream(_saved(hd, 'SAVE("FILE", [1, 2, 3, -1, 0, 127, 128])'))
    assert root == REF_NEW
    assert records == [{"TYPE": SS_TYPE_LIST,
                        "refs": [SMALL(128), SMALL(127), SMALL(0), SMALL(-1), SMALL(3), SMALL(2), SMALL(1)]}]


def test_save_shared_subobject_dedup(hd):
    """`[x, x]`: one record for x; its first REF (the last child) is a 0,
    the second its number."""
    root, records = parse_stream(_saved(hd, 'X = 100000\nSAVE("FILE", [X, X])'))
    assert len(records) == 2
    assert records[0] == {"TYPE": SS_TYPE_LIST, "refs": [0, 10]}
    assert _int_payload(records[1]["data"]) == 100000


def test_save_singletons_inside(hd):
    root, records = parse_stream(_saved(hd, 'SAVE("FILE", [NONE, TRUE, FALSE, NONE])'))
    assert records == [{"TYPE": SS_TYPE_LIST,
                        "refs": [REF_NONE, REF_FALSE, REF_TRUE, REF_NONE]}]


def test_save_cycle(hd):
    root, records = parse_stream(_saved(hd, 'L = [7]\nL.APPEND(L)\nSAVE("FILE", L)'))
    assert root == REF_NEW
    assert records == [{"TYPE": SS_TYPE_LIST, "refs": [8, SMALL(7)]}]   # itself, then 7


def test_save_nested_list(hd):
    """Breadth first: outer, its children (last first), then theirs."""
    root, records = _save_and_parse(hd, 'SAVE("FILE", [[100000, 200000], [300000]])')
    assert [r["TYPE"] for r in records] == [SS_TYPE_LIST] * 3 + [SS_TYPE_INT] * 3
    assert records[0]["refs"] == [12, 10]               # [1,2] is 12, [3] is 10
    assert records[1]["refs"] == [14]                   # [3]
    assert records[2]["refs"] == [18, 16]               # [1,2]
    assert [_int_payload(r["data"]) for r in records[3:]] == [300000, 200000, 100000]
    root, records = _save_and_parse(hd, 'SAVE("FILE", [[1, 2], [3]])')
    assert [r["TYPE"] for r in records] == [SS_TYPE_LIST] * 3
    assert [r["refs"] for r in records] == [[12, 10], [SMALL(3)], [SMALL(1), SMALL(2)]]


def test_save_tuple_and_dict(hd):
    root, records = _save_and_parse(hd, 'SAVE("FILE", (10, ["KEY": 20]))')
    # A dict's record holds its slots — key, value, key, value … — like any
    # other container's: no record of a pair in between.
    assert [r["TYPE"] for r in records] == [SS_TYPE_TUPLE, SS_TYPE_DICT, SS_TYPE_STR]
    assert records[0]["refs"] == [SMALL(10), 10]        # 10, and the dict: REF 10
    assert records[1]["refs"] == [12, SMALL(20)]        # the entry: key 12, value 20
    assert records[2]["data"] == b"KEY"
    root, records = _save_and_parse(hd, 'SAVE("FILE", (70000, ["KEY": 80000]))')
    assert [r["TYPE"] for r in records] == [
        SS_TYPE_TUPLE, SS_TYPE_DICT, SS_TYPE_INT, SS_TYPE_INT, SS_TYPE_STR]
    assert records[0]["refs"] == [12, 10]               # 70000 is 12, the dict 10
    assert records[1]["refs"] == [16, 14]               # the entry: key 16, value 14
    assert _int_payload(records[3]["data"]) == 80000
    assert records[4]["data"] == b"KEY"


def test_save_string_past_a_page(hd):
    blob = _saved(hd, 'SAVE("FILE", "AB" * 300)')
    assert blob == bytes([0, 0, SS_TYPE_STR, 600 & 0xFF, 600 >> 8]) + b"AB" * 300 + b"\x00"


def test_save_overwrites_existing(hd):
    hd.kernal_mock.files[b"FILE"] = b"\xAA" * 50
    assert _saved(hd, 'SAVE("FILE", 42)') == bytes([171, 0, 0])


def _count_calls_panic(h, src: str, label: str, max_steps=2_000_000) -> int:
    """As _count_calls for a src that panics: entries of `label` up to there."""
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    h.mpu.pc = h.sym["parser_eval"]
    target, panic, n = h.sym[label], h.sym["error_handler"], 0
    for _ in range(max_steps):
        if h.mpu.pc == panic:
            return n
        n += h.mpu.pc == target
        if h.kernal_mock.step_hook():
            continue
        h.mpu.step()
    raise TimeoutError(f"pc=${h.mpu.pc:04X}")


def _count_calls(h, src: str, label: str, max_steps=20_000_000) -> int:
    """Run src; how many times was `label` entered?"""
    handle = place_str(h, h.scratch, list(src.encode("ascii")))
    h.rs_push(handle)
    sentinel = 0xFFFE
    h.mpu.memory[0x0100 + h.mpu.sp] = sentinel >> 8
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.memory[0x0100 + h.mpu.sp] = sentinel & 0xFF
    h.mpu.sp = (h.mpu.sp - 1) & 0xFF
    h.mpu.pc = h.sym["parser_eval"]
    target, n = h.sym[label], 0
    for _ in range(max_steps):
        if h.mpu.pc == sentinel + 1:
            return n
        n += h.mpu.pc == target
        if h.kernal_mock.step_hook():
            continue
        h.mpu.step()
    raise TimeoutError(f"pc=${h.mpu.pc:04X}")


@pytest.mark.parametrize("src, finds", [
    ("L=[]\nFOR I=1 TO 40: L.APPEND(I+70000)\n", 41),      # the object + 40 children
    ("L=[]\nFOR I=1 TO 40: L.APPEND(I+70000)\nL=[L,L,L]\n", 1 + 3 + 40 + 2),
    ("L=[]\nFOR I=1 TO 40: L.APPEND(I)\n", 1),             # a small INT is no object
    ("L=[NONE]*40\n", 1 + 40 + 40),                         # found at once: entry 0
])
def test_save_searches_once_per_child(hd, src, finds):
    """Building the work list looks every child up; writing the stream looks
    up only a second or later REF to an object (a first REF is the list's
    next entry), so a tree costs what it did before the stream had numbers."""
    assert _count_calls(hd, src + 'SAVE("T",L)\n', "_dk_find") == finds


def test_save_out_of_memory_leaves_the_old_file(hd):
    """The file is opened save-and-replace: a panic in mid-stream would put
    half a file in the place of the old one. So the only allocation — the
    work list — is done before the file is opened."""
    hd.kernal_mock.files[b"T"] = b"the old file"
    opens = []
    orig = hd.kernal_mock._do_open
    hd.kernal_mock._do_open = lambda: (opens.append(1), orig())[1]
    code = err(hd, 'L=[]\nFOR I=1 TO 300: L.APPEND(I+70000)\n'
                   'X="A"*(MEM()-200)\nSAVE("T",L)\n', max_steps=80_000_000)
    assert code == ERR_OOM
    assert opens == []
    assert hd.kernal_mock.files[b"T"] == b"the old file"


def test_save_non_string_name_raises_type_err(hd):
    _eval_panics_with(hd, "SAVE(42, 1)", ERR_TYPE)


def test_save_empty_name_raises_type_err(hd):
    _eval_panics_with(hd, 'SAVE("", 1)', ERR_TYPE)


def test_save_oversized_name_raises_type_err(hd):
    _eval_panics_with(hd, 'SAVE("0123456789ABCDEFG", 1)', ERR_TYPE)
    assert hd.kernal_mock.files == {}


def test_save_bad_name_is_found_before_any_work(hd):
    """The name is checked first: no work list for a SAVE that cannot be."""
    assert _count_calls_panic(hd, 'SAVE("", [1,2,3])\n', "_dk_seed") == 0


# ---------------------------------------------------------------------------
# LOAD: round trips.
# ---------------------------------------------------------------------------


def _eval(h, source: str) -> int:
    """Evaluate Admiral source, return RV decoded as int."""
    payload = list(source.encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    h.call("parser_eval", max_steps=2_000_000)
    return _read_int(h, h.read_word(RV))


def _read_str_payload(h, handle_addr: int) -> bytes:
    obj = h.read_word(handle_addr + H_PTR)
    length = h.read_word(obj + O_LEN)
    return bytes(h.read_bytes(obj + O_HEADER, length))


def _eval_str(h, source: str) -> bytes:
    payload = list(source.encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    h.call("parser_eval", max_steps=2_000_000)
    return _read_str_payload(h, h.read_word(RV))


def _eval_handle(h, source: str) -> int:
    payload = list(source.encode("ascii"))
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    h.call("parser_eval", max_steps=2_000_000)
    return h.read_word(RV)


def test_load_round_trip_int(hd):
    """save 42 to disk, load it back, expect 42."""
    assert _eval(hd, 'SAVE("F", 42)\nLOAD("F")') == 42


def test_load_round_trip_negative_int(hd):
    """Negative ints round-trip: 2's complement bytes preserved."""
    assert _eval(hd, 'SAVE("F", -7)\nLOAD("F")') == -7


def test_load_round_trip_string(hd):
    assert _eval_str(hd, 'SAVE("F", "hello")\nLOAD("F")') == b"hello"


def test_load_round_trip_empty_string(hd):
    assert _eval_str(hd, 'SAVE("F", "")\nLOAD("F")') == b""


def test_load_round_trip_string_with_escape(hd):
    """Regression: strings containing escape sequences used to gain a trailing
    NUL on SAVE/LOAD. The lexer over-allocates STR literals to the source
    span size (counting `\\n` as 2 source bytes) and patches O_LEN down to
    the post-decode count; SAVE was streaming H_SIZE - O_HEADER bytes (the
    allocated size) instead of O_LEN, dragging the slack byte into the
    saved record."""
    # `\\n` is one backslash + n in the Admiral source we feed in — the
    # lexer decodes that to a LF byte ($0A). The outer `\n` (no raw r prefix)
    # is a real LF separating two Admiral statements.
    assert _eval_str(hd, 'SAVE("F", "a\\Nb")\nLOAD("F")') == b"a\nb"
    assert _eval_str(hd, 'SAVE("F", "x\\N\\N\\\\")\nLOAD("F")') == b"x\n\n\\"


def test_load_round_trip_bool(hd):
    """True/False round-trip as TYPE_BOOL with the right payload byte."""
    h_true = _eval_handle(hd, 'SAVE("F", TRUE)\nLOAD("F")')
    assert hd.type_of(h_true) == 0x22  # TYPE_BOOL
    obj = hd.read_word(h_true + H_PTR)
    # Bool payload is a single byte: 1 = True, 0 = False.
    assert hd.mpu.memory[obj + O_HEADER] == 1

    h_false = _eval_handle(hd, 'SAVE("F", FALSE)\nLOAD("F")')
    assert hd.type_of(h_false) == 0x22
    obj = hd.read_word(h_false + H_PTR)
    assert hd.mpu.memory[obj + O_HEADER] == 0


def test_load_round_trip_none(hd):
    """None as the root: after load, identity must equal the global NONE."""
    handle = _eval_handle(hd, 'SAVE("F", NONE)\nLOAD("F")')
    # Verify it's TYPE_NONE.
    assert hd.type_of(handle) == 0x23  # TYPE_NONE


def test_load_round_trip_list_of_ints(hd):
    """Round-trip a flat list, verify length and elements."""
    src = 'SAVE("F", [10, 20, 30])\nX = LOAD("F")\nX[0] + X[1] + X[2]'
    assert _eval(hd, src) == 60


def test_load_preserves_list_length(hd):
    src = 'SAVE("F", [1, 2, 3, 4, 5])\nLEN(LOAD("F"))'
    assert _eval(hd, src) == 5


def test_load_round_trip_empty_list(hd):
    src = 'SAVE("F", [])\nLEN(LOAD("F"))'
    assert _eval(hd, src) == 0


def test_load_round_trip_tuple(hd):
    """Tuples re-materialize as tuples; verify len + element access."""
    src = 'SAVE("F", (7, 8))\nX = LOAD("F")\nX[0] + X[1]'
    assert _eval(hd, src) == 15


def test_load_round_trip_nested_list(hd):
    """Deserialize transitively rebuilds nested containers."""
    src = 'SAVE("F", [[1, 2], [3, 4, 5]])\nX = LOAD("F")\nX[0][1] + X[1][2]'
    assert _eval(hd, src) == 7  # 2 + 5


def test_load_shared_subobject_identity(hd):
    """The defining property of the (de)serializer pair: when the same handle
    appears twice in the source graph, save+load reproduces a graph where
    the two slots STILL reference the same handle. Tested via mutation:
    after load, mutating slot[0] is visible through slot[1] iff the two
    refer to the same object.

    NOTE: Admiral lists are shallow-cloneable; re-saving an `[x, x]` shape
    with our serializer's dedup is what makes this work."""
    src = (
        'A = [1]\n'
        'SAVE("F", [A, A])\n'
        'B = LOAD("F")\n'
        'B[0].APPEND(99)\n'
        'LEN(B[1])'
    )
    # If b[0] and b[1] are the same handle, b[1] also has 2 elements after
    # the append. If they're independent copies, b[1] still has 1.
    assert _eval(hd, src) == 2


def test_load_missing_file_raises_disk_err(hd):
    _eval_panics_with(hd, 'LOAD("MISSING")', ERR_DISK)


def test_load_non_string_name_raises_type_err(hd):
    _eval_panics_with(hd, "LOAD(42)", ERR_TYPE)


def test_load_empty_name_raises_type_err(hd):
    _eval_panics_with(hd, 'LOAD("")', ERR_TYPE)


def test_load_oversized_name_raises_type_err(hd):
    _eval_panics_with(hd, 'LOAD("0123456789ABCDEFG")', ERR_TYPE)


def test_save_load_16_char_name(hd):
    """What DIR lists, LOAD opens: a CBM name is up to 16 bytes."""
    assert _eval(hd, 'SAVE("0123456789ABCDEF", 42)\nLOAD("0123456789ABCDEF")') == 42
    assert list(hd.kernal_mock.files) == [b"0123456789ABCDEF"]
    assert out(hd, 'PRINT DIR()\n') == ["['0123456789ABCDEF':1]"]


# ---------------------------------------------------------------------------
# DIR.
# ---------------------------------------------------------------------------


def test_dir_empty_disk_returns_empty_dict(hd):
    handle = _eval_handle(hd, "DIR()")
    assert hd.type_of(handle) == 0x26  # TYPE_DICT
    obj = hd.read_word(handle + H_PTR)
    assert hd.read_word(obj + O_LEN) == 0


def test_dir_returns_one_entry_per_file(hd):
    hd.kernal_mock.add_file(b"FOO", b"x" * 10)
    hd.kernal_mock.add_file(b"BAR", b"y" * 300)  # 2 blocks
    assert _eval(hd, 'DIR()\nLEN(DIR())') == 2


def test_dir_block_count_is_int(hd):
    """A 300-byte file occupies ceil(300/254)=2 blocks (CBM math)."""
    hd.kernal_mock.add_file(b"BIG", b"y" * 300)
    assert _eval(hd, 'DIR()["BIG"]') == 2


def test_dir_small_file_one_block(hd):
    hd.kernal_mock.add_file(b"TINY", b"x")
    assert _eval(hd, 'DIR()["TINY"]') == 1


def test_dir_skips_disk_header_line(hd):
    """The `0 "DISK NAME" 01 2A` header is not a file — len() of dir()
    on a brand-new (formatted-but-empty) disk is 0, not 1."""
    hd.kernal_mock.disk_name = b"ADMIRAL"
    assert _eval(hd, 'LEN(DIR())') == 0


def test_dir_after_save_includes_saved_file(hd):
    """End-to-end: save a value, dir() must list the file we wrote."""
    src = (
        'SAVE("THING", [1, 2, 3])\n'
        'D = DIR()\n'
        'LEN(D)'
    )
    assert _eval(hd, src) == 1


def test_dir_does_not_corrupt_existing_data(hd):
    """dir() must not touch other files; load round-trip still works after."""
    src = (
        'SAVE("DATA", 42)\n'
        'DIR()\n'
        'LOAD("DATA")'
    )
    assert _eval(hd, src) == 42


# ---------------------------------------------------------------------------
# error_handler closes leaked channels.
# ---------------------------------------------------------------------------


def test_error_handler_closes_data_lfn_after_panic(hd):
    """Trigger a panic with lfn 2 open; verify the mock no longer has it
    in `_channels` afterward — proof error_handler ran disk_close_data."""
    # A root scope for the shell_run that error_handler ends in.
    hd.call("screen_init")
    hd.call("dict_alloc")
    scope = hd.read_word(RV)
    hd.write_word(0x42, scope)           # CURRENT_SCOPE
    hd.write_word(0x44, scope)           # ROOT_SCOPE
    hd.rs_push(scope)

    # Open lfn 2 ourselves (simulating a load/save mid-op leak).
    hd.kernal_mock.add_file(b"X", b"x")
    _open_r(hd, b"X")
    assert 2 in hd.kernal_mock._channels, "precondition: lfn 2 IS open"

    # Trigger a panic by storing an error code and jumping to error_handler.
    hd.mpu.memory[ERROR_CODE_ZP] = ERR_DISK
    hd.mpu.pc = hd.sym["error_handler"]
    shell_run = hd.sym["shell_run"]
    for _ in range(200_000):
        if hd.mpu.pc == shell_run:
            break
        if hd.kernal_mock.step_hook():
            continue
        hd.mpu.step()
    else:
        raise TimeoutError("error_handler did NOT reach shell_run")

    assert 2 not in hd.kernal_mock._channels, (
        "error_handler should have closed lfn 2"
    )
    assert 15 not in hd.kernal_mock._channels, (
        "error_handler should have closed lfn 15"
    )


def test_dir_names_up_to_16_and_listing_order(hd):
    hd.kernal_mock.add_file(b"ABCDEFGHIJKLMNOP", b"x")
    hd.kernal_mock.add_file(b"B", b"y" * 600)
    assert out(hd, 'PRINT DIR()\n') == ["['ABCDEFGHIJKLMNOP':1,'B':3]"]


# ---------------------------------------------------------------------------
# LOAD: streams that are wrong.
# ---------------------------------------------------------------------------

INT7 = bytes([SS_TYPE_INT, 7, 0, 0, 0])


@pytest.mark.parametrize("stream", [
    b"",                                                    # nothing at all
    bytes([0, 0]) + INT7,                                   # no terminator
    bytes([0, 0, 0]),                                       # REF 0, no record
    bytes([0, 0]) + INT7 + INT7 + b"\x00",                  # a record nothing refers to
    bytes([8, 0]) + INT7 + b"\x00",                         # REF 8 before a REF 0
    bytes([10, 0, 0]),                                      # REF past the list
    bytes([4, 0]) + INT7 + b"\x00",                         # FALSE, and a record no REF led to
    bytes([85, 0]) + INT7 + b"\x00",                        # a small INT, and such a record
    bytes([85, 0]),                                         # a small INT, no terminator
    bytes([85]),
    bytes([0, 0, SS_TYPE_LIST, 1, 0, 0, 0, 0]),             # a child without its record
    bytes([0, 0, SS_TYPE_LIST, 1, 0, 10, 0, 0]),            # a child REF past the list
    bytes([0, 0, SS_TYPE_BOOL, 1, 0, 1, 0]),                # the singletons are REFs,
    bytes([0, 0, SS_TYPE_NONE, 0, 0, 0]),                   # never records
    bytes([0, 0, 0x2B, 0, 0, 0]),                           # TYPE_SUB: internal
    bytes([0, 0, 0x1F, 0, 0, 0]),
    bytes([0, 0, SS_TYPE_LIST, 0, 0x80, 0]),                # 32768 children
    bytes([0, 0, SS_TYPE_STR, 5, 0]) + b"AB\x00",           # shorter than its LEN
])
def test_load_wrong_stream_is_disk_error(hd, stream):
    """Never a half-built object, never a hang: ERR_DISK, the channel closed."""
    hd.kernal_mock.files[b"T"] = stream
    assert err(hd, 'X=LOAD("T")\n') == ERR_DISK
    assert hd.kernal_mock._channels == {}


def test_load_hand_made_stream(hd):
    """The format, read: [x, x, NONE, TRUE, [x]] with x = "AB", children
    last to first, a 0 for a first REF."""
    stream = bytes([0, 0,
                    SS_TYPE_LIST, 5, 0,   0, 0,  6, 0,  2, 0,  0, 0,  12, 0,
                    SS_TYPE_LIST, 1, 0,   12, 0,
                    SS_TYPE_STR, 2, 0]) + b"AB" + b"\x00"
    hd.kernal_mock.files[b"T"] = stream
    assert out(hd, 'M=LOAD("T")\nPRINT M\nPRINT M[0] IS M[1], M[0] IS M[4][0], '
                   'M[2] IS NONE, M[3] IS TRUE\n') == [
        "['AB','AB',NONE,TRUE,['AB']]", "TRUE TRUE TRUE TRUE"]


@pytest.mark.parametrize("stream, want", [
    (bytes([171, 0, 0]), ["42 TRUE TRUE"]),                             # the object itself
    (bytes([0xFB, 0xFF, 0]), ["-2 TRUE FALSE"]),
    (bytes([3, 0, 0]), ["0 TRUE FALSE"]),
    # An INT record takes any value: the old format wrote every integer so.
    (bytes([0, 0]) + INT7 + b"\x00", ["7 TRUE FALSE"]),
    (bytes([0, 0, SS_TYPE_INT, 0xA0, 0x86, 1, 0, 0]), ["100000 TRUE FALSE"]),
])
def test_load_an_int_stream(hd, stream, want):
    hd.kernal_mock.files[b"T"] = stream
    assert out(hd, 'M=LOAD("T")\nPRINT M, TYPE(M)==TYPE(1), M==42\n') == want


def test_load_small_ints_in_a_hand_made_stream(hd):
    """[42, -1, 0, x, 8191, -8192] with x a record: the odd REFs are the
    values, children last to first."""
    stream = bytes([0, 0,
                    SS_TYPE_LIST, 6, 0,   0x03, 0x80,  0xFF, 0x7F,  0, 0,  3, 0,  0xFF, 0xFF,  171, 0,
                    SS_TYPE_INT, 0xA0, 0x86, 1, 0,
                    0])
    hd.kernal_mock.files[b"T"] = stream
    assert out(hd, 'M=LOAD("T")\nPRINT M\nPRINT M[0]+M[1], M[3]+M[4], M[0] IS 42\n') == [
        "[42,-1,0,100000,8191,-8192]", "41 108191 TRUE"]


def test_load_under_gc_pressure(hd):
    """Placeholders become objects while the collector runs: a graph that
    takes most of the heap, loaded with little of it free."""
    src = ('L=[]\nFOR I=0 TO 199: L.APPEND([I,STR(I),(I,L)])\nSAVE("T",L)\n'
           'L=0\nX="A"*(MEM()-9000)\nM=LOAD("T")\n'
           'PRINT LEN(M),M[199][0],M[77][1],M[5][2][1] IS M\n')
    assert out(hd, src, max_steps=400_000_000) == ["200 199 77 TRUE"]


def test_save_load_float_and_code(hd):
    """A FLOAT record is its 5 bytes; CODE is LEN + bytes, as a string."""
    blob = _saved(hd, 'SAVE("FILE", [FLOAT(3), CODE("AB")])')
    root, records = resolve(blob)
    assert [r["TYPE"] for r in records] == [SS_TYPE_LIST, SS_TYPE_CODE, SS_TYPE_FLOAT]
    assert records[1]["data"].endswith(b"AB") and len(records[2]["data"]) == 5
    assert out(hd, 'M=LOAD("FILE")\nPRINT M[0]==3, TYPE(M[1])==TYPE(CODE("X")), LEN(M)\n') == [
        "TRUE TRUE 2"]


# ---------------------------------------------------------------------------
# A drive that is not there, or sends nothing.
# ---------------------------------------------------------------------------


@pytest.mark.parametrize("src", [
    'X=LOAD("T")\n', 'SAVE("T",[1,2])\n', "X=DIR()\n", 'RM("T")\n', "FORMAT()\n",
    'X=DOS("I0")\n', 'X=DOS("")\n',
])
def test_no_device_is_disk_error(hd, src):
    """OPEN / CHKIN / CHKOUT say "device not present" in C. Unheard, the
    KERNAL goes on with the keyboard as input and the screen as output."""
    hd.kernal_mock.files[b"T"] = bytes([0, 0]) + INT7 + b"\x00"
    hd.kernal_mock.device = 9                # the kernel still talks to 8
    chars = []
    hd.kernal_mock._do_chrin = lambda: chars.append("in")
    hd.kernal_mock._do_chrout = lambda: chars.append("out")
    assert err(hd, src) == ERR_DISK
    assert hd.mpu.memory[hd.sym["disk_status"]] == NO_DRIVE
    assert chars == []
    assert hd.mpu.memory[1] == MEM_NORMAL
    assert hd.kernal_mock.files[b"T"] == bytes([0, 0]) + INT7 + b"\x00"


@pytest.mark.parametrize("listing", [
    b"",                                     # no disk: 74,DRIVE NOT READY
    b"\x01\x04",
    b"\x01\x04\x01\x01\x00\x00\"ADM",       # cut in the first line
    b"\x01\x04\x01\x01\x00\x00\"ADMIRAL\" 01 2A\x00\x01\x01\x02",
])
def test_dir_cut_short_is_disk_error(hd, monkeypatch, listing):
    """The directory reader used not to look at the status byte: with no
    disk in the drive DIR() read the KERNAL's $0D for ever."""
    from conftest import _DirChan
    monkeypatch.setattr(_DirChan, "_build", lambda self, mock: listing)

    assert err(hd, "X=DIR()\n", max_steps=3_000_000) == ERR_DISK
    assert hd.kernal_mock._channels == {}


def test_dir_without_a_disk_tells_74(hd, monkeypatch):
    from conftest import _DirChan
    monkeypatch.setattr(_DirChan, "_build", lambda self, mock: b"")
    orig = hd.kernal_mock._do_open

    def open_():
        orig()
        if hd.kernal_mock._setlfs_sec != 15:
            hd.kernal_mock.last_dos_error = (74, b"DRIVE NOT READY", 0, 0)
    hd.kernal_mock._do_open = open_
    assert err(hd, "X=DIR()\n", max_steps=3_000_000) == ERR_DISK
    assert hd.mpu.memory[hd.sym["disk_status"]] == 74


def test_load_missing_file_tells_62(hd):
    assert err(hd, 'X=LOAD("NOPE")\n') == ERR_DISK
    assert hd.mpu.memory[hd.sym["disk_status"]] == 62
