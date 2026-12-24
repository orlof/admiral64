"""Regression tests for word-aware O_LEN handling on long containers.

Background: deref_W0_to_W2/W3 used to return only the low byte of O_LEN in A.
Callers that did `sta B0` then iterated saw `len & 0xFF` — strings/lists/tuples
≥256 silently truncated. The fix returns A:X = full 16-bit length and the
relevant routines (print_str, builtin_len, val_eq, val_cmp, array_find,
dict_binary_search, dict_get) iterate / compare on the full word.

These tests construct >255-byte strings via the C64-side parser and verify
each routine sees the full length.
"""
from __future__ import annotations

import sys

sys.path.insert(0, 'tests')
import test_parser as tp


def test_len_returns_full_word_for_long_string(h):
    """A 300-char string built via repetition reports len 300, not 44."""
    src = (
        's = "abcdefghij" * 30\n'   # 300 bytes
        'LEN(s)'
    )
    assert tp._eval(h, src) == 300


def test_len_returns_full_word_at_256_boundary(h):
    """The exact-256 boundary: len must return 256, not 0."""
    src = (
        's = "0123456789abcdef" * 16\n'  # 256 bytes
        'LEN(s)'
    )
    assert tp._eval(h, src) == 256


def test_str_eq_distinguishes_long_strings(h):
    """Two 300-char strings differing only in the high half compare unequal —
    the byte-only val_eq used to walk only the low 256 bytes and miss it."""
    src = (
        'a = "x" * 300\n'
        'b = "x" * 280 + "y" * 20\n'
        'a == b'
    )
    # 0 = false (correct: they differ in bytes 280..299)
    assert tp._eval(h, src) == 0


def test_str_eq_long_equal_strings(h):
    """Two identical 300-char strings still compare equal."""
    src = (
        'a = "z" * 300\n'
        'b = "z" * 300\n'
        'a == b'
    )
    assert tp._eval(h, src) == 1


def test_str_cmp_long_string_difference_past_256(h):
    """Lex-compare must reach a difference at index 280 — used to be invisible."""
    src = (
        'a = "a" * 280 + "x"\n'
        'b = "a" * 280 + "y"\n'
        'CMP(a, b)'
    )
    # a < b → -1
    assert tp._eval(h, src) == -1


def test_list_append_grows_past_127_elements(h):
    """Append more than 127 elements; len reports the full count, last index works."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l = l + [i]\n'
        '    i = i + 1\n'
        'LEN(l)'
    )
    # Note: `l + [i]` builds via array_merge each iter (still byte-only).
    # array_merge caps at 127, so this hits the cap if not extended.
    # If the test runs but caps the result, len returns < 200.
    # Currently expected to fail or be capped — keeping the test as a forward
    # signal for when array_merge gets the word treatment.
    result = tp._eval(h, src, max_steps=20_000_000)
    assert result == 200


def test_list_append_via_method_grows_past_127(h):
    """Same but uses .append() in-place (calls array_append directly)."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'LEN(l)'
    )
    result = tp._eval(h, src, max_steps=20_000_000)
    assert result == 200


def test_list_append_index_above_127(h):
    """After appending past 127, accessing element 150 returns the right value."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'l[150]'
    )
    result = tp._eval(h, src, max_steps=20_000_000)
    assert result == 150


def test_list_append_index_at_127_boundary(h):
    """l[127] just at the boundary."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'l[127]'
    )
    result = tp._eval(h, src, max_steps=20_000_000)
    assert result == 127


def test_list_append_index_at_128(h):
    """l[128] — first index past byte boundary."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'l[128]'
    )
    result = tp._eval(h, src, max_steps=20_000_000)
    assert result == 128


def test_list_append_index_zero_after_long_growth(h):
    """l[0] should still be 0 after the list has grown past 127."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'l[0]'
    )
    result = tp._eval(h, src, max_steps=20_000_000)
    assert result == 0


def test_list_repeat_past_127(h):
    """[1] * 200 → 200-element list — array_repeat past the byte cap."""
    src = (
        'l = [1] * 200\n'
        'LEN(l)'
    )
    assert tp._eval(h, src) == 200


def test_list_repeat_index_past_127(h):
    """l = [42] * 200; l[180] should be 42."""
    src = (
        'l = [42] * 200\n'
        'l[180]'
    )
    assert tp._eval(h, src) == 42


def test_str_repeat_past_127(h):
    """`"a" * 200` is past the byte cap. Multiplier itself is now read as a
    16-bit signed word (was capped at 255 in the original byte-only path)."""
    src = (
        's = "a" * 200\n'
        'LEN(s)'
    )
    assert tp._eval(h, src) == 200


def test_str_repeat_past_byte_multiplier(h):
    """Multiplier > 255 — exercises the word-aware multiplier path."""
    src = (
        's = "a" * 300\n'
        'LEN(s)'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 300


def test_list_del_past_127(h):
    """del l[150] removes the right element from a 200-element list."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'DEL l[150]\n'
        'l[150]'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 151


def test_list_del_decrements_len_past_127(h):
    """After del at idx>127, len drops by exactly 1."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'DEL l[180]\n'
        'LEN(l)'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 199


def test_long_string_literal_past_byte_cap(h):
    """A string literal of 300 chars survives the lexer (was truncated at 255).
    The lexer's _lgts_decode/copy loops used to be byte-only."""
    long_lit = '"' + 'K' * 300 + '"'
    src = f'LEN({long_lit})'
    assert tp._eval(h, src) == 300


# --- string methods on 300-char inputs --------------------------------------

def test_str_upper_long(h):
    """str.upper on a 300-char string folds every letter, returns len 300."""
    src = 'LEN(("ABC" * 100).UPPER())'
    assert tp._eval(h, src) == 300


def test_str_upper_long_first_byte(h):
    """str.upper preserves position 0 ('A' → shifted A = 0xC1)."""
    src = 'ORD(("ABC" * 100).UPPER()[0])'
    assert tp._eval(h, src) == 0xC1


def test_str_upper_long_byte_past_127(h):
    """str.upper output at idx > 127 must hold the upper-cased byte."""
    src = 'ORD(("ABC" * 100).UPPER()[200])'
    # cycle: pos 200 → pos%3 = 2 → 'C' → shifted C = 0xC3
    assert tp._eval(h, src) == 0xC3


def test_str_lower_long(h):
    """str.lower on a 300-char string returns len 300."""
    src = 'LEN(("\\xC1\\xC2\\xC3" * 100).LOWER())'
    assert tp._eval(h, src) == 300


def test_str_lower_long_byte_past_127(h):
    """str.lower output at idx > 127 — byte 200 = pos%3=2 = shifted C → 'C' = 0x43."""
    src = 'ORD(("\\xC1\\xC2\\xC3" * 100).LOWER()[200])'
    assert tp._eval(h, src) == 0x43


def test_str_find_long_haystack(h):
    """find a needle past the byte boundary in a 300-char string."""
    src = '("a" * 200 + "needle").FIND("needle")'
    assert tp._eval(h, src) == 200


def test_str_find_with_start_past_127(h):
    """find with start arg past the byte boundary (200) finds match at 250."""
    src = '("X" * 250 + "Y").FIND("Y", 200)'
    assert tp._eval(h, src) == 250


def test_str_find_with_end_past_127(h):
    """find with end arg past the byte boundary still searches up to it."""
    src = '("X" * 250 + "Y").FIND("Y", 0, 251)'
    assert tp._eval(h, src) == 250


def test_str_find_with_end_excludes_match_past_127(h):
    """end_excl past 127 still excludes the match exactly at end."""
    src = '("X" * 250 + "Y").FIND("Y", 0, 250)'
    assert tp._eval(h, src) == -1


def test_str_replace_many_matches(h):
    """Replace with > 127 matches — match counter must be word-wide."""
    src = 'LEN(("a" * 300).REPLACE("a", "BC"))'
    # 300 single-char matches, each replaced by 2 chars → 600 bytes
    assert tp._eval(h, src, max_steps=10_000_000) == 600


def test_str_replace_long_input_grows(h):
    """Replace shrinks the string by the right amount on long input."""
    src = 'LEN(("abc" * 100).REPLACE("b", ""))'
    # 100 matches deleted; result is 200 chars
    assert tp._eval(h, src, max_steps=10_000_000) == 200


def test_str_split_many_segments(h):
    """Split producing > 127 segments — segment-count must be word-wide."""
    src = 'LEN(("a, " * 200 + "end").SPLIT(", "))'
    # 200 separators → 201 segments
    assert tp._eval(h, src, max_steps=10_000_000) == 201


def test_str_split_long_segment(h):
    """A single segment longer than 256 — segment-length math must be word-wide."""
    src = 'LEN(("a" * 300 + "," + "b" * 50).SPLIT(","))'
    # Two segments — verify count
    assert tp._eval(h, src) == 2


def test_str_split_first_long_segment_byte_count(h):
    """The first 300-byte segment from split has length 300, not 44."""
    src = 'LEN(("a" * 300 + "," + "b" * 50).SPLIT(",")[0])'
    assert tp._eval(h, src) == 300


def test_str_startswith_long_prefix(h):
    """startswith with a prefix that crosses the byte boundary works."""
    src = '("a" * 250).STARTSWITH("a" * 200)'
    assert tp._eval(h, src) == 1


def test_str_startswith_long_prefix_mismatch(h):
    """startswith returns False when the prefix differs at byte 200."""
    src = '("a" * 199 + "b" + "a" * 50).STARTSWITH("a" * 200)'
    assert tp._eval(h, src) == 0


def test_str_endswith_long_suffix(h):
    """endswith with a suffix > 127 works."""
    src = '("a" * 250).ENDSWITH("a" * 200)'
    assert tp._eval(h, src) == 1


def test_str_endswith_long_suffix_mismatch(h):
    """endswith returns False when the suffix differs."""
    src = '("a" * 199 + "b" + "a" * 50).ENDSWITH("a" * 200)'
    assert tp._eval(h, src) == 0


def test_str_isalpha_long(h):
    """isalpha on a 300-letter string returns True."""
    src = '("\\xC1" * 300).ISALPHA()'
    assert tp._eval(h, src) == 1


def test_str_isalpha_long_with_late_digit(h):
    """isalpha returns False when a digit appears past the byte boundary."""
    src = '("A" * 200 + "1" + "A" * 50).ISALPHA()'
    assert tp._eval(h, src) == 0


def test_str_isdigit_long(h):
    """isdigit on a 300-digit string returns True."""
    src = '("5" * 300).ISDIGIT()'
    assert tp._eval(h, src) == 1


def test_str_isdigit_long_with_late_letter(h):
    """isdigit returns False when a letter appears past the byte boundary."""
    src = '("5" * 200 + "x" + "5" * 50).ISDIGIT()'
    assert tp._eval(h, src) == 0


def test_str_concat_past_byte_cap(h):
    """Concatenating two strings whose sum exceeds 255 chars yields full word len."""
    src = 'LEN("a" * 200 + "b" * 100)'
    assert tp._eval(h, src) == 300


def test_str_concat_byte_at_join(h):
    """The byte right at the join boundary holds the second operand's first byte."""
    src = '("a" * 200 + "b" * 100)[200]'
    assert tp._eval(h, src) == 0x62   # 'b'


def test_str_index_past_127(h):
    """Indexing a 300-char string at position 200 returns the right byte."""
    # "0123456789" * 30: pos 200 → 200 % 10 = 0 → '0' = 0x30
    src = '("0123456789" * 30)[200]'
    assert tp._eval(h, src) == 0x30


def test_str_in_long_haystack(h):
    """`needle in long_str` finds a match past the byte boundary."""
    src = '"needle" IN ("X" * 250 + "needle")'
    assert tp._eval(h, src) == 1


def test_str_in_long_haystack_no_match(h):
    """`needle in long_str` returns False when no match exists."""
    src = '"needle" IN ("X" * 300)'
    assert tp._eval(h, src) == 0


# --- 300-element list -------------------------------------------------------

def test_list_repeat_300_indexing_past_127(h):
    """[1,2,3]*100 has 300 elements; indexing at 250 follows the cycle."""
    src = '([1,2,3] * 100)[250]'
    # 250 % 3 = 1 → element 1 = 2
    assert tp._eval(h, src) == 2


def test_list_concat_long(h):
    """list_a + list_b past the byte boundary preserves total length."""
    src = 'LEN([1] * 200 + [2] * 100)'
    assert tp._eval(h, src) == 300


def test_list_concat_byte_at_join(h):
    """list-concat boundary element is the first of the right operand."""
    src = '([1] * 200 + [2] * 100)[200]'
    assert tp._eval(h, src) == 2


def test_list_in_long(h):
    """`x in long_list` finds a match past the byte boundary."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        '180 IN l'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 1


def test_list_eq_distinguishes_long_lists(h):
    """Two 200-element lists differing only past byte 127 compare unequal."""
    src = (
        'a = [0] * 200\n'
        'b = [0] * 199 + [1]\n'
        'a == b'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 0


def test_list_eq_long_equal(h):
    """Two identical 200-element lists compare equal."""
    src = (
        'a = [7] * 200\n'
        'b = [7] * 200\n'
        'a == b'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 1


def test_list_for_loop_count_past_127(h):
    """Iterate a 200-element list and count elements seen."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'c = 0\n'
        'FOR x IN l:\n'
        '    c = c + 1\n'
        'c'
    )
    assert tp._eval(h, src, max_steps=50_000_000) == 200


def test_list_insert_past_127(h):
    """list.insert at idx > 127 places item correctly."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'l.INSERT(150, 999)\n'
        'l[150]'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 999


def test_list_insert_increments_len_past_127(h):
    """After insert at idx > 127, len grows by exactly 1."""
    src = (
        'l = []\n'
        'i = 0\n'
        'WHILE i < 200:\n'
        '    l.APPEND(i)\n'
        '    i = i + 1\n'
        'l.INSERT(150, 999)\n'
        'LEN(l)'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 201


# --- 300-element tuple ------------------------------------------------------

def test_tuple_repeat_300_len(h):
    """(1,2,3)*100 has 300 elements."""
    src = 'LEN((1,2,3) * 100)'
    assert tp._eval(h, src) == 300


def test_tuple_repeat_300_indexing_past_127(h):
    """((1,2,3)*100)[250] follows the 3-cycle: 250%3=1 → 2."""
    src = '((1,2,3) * 100)[250]'
    assert tp._eval(h, src) == 2


def test_tuple_eq_distinguishes_long_tuples(h):
    """Two 300-element tuples differing past byte 127 compare unequal."""
    src = (
        'a = (1,) * 300\n'
        'b = (1,) * 299 + (2,)\n'
        'a == b'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 0


def test_tuple_eq_long_equal(h):
    """Two identical 300-element tuples compare equal."""
    src = (
        'a = (5,) * 300\n'
        'b = (5,) * 300\n'
        'a == b'
    )
    assert tp._eval(h, src, max_steps=20_000_000) == 1


# --- 300-entry dict ---------------------------------------------------------

# Dict tests use the `h` fixture (full ~30 KB heap, no BASIC ROM) — `h`'s
# handle table at $A000 leaves only ~6 KB and a 300-entry dict (key+val ints
# + pair tuples + handles) doesn't fit there.

def test_dict_300_entries_len(h):
    """A dict with 300 entries reports len 300."""
    src = (
        'd = [:]\n'
        'i = 0\n'
        'WHILE i < 300:\n'
        '    d[i] = i * 2\n'
        '    i = i + 1\n'
        'LEN(d)'
    )
    assert tp._eval(h, src, max_steps=200_000_000) == 300


def test_dict_get_past_127(h):
    """dict[k] for a key whose bin-search index is > 127 returns right value."""
    src = (
        'd = [:]\n'
        'i = 0\n'
        'WHILE i < 300:\n'
        '    d[i] = i * 2\n'
        '    i = i + 1\n'
        'd[200]'
    )
    assert tp._eval(h, src, max_steps=200_000_000) == 400


def test_dict_get_past_byte_at_high_key(h):
    """dict[k] with k > 255 (key value past byte boundary) works."""
    src = (
        'd = [:]\n'
        'i = 0\n'
        'WHILE i < 300:\n'
        '    d[i] = i * 2\n'
        '    i = i + 1\n'
        'd[280]'
    )
    assert tp._eval(h, src, max_steps=200_000_000) == 560


def test_dict_del_past_127(h):
    """del d[k] where k's slot is > 127 shrinks len by 1."""
    src = (
        'd = [:]\n'
        'i = 0\n'
        'WHILE i < 300:\n'
        '    d[i] = i * 2\n'
        '    i = i + 1\n'
        'DEL d[200]\n'
        'LEN(d)'
    )
    assert tp._eval(h, src, max_steps=200_000_000) == 299


def test_dict_del_past_127_remaining_intact(h):
    """After del at idx > 127, neighbouring entries stay intact."""
    src = (
        'd = [:]\n'
        'i = 0\n'
        'WHILE i < 300:\n'
        '    d[i] = i * 2\n'
        '    i = i + 1\n'
        'DEL d[200]\n'
        'd[201]'
    )
    assert tp._eval(h, src, max_steps=200_000_000) == 402


def test_dict_in_membership_long(h):
    """`k in d` for k whose slot is > 127 returns True."""
    src = (
        'd = [:]\n'
        'i = 0\n'
        'WHILE i < 300:\n'
        '    d[i] = i\n'
        '    i = i + 1\n'
        '250 IN d'
    )
    assert tp._eval(h, src, max_steps=200_000_000) == 1


# --- the counting loop: values and counts past the byte boundaries ---------

def _counted(h, header, expr, max_steps=200_000_000):
    """The list of the values `FOR i = <header>` goes through, then expr."""
    return tp._eval(h, "L = []\nFOR i = %s:\n    L.APPEND(i)\n%s" % (header, expr), max_steps=max_steps)


def test_count_value_past_127_is_positive(h):
    """The 150th value must be 150, not -106 (a 1-byte payload sign-extends)."""
    assert _counted(h, "0 TO 199", "L[150]") == 150
    assert _counted(h, "0 TO 199", "L[128]") == 128
    assert _counted(h, "0 TO 199", "LEN(L)") == 200


def test_count_200_sum(h):
    """0+1+...+199 = 19900 — a wrap would show any negative."""
    src = (
        's = 0\n'
        'FOR i=0 TO 199:\n'
        '    s = s + i\n'
        's'
    )
    assert tp._eval(h, src, max_steps=200_000_000) == 199 * 200 // 2


def test_count_from_to(h):
    """3 TO 6 → 3, 4, 5, 6: the end is in."""
    assert _counted(h, "3 TO 6", "LEN(L)") == 4
    assert _counted(h, "3 TO 6", "L[0]") == 3
    assert _counted(h, "3 TO 6", "L[3]") == 6
    assert _counted(h, "5 TO 5", "LEN(L)") == 1


def test_count_empty(h):
    """A start already past the end: the body never runs."""
    assert _counted(h, "5 TO 4", "LEN(L)") == 0
    assert _counted(h, "7 TO 5", "LEN(L)") == 0
    assert _counted(h, "0 TO 10 STEP -1", "LEN(L)") == 0


def test_count_step(h):
    assert _counted(h, "0 TO 8 STEP 2", "LEN(L)") == 5
    assert _counted(h, "0 TO 8 STEP 2", "L[3]") == 6
    assert _counted(h, "0 TO 9 STEP 2", "L[4]") == 8        # the end is not hit
    assert _counted(h, "0 TO 9 STEP 2", "LEN(L)") == 5


def test_count_down(h):
    assert _counted(h, "10 TO 1 STEP -1", "LEN(L)") == 10
    assert _counted(h, "10 TO 1 STEP -1", "L[0]") == 10
    assert _counted(h, "10 TO 1 STEP -1", "L[9]") == 1
    assert _counted(h, "10 TO 1 STEP -2", "LEN(L)") == 5
    assert _counted(h, "10 TO 1 STEP -2", "L[2]") == 6
    assert _counted(h, "5 TO 1 STEP -1", "L[0]+L[1]+L[2]+L[3]+L[4]") == 15


def test_count_values_past_a_byte(h):
    assert _counted(h, "300 TO 304", "LEN(L)") == 5
    assert _counted(h, "300 TO 304", "L[0]") == 300
    assert _counted(h, "300 TO 304", "L[4]") == 304
    assert _counted(h, "0 TO 900 STEP 100", "LEN(L)") == 10
    assert _counted(h, "0 TO 900 STEP 100", "L[5]") == 500


def test_count_negative_values(h):
    assert _counted(h, "-3 TO 2", "LEN(L)") == 6
    assert _counted(h, "-3 TO 2", "L[0]") == -3
    assert _counted(h, "-3 TO 2", "L[5]") == 2
    assert _counted(h, "-4 TO 4 STEP 2", "LEN(L)") == 5
    assert _counted(h, "-4 TO 4 STEP 2", "L[2]") == 0


def test_count_32_bit_values(h):
    """Start and end are full 32-bit INTs."""
    assert _counted(h, "2147480000 TO 2147480001", "LEN(L)") == 2
    assert _counted(h, "2147480000 TO 2147480001", "L[1] - 2147480000") == 1
    assert _counted(h, "-2147480001 TO -2147480000", "L[0] + 2147480000") == -1
    assert _counted(h, "70000 TO 10 STEP -30000", "L[2]") == 10000
