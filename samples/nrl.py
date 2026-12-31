# Noel's Retro Lab: sum 1-1000 ten times
for i in range(10):
    s = 0
    for j in range(1, 1001):
        s += j
    print(".", end="")
print(s)
