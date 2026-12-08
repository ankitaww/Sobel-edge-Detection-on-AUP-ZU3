import numpy as np, struct, sys
rng = np.random.default_rng(1)
f = np.float32
def bits(x): return struct.unpack('<I', struct.pack('<f', float(x)))[0]
lines = []
def rint(hi):
    k = rng.integers(0, 4)
    if k == 0: return int(rng.integers(0, 64))
    if k == 1: return int(rng.integers(0, 1 << 24))
    return int(rng.integers(0, hi))
for _ in range(60000):
    op = rng.integers(0, 3)
    if op == 1:   # div: int/int, den != 0
        a = f(rint(1 << 24)); b = f(max(1, rint(65536)))
        r = f(a / b); lines.append((1, bits(a), bits(b), bits(r)))
    elif op == 2: # sub of two non-negative quotients
        n1, d1, n2, d2 = rint(1<<24), max(1, rint(65536)), rint(1<<24), max(1, rint(65536))
        if rng.integers(0, 4) == 0:   # near-equal operands
            n2, d2 = n1, d1
            if rng.integers(0, 2): n2 = n1 + int(rng.integers(-3, 4)); n2 = max(n2, 0)
        a = f(f(n1) / f(d1)); b = f(f(n2) / f(d2))
        r = f(a - b); lines.append((2, bits(a), bits(b), bits(r)))
    else:         # mul: positive*positive or positive*negative
        k = rng.integers(0, 3)
        if k == 0: a = f(rint(65536)); b = f(max(1, rint(65536)))
        else:
            a = f(f(rint(1<<24)) / f(max(1, rint(65536)))); b = f(f(rint(1<<24)) / f(max(1, rint(65536))))
            if rng.integers(0, 2): b = f(-b)
        r = f(a * b); lines.append((0, bits(a), bits(b), bits(r)))
with open('fp_vectors.txt', 'w') as fh:
    for op, a, b, r in lines: fh.write(f"{op} {a:08x} {b:08x} {r:08x}\n")
print(len(lines))
