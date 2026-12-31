"""Test of the disk functions: load/save/files, running text and the line numbers of errors."""
import pathlib, sys, tempfile
sys.path.insert(0, str(pathlib.Path(__file__).parent.parent / "tools"))
import run

PROG = "\n".join(["# test program", "def f(a):", "", "    # comment then empty line", "    b = a + 1", "",
                  "    return b / (a - 3)"] + [f"v{i % 9} = 'string {i}'" for i in range(60)] +
                 ["x = [1, 2]", "print(f(1), v5)", "if x:", "    x.append(3)", "else:", "    pass", "",
                  "for i in range(5):", "    print(f(i))", "print('not here')", ""])
LOOP = "for i in range(2):\n    save('z', 'abc')\n    print(files()[-1][0] == '')\nprint('line intact', i)\n"      # files and save in a loop
FILES = {"loop": LOOP, "p1": PROG, "syn": "x = 1\n\ndef g():\n    y = 1\n\n    z = = 2\n", "solo": "print('ended')",
         "run": "def h():\n    return [1][1]\n\nprint(5)\n# x\nk = h()\nprint(6)\n",
         "late": "\n" * 300 + "".join(f"a{i % 50} = {i}\n" for i in range(150)) + "print(a1)\nprint(missing)\n"}
RUN1 = ["-1.0 string 59", "-0.333333333", "-1.0", "-3.0", "ZeroDivisionError line 7"]
SCRIPT = [("load('p1')()", RUN1), ("print('goes on')", ["goes on"]), ("p = load('p1')", []), ("save('p2', p)", []),
          ("p()", RUN1), ("load('missing')", ["OSError: 62, file not found,00,00"]), ("load('p2')()", RUN1),
          ("save('p2', p)", []), ("load('syn')()", ["SyntaxError line 6"]), ("load('run')()", ["5", "IndexError line 2"]),
          ("load('solo')()", ["ended"]), ("load('late')()", ["101", "NameError: missing line 452"]),
          ("''()", []), ("print(len(p), p == load('p2'))", [f"{len(PROG)} True"]), ("save('x', [print])", ["NameError: print"]),
          ("save(1, 'x')", ["TypeError"]), ("print([f for f in files() if f[0] in ['p2', 'solo']])", ["[('p2', 5, 'seq'), ('solo', 1, 'seq')]"]),
          ("print(sum([f[1] for f in files()]), files()[-1][1] > 500, len(files()[0]))", ["664 True 3"]), ("load('loop')()", ["True", "True", "line intact 1"]),
          ("save('temp', 1)", []), ("dos('r0:new name=temp')", []), ("print(load('new name'))", ["1"]), ("load('temp')", ["OSError: 62, file not found,00,00"]),
          ("dos('s0:new name')", []), ("load('new name')", ["OSError: 62, file not found,00,00"]), ("dos('q')", ["OSError: 31, syntax error,00,00"]),
          ("dos(1)", ["TypeError"]), ("dos('s0:' + 'x' * 34)", ["ValueError"]), ("dos('')", ["ValueError"]), ("save('x' * 17, 1)", ["ValueError"]), ("dos = 5", []), ("print(dos)", ["5"])]


def main(prg):
    saved = []
    def after(d):
        saved.append((d / "p2.s").read_bytes() if (d / "p2.s").exists() else None)
    with tempfile.TemporaryDirectory() as d:
        p = pathlib.Path(d) / "disk.py"
        p.write_text("".join(f"{s}\nprint({9000 + i})\n" for i, (s, _) in enumerate(SCRIPT)))
        got = run.run(p, prg=prg, files=FILES, after=after)
    bad, a = [], 0
    for i, (s, want) in enumerate(SCRIPT):
        if str(9000 + i) not in got: bad.append((s, "did not continue", got[a:])); break
        b = got.index(str(9000 + i)); part = got[a:b]; a = b + 1
        if [x.lower() for x in part] != [x.lower() for x in want]: bad.append((s, part))
    if [run.ungraph(x) for x in saved] != [run.petscii(PROG)]: bad.append("p2 does not match the original")
    return not bad, f"{len(SCRIPT)} commands, wrong: {bad}"
