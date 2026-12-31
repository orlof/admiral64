# byte sieve, 9/1981: 8191 flags, 1899 primes
size = 8191
flags = bytearray(size + 1)
print("10 iterations")
for iter in range(10):
    count = 0
    for i in range(1, size + 1):
        flags[i] = 1
    for i in range(1, size + 1):
        if flags[i]:
            prime = i + i + 1
            k = i + prime
            while k <= size:
                flags[k] = 0
                k += prime
            count += 1
print()
print(count, "primes")
