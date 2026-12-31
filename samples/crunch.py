# Interface Age 6/1980: primes 1-1000 by division
print("starting:")
for n in range(1, 1001):
    prime = True
    for k in range(2, 501):
        l = n // k
        if l == 0: break
        if l > 1 and n == l * k:
            prime = False
            break
    if prime: print(n, end=" ")
print()
print("finished.")
