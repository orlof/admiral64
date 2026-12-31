# Disk

## Saving and loading
```python
d = [1:2, "hi":[1, 2, 3]]
save("data", d)
d = load("data")
```

- `save(name, value)` replaces an old file. The value can be a number, string, list, dictionary, tuple, `bytearray` or a structure made of these.
- If the same object is in the structure many times, or the structure contains itself, it comes back the same way.
- A program is a string, so it is saved in the same way: `save("game", p)`. A compiled function cannot be saved (`TypeError`).
- A program can be run straight from disk: `load("sieve")()`. The text is freed bit by bit as it is compiled.
- Files have a single format: a SEQ file with a 6-byte header and the objects as they are in memory
  ([`src/image.asm`](../src/image.asm)). Any other file gives a `ValueError`. `make` converts the text files in the directory `samples/` to the disk.

## Listing and commands
`files()` returns the contents of the disk as a list. The items are name, blocks and type. The last name is empty, and its blocks are the free
space on the disk:

```
[("fibo", 1, "seq"), ("balls", 9, "seq"), ("", 505, "")]
```

`dos(command)` sends a command of at most 36 characters to the drive. An error from the drive is an `OSError`.

| Command | What it does |
|---|---|
| `dos("s0:name")` | deletes a file |
| `dos("r0:new=old")` | renames a file |
| `dos("n0:name,id")` | formats the disk |

## qdisk: faster loading
`qdisk` speeds up `load` and [the return of the compiler](Memory.md#the-compiler) on a 1541 (also 1541-II and 1571). It is on from the start if the
system was started with the fast loader: the same transfer then works on this machine.

| `load`, including opening the file | Kernal | `qdisk` |
|---|---:|---:|
| `hamurabi`, 20 blocks | 13.7 s | 3.7 s |
| `shell`, 16 blocks | 11.2 s | 3.9 s |
| `balls`, 9 blocks | 6.8 s | 2.5 s |
| `fibo`, 1 block | 1.2 s | 1.2 s |
| return of the compiler, 28 blocks | 18.7 s | 4.1 s |

The times were measured with the sizes in the table. Now `hamurabi` has 21 blocks and `shell` 17, so they take slightly longer. If the drive motor
has stopped, add about a second.

```python
del qdisk                       # normal loading from the next collection on
qdisk = load("qdisk")()         # on again
```

- It takes 448 bytes of heap including its name. `save`, `files` and `dos` work as before and do not get faster.
- The drive's part stays in the drive from startup and works with other disks too. If the drive is reset or turned off, the part is read again
  from the file `&QDISK`; if the disk does not have it, `load` uses the Kernal.
- The Kernal is also used with other drives (1581, SD2IEC), on an NTSC machine and whenever there is a transfer error.
- Sprites other than the status display are hidden during loading.

## System files
If you copy the system to another disk, take all four:

| File | Contents |
|---|---|
| `LOADER` | the fast loader, first file on the disk |
| `&QDISK` | the drive's part |
| `ADMIRAL` | the system |
| `COMPILER` | the compiler, read again after it has made room |
