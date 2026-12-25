"""End-to-end boot smoke test.

Runs the full `boot` routine up to its jump into `shell_main` and verifies
what it leaves: the banner in screen RAM, the vectors, the heap's floor. This
is the py65 half of the VICE ↔ py65 parity check: what py65 shows here should
visually match what VICE renders.
"""

from __future__ import annotations

from test_screen import SCREEN_BASE


from test_print import petscii_to_screen_code  # full PETSCII → screen-code lookup


def _expected_screen_codes(text: str) -> list[int]:
    return [petscii_to_screen_code(ord(c)) for c in text]


def test_boot_prints_banner(h):
    # The `h` fixture already ran the boot memory setup (_boot). Boot is
    # end-to-end so it will redo those (harmless) plus run screen_init and
    # print the banner. We direct-call boot and stop when PC reaches
    # boot_hang — which the harness detects as a no-progress loop via its
    # step cap, but we can also just run a fixed number of steps and
    # inspect memory.
    boot_addr = h.sym["boot"]
    stop_addr = h.sym["shell_main"]     # boot jumps into the shell runner

    # Arm the MPU at boot.
    h.mpu.pc = boot_addr
    # Step until we land at boot_hang's jmp or hit a cap.
    for _ in range(1_000_000):
        if h.mpu.pc == stop_addr:
            break
        h.mpu.step()
    else:
        raise TimeoutError("boot did NOT reach shell_main")

    expected = _expected_screen_codes("     **** COMMODORE 64 ADMIRAL ****")
    actual = [h.mpu.memory[SCREEN_BASE + i] for i in range(len(expected))]
    assert actual == expected, f"banner mismatch\nexpected: {expected}\nactual:   {actual}"

    # Line 2: "  64K RAM SYSTEM  " <heap-free-int> " HEAP BYTES FREE".
    # The middle integer's width depends on the heap layout (the harness
    # relocates the heap; production has ~23 KB → 5 digits), so we
    # check the prefix at col 0 and the suffix immediately after a digit run.
    line2 = bytes(h.mpu.memory[SCREEN_BASE + 40 : SCREEN_BASE + 80])
    prefix = bytes(_expected_screen_codes(" 64K RAM SYSTEM  "))
    suffix = bytes(_expected_screen_codes(" HEAP BYTES FREE"))
    assert line2.startswith(prefix), f"banner line 2 prefix wrong: {line2!r}"
    # After the prefix, scan past the digit screen-codes ($30..$39).
    i = len(prefix)
    digits = 0
    while i < 40 and 0x30 <= line2[i] <= 0x39:
        i += 1
        digits += 1
    assert digits >= 1, "banner line 2 has no heap-free digits"
    assert line2[i : i + len(suffix)] == suffix, (
        f"banner line 2 suffix wrong at col {i}: {line2!r}"
    )

    # After the two-line banner + println, cursor is at row 2, col 0.
    assert h.mpu.memory[0x33] == 2, "CURSOR row after banner should be 2"
    assert h.mpu.memory[0x34] == 0, "CURSOR col after banner should be 0"

    # Static cursor block painted at (2, 0).
    cursor_addr = SCREEN_BASE + 2 * 40 + 0
    assert h.mpu.memory[cursor_addr] == 0xA0, "static CURSOR NOT painted"


def test_boot_sets_border_and_bg_to_green_theme(h):
    boot_addr = h.sym["boot"]
    stop_addr = h.sym["shell_main"]     # boot jumps into the shell runner
    h.mpu.pc = boot_addr
    for _ in range(1_000_000):
        if h.mpu.pc == stop_addr:
            break
        h.mpu.step()
    assert h.mpu.memory[0xD020] == 0x0D, "border should be light green"
    assert h.mpu.memory[0xD021] == 0x05, "background should be dark green"
    # First character cell should have the light-green foreground color.
    assert h.mpu.memory[0xD800] == 0x0D


def _run_boot(h, entry="boot"):
    h.mpu.pc = h.sym[entry]
    stop = h.sym["shell_main"]
    for _ in range(1_000_000):
        if h.mpu.pc == stop:
            return
        h.mpu.step()
    raise TimeoutError("boot did NOT reach shell_main")


def test_boot_points_the_vectors(h):
    """Every interrupt has two ways in — the RAM vector when the KERNAL is
    banked out, the KERNAL's own vector in page 3 when it is mapped — and a
    BRK its own exit ($0316). There is no RESET vector to set: a reset maps
    the KERNAL ROM back in and the CPU reads the ROM's."""
    sym = h.sym
    h.write_word(0xFFFC, 0xBEEF)
    _run_boot(h)
    assert h.read_word(0xFFFE) == sym["irq_handler"]
    assert h.read_word(0x0314) == sym["irq_kernal"]
    assert h.read_word(0x0316) == sym["irq_brk"]
    assert h.read_word(0xFFFA) == h.read_word(0x0318) == sym["nmi_handler"]
    assert h.read_word(0x0300) == sym["fp_rom_error"]
    assert h.read_word(0xFFFC) == 0xBEEF
    assert h.mpu.memory[0x01] == 0x34                       # MEM_NORMAL
    assert not h.mpu.p & 0x04                               # interrupts on


def test_boot_banner_allocates_nothing(h):
    """The banner's texts are no string objects and its number no INT: the
    heap is untouched when the shell runner takes over, and the number is
    exactly what the heap has."""
    sym = h.sym
    _run_boot(h)
    next_handle, next_data = h.read_word(0x20), h.read_word(0x22)
    assert h.read_word(0x2B) == 0                           # RESERVED_HEAD: no object
    assert next_data == h.read_word(sym["HEAP_BASE"])
    free = next_handle - next_data
    line2 = bytes(h.mpu.memory[SCREEN_BASE + 40:SCREEN_BASE + 80])
    want = f" 64K RAM SYSTEM  {free} HEAP BYTES FREE"
    assert line2 == bytes(_expected_screen_codes(want.ljust(40)))
    for name in ("STR_BANNER", "STR_BANNER_2A", "STR_BANNER_2B", "print_str", "print_int"):
        assert name not in sym


def test_heap_starts_right_above_the_kernel(h):
    """No page rounding: the data floor is the first byte above the code, so
    a byte saved in the kernel is a byte of heap."""
    sym = h.sym
    _run_boot(h, "cold")
    assert sym["HEAP_BASE_DEFAULT"] == sym["kernel_end"]
    assert h.read_word(sym["HEAP_BASE"]) == sym["kernel_end"]
    # The 32 KB rule (admiral.asm), with what is left over it.
    assert 0xFFF8 - 6448 - sym["kernel_end"] >= 0x8000


def test_boot_clears_the_pause_flags(h):
    """PAUSE_BLOCKED / NMI_PAUSED are zero-page cells BASIC used before us:
    the boot zeroes them before interrupts come on (task_init)."""
    h.mpu.memory[0x49] = 0x7F                               # PAUSE_BLOCKED
    h.mpu.memory[0x4A] = 0x80                               # NMI_PAUSED
    _run_boot(h)
    assert h.mpu.memory[0x49] == 0 and h.mpu.memory[0x4A] == 0
