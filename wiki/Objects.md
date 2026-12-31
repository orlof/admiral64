# Objects

A dictionary works as a lightweight object. There are no classes, inheritance or bound methods: an ordinary function creates the object.

```python
def move(self, dx, dy):
  self.x += dx
  self.y += dy
def Point(x, y):
  return ["x": x, "y": y,
          "move": move]
p = Point(1, 2)
p.move(10, 20)
print(p.x)              # 11
```

- `p.x` is the same as `p["x"]`, also in assignment and `del`. A missing name gives a `KeyError`.
- `p.move(...)` calls the function in the dictionary and passes `p` as its first argument. `self` is passed only in this form.
- The name is looked up on every call. In a loop a library function is faster from a variable, for example `plot = m.plot` before the loop.
- The name of a built-in method (`get items pop append` etc.) means the built-in method when followed by `(`. Otherwise it is an ordinary key:
  `p.items = [1]` and `p.items.append(2)` work.

## Objects that can be saved
A function cannot be saved to disk, but text can. That is why a method can also be text with a nameless `def`. The object then contains only
data, so `save` and `load` work:

```python
p = ["x": 1, "move": "def(self, dx): self.x += dx"]
p.move(10)
save("point", p)
```

- The text sees its own parameters and the global variables, not the local variables of the caller.
- Program text has no arguments, so it cannot be a method (`TypeError`).
- A nameless `def` is compiled on the first call (about 0.3-0.8 s). The compiled code stays in memory, so the next calls are as fast as those of
  a function. When memory runs out, compiled code is removed and made again if needed.
- Keep the text in a variable or an object: a string that is put together again each time is also compiled each time. Program text is compiled
  on every run.
