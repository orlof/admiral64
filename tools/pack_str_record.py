#!/usr/bin/env python3
"""Pack a text source file into Admiral's serialization stream as a single
TYPE_STR record, suitable for `LOAD("name")` to deserialize.

Stream layout (src/disk.asm, "Object-graph serialization"):
    REF   : 2 bytes — 0: the object saved is the next (here: the only) record
    TYPE  : 1 byte  — 0x21 = TYPE_STR
    LEN   : 2 bytes LE — payload length in bytes
    DATA  : LEN bytes — the string (PETSCII, $0D-separated lines)
    END   : 1 byte  — 0

ASCII LF ($0A) is translated to PETSCII CR ($0D) so the C64 lexer sees its
native line separator, and lower-case letters become upper case: uppercase
A-Z map 1:1 between ASCII and PETSCII in the default unshifted display mode,
while a-z ($61-$7A) show as graphics characters in EDIT. That covers the
escape letters too (a backslash-n is stored as backslash-N, which the lexer
reads the same) and the comments. Every other byte passes through unchanged.
"""

import sys
from pathlib import Path

TYPE_STR = 0x21


def petscii_source(text: bytes) -> bytes:
    """Source text as it is stored on the disk: CR line ends, no lower case."""
    return text.replace(b"\n", b"\r").upper()


def pack(text: bytes) -> bytes:
    payload = petscii_source(text)
    if len(payload) > 0xFFFF:
        sys.exit(f"payload too large: {len(payload)} bytes")
    out = bytearray()
    out += b"\x00\x00"                                 # REF: the next record
    out += bytes([TYPE_STR])                            # TYPE
    out += bytes([len(payload) & 0xFF, len(payload) >> 8])  # LEN
    out += payload                                      # DATA
    out += b"\x00"                                      # the end
    return bytes(out)


def main():
    if len(sys.argv) != 3:
        sys.exit(f"usage: {sys.argv[0]} <input.txt> <output.bin>")
    src = Path(sys.argv[1]).read_bytes()
    Path(sys.argv[2]).write_bytes(pack(src))


if __name__ == "__main__":
    main()
