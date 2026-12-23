#!/usr/bin/env python3
# Build the kernel's static name tables: the keywords (lexer.asm), the builtin
# functions and one method table per type (builtins.asm, parser.asm). All are
# scanned by one routine, `name_scan` (builtins.asm).
#
# A table is a set of BUCKETS, one per first letter. A bucket is a run of
# records ended by a 0:
#
#       .byte len, <chars 1 .. len-1>, <payload>
#
# The first letter chose the bucket, so it is not stored: the length byte
# sits in its place, record[y] lines up with name[y] for y = 1 .. len-1 and
# the payload starts at record[len]. A record is skipped with one add
# (len + payload size).
#
#   keywords   payload = the token kind (1 byte). `kw_idx`: one byte per
#              letter, the bucket's offset from kw_idx; 0 = no keyword starts
#              with that letter.
#   builtins   payload = >impl, <impl (the high byte first: it is never 0, so
#              it doubles as the hit flag). `builtin_idx_lo/hi`: the bucket's
#              address per letter; high byte 0 = none.
#   methods    three small tables without an index: one bucket each, holding
#              the WHOLE name behind a length byte of len + 1. The caller
#              passes name - 1 and len + 1, and the same compare loop fits.
#
# Records keep the order of the lists below inside their bucket, and a hit
# ends the scan: put the common names first. (A miss walks its whole bucket
# whatever the order.)
#
# History: this replaced a length-sorted flat table (a builtin miss walked
# every shorter name: ~1 700 cycles for a 4-letter user function), which had
# replaced a ternary search tree (870 B) — hence the file names. See
# PLANS/name-lookup.md.
#
# Usage: build_tst.py <output.asm>

from __future__ import annotations

import sys
from pathlib import Path

# (source text, token-kind constant of defs.asm).
KEYWORDS = [
    ("IF",       "TK_IF"),
    ("IN",       "TK_IN"),
    ("RETURN",   "TK_RETURN"),
    ("PRINT",    "TK_PRINT"),
    ("AND",      "TK_AND"),
    ("OR",       "TK_OR"),
    ("NONE",     "TK_NONE_KW"),
    ("NOT",      "TK_NOT"),
    ("FOR",      "TK_FOR"),
    ("WHILE",    "TK_WHILE"),
    ("ELSE",     "TK_ELSE"),
    ("ELIF",     "TK_ELIF"),
    ("IS",       "TK_IS"),
    ("TRUE",     "TK_TRUE"),
    ("FALSE",    "TK_FALSE"),
    ("PASS",     "TK_PASS"),
    ("BREAK",    "TK_BREAK"),
    ("CONTINUE", "TK_CONTINUE"),
    ("DEL",      "TK_DEL"),
    ("IMPORT",   "TK_IMPORT"),
    ("CLS",      "TK_CLS"),
    ("TRY",      "TK_TRY"),
    ("EXCEPT",   "TK_EXCEPT"),
    ("FINALLY",  "TK_FINALLY"),
    ("RAISE",    "TK_RAISE"),
]

# (admiral-source name, kickass impl label).
BUILTINS = [
    ("LEN",     "builtin_len"),
    ("RANGE",   "builtin_range"),
    ("CHR",     "builtin_chr"),
    ("ORD",     "builtin_ord"),
    ("STR",     "builtin_str"),
    ("INT",     "builtin_int"),
    ("LOAD",    "builtin_load"),
    ("ABS",     "builtin_abs"),
    ("TYPE",    "builtin_type"),
    ("FLOAT",   "builtin_float"),
    ("BOOL",    "builtin_bool"),
    ("INPUT",   "builtin_input"),
    ("RND",     "builtin_rnd"),
    ("PEEK",    "builtin_peek"),
    ("POKE",    "builtin_poke"),
    ("KEY",     "builtin_key"),
    ("GETC",    "builtin_getc"),
    ("HEX",     "builtin_hex"),
    ("REPR",    "builtin_repr"),
    ("CMP",     "builtin_cmp"),
    ("ID",      "builtin_id"),
    ("MEM",     "builtin_mem"),
    ("GLOBALS", "builtin_globals"),
    ("LOCALS",  "builtin_locals"),
    ("CODE",    "builtin_code"),
    ("BITMAP",  "builtin_bitmap"),
    ("CURSOR",  "builtin_cursor"),
    ("FORMAT",  "builtin_format"),
    ("WSET",    "builtin_wset"),
    ("WGET",    "builtin_wget"),
    ("EXEC",    "builtin_exec"),
    ("SAVE",    "builtin_save"),
    ("DIR",     "builtin_dir"),
    ("RM",      "builtin_rm"),
    ("SPAWN",   "builtin_spawn"),
    ("YIELD",   "builtin_yield"),
    ("SEND",    "builtin_send"),
    ("RECV",    "builtin_recv"),
    ("SLEEP",   "builtin_sleep"),
    ("KILL",    "builtin_kill"),
    ("TASKS",   "builtin_tasks"),
    ("EXIT",    "builtin_exit"),
    ("CONSOLE", "builtin_console"),
    ("SIN",     "builtin_sin"),
    ("COS",     "builtin_cos"),
    ("SQRT",    "builtin_sqrt"),
    ("EXP",     "builtin_exp"),
    ("LOG",     "builtin_log"),
    ("TAN",     "builtin_tan"),
    ("ATAN",    "builtin_atan"),
]

# Methods, per receiver type. A tuple has no methods.
METHODS = {
    "str_methods": [
        ("UPPER",      "builtin_str_upper"),
        ("LOWER",      "builtin_str_lower"),
        ("FIND",       "builtin_str_find"),
        ("SPLIT",      "builtin_str_split"),
        ("REPLACE",    "builtin_str_replace"),
        ("JOIN",       "builtin_str_join"),
        ("STARTSWITH", "builtin_str_startswith"),
        ("ENDSWITH",   "builtin_str_endswith"),
        ("ISALPHA",    "builtin_str_isalpha"),
        ("ISDIGIT",    "builtin_str_isdigit"),
    ],
    "list_methods": [
        ("APPEND", "builtin_list_append"),
        ("POP",    "builtin_list_pop"),
        ("INSERT", "builtin_list_insert"),
    ],
    "dict_methods": [
        ("KEYS",   "builtin_dict_keys"),
        ("VALUES", "builtin_dict_values"),
        ("CREATE", "builtin_dict_create"),
    ],
}

LETTERS = "ABCDEFGHIJKLMNOPQRSTUVWXYZ"


def fmt_chars(text: str) -> list[str]:
    # Hex literals: KickAssembler's char literals are screen codes. The names
    # are PETSCII / ASCII uppercase ($41-$5A): what an unshifted C64 keyboard
    # types and what the disk text uses.
    return [f"${ord(c):02X}" for c in text]


def buckets(table: list[tuple[str, str]]) -> dict[str, list[tuple[str, str]]]:
    """The table by first letter, list order kept inside a bucket."""
    out: dict[str, list[tuple[str, str]]] = {}
    for name, value in table:
        out.setdefault(name[0], []).append((name, value))
    return out


def letters_used(bk: dict[str, list]) -> str:
    """A .. the last letter that has a bucket: the index covers these."""
    return LETTERS[: LETTERS.index(max(bk)) + 1]


def record(length: int, chars: str, payload: list[str], comment: str) -> str:
    return "    .byte " + ", ".join([str(length)] + fmt_chars(chars) + payload) + f"   // {comment}"


def scan(bucket: list[tuple[str, str]], name: str, start: int) -> str | None:
    """Reference walk mirroring name_scan: the length, then chars start .. end."""
    for entry, value in bucket:
        if len(entry) == len(name) and entry[start:] == name[start:]:
            return value
    return None


def lookup(table: list[tuple[str, str]], name: str) -> str | None:
    """An indexed table (keywords, builtins): first letter, then the bucket."""
    if not name:
        return None
    return scan(buckets(table).get(name[0], []), name, 1)


def check(what: str, table: list[tuple[str, str]], indexed: bool) -> None:
    seen = set()
    for name, value in table:
        if name in seen:
            raise SystemExit(f"{what}: duplicate name {name!r}")
        seen.add(name)
        # The scan keeps a length + 1 in a byte for the method tables, and the
        # first letter picks the bucket of an indexed table.
        if not 1 <= len(name) <= 254 or not all(0 < ord(c) < 0x80 for c in name):
            raise SystemExit(f"{what}: bad name {name!r}")
        if indexed and name[0] not in LETTERS:
            raise SystemExit(f"{what}: {name!r} must start with A-Z")
        got = lookup(table, name) if indexed else scan(table, name, 0)
        if got != value:
            raise SystemExit(f"{what}: self-check failed: {name!r} -> {got}")
    for name, _ in table:
        for miss in ("", name[:-1], name + "S", name[1:], "Z" + name[1:], name[:-1] + "@"):
            if miss in seen:
                continue
            if (lookup(table, miss) if indexed else scan(table, miss, 0)) is not None:
                raise SystemExit(f"{what}: self-check failed: {miss!r} should miss")


def emit_keywords(lines: list[str]) -> int:
    bk = buckets(KEYWORDS)
    used = letters_used(bk)
    size = len(used) + sum(len(n) + 1 for n, _ in KEYWORDS) + len(bk)
    lines += [
        f"// Keywords: {len(KEYWORDS)} names, {size} bytes. kw_idx[letter - 'A'] = the bucket's",
        "// offset from kw_idx (0 = none); the lexer takes the index length from",
        "// kw_tab - kw_idx.",
        "kw_idx:",
        "    .byte " + ", ".join(f"kw_{c} - kw_idx" if c in bk else "0" for c in used),
        "kw_tab:",
    ]
    for c in used:
        if c not in bk:
            continue
        lines.append(f"kw_{c}:")
        for name, kind in bk[c]:
            lines.append(record(len(name), name[1:], [kind], name))
        lines.append("    .byte 0")
    lines += [
        "kw_end:",
        '.errorif kw_end - kw_idx > 256, "kw_idx holds 8-bit offsets"',
        "",
    ]
    return size


def emit_builtins(lines: list[str]) -> int:
    bk = buckets(BUILTINS)
    used = letters_used(bk)
    size = 2 * len(used) + sum(len(n) + 2 for n, _ in BUILTINS) + len(bk)
    lines += [
        f"// Builtins: {len(BUILTINS)} names, {size} bytes. builtin_idx_lo/hi[letter - 'A'] =",
        "// the bucket's address (high byte 0 = none); builtin_lookup takes the index",
        "// length from builtin_idx_hi - builtin_idx_lo.",
        "builtin_idx_lo:",
        "    .byte " + ", ".join(f"<bi_{c}" if c in bk else "0" for c in used),
        "builtin_idx_hi:",
        "    .byte " + ", ".join(f">bi_{c}" if c in bk else "0" for c in used),
    ]
    for c in used:
        if c not in bk:
            continue
        lines.append(f"bi_{c}:")
        for name, label in bk[c]:
            lines.append(record(len(name), name[1:], [f">{label}", f"<{label}"], name))
        lines.append("    .byte 0")
    lines.append("")
    return size


def emit_methods(lines: list[str]) -> int:
    total = 0
    for tab, methods in METHODS.items():
        size = sum(len(n) + 3 for n, _ in methods) + 1
        total += size
        lines += [f"// {len(methods)} names, {size} bytes: one bucket, whole names, length byte = len + 1.",
                  f"{tab}:"]
        for name, label in methods:
            lines.append(record(len(name) + 1, name, [f">{label}", f"<{label}"], name))
        lines += ["    .byte 0", ""]
    return total


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: build_tst.py <output.asm>", file=sys.stderr)
        return 2
    out_path = Path(sys.argv[1])

    check("keywords", KEYWORDS, True)
    check("builtins", BUILTINS, True)
    for tab, methods in METHODS.items():
        check(tab, methods, False)

    lines = [
        "// Auto-generated by tools/build_tst.py — do not edit by hand.",
        "// Name tables for name_scan (builtins.asm). A record is",
        "//     .byte len, chars 1 .. len-1, payload",
        "// in the bucket of its first letter; a 0 ends a bucket.",
        "",
    ]
    sizes = (emit_keywords(lines), emit_builtins(lines), emit_methods(lines))
    out_path.write_text("\n".join(lines))
    print(f"build_tst.py: wrote {out_path} (keywords {sizes[0]}, builtins {sizes[1]}, "
          f"methods {sizes[2]} bytes)", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
