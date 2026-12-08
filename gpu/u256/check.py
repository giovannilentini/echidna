#!/usr/bin/env python3
"""Differential test of u256.glsl: random + edge-case inputs, GPU results vs
exact Python integers with EVM semantics. Usage: ./check.py [N] [seed]"""
import os, random, struct, subprocess, sys

M = 1 << 256
MASK = M - 1
HERE = os.path.dirname(os.path.abspath(__file__))

def s(x):  # unsigned -> signed
    return x - M if x >> 255 else x

def u(x):  # signed -> unsigned
    return x & MASK

def sdiv(a, b):
    if b == 0: return 0
    q = abs(s(a)) // abs(s(b))
    return u(-q if (s(a) < 0) != (s(b) < 0) else q)

def smod(a, b):
    if b == 0: return 0
    r = abs(s(a)) % abs(s(b))
    return u(-r if s(a) < 0 else r)

def byte(i, x):
    return 0 if i >= 32 else (x >> (8 * (31 - i))) & 0xff

def signextend(b, x):
    if b >= 31: return x
    bit = 8 * b + 7
    low = x & ((1 << (bit + 1)) - 1)
    return u(low - (1 << (bit + 1))) if (x >> bit) & 1 else low

def sar(sh, v):
    if sh >= 256: return MASK if s(v) < 0 else 0
    return u(s(v) >> sh)

OPS = [
    ("ADD", lambda a, b: (a + b) & MASK),
    ("MUL", lambda a, b: (a * b) & MASK),
    ("SUB", lambda a, b: (a - b) & MASK),
    ("DIV", lambda a, b: 0 if b == 0 else a // b),
    ("SDIV", sdiv),
    ("MOD", lambda a, b: 0 if b == 0 else a % b),
    ("SMOD", smod),
    ("EXP", lambda a, b: pow(a, b, M)),
    ("LT", lambda a, b: int(a < b)),
    ("GT", lambda a, b: int(a > b)),
    ("SLT", lambda a, b: int(s(a) < s(b))),
    ("SGT", lambda a, b: int(s(a) > s(b))),
    ("EQ", lambda a, b: int(a == b)),
    ("ISZERO", lambda a, b: int(a == 0)),
    ("AND", lambda a, b: a & b),
    ("OR", lambda a, b: a | b),
    ("XOR", lambda a, b: a ^ b),
    ("NOT", lambda a, b: a ^ MASK),
    ("BYTE", byte),
    ("SHL", lambda a, b: 0 if a >= 256 else (b << a) & MASK),
    ("SHR", lambda a, b: 0 if a >= 256 else b >> a),
    ("SAR", sar),
    ("SIGNEXTEND", signextend),
]

def edge_values():
    v = [0, 1, 2, 3, 7, 31, 32, 33, 255, 256, 257, 2**32 - 1, 2**32, 2**64 - 1, 2**64,
         2**128, 2**255 - 1, 2**255, 2**255 + 1, MASK, MASK - 1, u(-2), u(-7), 10**18]
    v += [1 << k for k in range(0, 256, 17)]
    v += [(1 << k) - 1 for k in range(1, 256, 23)]
    return v

def rand_value(rng):
    kind = rng.randrange(6)
    if kind == 0: return rng.getrandbits(256)
    if kind == 1: return rng.getrandbits(rng.randrange(1, 257))       # random size
    if kind == 2: return rng.randrange(300)                           # shift amounts, indices
    if kind == 3: return u(-rng.getrandbits(rng.randrange(1, 256)))   # negative
    if kind == 4:  # some limbs zero, some full
        return sum((rng.choice([0, 0xffffffff, rng.getrandbits(32)]) << (32 * i)) for i in range(8))
    return rng.choice(edge_values())

def to_limbs(x):
    return struct.pack("<8I", *[(x >> (32 * i)) & 0xffffffff for i in range(8)])

def main():
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 20000
    rng = random.Random(int(sys.argv[2]) if len(sys.argv) > 2 else 1)
    edges = edge_values()
    cases = [(a, b) for a in edges for b in edges]
    cases += [(rand_value(rng), rand_value(rng)) for _ in range(n)]
    tmp = os.environ.get("TMPDIR", "/tmp")
    inp, outp = os.path.join(tmp, "u256-in.bin"), os.path.join(tmp, "u256-out.bin")
    with open(inp, "wb") as f:
        for a, b in cases:
            f.write(to_limbs(a) + to_limbs(b))
    subprocess.run([os.path.join(HERE, "u256test"), os.path.join(HERE, "test.spv"), inp, outp, str(len(OPS))], check=True)
    data = open(outp, "rb").read()
    fails = {}
    for t, (a, b) in enumerate(cases):
        for k, (name, ref) in enumerate(OPS):
            off = (t * len(OPS) + k) * 32
            limbs = struct.unpack_from("<8I", data, off)
            got = sum(l << (32 * i) for i, l in enumerate(limbs))
            want = ref(a, b)
            if got != want:
                fails.setdefault(name, []).append((a, b, got, want))
    total = len(cases) * len(OPS)
    bad = sum(len(v) for v in fails.values())
    print(f"{len(cases)} cases x {len(OPS)} ops = {total} checks, {bad} wrong")
    for name, lst in fails.items():
        a, b, got, want = lst[0]
        print(f"  {name}: {len(lst)} wrong, e.g. a={a:#x} b={b:#x} got={got:#x} want={want:#x}")
    sys.exit(1 if bad else 0)

if __name__ == "__main__":
    main()
