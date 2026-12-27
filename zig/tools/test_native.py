#!/usr/bin/env python3
r"""Native-backend test runner for zig/.

Pipeline per case: source.c ( + *_aux*.c ) -> zsc self-hosted object/COFF/PE
-> native exit code + stdout.  Reference: zsc interpreter and gcc -O2.
All three must agree on the exit code and the captured stdout bytes.

Unlike tools/test.py this never calls gcc/as to build the binary; gcc is only
used for the independent reference program (and can be skipped with -nogcc).
"""

import os
import subprocess
import sys
from pathlib import Path

ZIG_DIR = Path(__file__).resolve().parents[1]
EXE = ".exe" if os.name == "nt" else ""
OUT = ZIG_DIR / "out-native"
BIN = ZIG_DIR / "zig-out" / "bin" / ("zsc" + EXE)
CC = os.environ.get("CC", "gcc")


def run(cmd, **kw):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, errors="replace", timeout=120, **kw)


def brief(r):
    text = (r.stdout + r.stderr).strip().replace("\n", " | ")
    return text[:300]


def main() -> int:
    nogcc = "-nogcc" in sys.argv
    only = [a for a in sys.argv[1:] if not a.startswith("-")]
    if not BIN.exists():
        print(f"missing binary {BIN}")
        return 1
    OUT.mkdir(exist_ok=True)
    tests_dir = ZIG_DIR / "tests"
    cases = sorted(p for p in tests_dir.glob("*.c") if "_aux" not in p.stem)
    if only:
        cases = [c for c in cases if c.stem in only]
    failed = 0
    for src in cases:
        name = src.stem
        srcs = [src] + sorted(tests_dir.glob(f"{name}_aux*.c"))
        src_args = [str(s) for s in srcs]
        nat = OUT / f"{name}-native{EXE}"
        ref = OUT / f"{name}-ref{EXE}"

        problems = []
        r_int = run([str(BIN), "interp", *src_args])
        if r_int.returncode not in range(0, 256):
            problems.append(f"interp rc={r_int.returncode}: {brief(r_int)}")

        rn0 = run([str(BIN), *src_args, "-o", str(nat)])
        if rn0.returncode != 0 or not nat.exists():
            problems.append(f"zsc native build rc={rn0.returncode}: {brief(rn0)}")
        else:
            try:
                rn = run([str(nat)])
            except subprocess.TimeoutExpired:
                problems.append("native TIMEOUT")
                rn = None
            if rn is not None:
                if rn.returncode != r_int.returncode:
                    problems.append(f"native rc={rn.returncode} interp rc={r_int.returncode}")
                elif rn.stdout != r_int.stdout:
                    problems.append(f"stdout mismatch native={rn.stdout!r} interp={r_int.stdout!r}")

        if not nogcc:
            rr = run([CC, "-O2", "-w", "-Wno-error=implicit-function-declaration",
                      "-I", str(tests_dir), *src_args, "-o", str(ref)])
            if rr.returncode != 0:
                problems.append(f"gcc ref: {brief(rr)}")
            else:
                rg = run([str(ref)])
                if rg.returncode != r_int.returncode:
                    problems.append(f"gcc rc={rg.returncode} interp rc={r_int.returncode}")
                elif rg.stdout != r_int.stdout:
                    problems.append(f"stdout mismatch gcc={rg.stdout!r} interp={r_int.stdout!r}")

        if problems:
            failed += 1
            print(f"FAIL {name}: " + " | ".join(problems))
        else:
            suffix = f", out={len(r_int.stdout)}B" if r_int.stdout else ""
            print(f"PASS {name} (exit {r_int.returncode}{suffix})")
    print("ALL TESTS PASS" if failed == 0 else f"{failed} FAILED")
    return 0 if failed == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
