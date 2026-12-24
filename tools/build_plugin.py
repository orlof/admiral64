#!/usr/bin/env python3
"""Build a TYPE_CODE plugin from plugins/*.asm and verify it is PIC.

Pipeline:
  1. Assemble the source at three bases with KickAssembler:
       A = $1000 (reference), B = $1100 (hi-byte delta), C = $1001 (lo delta).
  2. Diff the binaries. Every byte that depends on the load address is an
     absolute reference to the plugin's own bytes — forbidden. Each leak is
     reported with the nearest preceding label (from the symbol file) and
     the build fails. Internal control flow and data access must go through
     src/pic.inc (lcall/ljmp/bra/lptr, FS locals via SB). A bare `jsr` to a
     GATE-marked (allocating) slot is rejected too: use scall().
  3. The header must be `jsr SYS_LENTER` (payload+0): the signature the
     dispatcher probes. Entry is payload+3.
  4. Wrap the payload as a single TYPE_CODE record for LOAD("name"):
       REF 0x0000 (the next record), TYPE=0x2D, LEN (LE), payload, end 0x00
     (same stream framing as tools/pack_str_record.py).

Usage: build_plugin.py <src.asm> <out.bin> [--kickass JAR] [--libdir DIR]
"""

from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

TYPE_CODE = 0x2D
BASE_A = 0x1000
BASE_B = 0x1100  # +$0100 → every absolute ref's hi byte shifts by 1
BASE_C = 0x1001  # +$0001 → every absolute ref's lo byte shifts by 1


def gate_slots(libdir: Path) -> set[str]:
    """Names of GATE-marked (allocating) slots in sys.inc."""
    text = (libdir / "sys.inc").read_text()
    return set(re.findall(r"\.const (SYS_\w+)\s*=[^\n]*//[^\n]*\bGATE\b", text))


def check_gates(src: Path, gated: set[str]) -> None:
    """A bare `jsr` to an allocating slot would leave an absolute return
    address into the (movable) payload on the HW stack — demand scall()."""
    bad = []
    for n, line in enumerate(src.read_text().splitlines(), 1):
        code = line.split("//", 1)[0]
        m = re.search(r"\bjsr\s+(SYS_\w+)", code)
        if m and m.group(1) in gated:
            bad.append(f"  {src.name}:{n}: jsr {m.group(1)} → use scall({m.group(1)})")
    if bad:
        sys.exit("bare jsr to GATE-marked (allocating) slot(s):\n" + "\n".join(bad))


def sys_lenter(libdir: Path) -> int:
    """SYS_LENTER's absolute address, parsed from sys.inc so the signature
    check can't drift from the ABI."""
    text = (libdir / "sys.inc").read_text()
    tab = re.search(r"\.const SYS_TAB\s*=\s*\$([0-9A-Fa-f]+)", text)
    slot = re.search(r"\.const SYS_LENTER\s*=\s*SYS_TAB \+ 3\*(\d+)", text)
    if not (tab and slot):
        sys.exit("sys.inc: SYS_TAB / SYS_LENTER not found")
    return int(tab.group(1), 16) + 3 * int(slot.group(1))


def assemble(kickass: str, src: Path, base: int, libdir: Path, outdir: Path,
             symbols: bool = False) -> tuple[bytes, dict[int, str]]:
    out = outdir / f"plugin_{base:04x}.prg"
    cmd = [
        "java", "-jar", kickass,
        str(src),
        "-libdir", str(libdir),
        "-odir", str(outdir),
        "-o", str(out),
        f":base={base}",
    ]
    if symbols:
        cmd.append("-symbolfile")
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f"KickAssembler failed for base ${base:04X}:\n{r.stdout}{r.stderr}")
    data = out.read_bytes()
    load = data[0] | (data[1] << 8)
    if load != base:
        sys.exit(f"unexpected load address ${load:04X} (wanted ${base:04X})")
    syms: dict[int, str] = {}
    if symbols:
        symfile = outdir / (src.stem + ".sym")
        for line in symfile.read_text().splitlines():
            m = re.match(r"\.label\s+(\S+)\s*=\s*\$([0-9A-Fa-f]+)", line.strip())
            if m:
                addr = int(m.group(2), 16)
                if base <= addr < base + len(data) - 2:
                    syms.setdefault(addr - base, m.group(1))
    return data[2:], syms


def nearest_label(syms: dict[int, str], off: int) -> str:
    best = max((o for o in syms if o <= off), default=None)
    if best is None:
        return "?"
    return f"{syms[best]}+{off - best}"


def check_pic(a: bytes, b: bytes, c: bytes, syms: dict[int, str]) -> None:
    """Refuse any byte that depends on the load address."""
    if not (len(a) == len(b) == len(c)):
        sys.exit(f"binary sizes differ across bases: {len(a)}/{len(b)}/{len(c)} "
                 "— base-dependent .if/.fill in the source?")
    leaks = sorted({p for p in range(len(a)) if a[p] != b[p] or a[p] != c[p]})
    if leaks:
        lines = [f"plugin has {len(leaks)} load-address-dependent byte(s) — "
                 "use lcall()/ljmp()/bra()/lptr()/SB locals from pic.inc instead "
                 "of absolute refs:"]
        for p in leaks:
            lines.append(f"  offset ${p:04X} ({nearest_label(syms, p)}): "
                         f"${a[p]:02X} ${b[p]:02X} ${c[p]:02X} at bases A/B/C")
        sys.exit("\n".join(lines))


def check_header(a: bytes, lenter: int) -> None:
    if len(a) < 4 or a[0] != 0x20 or (a[1] | (a[2] << 8)) != lenter:
        sys.exit(f"payload must start with `jsr SYS_LENTER` (20 {lenter & 0xFF:02X} "
                 f"{lenter >> 8:02X}) followed by the entry point")


def pack_record(payload: bytes) -> bytes:
    if len(payload) > 0xFFFF:
        sys.exit(f"payload too large: {len(payload)}")
    # A one-record stream (src/disk.asm): REF 0 = "the next record", TYPE,
    # LEN, the bytes, the end.
    out = bytearray()
    out += b"\x00\x00"
    out.append(TYPE_CODE)
    out += bytes([len(payload) & 0xFF, len(payload) >> 8])
    out += payload
    out += b"\x00"
    return bytes(out)


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("src", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("--kickass",
                    default=os.path.expanduser("~/bin/KickAssembler/KickAss.jar"))
    ap.add_argument("--libdir", type=Path, default=Path("src"))
    args = ap.parse_args()

    with tempfile.TemporaryDirectory() as td:
        outdir = Path(td)
        a, syms = assemble(args.kickass, args.src, BASE_A, args.libdir, outdir,
                           symbols=True)
        b, _ = assemble(args.kickass, args.src, BASE_B, args.libdir, outdir)
        c, _ = assemble(args.kickass, args.src, BASE_C, args.libdir, outdir)

    check_header(a, sys_lenter(args.libdir))
    check_pic(a, b, c, syms)
    check_gates(args.src, gate_slots(args.libdir))

    args.out.write_bytes(pack_record(a))
    print(f"{args.src.name}: {len(a)} code bytes, PIC verified "
          f"→ {args.out} ({len(a)} payload)")


if __name__ == "__main__":
    main()
