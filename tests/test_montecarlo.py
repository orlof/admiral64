import sys
sys.path.insert(0, 'tests')
import test_parser as tp


def test_inline_montecarlo_small(hfp):
    h = hfp
    src = (
        'N = 20\n'
        'HITS = 0\n'
        'I = 0\n'
        'WHILE I < N:\n'
        '    X = RND()\n'
        '    Y = RND()\n'
        '    IF X*X + Y*Y < 1.0:\n'
        '        HITS = HITS + 1\n'
        '    I = I + 1\n'
        '4 * HITS'  # final expression
    )
    # Just verify it returns without crash. The actual value is non-deterministic.
    tp._eval(h, src)


def test_inline_montecarlo_full(hfp):
    h = hfp
    """The full 200-iteration variant the user reported as crashing.
    Each iteration is ~94k emulator steps in py65 (BASIC FP is the
    bottleneck), so 200 iters need ~20M steps; we budget 30M for the
    GC overhead that accumulates as the heap fills."""
    src = (
        'N = 200\n'
        'HITS = 0\n'
        'I = 0\n'
        'WHILE I < N:\n'
        '    X = RND()\n'
        '    Y = RND()\n'
        '    IF X*X + Y*Y < 1.0:\n'
        '        HITS += 1\n'
        '    I += 1\n'
        '4 * HITS'
    )
    tp._eval(h, src, max_steps=30_000_000)


def test_string_call_with_rnd(hfp):
    """Minimal string-call lambda calling rnd()."""
    h = hfp
    src = (
        'T1 = "RETURN RND()"\n'
        'T1()'
    )
    tp._eval(h, src)


def test_string_call_with_int_arith(hfp):
    """Minimal string-call lambda doing pure int arithmetic."""
    h = hfp
    src = (
        'T1 = "RETURN 1 + 2"\n'
        'T1()'
    )
    assert tp._eval(h, src) == 3


def test_string_call_with_float_arith(hfp):
    """Minimal string-call lambda doing FP arithmetic."""
    h = hfp
    src = (
        'T1 = "RETURN 1.0 + 2.0"\n'
        'T1()'
    )
    tp._eval(h, src)


def test_string_call_one_iter_loop(hfp):
    h = hfp
    src = (
        'T1 = "I = 0\\NWHILE I < 5: I = I + 1\\NRETURN I"\n'
        'T1()'
    )
    assert tp._eval(h, src) == 5


def test_string_call_augass(hfp):
    """Augmented assignment inside a string-call lambda."""
    h = hfp
    src = (
        'T1 = "I = 0\\NI += 5\\NRETURN I"\n'
        'T1()'
    )
    assert tp._eval(h, src) == 5


def test_string_call_if_inside_while(hfp):
    h = hfp
    src = (
        'T1 = "N = 5\\NH = 0\\NI = 0\\NWHILE I < N:\\N    IF I < 3:\\N        H = H + 1\\N    I = I + 1\\NRETURN H"\n'
        'T1()'
    )
    assert tp._eval(h, src) == 3


def test_string_call_float_compare_in_if(hfp):
    h = hfp
    src = (
        'T1 = "X = 0.5\\NIF X*X < 1.0:\\N    RETURN 1\\NRETURN 0"\n'
        'T1()'
    )
    assert tp._eval(h, src) == 1


def test_montecarlo_string_call_n5(hfp):
    """Same body as the full version but n=5 — bisect the failure."""
    h = hfp
    src = (
        'T1 = "N = 5\\N'
        'HITS = 0\\N'
        'I = 0\\N'
        'WHILE I < N:\\N'
        '    X = RND()\\N'
        '    Y = RND()\\N'
        '    IF X*X + Y*Y < 1.0:\\N'
        '        HITS += 1\\N'
        '    I += 1\\N'
        'RETURN 4 * HITS"\n'
        'T1()'
    )
    tp._eval(h, src)


def test_montecarlo_string_call_n20(hfp):
    h = hfp
    src = (
        'T1 = "N = 20\\N'
        'HITS = 0\\N'
        'I = 0\\N'
        'WHILE I < N:\\N'
        '    X = RND()\\N'
        '    Y = RND()\\N'
        '    IF X*X + Y*Y < 1.0:\\N'
        '        HITS += 1\\N'
        '    I += 1\\N'
        'RETURN 4 * HITS"\n'
        'T1()'
    )
    tp._eval(h, src)


import pytest


@pytest.mark.parametrize("n", [6, 8, 10, 12, 15])
def test_mc_string_call_bisect_n(hfp, n):
    h = hfp
    src = (
        f'T1 = "N = {n}\\N'
        'HITS = 0\\N'
        'I = 0\\N'
        'WHILE I < N:\\N'
        '    X = RND()\\N'
        '    Y = RND()\\N'
        '    IF X*X + Y*Y < 1.0:\\N'
        '        HITS += 1\\N'
        '    I += 1\\N'
        'RETURN 4 * HITS"\n'
        'T1()'
    )
    tp._eval(h, src)


@pytest.mark.parametrize("n", [12, 15, 20, 30])
def test_mc_inline_bisect_n(hfp, n):
    """Same as bisect_n but inline (no string-call lambda).
    n=30 needs ~3M steps; bump budget for that case."""
    h = hfp
    src = (
        f'N = {n}\n'
        'HITS = 0\n'
        'I = 0\n'
        'WHILE I < N:\n'
        '    X = RND()\n'
        '    Y = RND()\n'
        '    IF X*X + Y*Y < 1.0:\n'
        '        HITS += 1\n'
        '    I += 1\n'
        '4 * HITS'
    )
    tp._eval(h, src, max_steps=5_000_000)


def test_montecarlo_via_string_call(hfp):
    h = hfp
    """User's exact path: assign source as string, call as lambda via T1()."""
    src = (
        'T1 = "N = 20\\N'
        'HITS = 0\\N'
        'I = 0\\N'
        'WHILE I < N:\\N'
        '    X = RND()\\N'
        '    Y = RND()\\N'
        '    IF X*X + Y*Y < 1.0:\\N'
        '        HITS += 1\\N'
        '    I += 1\\N'
        'RETURN 4 * HITS"\n'
        'T1()'
    )
    tp._eval(h, src)
