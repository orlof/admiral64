# Command shell: help shows the help, quit exits
def shell():
  # w prompt, s initial text, h history
  # -> [line without surrounding spaces, position in history], RUN/STOP None
  def line(w, s, h):
    nonlocal u
    if peek(211): print()
    s = list(s)                 # characters as a list: inserting makes no new strings
    n = len(w)
    p = len(s)
    k = len(h)
    i = -1                      # draw from here, -1 = the prompt too
    m = o = 0                   # old length, key
    while True:
      if i < 0:
        poke(646, a[0])
        print(w, end="")
        poke(646, a[1])
        r = peek(214)
        i = 0
      q = n + i
      at(q % 40, r + q // 40)
      e = m + 1 - len(s)        # no max or min: they allocate memory, and a collection would stall typing
      if e < 1: e = 1
      x = s[i] if i + 1 == len(s) else "".join(s[i:])
      print(x, end=" " if e == 1 else " " * e)
      poke(212, 0)              # quote mode off
      m = len(s)
      r = peek(214) - (n + m + e) // 40     # the screen may scroll
      if o == 13 or o == 3:
        print()
        if o == 3: return None
        while s and s[-1] == " ": s.pop()
        while s and s[0] == " " and w == "py> ": s.pop(0)     # in a block the leading spaces are indentation
        return ["".join(s), k]
      q = n + p
      at(q % 40, r + q // 40)
      poke(207, 0)
      poke(204, 0)              # the Kernal blinks the cursor
      try:
        c = key()
        while c == "": c = key()
      except KeyboardInterrupt:
        poke(198, 0)
        c = chr(3)
      poke(204, 1)
      o = ord(c)
      i = p
      if o & 127 > 31:
        if m < 160:
          s.insert(p, c)
          p += 1
      elif o == 20:
        if p:
          p -= 1
          s.pop(p)
      elif o == 157:
        if p: p -= 1
      elif o == 29:
        if p < m: p += 1
      elif o == 19: p = 0
      elif o == 133:            # F1: status display (lib/status.asm), from disk only if not in memory
        if peek(0x315) == 3: off()
        else:
          if u is None: u = load("status")
          u.status()
      elif o == 147:
        cls()
        i = -1
      elif o == 145 and k or o == 17 and k < len(h):
        if k == len(h): d = s   # the unfinished line
        k += 1 if o == 17 else -1
        s = list(h[k][0]) if k < len(h) else d
        p = len(s)
        i = 0
      if i > p: i = p

  # interrupt back to the Kernal (this order: the intermediate $ea34 is valid) and sprite off
  def off():
    poke(0x315, 0xea)
    poke(0x314, 0x31)
    poke(0xd015, peek(0xd015) & 127)
    poke(0xd01d, peek(0xd01d) & 127)    # normal width

  # files (f = True) or vars. Longer than a screen goes to the pager if less is on the disk and memory allows. Otherwise lines print at once
  def show(f):
    # value s as text; only the start of a long one, at least n characters. str() would format nested values in full
    def text(s, n):
      d = False                 # dictionary
      try:
        if str(s[:0])[:1] == "<": return str(s)     # bytearray: only the size
        s = s[:n]
      except Exception:
        try: d = len(s) > -1
        except Exception: return str([s])[1:-1]   # number or function
      try: return str([s + ""])[1:-1]
      except Exception: pass
      o = ""
      for i in s:
        if o != "": o += ", "
        o += text(i, n - len(o))
        if d and len(o) < n: o += ":" + text(s[i], n - len(o))
        if len(o) > n - 3: break
      if d: return "[" + (o or ":") + "]"
      if s == tuple(s): return "(" + o + (",)" if len(s) == 1 else ")")
      return "[" + o + "]"

    o = files() if f else [n for n in sorted(dir()) if n != "shell"]
    m = peek(12) + 16 + len(o) // 4     # room needed: peek(12) is the lower limit of the heap and peek(179) its bottom after the last collection (pages), 0 = none yet
    p = None
    if len(o) > 24 and (peek(179) or 208) > m:
      try:
        p = load("less")        # loading collects garbage
        if peek(179) <= m: p = None
      except Exception: pass
    l = []
    for i in o:
      if f:
        n, k, s = i
        k = str(k)
        s = k + " " * (5 - len(k)) + n + " " * (18 - len(n)) + s if n else k + " blocks free"
      else:
        s = i()                 # a name is a program whose value is the variable
        try: s = text(s, 40)
        except Exception: s = "..."
        s = i + " = " + s
        if len(s) > 39: s = s[:36] + "..."
      if p: l.append(s)
      else: print(s)
    if p: p(chr(13).join(l))

  u = None                      # status display library, when loaded
  h = []                        # history: a command is a list of lines
  # shell colors: output, background, border. A program may change them, the prompt restores them
  t = [peek(646), peek(0xd021) & 15, peek(0xd020) & 15]
  e = ""                        # error
  f = False                     # out of memory, and no line has been read since
  poke(0xdbff, 8)               # marker byte, see below: the logo keeps its colors
  print("Type help for commands")
  try:                          # status display on, if it is on the disk and the interrupt is free
    if peek(0x315) == 0xea:
      u = load("status")
      u.status()
  except KeyboardInterrupt: pass
  except Exception: pass
  while True:
    try:
      color(t[0], t[1], t[2])
      # leaving graphics mode recolors the whole screen, also the invisible marker byte: then do it again in our color
      if peek(0xdbff) & 15 != 8: poke(0x101c, 128)
      sys(0x1004)               # text mode
      poke(0xdbff, 8)
      if e != "":
        poke(204, 1)            # cursor off
        if e[:1] == "K": poke(198, 0)   # RUN/STOP is also in the key queue
        if e[:3] == "Mem":
          if f: break           # no room for the shell to run: to the system prompt
          f = True
          h = []
      # colors of prompt, input and error; one equal to the background becomes the output color
      a = [t[0] if c == t[1] else c for c in [5, 1, 10]]
      if e != "":
        if peek(211): print()
        poke(646, a[2])
        print(e)
        e = ""
      v = line("py> ", "", h)
      f = False
      if v is None: continue
      s = v[0]
      if s == "": continue
      if s == "quit": break
      b = [s]
      if s[-1:] in [":", ",", "(", "["] or s.split(" ")[0] in ["if", "for", "while", "try:", "def"]:
        k = v[1]
        o = h[k] if k < len(h) else []
        while True:
          s = b[-1]             # line from history, or indentation
          n = 0
          while s[n:n + 1] == " ": n += 1
          if s[-1:] == ":": n += 2
          v = line("..> ", o[len(b)] if len(b) < len(o) else "" if o else " " * n, [])
          if v is None: break
          s = v[0]
          if s == "": break
          b.append(s)
        if v is None: continue
      if h[-1:] != [b]: h.append(b)
      if len(h) > 20: h.pop(0)
      poke(646, t[0])
      if b == ["help"]:
        print("""files      list the disk
vars       list variables
reset()    clear memory, leave shell
quit       leave the shell
up/down    earlier commands
home, clr  start of line, clear screen
run/stop   cancel
f1         status on/off
An empty line ends a block.""")
      elif s in ["files", "vars"]: show(s == "files")
      else:
        v = chr(13).join(b)()
        if s[:6] == "color(": t = [peek(646), peek(0xd021) & 15, peek(0xd020) & 15]
        poke(646, t[0])
        if v is not None: print(str([v])[1:-1])
      v = None
    except KeyboardInterrupt: e = "KeyboardInterrupt"
    except Exception: e = err()
  if peek(0x315) == 3: off()
  poke(646, t[0])
shell()
