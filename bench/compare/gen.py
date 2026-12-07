#!/usr/bin/env python3
"""gen.py - write the comparison harness's file-based datasets.

These are the succinct-structure comparison's shapes, byte for byte (same
RNG seeds and code): uniform, clustered and runs in a 10^8 universe.  The
other datasets (sparse64, longruns, oltp, and CRoaring's realdata) are
generated or loaded by the driver itself; see README.md.

Each dataset is two files in OUTDIR, both a little-endian u64 count
followed by that many little-endian u64 values:

  <name>.pos.bin  sorted, unique members
  <name>.q.bin    1,000,000 query positions, uniform in [0, universe)

A line "name universe npos" per dataset goes to OUTDIR/manifest.txt.
Deterministic: rerunning writes identical files.

Usage: python3 gen.py OUTDIR [--quick]
  --quick  only the four small datasets (for a smoke run)
"""
import os
import random
import struct
import sys

NQ = 1_000_000


def write(path, values):
    with open(path, "wb") as f:
        f.write(struct.pack("<Q", len(values)))
        # Chunked so the 5e7-member sets do not build one huge format.
        for i in range(0, len(values), 1 << 20):
            part = values[i:i + (1 << 20)]
            f.write(struct.pack("<%dQ" % len(part), *part))


def uniform(rng, universe, density):
    n = int(universe * density)
    if density <= 0.05:
        return sorted(set(rng.randrange(universe) for _ in range(n)))
    return sorted(rng.sample(range(universe), n))


def clustered(rng, universe, density):
    target, s = int(universe * density), set()
    while len(s) < target:
        base = rng.randrange(universe - 4096)
        width = rng.randint(64, 512)
        for _ in range(max(1, int(width * 0.6))):
            s.add(base + rng.randrange(width))
    return sorted(s)[:target] if len(s) > target else sorted(s)


def runs(rng, universe, density):
    target, v, x = int(universe * density), [], 0
    while len(v) < target and x < universe:
        length = rng.randint(1000, 20000)
        gap = int(length * (1 - density) / max(density, 1e-9))
        x += rng.randint(gap // 2, gap * 3 // 2 + 1)
        v.extend(range(x, min(x + length, universe)))
        x += length
    return v[:target]


SHAPES = {"uniform": uniform, "clustered": clustered, "runs": runs}
CASES = [
    ("uniform", 100_000_000, 0.0001),
    ("uniform", 100_000_000, 0.001),
    ("uniform", 100_000_000, 0.01),
    ("uniform", 100_000_000, 0.1),
    ("uniform", 100_000_000, 0.5),
    ("clustered", 100_000_000, 0.001),
    ("clustered", 100_000_000, 0.01),
    ("runs", 100_000_000, 0.1),
    ("runs", 100_000_000, 0.5),
]
QUICK = {"uniform-u100000000-d0.0001", "uniform-u100000000-d0.001",
         "clustered-u100000000-d0.001", "runs-u100000000-d0.1"}


def main():
    out = sys.argv[1]
    quick = "--quick" in sys.argv[2:]
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, "manifest.txt"), "w") as manifest:
        for shape, universe, d in CASES:
            name = f"{shape}-u{universe}-d{d}"
            if quick and name not in QUICK:
                continue
            rng = random.Random(f"{shape}-{universe}-{d}")
            pos = SHAPES[shape](rng, universe, d)
            write(f"{out}/{name}.pos.bin", pos)
            qrng = random.Random(f"q-{name}")
            write(f"{out}/{name}.q.bin",
                  [qrng.randrange(universe) for _ in range(NQ)])
            manifest.write(f"{name} {universe} {len(pos)}\n")
            print(name, universe, len(pos), flush=True)


if __name__ == "__main__":
    main()
