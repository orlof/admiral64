#!/usr/bin/env python3
"""Pack a .admiral file as a serialized Admiral OBJECT on disk.

The source must end with `RETURN <var>` returning the value to persist (a dict,
list, whatever). Runs the source through admiral.prg in py65 with a mocked
1541, calls SAVE on the result, and captures the on-disk bytes — the same
format LOAD will read back. Output is the binary record c1541 should add to
the .d64 image.

Usage:  pack_object.py <input.admiral> <output.bin> <save-name> [--code REC...]

The save-name is the filename Admiral uses for the SAVE call; it determines
both the on-disk record header and (downstream) the LOAD lookup key. Use the
same name the user will type into LOAD("...").

--code seeds extra records onto the pack-time disk before the source runs,
each under its file stem uppercased: `--code build/gfx/hires_plot.bin` makes
`LOAD("HIRES_PLOT")` resolve inside the source; `--code NAME=path`
names the record explicitly (any record stream, not only TYPE_CODE). This is how the graphics
libraries pull their TYPE_CODE primitives (plugins/gfx/*.asm, built by
tools/build_plugin.py) into the dict they SAVE — the primitives never ship
as separate disk files.
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))

from py65.devices.mpu6502 import MPU                       # noqa: E402
from conftest import (                                     # noqa: E402
    Harness, KernalDiskMock, _load_prg, _load_symbols, _install_parser_eval,
)


def pack(prg: Path, vs: Path, src: Path, save_name: str,
         extra_files: dict[bytes, bytes] | None = None) -> bytes:
    mpu = MPU()
    mpu.sp = 0xFF
    _load_prg(mpu, prg)
    syms = _load_symbols(vs)
    mock = KernalDiskMock(mpu)
    for name, contents in (extra_files or {}).items():
        mock.add_file(name, contents)
    h = Harness(mpu=mpu, sym=syms, kernal_mock=mock)
    h.call("_heap_apply")          # GFX_CONFIG=0 -> text heap ($FFF8 ceiling)
    h.call("alloc_init")
    h.call("task_boot0")           # task 0's block: FSP/FP/RSP
    h.call("rnd_init")
    h.call("task_init")
    _install_parser_eval(h)        # the kernel has no parser_eval: a RAM stub

    # The source defines and `RETURN`s a value: the object the file is to
    # hold. We strip the trailing `RETURN <var>` and substitute a SAVE call
    # that serializes the same var.
    source = src.read_text()
    m = re.search(r"\n\s*RETURN\s+(\w+)\s*\n?\s*\Z", source)
    if not m:
        sys.exit(f"{src}: must end with `RETURN <var>` (last 80 chars: {source[-80:]!r})")
    var = m.group(1)
    # Upper case, as pack_str_record.py stores a source: the function bodies
    # in the dict are strings the user will open in EDIT, where a lower-case
    # letter (a comment, an escape letter kept as text) is a graphics character.
    rewritten = (source[: m.start()] + f'\nSAVE("{save_name}", {var})\n').upper()

    payload = list(rewritten.encode("ascii"))
    handle = h.alloc_str(len(payload))
    h.write_bytes(h.read_word(handle) + 2, payload)
    h.rs_push(handle)
    # Big budget — eval has to assemble + SAVE the whole dict.
    h.call("parser_eval", max_steps=30_000_000)

    key = save_name.encode("ascii")
    if key not in mock.files:
        sys.exit(f"{src}: SAVE did not produce file {save_name!r} "
                 f"(disk has {list(mock.files)})")
    return mock.files[key]


def code_records(paths: list[str]) -> dict[bytes, bytes]:
    """{b"HIRES_PLOT": bytes, ...} from build/gfx/hires_plot.bin etc.
    `NAME=path` names the record explicitly."""
    out = {}
    for p in paths:
        name, _, path = p.rpartition("=")
        if not name:
            name = Path(path).stem
        out[name.upper().encode("ascii")] = Path(path).read_bytes()
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("src", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("name", help="SAVE name = the LOAD(...) key")
    ap.add_argument("--code", nargs="*", default=[], metavar="REC",
                    help="record files to seed onto the pack-time disk")
    args = ap.parse_args()
    out = pack(
        prg=ROOT / "build" / "admiral.prg",
        vs=ROOT / "build" / "admiral.vs",
        src=args.src,
        save_name=args.name,
        extra_files=code_records(args.code),
    )
    args.out.write_bytes(out)
    print(f"wrote {args.out} ({len(out)} bytes)")


if __name__ == "__main__":
    main()
