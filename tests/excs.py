try:
    print(1 / 0)
    print("no")
except ZeroDivisionError:
    print("zero")
print("continues")
try:
    print("ok")
except:
    print("no")
def kind(n):
    try:
        if n == 0:
            return [1][5]
        elif n == 1:
            return {}["k"]
        elif n == 2:
            return "a" + 1
        elif n == 3:
            return int("zz")
        elif n == 4:
            return missing
        elif n == 5:
            raise ValueError("own")
        return "no error"
    except IndexError:
        return "index"
    except KeyError:
        return "key"
    except TypeError:
        return "type"
    except NameError:
        return "name"
    except ValueError as e:
        return "value"
for i in range(7):
    print(i, kind(i))
try:
    raise ValueError("own message")
except ValueError as e:
    print("message:", e)
def deep(n):
    if n == 0:
        raise KeyError
    deep(n - 1)
for i in range(3):
    try:
        deep(i * 5)
    except KeyError:
        print("deep", i)
for i in range(6):
    try:
        if i == 1:
            continue
        if i == 4:
            break
        print("i", i)
    except:
        print("no")
i = 0
while i < 40:
    try:
        i += 1
        if i % 2:
            continue
        x = 1 // (i % 4)
    except ZeroDivisionError:
        x = 5
print("loop", i, x)
try:
    try:
        raise IndexError("inner")
    except KeyError:
        print("no")
except IndexError as e:
    print("outer", e)
try:
    try:
        1 / 0
    except ZeroDivisionError:
        print("a")
        raise
except ZeroDivisionError:
    print("b")
def nest(n):
    for k in [1, 2, 3]:
        for m in range(3):
            try:
                if m == n:
                    return k, m
            except:
                pass
    return None
print(nest(2), nest(1), nest(7))
def f(a):
    try:
        b = a[0]
    except Exception as err:
        b = -1
    return b
print(f([8]), f([]), f(5))
def rec(n):
    return rec(n + 1)
try:
    rec(0)
except RecursionError:
    print("recursion")
t = 0
for i in range(100):
    try:
        t += i
        if i % 10 == 0:
            raise ValueError
    except ValueError:
        t += 1
print(t)
print(1 + 2, [1, 2, 3])
try:
    print(max([]))
except ValueError:
    print("empty max")
try:
    a, b = [1, 2, 3]
except ValueError:
    print("unpack")
