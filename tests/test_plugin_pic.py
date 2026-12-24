"""PIC plugin runtime (src/plugin_rt.asm) and the build tool's checks.

Trampoline tests poke a hand-assembled blob into RAM behind a fake TYPE_CODE
handle and run it through SYS_LENTER / SYS_LCALL / SYS_LJMP / SYS_LJMP_AX /
SYS_GATE. The key property under test: nothing is pinned — the blob is MOVED
while it is suspended inside a gated kernel call, and execution must resume
in the new copy. The build-tool tests feed tools/build_plugin.py sources with
a leaked absolute reference / a bare jsr to an allocating slot and expect a
hard error naming the offending site.
"""

import pathlib
import re
import subprocess
import sys
import tempfile

import pytest

ROOT = pathlib.Path(__file__).resolve().parent.parent

BLOB = 0xC000
OUT = 0xC100          # result cells written by the blob
HANDLE = 0xC1F0       # fake 8-byte TYPE_CODE handle: H_PTR = payload - O_HEADER
LH, SB, W0 = 0x0C, 0x08, 0x10


def _sys(name: str) -> int:
    text = (ROOT / "src" / "sys.inc").read_text()
    tab = int(re.search(r"\.const SYS_TAB\s*=\s*\$([0-9A-F]+)", text).group(1), 16)
    slot = int(re.search(rf"\.const {name}\s*=\s*SYS_TAB \+ 3\*(\d+)", text).group(1))
    return tab + 3 * slot


def _word(v: int) -> list[int]:
    return [v & 0xFF, (v >> 8) & 0xFF]


def _jsr(addr: int) -> list[int]:
    return [0x20, *_word(addr)]


def _jmp(addr: int) -> list[int]:
    return [0x4C, *_word(addr)]


def _build_blob() -> tuple[list[int], dict[str, int]]:
    """Hand-assemble the test blob (relative to its own start)."""
    lenter, lcall, ljmp, ljmp_ax, gate = (_sys(n) for n in
        ("SYS_LENTER", "SYS_LCALL", "SYS_LJMP", "SYS_LJMP_AX", "SYS_GATE"))
    code: list[int] = []
    labels: dict[str, int] = {}
    fix: list[tuple[int, str]] = []

    def emit(*bs: int) -> None:
        code.extend(bs)

    def lab(n: str) -> None:
        labels[n] = len(code)

    def rel_word(n: str) -> None:
        fix.append((len(code), n))
        emit(0, 0)

    emit(*_jsr(lenter))                          # +0 signature
    lab("entry")
    emit(0xA9, 0x11)                              # lda #$11
    emit(0xA2, 0x22)                              # ldx #$22
    emit(0xA0, 0x33)                              # ldy #$33
    emit(0x38)                                    # sec
    emit(*_jsr(lcall)); rel_word("sub")           # lcall(sub): A X Y C reach sub?
    emit(0x8D, *_word(OUT + 8))                   # sta OUT+8  (sub's A came back via lret)
    emit(0xBA, 0x8E, *_word(OUT + 4))             # tsx ; stx OUT+4 (SP before ljmp)
    emit(*_jsr(ljmp)); rel_word("tail")           # ljmp(tail)
    emit(0x00)                                    # brk — never reached
    lab("tail")
    emit(0xBA, 0x8E, *_word(OUT + 5))             # tsx ; stx OUT+5 (SP after ljmp)
    emit(0xA2, 0x00)                              # ldx #>off(tail2)  (patched below)
    emit(0xA9, 0x00)                              # lda #<off(tail2)
    emit(*_jmp(ljmp_ax))                          # jmp SYS_LJMP_AX
    emit(0x00)
    lab("tail2")
    emit(0xA5, LH, 0x8D, *_word(OUT + 6))         # lda LH   ; sta OUT+6
    emit(0xA5, LH + 1, 0x8D, *_word(OUT + 7))     # lda LH+1 ; sta OUT+7
    emit(0x18, 0x60)                              # clc ; rts  (int return)
    lab("sub")
    emit(0x8D, *_word(OUT + 0))                   # sta OUT+0  (A as passed in)
    emit(0x8E, *_word(OUT + 1))                   # stx OUT+1
    emit(0x8C, *_word(OUT + 2))                   # sty OUT+2
    emit(0x08, 0x68, 0x8D, *_word(OUT + 3))       # php ; pla ; sta OUT+3 (P as passed in)
    emit(0xA9, 0x77, 0x85, W0)                    # lda #$77 ; sta W0
    emit(0xA9, 0x00, 0x85, W0 + 1)                # lda #0   ; sta W0+1
    emit(*_jsr(gate)); emit(*_word(_sys("SYS_RS_PUSH_W0")))   # scall(SYS_RS_PUSH_W0)
    emit(0xA9, 0x99, 0x18, 0x60)                  # lda #$99 ; clc ; rts → sys_lret

    for off, n in fix:
        code[off:off + 2] = _word(labels[n])
    t2 = labels["tail2"]
    i = labels["tail"] + 4
    assert code[i] == 0xA2 and code[i + 2] == 0xA9
    code[i + 1] = t2 >> 8
    code[i + 3] = t2 & 0xFF
    return code, labels


def _install(h, at: int) -> list[int]:
    code, _ = _build_blob()
    h.write_bytes(at, code)
    h.write_word(HANDLE, at - 2)              # H_PTR → object header; payload = +2
    h.write_word(LH, HANDLE)
    h.sym["pic_blob"] = at
    return code


def _run_moving(h, start: int, move_to: int | None, max_steps: int = 20_000) -> None:
    """Like Harness.call, but when PC first reaches rs_push_w0 (inside the
    gated kernel call) the blob is relocated to `move_to`, the old copy is
    wiped to BRKs and the handle's H_PTR is updated — exactly what a GC
    compaction does to a TYPE_CODE payload."""
    sentinel = 0xFFFE
    mpu = h.mpu
    mpu.memory[0x0100 + mpu.sp] = sentinel >> 8
    mpu.sp = (mpu.sp - 1) & 0xFF
    mpu.memory[0x0100 + mpu.sp] = sentinel & 0xFF
    mpu.sp = (mpu.sp - 1) & 0xFF
    mpu.pc = start
    hook = h.sym["rs_push_w0"]
    moved = move_to is None
    for _ in range(max_steps):
        if mpu.pc == sentinel + 1:
            return
        if mpu.pc == h.sym["error_handler"]:
            raise AssertionError("blob panicked")
        if not moved and mpu.pc == hook:
            code = h.read_bytes(start, 0x60)
            h.write_bytes(move_to, code)
            h.write_bytes(start, [0] * 0x60)      # old copy → BRK soup
            h.write_word(HANDLE, move_to - 2)
            moved = True
        mpu.step()
    raise TimeoutError(f"blob did not return (pc=${mpu.pc:04X})")


def _check_results(h, final_base: int, sp_before: int) -> None:
    assert h.mpu.sp == sp_before                    # lenter/lcall/lret/ljmp/gate balanced
    out = h.read_bytes(OUT, 9)
    assert out[0:3] == [0x11, 0x22, 0x33]           # A X Y reach the lcall target
    assert out[3] & 0x01 == 1                       # carry reaches the lcall target
    assert out[8] == 0x99                           # callee's A came back through sys_lret
    assert out[4] == out[5]                         # ljmp dropped exactly its return addr
    assert out[6] | (out[7] << 8) == HANDLE         # LH untouched by the trampolines
    assert h.rs_peek() == 0x0077                    # the gated SYS_RS_PUSH_W0 ran
    assert h.read_word(W0) in (0x0077, final_base + 3)  # W0 = entry at lenter, then sub's


def test_trampolines_registers_flags_and_stack(h):
    _install(h, BLOB)
    sp = h.mpu.sp
    _run_moving(h, BLOB, move_to=None)
    _check_results(h, BLOB, sp)


def test_lenter_sets_w0_to_entry(h):
    """CODE() blobs rely on W0 = their own first byte."""
    code, _ = _build_blob()
    # A blob that just records W0 and returns.
    probe = [*_jsr(_sys("SYS_LENTER")), 0xA5, W0, 0x8D, *_word(OUT), 0xA5, W0 + 1,
             0x8D, *_word(OUT + 1), 0x18, 0x60]
    h.write_bytes(BLOB, probe)
    h.write_word(HANDLE, BLOB - 2)
    h.write_word(LH, HANDLE)
    h.sym["pic_probe"] = BLOB
    h.call("pic_probe", max_steps=1_000)
    assert h.read_word(OUT) == BLOB + 3


def test_payload_moves_during_gated_call(h):
    """Nothing is pinned: relocate the executing blob while it sits inside
    SYS_RS_PUSH_W0 (entered via SYS_GATE). sys_lret must return into the NEW
    copy, and the subsequent lcall-return / ljmp / ljmp_ax must all resolve
    there too. The old copy is zeroed, so any stale address executes BRK."""
    _install(h, BLOB)
    sp = h.mpu.sp
    new = 0xC800
    _run_moving(h, BLOB, move_to=new)
    _check_results(h, new, sp)
    assert h.read_word(HANDLE) == new - 2


# --- the trampolines in detail (2026-12: no byte moves on the HW stack; the
# --- registers wait in zero page, the return address is rewritten in place) --

PIC_CELLS = {0x51, 0x52, 0x57, 0x58, 0x59, 0x5A, 0x5B}   # PIC_TGT, PIC_A..PIC_LO
FLAGS = 0xC3                                             # N V Z C


def _place(h, at: int, code: list[int]) -> None:
    h.write_bytes(at, code)
    h.write_word(HANDLE, at - 2)
    h.write_word(LH, HANDLE)


def _cycles(h, start: int, stop: int, a: int = 0, x: int = 0, y: int = 0,
            max_steps: int = 5_000) -> int:
    m = h.mpu
    m.pc, m.a, m.x, m.y = start, a, x, y
    c0 = m.processorCycles
    for _ in range(max_steps):
        if m.pc == stop:
            return m.processorCycles - c0
        m.step()
    raise TimeoutError(f"pc=${m.pc:04X}")


def _flag_blob(p_in: int, p_out: int) -> tuple[list[int], int]:
    """lcall(sub) and ljmp(tail) with every flag and register checked on both
    sides of each. Returns the code and the offset of its last byte (a nop)."""
    c: list[int] = []
    fix: list[tuple[int, str]] = []
    lab: dict[str, int] = {}

    def setp(p: int, a: int, x: int, y: int) -> None:
        c.extend([0xA9, p, 0x48,                 # lda #p ; pha
                  0xA9, a, 0xA2, x, 0xA0, y,     # lda #a ; ldx #x ; ldy #y
                  0x28])                         # plp

    def snap(at: int) -> None:                   # P A X Y → OUT+at .. at+3
        c.extend([0x08, 0x8D, *_word(OUT + at + 1), 0x8E, *_word(OUT + at + 2),
                  0x8C, *_word(OUT + at + 3), 0x68, 0x8D, *_word(OUT + at)])

    def rel(n: str) -> None:
        fix.append((len(c), n))
        c.extend([0, 0])

    setp(p_in, 0x11, 0x22, 0x33)
    c.extend(_jsr(_sys("SYS_LCALL"))); rel("sub")
    snap(4)                                      # what came back
    setp(p_in, 0x44, 0x55, 0x66)
    c.extend(_jsr(_sys("SYS_LJMP"))); rel("tail")
    c.append(0x00)
    lab["sub"] = len(c)
    snap(0)                                      # what the callee got
    setp(p_out, 0x77, 0x88, 0x99)
    c.append(0x60)                               # rts → sys_lret
    lab["tail"] = len(c)
    snap(8)                                      # what the jump target got
    lab["end"] = len(c)
    c.append(0xEA)
    for off, n in fix:
        c[off:off + 2] = _word(lab[n])
    return c, lab["end"]


@pytest.mark.parametrize("p_in,p_out", [(FLAGS, 0x00), (0x00, FLAGS), (0x81, 0x42)])
def test_lcall_and_ljmp_keep_every_flag_and_register(h, p_in, p_out):
    code, end = _flag_blob(p_in, p_out)
    _place(h, BLOB, code)
    sp = h.mpu.sp
    _cycles(h, BLOB, BLOB + end)
    out = h.read_bytes(OUT, 12)
    assert out[0] & FLAGS == p_in and out[1:4] == [0x11, 0x22, 0x33]      # into the callee
    assert out[4] & FLAGS == p_out and out[5:8] == [0x77, 0x88, 0x99]     # back from it
    assert out[8] & FLAGS == p_in and out[9:12] == [0x44, 0x55, 0x66]     # through ljmp
    assert h.mpu.sp == sp                        # nothing left, nothing taken


def test_trampolines_at_every_alignment(h):
    """The return address is incremented and rebased in place: run the blob
    with each call site on every side of a page boundary, and move it to
    another alignment while it is inside the gated call."""
    for i in range(0x40):
        at, new = 0xC2C0 + i, 0xC8FF - 3 * i
        h.write_bytes(OUT, [0] * 9)
        h.write_bytes(0xC2C0, [0] * 0x100)
        _install(h, at)
        sp = h.mpu.sp
        rsp = h.read_word(0x04)
        _run_moving(h, at, move_to=new)
        _check_results(h, new, sp)
        h.write_word(0x04, rsp)                  # (drop the word the blob pushed)


def test_trampolines_write_only_their_own_cells(h):
    """lcall + rts, ljmp and ljmp_ax touch no zero page but the PIC cells, and
    nothing on the HW stack is moved: the bytes above S are as they were."""
    code = [*_jsr(_sys("SYS_LCALL")), *_word(18), *_jsr(_sys("SYS_LJMP")), *_word(11),
            0x00, 0xA9, 19, 0xA2, 0, 0x4C, *_word(_sys("SYS_LJMP_AX")), 0x60, 0xEA]
    #        +0 lcall(18)  +5 ljmp(11)  +10 brk  +11 lda #19 ; ldx #0 ; jmp LJMP_AX
    #        +18 rts (the lcall target)  +19 nop (the end)
    assert code[18] == 0x60 and code[19] == 0xEA
    _place(h, BLOB, code)
    m = h.mpu
    m.sp = 0xF7
    h.write_bytes(0x01F8, [0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8])
    zp = h.read_bytes(0, 0x100)
    _cycles(h, BLOB, BLOB + 19)
    now = h.read_bytes(0, 0x100)
    assert [i for i in range(0x100) if now[i] != zp[i] and i not in PIC_CELLS] == []
    assert m.sp == 0xF7
    assert h.read_bytes(0x01F8, 8) == [0xA1, 0xA2, 0xA3, 0xA4, 0xA5, 0xA6, 0xA7, 0xA8]


def test_ljmp_ax_keeps_x(h):
    code = [0x4C, *_word(_sys("SYS_LJMP_AX")), 0x00, 0x00, 0xEA]
    _place(h, BLOB, code)
    _cycles(h, BLOB, BLOB + 5, a=5, x=0)
    assert h.mpu.x == 0
    # an offset past a page, the payload not page-aligned
    at = 0xC2F1
    h.write_bytes(at, [0x4C, *_word(_sys("SYS_LJMP_AX"))])
    h.mpu.memory[at + 0x1FE] = 0xEA
    h.write_word(HANDLE, at - 2)
    _cycles(h, at, at + 0x1FE, a=0xFE, x=0x01)
    assert h.mpu.x == 0x01


def test_trampoline_costs(h):
    """What pic.inc and EXTENSIONS.md promise (a plain jsr + rts is 12)."""
    _place(h, BLOB, [*_jsr(_sys("SYS_LCALL")), *_word(8), 0xEA, 0xEA, 0xEA, 0x60])
    assert _cycles(h, BLOB, BLOB + 5) <= 260                 # lcall + rts: 252
    _place(h, BLOB, [*_jsr(_sys("SYS_GATE")), *_word(_sys("SYS_TASK_CUR")), 0xEA])
    gated = _cycles(h, BLOB, BLOB + 5)
    _place(h, BLOB, [*_jsr(_sys("SYS_TASK_CUR")), 0xEA])
    assert gated - _cycles(h, BLOB, BLOB + 3) <= 250         # the gate: 240
    _place(h, BLOB, [*_jsr(_sys("SYS_LJMP")), *_word(8), 0, 0, 0, 0xEA])
    assert _cycles(h, BLOB, BLOB + 8) <= 135                 # ljmp: 130
    _place(h, BLOB, [0x4C, *_word(_sys("SYS_LJMP_AX")), 0, 0, 0xEA])
    assert _cycles(h, BLOB, BLOB + 5, a=5) <= 45             # ljmp_ax: 42


def test_dispatcher_restores_caller_lh_and_sb(hd):
    """A plugin call from inside another plugin must leave LH/SB untouched."""
    r = subprocess.run(
        [sys.executable, str(ROOT / "tools" / "build_plugin.py"),
         str(ROOT / "plugins" / "sort.asm"), str(ROOT / "build" / "plugin_sort.bin")],
        cwd=ROOT, capture_output=True, text=True)
    assert r.returncode == 0, r.stdout + r.stderr
    hd.kernal_mock.files[b"SORT"] = (ROOT / "build" / "plugin_sort.bin").read_bytes()
    from test_str import place_str
    src = 'S = LOAD("SORT")\nS("cba")'
    handle = place_str(hd, hd.scratch, list(src.encode("ascii")))
    hd.write_word(LH, 0x1234)             # pretend an outer plugin is running
    hd.write_word(SB, 0x5678)
    hd.rs_push(handle)
    hd.call("parser_eval", max_steps=5_000_000)
    assert hd.read_word(LH) == 0x1234
    assert hd.read_word(SB) == 0x5678


# --- build tool: the PIC verifier and the GATE lint ---------------------------

V3_HEAD = """
#import "defs.asm"
#import "sys.inc"
#import "pic.inc"
.var pbase = $1000
.if (cmdLineVars.containsKey("base")) .eval pbase = cmdLineVars.get("base").asNumber()
* = pbase "Plugin"
lib_base:
    jsr SYS_LENTER
entry:
"""


def _build(src_text: str) -> subprocess.CompletedProcess:
    with tempfile.TemporaryDirectory() as td:
        src = pathlib.Path(td) / "leaky.asm"
        src.write_text(src_text)
        out = pathlib.Path(td) / "leaky.bin"
        return subprocess.run(
            [sys.executable, str(ROOT / "tools" / "build_plugin.py"),
             str(src), str(out), "--libdir", str(ROOT / "src")],
            cwd=ROOT, capture_output=True, text=True)


def test_pic_check_rejects_bare_jsr():
    r = _build(V3_HEAD + """
    jsr helper
    clc
    rts
helper:
    rts
""")
    assert r.returncode != 0
    assert "load-address-dependent" in r.stderr
    assert "entry+1" in r.stderr                 # the jsr operand sits at entry+1


def test_pic_check_rejects_lo_byte_immediate():
    r = _build(V3_HEAD + """
    lda #<table
    clc
    rts
table: .byte 1, 2, 3
""")
    assert r.returncode != 0
    assert "load-address-dependent" in r.stderr


def test_gate_lint_rejects_bare_jsr_to_allocating_slot():
    r = _build(V3_HEAD + """
    jsr SYS_STR_ALLOC
    clc
    rts
""")
    assert r.returncode != 0
    assert "scall(SYS_STR_ALLOC)" in r.stderr


def test_pic_check_accepts_macros():
    r = _build(V3_HEAD + """
    lcall(helper)
    lptr(table, W0)
    scall(SYS_STR_ALLOC)
    jsr SYS_RS_PUSH_RV
    ljmp(done)
helper:
    rts
done:
    clc
    rts
table: .byte 1, 2, 3
""")
    assert r.returncode == 0, r.stdout + r.stderr
    assert "PIC verified" in r.stdout


# --- retired slots ------------------------------------------------------------

RETIRED = {4: "SYS_POSTAMBLE_ARG0_RV", 8: "SYS_ARG_GET_RV", 37: "SYS_DICT_GET",
           42: "SYS_LIST_GET", 44: "SYS_LIST_LEN", 47: "SYS_FS_PUSH_AX"}


def test_retired_slots_keep_their_place_and_panic(h):
    """The routines behind these slots had no caller and are gone. The table is
    ABI, so the slot stays where it was — as a jump to panic_name — and
    sys.inc no longer names it: a plugin that asks for one fails to assemble."""
    text = (ROOT / "src" / "sys.inc").read_text()
    panic = h.sym["panic_name"]
    for slot, name in RETIRED.items():
        addr = 0x0820 + 3 * slot
        assert list(h.mpu.memory[addr:addr + 3]) == [0x4C, *_word(panic)], name
        assert not re.search(rf"\.const {name}\b", text), name
        assert not re.search(rf"SYS_TAB \+ 3\*{slot}\b", text), name
    assert _sys("SYS_CONSOLE") == 0x0820 + 3 * 50      # nothing has moved
