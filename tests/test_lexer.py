"""Tests for the lexer (Stage 7).

Each test places a source string in the heap (via place_str), pushes the
handle on RS, and calls lexer_init. Then it pulls tokens via lexer_next
and verifies LEX_TOKEN_KIND + the (start, end) span.

Token kind values are read from the assembly symbol table so tests stay
in sync with src/defs.asm renames.
"""

from __future__ import annotations

import pytest

from conftest import RV, TYPE_STR
from test_str import place_str, read_str


# ZP cells (must stay in sync with src/defs.asm).
LEX_SRC_HANDLE = 0x35
LEX_PTR = 0x37
LEX_END = 0x39
LEX_TOKEN_START = 0x3B
LEX_TOKEN_END = 0x3D
LEX_TOKEN_KIND = 0x3F
LEX_INDENT_TARGET = 0x40
LEX_INDENT_CURRENT = 0x41

# Token kinds (must stay in sync with src/defs.asm).
TK_EOF = 0x00
TK_NEWLINE = 0x01
TK_INDENT = 0x02
TK_DEDENT = 0x03
TK_INT = 0x04
TK_HEX = 0x05
TK_BIN = 0x06
TK_FLOAT_LIT = 0x07
TK_STR = 0x08
TK_NAME = 0x09
TK_LPAREN = 0x0A
TK_RPAREN = 0x0B
TK_LBRACK = 0x0C
TK_RBRACK = 0x0D
TK_COMMA = 0x0E
TK_COLON = 0x0F
TK_SEMICOLON = 0x10
TK_DOT = 0x11
TK_PLUS = 0x12
TK_MINUS = 0x13
TK_STAR = 0x14
TK_SLASH = 0x15
TK_DSLASH = 0x16
TK_PERCENT = 0x17
TK_POWER = 0x18
TK_LSHIFT = 0x19
TK_RSHIFT = 0x1A
TK_AMP = 0x1B
TK_BANG = 0x1C
TK_CARET = 0x1D
TK_LT = 0x1E
TK_LE = 0x1F
TK_GT = 0x20
TK_GE = 0x21
TK_EQ = 0x22
TK_NEQ = 0x23
TK_ASSIGN = 0x24
TK_PLUSEQ = 0x25
TK_MINUSEQ = 0x26
TK_STAREQ = 0x27
TK_SLASHEQ = 0x28
TK_DSLASHEQ = 0x29
TK_PERCENTEQ = 0x2A
TK_POWEREQ = 0x2B
TK_LSHIFTEQ = 0x2C
TK_RSHIFTEQ = 0x2D
TK_AMPEQ = 0x2E
TK_BANGEQ = 0x2F
TK_CARETEQ = 0x30
TK_IF = 0x41
TK_ELIF = 0x39
TK_ELSE = 0x3A
TK_WHILE = 0x42
TK_FOR = 0x43
TK_IN = 0x31
TK_BREAK = 0x44
TK_CONTINUE = 0x45
TK_PASS = 0x46
TK_RETURN = 0x47
TK_TRY = 0x3B
TK_EXCEPT = 0x3C
TK_FINALLY = 0x3D
TK_RAISE = 0x3E
TK_TO = 0x3F
TK_STEP = 0x40
TK_DEL = 0x48
TK_AND = 0x32
TK_OR = 0x33
TK_NOT = 0x35
TK_IS = 0x34
TK_TRUE = 0x36
TK_FALSE = 0x37
TK_NONE_KW = 0x38

ERR_LEX = 0x04


# --- helpers -----------------------------------------------------------------

def _place_source(h, text: str, addr: int | None = None) -> int:
    """Place a string source at addr (default: scratch); push handle on RS; return handle addr."""
    if addr is None:
        addr = h.scratch
    payload = list(text.encode("ascii"))
    handle = place_str(h, addr, payload)
    h.rs_push(handle)
    return handle


def _init_and_run(h, text: str):
    """Place source, init lexer (which lexes the first token)."""
    _place_source(h, text)
    h.call("lexer_init")


def _next(h):
    h.call("lexer_next")


def _kind(h) -> int:
    return h.mpu.memory[LEX_TOKEN_KIND]


def _span(h) -> bytes:
    start = h.read_word(LEX_TOKEN_START)
    end = h.read_word(LEX_TOKEN_END)
    return bytes(h.mpu.memory[start:end])


def _drive(h, text: str) -> list[tuple[int, bytes]]:
    """Init lexer on text, return list of (kind, span_bytes) including EOF."""
    _init_and_run(h, text)
    out = [(_kind(h), _span(h))]
    while out[-1][0] != TK_EOF:
        _next(h)
        out.append((_kind(h), _span(h)))
    return out


# --- A: char dispatch / single-char punctuation ------------------------------

@pytest.mark.parametrize("ch,kind", [
    ("(", TK_LPAREN), (")", TK_RPAREN),
    ("[", TK_LBRACK), ("]", TK_RBRACK),
    (",", TK_COMMA), (":", TK_COLON), (";", TK_SEMICOLON),
])
def test_punct_single(h, ch, kind):
    toks = _drive(h, ch)
    assert toks[0][0] == kind
    assert toks[0][1] == ch.encode()
    assert toks[1][0] == TK_EOF


def test_dot_is_dot_when_not_followed_by_digit(h):
    toks = _drive(h, ".X")
    assert toks[0][0] == TK_DOT
    assert toks[1][0] == TK_NAME


def test_illegal_char_panics(h):
    _place_source(h, "?")
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


def test_high_bit_byte_panics(h):
    """Byte $80+ is illegal — early high-bit check triggers _lh_recover."""
    payload = [0x80]
    handle = place_str(h, h.scratch, payload)
    h.rs_push(handle)
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


# --- B: multi-char operators / augmented-assigns -----------------------------

@pytest.mark.parametrize("text,kind", [
    ("+",   TK_PLUS),    ("+=",  TK_PLUSEQ),
    ("-",   TK_MINUS),   ("-=",  TK_MINUSEQ),
    ("*",   TK_STAR),    ("*=",  TK_STAREQ),
    ("**",  TK_POWER),   ("**=", TK_POWEREQ),
    ("/",   TK_SLASH),   ("/=",  TK_SLASHEQ),
    ("//",  TK_DSLASH),  ("//=", TK_DSLASHEQ),
    ("%",   TK_PERCENT), ("%=",  TK_PERCENTEQ),
    ("&",   TK_AMP),     ("&=",  TK_AMPEQ),
    ("!",   TK_BANG),    ("!=",  TK_BANGEQ),   # bitwise OR, OR-assign
    ("^",   TK_CARET),   ("^=",  TK_CARETEQ),
    ("<",   TK_LT),      ("<=",  TK_LE),
    (">",   TK_GT),      (">=",  TK_GE),
    ("<<",  TK_LSHIFT),  ("<<=", TK_LSHIFTEQ),
    (">>",  TK_RSHIFT),  (">>=", TK_RSHIFTEQ),
    ("=",   TK_ASSIGN),  ("==",  TK_EQ),
    ("<>",  TK_NEQ),
])
def test_operator_kinds(h, text, kind):
    toks = _drive(h, text)
    assert toks[0][0] == kind
    assert toks[0][1] == text.encode()


@pytest.mark.parametrize("ch", ["|", "~", "@", "$", "?", "{", "}", "\\", "`"])
def test_chars_that_are_no_token(h, ch):
    """`|` and `~` went with the C64 keyboard, which has no key for them: OR
    is `!`, NOT is a prefix `^`."""
    _place_source(h, ch)
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


def test_plus_followed_by_non_eq(h):
    """`+x` should lex `+` then `x`, not `+=`."""
    toks = _drive(h, "+X")
    assert toks[0][0] == TK_PLUS
    assert toks[1][0] == TK_NAME
    assert toks[1][1] == b"X"


# --- C: numbers --------------------------------------------------------------

@pytest.mark.parametrize("text", ["0", "1", "9", "10", "1234", "999999999999"])
def test_int_decimal(h, text):
    toks = _drive(h, text)
    assert toks[0][0] == TK_INT
    assert toks[0][1] == text.encode()


@pytest.mark.parametrize("text", ["0X0", "0XFF", "0XDEADBEEF", "0X1A"])
def test_int_hex(h, text):
    toks = _drive(h, text)
    assert toks[0][0] == TK_HEX
    assert toks[0][1] == text.encode()


@pytest.mark.parametrize("text", ["0B0", "0B1", "0B101", "0B1010"])
def test_int_bin(h, text):
    toks = _drive(h, text)
    assert toks[0][0] == TK_BIN
    assert toks[0][1] == text.encode()


@pytest.mark.parametrize("text", [
    "1.0", "1.", ".5", "1E5", "1E+5", "1E-5", "1.5E2", "1.5E+2", "0.5",
])
def test_float_literal(h, text):
    toks = _drive(h, text)
    assert toks[0][0] == TK_FLOAT_LIT
    assert toks[0][1] == text.encode()


@pytest.mark.parametrize("text", ["1E+", "1E", "1E-"])
def test_float_malformed_panics(h, text):
    _place_source(h, text)
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


def _lex_error(h, text):
    """Lex text to its end: the error code of the panic, None without one."""
    _place_source(h, text)
    try:
        h.call("lexer_init")
        while _kind(h) != TK_EOF:
            _next(h)
    except AssertionError:
        return h.mpu.memory[0x27]
    return None


@pytest.mark.parametrize("text", [
    "x", "abc", "A = b", "Ab", "aB", "iF", "if", "print",       # names and keywords
    "1e5", "1.5e2", "1.e2",                                      # the exponent
    "0x1F", "0b101", "0XfF", "0X1f",                             # prefixes and hex digits
    '"A\\nB"', '"\\x41"', '"\\X4a"', '"\\t"', '"\\r"',  # escapes
    "A.b", "F(x=1)", "[a]", "A + z",
])
def test_lower_case_is_no_letter_of_the_language(h, text):
    """One case: the letters the lexer knows are the keyboard's, $41-$5A — in
    names, keywords, the exponent's E, the 0X / 0B prefixes, hex digits and
    the escape letters. $61-$7A outside a string or a comment is ERR_LEX."""
    assert _lex_error(h, text) == ERR_LEX
    assert _lex_error(h, text.upper()) is None


def test_lower_case_is_data_in_strings_and_comments(h):
    toks = _drive(h, 'X = "abc xyz"  # a comment, lower case\nY = \'q\'\n')
    assert _kinds(toks) == [TK_NAME, TK_ASSIGN, TK_STR, TK_NEWLINE, TK_NAME, TK_ASSIGN, TK_STR, TK_NEWLINE, TK_EOF]
    assert toks[2][1] == b"abc xyz" and toks[6][1] == b"q"


def test_no_char_from_60_to_7f_starts_a_token(h):
    """The class table has nothing above `_` ($5F): every byte $60-$7F is an
    illegal character."""
    for c in range(0x60, 0x80):
        assert _lex_error(h, chr(c)) == ERR_LEX, hex(c)


def test_float_dot_then_letter(h):
    """`1.E` lexes as `1.` (float) followed by `E` (name) — no panic."""
    toks = _drive(h, "1.E")
    assert toks[0][0] == TK_FLOAT_LIT
    assert toks[0][1] == b"1."
    assert toks[1][0] == TK_NAME
    assert toks[1][1] == b"E"


def test_dotted_number_then_dot(h):
    """`1.2.3` lexes as float `1.2` followed by `.3` (which is also a float)."""
    toks = _drive(h, "1.2.3")
    assert toks[0][0] == TK_FLOAT_LIT
    assert toks[0][1] == b"1.2"
    assert toks[1][0] == TK_FLOAT_LIT
    assert toks[1][1] == b".3"


# --- D: strings --------------------------------------------------------------

def test_str_empty(h):
    toks = _drive(h, '""')
    assert toks[0][0] == TK_STR
    assert toks[0][1] == b""


def test_str_simple(h):
    toks = _drive(h, '"hello"')
    assert toks[0][0] == TK_STR
    assert toks[0][1] == b"hello"


def test_str_single_quote(h):
    toks = _drive(h, "'a'")
    assert toks[0][0] == TK_STR
    assert toks[0][1] == b"a"


def test_str_mixed_quotes(h):
    toks = _drive(h, "\"it's\"")
    assert toks[0][0] == TK_STR
    assert toks[0][1] == b"it's"


def test_str_with_escapes(h):
    """Span includes the raw backslash-escape sequences (decode is deferred)."""
    toks = _drive(h, '"a\\Nb"')
    assert toks[0][0] == TK_STR
    assert toks[0][1] == b"a\\Nb"


def test_str_hex_escape(h):
    toks = _drive(h, '"\\XFF"')
    assert toks[0][0] == TK_STR
    assert toks[0][1] == b"\\XFF"


def test_str_unterminated_panics(h):
    _place_source(h, '"abc')
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


def test_str_lf_inside_panics(h):
    _place_source(h, '"a\nb"')
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


def test_str_bad_escape_panics(h):
    """`\\q` is not a recognized escape."""
    _place_source(h, '"\\q"')
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


@pytest.mark.parametrize("ch", ["Q", "q", "1", "A", "a", " ", "/", "@", "n", "t", "r", "x", "|"])
def test_str_bad_escape_panics(h, ch):
    """The escape letters are N T R X as the keyboard has them; nothing else
    goes after a backslash — not their lower case either (no case is folded:
    `|` is `\\` + $20, which the old fold let through as a backslash)."""
    _place_source(h, '"\\%s"' % ch)
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


def test_str_bad_hex_panics(h):
    """`\\XGG` — invalid hex digit."""
    _place_source(h, '"\\XGG"')
    h.call("lexer_init", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


# --- E: identifiers + keywords -----------------------------------------------

ALL_KEYWORDS = [
    ("IF", TK_IF), ("ELIF", TK_ELIF), ("ELSE", TK_ELSE),
    ("WHILE", TK_WHILE), ("FOR", TK_FOR), ("IN", TK_IN),
    ("BREAK", TK_BREAK), ("CONTINUE", TK_CONTINUE), ("PASS", TK_PASS),
    ("RETURN", TK_RETURN),
    ("TRY", TK_TRY), ("EXCEPT", TK_EXCEPT), ("FINALLY", TK_FINALLY),
    ("RAISE", TK_RAISE), ("DEL", TK_DEL),
    ("AND", TK_AND), ("OR", TK_OR), ("NOT", TK_NOT), ("IS", TK_IS),
    ("TRUE", TK_TRUE), ("FALSE", TK_FALSE), ("NONE", TK_NONE_KW),
]


@pytest.mark.parametrize("kw,kind", ALL_KEYWORDS)
def test_keyword(h, kw, kind):
    toks = _drive(h, kw)
    assert toks[0][0] == kind
    assert toks[0][1] == kw.encode()


@pytest.mark.parametrize("text", [
    "IFF", "ELS", "ELSE_", "_WHILE", "WHILEX", "IFX",
])
def test_near_miss_is_name(h, text):
    toks = _drive(h, text)
    assert toks[0][0] == TK_NAME
    assert toks[0][1] == text.encode()


@pytest.mark.parametrize("text", [
    "BREAKABLE", "WHILENESS", "CONTINUEE", "ABCDEFGHI",  # > 8 chars
])
def test_long_identifier_skips_keyword_lookup(h, text):
    toks = _drive(h, text)
    assert toks[0][0] == TK_NAME
    assert toks[0][1] == text.encode()


@pytest.mark.parametrize("text", ["FOO_BAR_3", "_X", "X9", "ABC", "_"])
def test_identifier_chars(h, text):
    toks = _drive(h, text)
    assert toks[0][0] == TK_NAME
    assert toks[0][1] == text.encode()


# --- F: indent / dedent ------------------------------------------------------

def _kinds(toks):
    return [t[0] for t in toks]


def test_simple_indent(h):
    toks = _drive(h, "IF X:\n    Y\n")
    assert _kinds(toks) == [
        TK_IF, TK_NAME, TK_COLON, TK_NEWLINE,
        TK_INDENT, TK_NAME, TK_NEWLINE,
        TK_DEDENT, TK_EOF,
    ]


def test_two_level_indent(h):
    src = "IF A:\n    IF B:\n        C\n"
    toks = _drive(h, src)
    assert _kinds(toks) == [
        TK_IF, TK_NAME, TK_COLON, TK_NEWLINE,
        TK_INDENT, TK_IF, TK_NAME, TK_COLON, TK_NEWLINE,
        TK_INDENT, TK_NAME, TK_NEWLINE,
        TK_DEDENT, TK_DEDENT, TK_EOF,
    ]


def test_dedent_back_to_zero(h):
    src = "IF A:\n    IF B:\n        C\nQ\n"
    toks = _drive(h, src)
    # ... INDENT b INDENT c NEWLINE DEDENT DEDENT NEWLINE q NEWLINE EOF
    expected_tail = [TK_DEDENT, TK_DEDENT, TK_NAME, TK_NEWLINE, TK_EOF]
    assert _kinds(toks)[-len(expected_tail):] == expected_tail


def test_blank_line_inside_block(h):
    """A blank line in a block doesn't emit DEDENT/INDENT bursts."""
    src = "IF A:\n    X\n\n    Y\n"
    toks = _drive(h, src)
    # No DEDENT between x's NEWLINE and y; the two y-block statements are
    # both at indent 4.
    kinds = _kinds(toks)
    indent_count = kinds.count(TK_INDENT)
    dedent_count = kinds.count(TK_DEDENT)
    assert indent_count == 1
    assert dedent_count == 1


def test_comment_only_line_inside_block(h):
    src = "IF A:\n    X\n    # c\n    Y\n"
    kinds = _kinds(_drive(h, src))
    assert kinds.count(TK_INDENT) == 1
    assert kinds.count(TK_DEDENT) == 1


def test_eof_flushes_dedents(h):
    """Source ending mid-block (no trailing newline) still emits DEDENTs."""
    src = "IF A:\n    X"   # no trailing \n
    kinds = _kinds(_drive(h, src))
    # Whatever comes before, the tail must include a DEDENT then EOF.
    assert TK_DEDENT in kinds
    assert kinds[-1] == TK_EOF


def test_comment_at_top_level(h):
    """Lone comment-only file — should produce just NEWLINE/EOF, no indents."""
    src = "# just a comment"
    kinds = _kinds(_drive(h, src))
    assert TK_INDENT not in kinds
    assert TK_DEDENT not in kinds


# --- G: integration / full programs ------------------------------------------

def test_assignment_program(h):
    src = "X = 1 + 2\n"
    toks = _drive(h, src)
    assert _kinds(toks) == [
        TK_NAME, TK_ASSIGN, TK_INT, TK_PLUS, TK_INT,
        TK_NEWLINE, TK_EOF,
    ]
    assert toks[0][1] == b"X"
    assert toks[2][1] == b"1"
    assert toks[4][1] == b"2"


def test_function_call_like(h):
    src = "FOO(X, Y)\n"
    toks = _drive(h, src)
    assert _kinds(toks) == [
        TK_NAME, TK_LPAREN, TK_NAME, TK_COMMA, TK_NAME, TK_RPAREN,
        TK_NEWLINE, TK_EOF,
    ]


def test_for_to_step(h):
    src = "FOR I=0 TO 9 STEP 3:\n    PASS\n"
    toks = _drive(h, src)
    assert _kinds(toks) == [
        TK_FOR, TK_NAME, TK_ASSIGN, TK_INT, TK_TO, TK_INT, TK_STEP, TK_INT,
        TK_COLON, TK_NEWLINE,
        TK_INDENT, TK_PASS, TK_NEWLINE,
        TK_DEDENT, TK_EOF,
    ]


# --- H: lexer_get_token_as_string --------------------------------------------

def _materialize(h) -> bytes:
    """Call lexer_get_token_as_string and read back the resulting TYPE_STR."""
    h.call("lexer_get_token_as_string")
    handle = h.read_word(RV)
    return bytes(read_str(h, handle))


def test_get_token_as_string_name(h):
    _init_and_run(h, "FOO")
    assert _kind(h) == TK_NAME
    assert _materialize(h) == b"FOO"


def test_get_token_as_string_int(h):
    _init_and_run(h, "1234")
    assert _kind(h) == TK_INT
    assert _materialize(h) == b"1234"


def test_get_token_as_string_str_simple(h):
    _init_and_run(h, '"hello"')
    assert _kind(h) == TK_STR
    # Span excludes quotes; v1 doesn't escape-decode.
    assert _materialize(h) == b"hello"


def test_get_token_as_string_str_decodes_escape(h):
    r"""Backslash-n decodes to a literal newline byte."""
    _init_and_run(h, '"a\\Nb"')
    assert _kind(h) == TK_STR
    assert _materialize(h) == b"a\nb"


@pytest.mark.parametrize("src,expected", [
    (r'"\N"', b"\n"),
    (r'"\T"', b"\t"),
    (r'"\R"', b"\r"),
    (r'"\\"', b"\\"),
    (r'"\""', b'"'),
    (r'"\0"', b"\x00"),
    (r'"\XFF"', b"\xff"),
    (r'"\XAB"', b"\xab"),
    (r'"\X41B"', b"AB"),       # \X41 = 'A', then literal 'B'
    (r'"\X4A\X4B"', b"JK"),
    (r'"A\NB\TC"', b"A\nB\tC"),
    (r'"a\Nb\Tc"', b"a\nb\tc"),  # the text of a string is data: any case
])
def test_get_token_as_string_decodes_all_escapes(h, src, expected):
    _init_and_run(h, src)
    assert _kind(h) == TK_STR
    assert _materialize(h) == expected


def test_get_token_as_string_two_in_a_row(h):
    """After materializing one token, advancing must still work — pointers
    must rebase correctly across the alloc."""
    _init_and_run(h, "ALPHA BETA")
    assert _kind(h) == TK_NAME
    assert _materialize(h) == b"ALPHA"
    _next(h)
    assert _kind(h) == TK_NAME
    # Span pointers must have rebased to whatever new payload base str_alloc
    # left us with — verified by being able to materialize "beta" too.
    assert _materialize(h) == b"BETA"


def test_get_token_as_string_preserves_lex_state(h):
    """Materialization must not corrupt LEX_PTR / indent state, etc."""
    _init_and_run(h, "IF X:\n    Y\n")
    # First token: TK_IF
    assert _kind(h) == TK_IF
    assert _materialize(h) == b"IF"
    # Lex stream continues unchanged.
    _next(h); assert _kind(h) == TK_NAME
    _next(h); assert _kind(h) == TK_COLON
    _next(h); assert _kind(h) == TK_NEWLINE
    _next(h); assert _kind(h) == TK_INDENT
    _next(h); assert _kind(h) == TK_NAME
    assert _materialize(h) == b"Y"


# --- frameless lexer: registers, snapshots, block skip ------------------------

FSP = 0x02
WB_LO, WB_HI = 0x10, 0x20          # W0-W3, B0-B7


def _fill_wb(h):
    for i in range(WB_LO, WB_HI):
        h.mpu.memory[i] = 0xA0 + (i - WB_LO)


def _wb(h) -> list[int]:
    return list(h.mpu.memory[WB_LO:WB_HI])


def test_lexer_leaves_register_file_alone(h):
    """lexer_init / lexer_next / lexer_get_token_as_string build no frame and
    use none of W0-W3 / B0-B7: the parser's registers survive every token,
    whatever its kind."""
    src = ('IF ABC_1 >= 0X1F:\n    X **= 1.5E3 # c\n\n    "A\\X41\\N" . Y <<= 0B1\n'
           'ELSE:\n    [1, 2](.5) <> ! ^ != , : , ; Z // 3\n')
    _place_source(h, src)
    _fill_wb(h)
    want = _wb(h)
    fsp = h.read_word(FSP)
    h.call("lexer_init")
    assert _wb(h) == want
    n = 0
    while _kind(h) != TK_EOF:
        if _kind(h) in (TK_NAME, TK_STR, TK_INT, TK_HEX, TK_BIN, TK_FLOAT_LIT):
            h.call("lexer_get_token_as_string")
            assert _wb(h) == want
        _next(h)
        assert _wb(h) == want
        n += 1
    assert n > 40
    assert h.read_word(FSP) == fsp            # and no frame is left behind


def _state(h):
    m = h.mpu.memory
    aux = h.sym["indent_stack"]
    return (_kind(h), _span(h), h.read_word(LEX_PTR), m[LEX_INDENT_TARGET],
            m[LEX_INDENT_CURRENT], bytes(m[aux:aux + 18]))


def test_lexer_reload_keeps_the_snapshot(h):
    """lexer_reload goes back to the snapshot on FS top as often as asked and
    leaves it there (a loop's head); lexer_restore pops it."""
    _init_and_run(h, "WHILE A:\n    IF B:\n        (C)\n    D\nE\n")
    _next(h)                                   # at `a`
    fsp0 = h.read_word(FSP)
    h.call("lexer_save")
    fsp1 = h.read_word(FSP)
    assert fsp0 - fsp1 == 31
    want = _state(h)
    for steps in (3, 9, 1):
        for _ in range(steps):
            _next(h)
        assert _state(h) != want
        h.call("lexer_reload")
        assert _state(h) == want
        assert h.read_word(FSP) == fsp1        # still there
    for _ in range(6):
        _next(h)
    h.call("lexer_restore")
    assert _state(h) == want
    assert h.read_word(FSP) == fsp0


def test_lexer_snapshot_follows_a_moved_source(h):
    """A snapshot holds offsets: when the source's payload moves between save
    and reload (a compaction), the reloaded pointers are in the new place."""
    text = "A = [1, 2]\nB\n"
    handle = _place_source(h, text)
    h.call("lexer_init")
    _next(h)                                   # at `=`
    h.call("lexer_save")
    _next(h); _next(h)
    old = h.read_word(handle)                  # H_PTR
    new = old + 0x180
    n = len(text) + 2
    h.write_bytes(new, h.read_bytes(old, n))
    h.write_bytes(old, [0xEE] * n)
    h.write_word(handle, new)
    h.call("lexer_restore")
    assert _kind(h) == TK_ASSIGN and _span(h) == b"="
    assert h.read_word(LEX_PTR) == new + 2 + 3
    assert h.read_word(LEX_END) == new + n
    got = []
    while _kind(h) != TK_EOF:
        got.append(_span(h)); _next(h)
    assert got == [b"=", b"[", b"1", b",", b"2", b"]", b"\n", b"B", b"\n"]


def _skip_at_indent(h):
    assert _kind(h) == TK_INDENT
    h.call("lexer_skip_block")


@pytest.mark.parametrize("nl", ["\n", "\r", "\r\n"])
def test_skip_block_lands_after_the_dedent(h, nl):
    """lexer_skip_block skips the block's lines as text — nested blocks, blank
    lines and comment lines at any column included — and leaves the token
    after the block's DEDENT current."""
    src = nl.join(["IF A:",
                   "    B = '#' + \"X:\"",
                   "",
                   "# C AT COLUMN 0",
                   "    IF D:",
                   "        E",
                   "      # DEEPER COMMENT",
                   "    F",
                   "G = 1",
                   ""])
    _init_and_run(h, src)
    while _kind(h) != TK_INDENT:
        _next(h)
    _skip_at_indent(h)
    assert (_kind(h), _span(h)) == (TK_NAME, b"G")
    m = h.mpu.memory
    assert m[LEX_INDENT_TARGET] == 0 and m[LEX_INDENT_CURRENT] == 0
    assert m[h.sym["indent_depth"]] == 0
    _next(h); assert _kind(h) == TK_ASSIGN


def test_skip_block_inner_block_leaves_the_outer_one(h):
    """Skipping an inner block stops at the next line of the enclosing block;
    leaving two levels at once leaves the second DEDENT as the current token."""
    _init_and_run(h, "IF A:\n    IF B:\n        C\n    D\nIF E:\n    IF F:\n        G\nH\n")
    seen = 0
    while seen < 2:
        _next(h)
        seen += _kind(h) == TK_INDENT
    _skip_at_indent(h)                         # the `c` block
    assert (_kind(h), _span(h)) == (TK_NAME, b"D")
    assert h.mpu.memory[LEX_INDENT_CURRENT] == 1
    seen = 0
    while seen < 2:
        _next(h)
        seen += _kind(h) == TK_INDENT
    _skip_at_indent(h)                         # the `g` block: two levels end
    assert _kind(h) == TK_DEDENT
    _next(h); assert (_kind(h), _span(h)) == (TK_NAME, b"H")


@pytest.mark.parametrize("tail", ["", "\n", "\n\n   ", "  # end"])
def test_skip_block_to_the_end_of_the_source(h, tail):
    _init_and_run(h, "IF A:\n    IF B:\n        C" + tail)
    seen = 0
    while seen < 2:
        _next(h)
        seen += _kind(h) == TK_INDENT
    _skip_at_indent(h)
    assert _kind(h) == TK_DEDENT               # the outer block's
    _next(h); assert _kind(h) == TK_EOF
    _next(h); assert _kind(h) == TK_EOF


def test_nul_ends_the_source(h):
    """A NUL byte is the end of the source wherever it stands: after a token,
    in a comment — and inside a string literal, which is then unterminated."""
    _init_and_run(h, "A # c\x00 b")
    assert _kind(h) == TK_NAME
    _next(h); assert _kind(h) == TK_NEWLINE
    _next(h); assert _kind(h) == TK_EOF
    _next(h); assert _kind(h) == TK_EOF


def test_nul_in_string_is_unterminated(h):
    _place_source(h, 'X = "a\x00b"')
    h.call("lexer_init")
    _next(h)
    h.call("lexer_next", expect_panic=True)
    assert h.mpu.memory[0x27] == ERR_LEX


@pytest.mark.parametrize("src,spans", [
    ("A++B", [b"A", b"+", b"+", b"B"]),
    ("A--B", [b"A", b"-", b"-", b"B"]),
    ("A&&B", [b"A", b"&", b"&", b"B"]),
    ("A===B", [b"A", b"==", b"=", b"B"]),
    ("A<<<B", [b"A", b"<<", b"<", b"B"]),
    ("A***=B", [b"A", b"**", b"*=", b"B"]),
    ("A>>>=B", [b"A", b">>", b">=", b"B"]),
    ("A<=>B", [b"A", b"<=", b">", b"B"]),
    ("A<>B", [b"A", b"<>", b"B"]),
    ("A<>=B", [b"A", b"<>", b"=", b"B"]),
    ("A><B", [b"A", b">", b"<", b"B"]),
    ("A<<>B", [b"A", b"<<", b">", b"B"]),
    ("A<><B", [b"A", b"<>", b"<", b"B"]),
    ("A!!B", [b"A", b"!", b"!", b"B"]),
    ("A!==B", [b"A", b"!=", b"=", b"B"]),
    ("A!>B", [b"A", b"!", b">", b"B"]),
    ("A^^B", [b"A", b"^", b"^", b"B"]),
])
def test_operator_runs_split_greedily(h, src, spans):
    toks = _drive(h, src)
    assert [t[1] for t in toks[:-1]] == spans


def test_long_name_token_as_string(h):
    """A span of 256 bytes or more takes the general copy loop."""
    name = "".join(chr(0x41 + i % 26) for i in range(700))
    _init_and_run(h, name + " Z")
    assert _kind(h) == TK_NAME
    assert _materialize(h) == name.encode()
    _next(h)
    assert _materialize(h) == b"Z"
