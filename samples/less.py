# Text pager: less = load("less"), then less(text)
# Space and b = page forward and back, arrows = line, HOME = start, q and RUN/STOP = quit
def(x):
  r = chr(13)
  l = []                        # starts of the lines in the text
  i = 0                         # start of the next line, -1 = all found
  t = 0                         # top line
  o = -9                        # top line now on the screen
  cls()
  try:
    while True:
      if i >= 0:                # one line at a time: the first page shows at once
        l.append(i)
        s = x[i:i + 40]
        k = s.find(r)
        if k >= 0: i += k + 1
        elif len(s) == 40: i += 39      # a 40th character would join the screen lines
        else:
          i = -1
          p = True              # the number of lines is known
        if i >= 0 and len(l) < t + 24: continue
      if i < 0 and t > len(l) - 24: t = len(l) - 24
      if t < 0: t = 0
      if t != o:
        a = 0                   # screen lines to draw: a..b-1
        b = 24
        if t == o + 1:          # the screen scrolls, only the bottom line is new
          print()
          a = 23
        elif t == o - 1:        # the Kernal inserts a line below the top one
          at(0, 0)
          sys(0xe965)
          poke(0xda, peek(0xda) | 128)  # and would join it to the top one
          b = 2
        for y in range(a, b):
          s = ""
          if t + y < len(l):
            k = l[t + y]
            s = x[k:k + 39]
            k = s.find(r)
            if k >= 0: s = s[:k]
          at(0, y)
          print(s, end=" " * (39 - len(s)))
        o = t
        p = True
      if p:
        at(0, 24)
        s = str(t + 1) + "-" + str(min(t + 24, len(l))) + ("" if i >= 0 else "/" + str(len(l))) + "  space/b page  q quit"
        print(s, end=" " * (39 - len(s)))
        p = False
      c = key()
      while c == "" and i < 0: c = key()
      if c == "": continue
      k = ord(c)
      if k == 3:                # RUN/STOP: if still held down, the loop is interrupted and waits for release
        while peek(145) < 128: pass
        break
      if c == "q": break
      if c == " ": t += 24
      elif c == "b": t -= 24
      elif k == 17: t += 1
      elif k == 145: t -= 1
      elif k == 19: t = 0
  except KeyboardInterrupt: poke(198, 0)        # RUN/STOP is also in the key queue
  at(0, 24)
  print(" " * 39, end="")
  at(0, 24)
