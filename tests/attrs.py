# d.name is d['name'], d.name(...) calls the function with d as the first argument
def move(self, dx, dy):
  self.x += dx
  self.y = self.y + dy
  return self
def show(self): print(self.name, self.x, self.y)
def Point(name, x, y):
  return ['name': name, 'x': x, 'y': y, 'move': move, 'show': show]
p = Point('a', 1, 2)
p.show()
p.move(10, 20).show()
q = Point('b', 0, 0)
p.friend = q
p.friend.x = 7
p.friend.move(1, 1)
q.show()
p.items = [1, 2]
p.items.append(3)
p.items[0] = 9
print(p.items, len(p.items), p.x*2, -p.x, 'y' in p, 1.5+p.x)
p.a, p.b = 5, 6
print(p.a, p.b, p['a'])
del p.a
print('a' in p, p.get ('b'))
for i in range(3): p.x -= i
print(p.x, len(p.keys()))
def f(d): return d.name + 'z'
print(f(p))
p.move (1, 1).show()
r = ['a': 1,
  'b': ['x': 2]]
r.b.x = (r.a +
  r.b.x)
print(r.b.x, r.a)
