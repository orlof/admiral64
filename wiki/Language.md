# Language

The Admiral language resembles Python but is only a part of it. This page tells what the language has, where it differs from Python and what
its limits are. The built-in functions are on the page [Functions](Functions.md).

## What the language has
- **Types:** integer, float, `True`, `False`, `None`, string, list, tuple, dictionary, `bytearray` and function
- **Operators:** `+ - * / // % & | ^ << >>`, comparisons, also chained (`0 <= x < 40`), `is`, `in`, `and`, `or`, `not`, `a if c else b`
- **Assignment:** `+=` etc., `a = b = 0`, `a, b = b, a`, `a[i] = v`, `a[i] += v`, `a[i], a[j] = a[j], a[i]`, `del a[i]`
- **Slices:** `a[1:3]`, `a[:-1]`
- **Statements:** `if`/`elif`/`else`, `while`, `for x in seq`, `for a, b in seq`, `break`, `continue`, `pass`, `def`, `return`, `global`,
  `nonlocal`, `del`, `try`/`except`, `raise`
- **List comprehension:** `[x * x for x in range(10) if x % 2]`
- **A comment** starts with `#`, and statements on one line can be separated with a semicolon
- An expression continues on the next line while a `(` or `[` is open

Numbers are written as `255`, `0xff`, `1.5` or `1e3`. A string is `"..."`, `'...'` or the multi-line `"""..."""`, where `\n` is a newline.

There are no classes, `import`, `lambda`, `with`, generators, decorators, sets, f-strings, `%` formatting, power operator `**` or `assert`.

## Text is code
A string can be run: `()` after it compiles and runs it.

```python
load("fibo")()                  # a program from disk
"x = 1; print(x)"()             # a program from a string
"1+2"()                         # the value is 3
```

- The program runs as if it had been typed at the prompt, even when called inside a function: variables and `def name(...)` are global.
- The value is the last expression evaluated in the last block. If the last thing is, for example, an assignment or a `def`, the value is
  `None`.
- **If the text starts with a `def` without a name, it is a function:** `"def(x): return x * 2"(21)` is 42. A nameless `def` is always the only
  statement in the text; helper functions are written inside it. There is no `exec`.
- The text is read one statement or function at a time, so a syntax error is noticed only when it is reached.
- A program uses the same variables as the prompt. If the program is in the variable `p` and sets a variable `p` itself, its text is lost.

## Functions
```python
def area(x, y=10):
  return x * y
area(2)                         # 20
```

- A function is a value: it can be assigned to a variable, put in a list or passed as an argument.
- An inner function sees the variables of the outer functions and can change them if they are declared `nonlocal`. It can also call itself and
  its sibling inner functions.
- **An inner function can only be called by name,** see [Differences from Python](#differences-from-python).
- The name of a built-in function is reserved only when followed by `(`: `color = 5` works. `def color():` replaces the built-in function, and
  `del color` restores it.

## Errors
```python
try:
  x = int(input("number: "))
except ValueError as e:
  print("not a number", err())
```

- Exceptions: `Exception TypeError NameError ValueError IndexError KeyError ZeroDivisionError OverflowError MemoryError RecursionError
  OSError KeyboardInterrupt SyntaxError`. You cannot define your own.
- `raise X("message")` raises an exception, and `raise` alone raises the caught one again. The message and the line are kept.
- `e` is the message, or the name of the exception if there is no message.
- `err()` is the latest error in the same form as at the prompt, for example `NameError: q line 3`, or `""` if there has been no error during
  this command. A new error or a disk command changes it.
- A plain `except:` also catches RUN/STOP, as in CPython; `except Exception:` does not. The interrupt comes when the key is released.
- There is no `finally` or `else` part. At most 16 `try` blocks can be nested.

## Differences from Python

| Topic | Admiral |
|---|---|
| Dictionary | in square brackets: `[1: 2, "a": 3]`, an empty one is `[:]` |
| Dictionary order | always key order: numbers by size first, then `None`, strings and tuples. This applies to loops, `keys()` and printing |
| Printing | no space after `:`, so that more fits on the screen: `[1:2, 'a':3]` |
| `d.name` | the same as `d["name"]`, see [Objects](Objects.md) |
| Bitwise not | `^x`, because the keyboard has no tilde. `a ^ b` is XOR |
| `range()` | lazy only in a `for` loop and a list comprehension. Elsewhere a list: `print(range(3))` prints `[0, 1, 2]` |
| `enumerate()` | returns a list |
| `bytearray` | is printed and converted by `str` as `<bytearray: 231>`, where the number is the length. `list(b)` shows the contents |
| `==` on `bytearray` | tells only whether they are the same object. Compare contents with `list(a) == list(b)` |
| Default argument | evaluated on every call: `def f(a=[])` always gets a new list, and `def f(a=k)` uses the current value of `k` |
| Inner function as a value | `return h`, `x = h`, `g(h)` and `[h]` are a `SyntaxError`, and so is assigning to the name of an inner function. The variables are on the stack and disappear when the outer function returns |
| `items += [x]` | makes a new list |
| `int("1.5")` | is 1, not an error |
| Characters | PETSCII: `ord("a")` is 65 and `ord("A")` is 193 |

These are missing:

- slice step (`a[::2]`), assigning to a slice and deleting a slice
- keyword arguments (`f(y=2)`), `*args`, and `sep` of `print`
- parentheses in the targets of assignments and `for` loops: `(a, b) = t`, `a, (b, c) = t` and `for i, (k, v) in ...` give a `SyntaxError`.
  Unpack in two steps: `a, t = f()` and `b, c = t`
- two `for`s in the same list comprehension
- ordering of lists and tuples (`(1, 2) < (1, 3)`); `==` works

## Numbers
- Integers -65536...65535 are fast and need no heap memory. A larger one becomes a 5-byte number and changes back when the value fits again.
- Integers are exact up to 32 bits; larger ones are rounded.
- `& | ^`, `^x` and `>>` work only on integers -65536...65535, others give a `TypeError`. `x << n` is a multiplication: `n` is at most 15
  (otherwise `ValueError`), but the result can be larger.
- Floats are calculated by the BASIC ROM, so the precision is about 9 digits and the largest number about 1.7e38.

## Limits

| Topic | Limit |
|---|---|
| Program line | 190 characters. Inside parentheses an expression can be split over lines |
| Prompt line and `input` | prompt and input 79 characters together, in the shell a command can have 160 |
| Different names in use at the same time | 253, then `MemoryError: too many names` |
| Own names in a function and its inner functions together | 64. An inner function and a `global` or `nonlocal` name take two, using an outer variable takes none |
| Nested calls | 64 |
| Nested functions | 9 levels |
| Program size | over 30 kB when run, about 18 kB in the editor |

- A name is in use if the global has a value or some code refers to it. Unused names are collected when all 253 are taken; this takes 0.4-1.5 s.
- `global` and `nonlocal` must come before assigning to the name, and a parameter cannot be declared (`SyntaxError`, as in Python).
- `find`, `split` and `in` can search for at most 255 characters.
- A nested tuple as a key (`((1, [2]), 3)`) is not always noticed to contain a mutable list.

## Speed tips
- A local variable is faster than a variable of an outer function: the difference is 0.14 ms, and every call in between adds 0.02 ms.
- `0 <= x and x < 320` is about 0.6 ms faster than `0 <= x < 320`.
- Put a library function in a variable before a loop: `plot = m.plot` halves the time of the call.
- Calling a function that has default arguments is 0.15-0.25 ms slower.
- Dictionary lookup is a binary search: even with hundreds of keys it takes less than 3 ms. Adding a new key moves the larger keys (filling a
  dictionary with 400 keys takes about 16 ms per key).
- A caught error takes about 2 ms.
- The module `qmath` speeds up floats, multiplication and division, see [Memory](Memory.md#the-fast-math-module-qmath).
