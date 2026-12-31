# Hamurabi: govern Sumeria for ten years (David Ahl, BASIC Computer Games, 1978)
# Based on hamurabi.py, github.com/coding-horror/basic-computer-games (Unlicense),
# logic corrected to match the BASIC listing. A negative number quits, hamurabi() starts again.
def hamurabi():
  def ask(w):
    while True:
      try: return int(input(w))
      except ValueError: print("?REDO FROM START")
  def rnd5(): return int(random() * 5) + 1
  def fink():
    print("DUE TO THIS EXTREME MISMANAGEMENT YOU")
    print("HAVE NOT ONLY BEEN IMPEACHED AND THROWN")
    print("OUT OF OFFICE BUT YOU HAVE ALSO BEEN")
    print("DECLARED NATIONAL FINK!!!!")
  def refuse():
    print()
    print("HAMURABI:  I CANNOT DO WHAT YOU WISH.")
    print("GET YOURSELF ANOTHER STEWARD!!!!!")
  def reign():
    d1 = p1 = 0                 # deaths in total, average percentage
    year = d = 0                # d = starved
    p = 95                      # population
    s = 2800                    # grain in store
    e = 200                     # eaten by rats
    y = 3                       # harvest per acre, later the price of land
    a = 1000                    # acres of land
    i = 5                       # newcomers
    q = 1                       # 0 = plague
    def grain():
      print("HAMURABI:  THINK AGAIN.  YOU HAVE ONLY")
      print(s, "BUSHELS OF GRAIN.  NOW THEN,")
    def land():
      print("HAMURABI:  THINK AGAIN.  YOU OWN ONLY")
      print(a, "ACRES.  NOW THEN,")
    def verdict():
      print("IN YOUR 10-YEAR TERM OF OFFICE,")
      print(int(p1 * 10 + 0.5) / 10, "PERCENT OF THE POPULATION")
      print("STARVED PER YEAR ON THE AVERAGE, I.E.")
      print("A TOTAL OF", d1, "PEOPLE DIED!!")
      l = a / p
      print("YOU STARTED WITH 10 ACRES PER PERSON")
      print("AND ENDED WITH", int(l * 10 + 0.5) / 10, "ACRES PER PERSON.")
      print()
      if p1 > 33 or l < 7: fink()
      elif p1 > 10 or l < 9:
        print("YOUR HEAVY-HANDED PERFORMANCE SMACKS OF")
        print("NERO AND IVAN IV.  THE PEOPLE")
        print("(REMAINING) FIND YOU AN UNPLEASANT")
        print("RULER, AND, FRANKLY, HATE YOUR GUTS!!")
      elif p1 > 3 or l < 10:
        print("YOUR PERFORMANCE COULD HAVE BEEN")
        print("SOMEWHAT BETTER, BUT REALLY WASN'T TOO")
        print("BAD AT ALL.", int(p * 0.8 * random()), "PEOPLE WOULD")
        print("DEARLY LIKE TO SEE YOU ASSASSINATED")
        print("BUT WE ALL HAVE OUR TRIVIAL PROBLEMS.")
      else:
        print("A FANTASTIC PERFORMANCE!!!")
        print("CHARLEMANGE, DISRAELI, AND JEFFERSON")
        print("COMBINED COULD NOT HAVE DONE BETTER!")
    while True:
      print()
      print()
      year += 1
      print("HAMURABI:  I BEG TO REPORT TO YOU,")
      print("IN YEAR " + str(year) + ",", d, "PEOPLE STARVED,")
      print(i, "CAME TO THE CITY.")
      p += i
      if q == 0:
        p = p // 2
        print("A HORRIBLE PLAGUE STRUCK!")
        print("HALF THE PEOPLE DIED.")
      print("POPULATION IS NOW", p)
      print("THE CITY NOW OWNS", a, "ACRES.")
      print("YOU HARVESTED", y, "BUSHELS PER ACRE.")
      print("THE RATS ATE", e, "BUSHELS.")
      print("YOU NOW HAVE", s, "BUSHELS IN STORE.")
      print()
      if year == 11: return verdict()
      y = int(10 * random()) + 17
      print("LAND IS TRADING AT", y, "BUSHELS PER ACRE.")
      while True:
        q = ask("HOW MANY ACRES DO YOU WISH TO BUY? ")
        if q < 0: return refuse()
        if y * q <= s: break
        grain()
      if q == 0:
        while True:
          q = ask("HOW MANY ACRES DO YOU WISH TO SELL? ")
          if q < 0: return refuse()
          if q < a: break
          land()
        q = -q
      a += q
      s -= y * q
      print()
      while True:
        print("HOW MANY BUSHELS DO YOU WISH TO FEED")
        q = ask("YOUR PEOPLE? ")
        if q < 0: return refuse()
        if q <= s: break
        grain()
      s -= q
      print()
      while True:
        print("HOW MANY ACRES DO YOU WISH TO PLANT")
        d = ask("WITH SEED? ")
        if d < 0: return refuse()
        if d > a: land()
        elif d // 2 > s: grain()
        elif d and d >= 10 * p:
          print("BUT YOU HAVE ONLY", p, "PEOPLE TO TEND")
          print("THE FIELDS!  NOW THEN,")
        else: break
      s -= d // 2
      y = rnd5()                # harvest
      c = rnd5()                # the rats eat if c is 2 or 4
      e = 0 if c % 2 else s // c
      s += d * y - e
      i = int(rnd5() * (20 * a + s) / p / 100 + 1)
      c = q // 20               # this many were fed
      q = int(random() * 5)     # plague 20 %, as in the original
      d = 0
      if p >= c:
        d = p - c
        if d > 0.45 * p:
          print()
          print("YOU STARVED", d, "PEOPLE IN ONE YEAR!!!")
          return fink()
        p1 = ((year - 1) * p1 + d * 100 / p) / year
        p = c
        d1 += d
  cls()
  print("                HAMURABI")
  print("           CREATIVE COMPUTING")
  print("         MORRISTOWN, NEW JERSEY")
  print()
  print("TRY YOUR HAND AT GOVERNING ANCIENT")
  print("SUMERIA FOR A TEN-YEAR TERM OF OFFICE.")
  reign()
  print()
  print("SO LONG FOR NOW.")
hamurabi()
