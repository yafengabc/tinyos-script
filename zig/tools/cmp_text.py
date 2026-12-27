#!/usr/bin/env python3
r"""Byte-compare zsc's own assembler against GNU as (gcc).

For every tests/*.c translated alone:
  zsc asm src out.s        (legacy GAS-Intel text emitter)
  gcc -c out.s -o gcc.o    (reference assembler)
  zsc -c src -o zsc.o      (self-hosted assembler -> COFF)
then compare the .text bytes of both objects.

Auxiliary translation units are excluded (they are linked, not compared).
"""

import os
import struct
import subprocess
import sys
from pathlib import Path

ZIG_DIR = Path(__file__).resolve().parents[1]
EXE = ".exe" if os.name == "nt" else ""
BIN = ZIG_DIR / "zig-out" / "bin" / ("zsc" + EXE)
CC = os.environ.get("CC", "gcc")
OUT = ZIG_DIR / "out-cmp"


def run(cmd):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, errors="replace")


def coff_text(path):
    """Return the raw bytes of the first .text section of a COFF object."""
    d = Path(path).read_bytes()
    nsec = struct.unpack_from('<H', d, 2)[0]
    opt_size = struct.unpack_from('<H', d, 16)[0]
    sym_off = struct.unpack_from('<I', d, 8)[0]
    p = 20 + opt_size
    for i in range(nsec):
        name = d[p:p + 8].rstrip(b'\x00')
        vsize, vaddr, rawsize, rawptr = struct.unpack_from('<IIII', d, p + 8)
        if name == b'.text':
            n = vsize or rawsize
            return d[rawptr:rawptr + n], n
        p += 40
    return b'', 0


def main() -> int:
    OUT.mkdir(exist_ok=True)
    tests = ZIG_DIR / "tests"
    cases = sorted(p for p in tests.glob("*.c") if "_aux" not in p.stem)
    only = [a for a in sys.argv[1:] if not a.startswith("-")]
    if only:
        cases = [c for c in cases if c.stem in only]
    bad = 0
    for src in cases:
        name = src.stem
        asm = OUT / f"{name}.s"
        gcc_o = OUT / f"{name}-gcc.o"
        zsc_o = OUT / f"{name}-zsc.o"
        r = run([str(BIN), "asm", str(src), str(asm)])
        if r.returncode != 0:
            print(f"FAIL {name}: asm emit: {(r.stdout + r.stderr).strip()[:200]}")
            bad += 1
            continue
        r = run([CC, "-c", str(asm), "-o", str(gcc_o)])
        if r.returncode != 0:
            print(f"FAIL {name}: gcc -c: {(r.stdout + r.stderr).strip()[:200]}")
            bad += 1
            continue
        r = run([str(BIN), "-c", str(src), "-o", str(zsc_o)])
        if r.returncode != 0:
            print(f"FAIL {name}: zsc -c: {(r.stdout + r.stderr).strip()[:200]}")
            bad += 1
            continue
        a, an = coff_text(gcc_o)
        b, bn = coff_text(zsc_o)
        if a == b:
            print(f"PASS {name} ({an} bytes)")
        else:
            bad += 1
            first = next((i for i in range(min(len(a), len(b))) if a[i] != b[i]), None)
            print(f"FAIL {name}: text differs len gcc={len(a)} zsc={len(b)} first_diff={first}")
    print("ALL MATCH" if bad == 0 else f"{bad} MISMATCH")
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
