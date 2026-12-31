# one neuron learns an AND gate (from the Admiral64 program neuron)
# the work is in a function: only its run time is measured
def train():
    t = ticks()
    x1 = [0, 0, 1, 1]
    x2 = [0, 1, 0, 1]
    y = [0, 0, 0, 1]
    w1 = w2 = b = 0.0
    print("training")
    for e in range(100):
        if e % 10 == 0: print("round", e)
        for i in range(4):
            p = 1 / (1 + exp(-(x1[i] * w1 + x2[i] * w2 + b)))
            d = (y[i] - p) * 0.5
            w1 += d * x1[i]
            w2 += d * x2[i]
            b += d
    print("AND-gate simulation")
    for i in range(4):
        p = 1 / (1 + exp(-(x1[i] * w1 + x2[i] * w2 + b)))
        print(x1[i], x2[i], int(p * 100 + 0.5), "%")
    t = (ticks() - t) & 65535       # the counter is 16 bits
    print("time", int(t / 6 + 0.5) / 10, "s")
print("C64-NEURON")
train()
