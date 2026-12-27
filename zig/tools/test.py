#!/usr/bin/env python3
r"""Prototype test runner for zig/.

Pipeline per case: source.c -> IR -> interpreted exit code + stdout
                                   \-> x64 asm -> gcc -> native exit code + stdout
and the same source compiled by gcc -O2 is the third reference. All three
must agree on both the exit code and the captured stdout bytes.
"""

import os
import subprocess
import sys
from pathlib import Path

ZIG_DIR = Path(__file__).resolve().parents[1]
ZIG = os.environ.get("ZIG", "zig")
CC = os.environ.get("CC", "gcc")
EXE = ".exe" if os.name == "nt" else ""
OUT = ZIG_DIR / "out-test"
BIN = ZIG_DIR / "zig-out" / "bin" / ("zsc" + EXE)


def run(cmd, **kw):
    return subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, errors="replace", **kw)


def brief(r):
    text = (r.stdout + r.stderr).strip().replace("\n", " | ")
    return text[:300]


def main() -> int:
    print(f"zig: {ZIG}")
    r = run([ZIG, "build", "-Doptimize=ReleaseSafe"], cwd=ZIG_DIR)
    if r.returncode != 0:
        print(r.stdout + r.stderr)
        print("BUILD FAILED")
        return 1
    if not BIN.exists():
        print(f"missing binary {BIN}")
        return 1

    OUT.mkdir(exist_ok=True)
    tests_dir = ZIG_DIR / "tests"
    # Cases are *.c files; `*_aux*.c` are helper translation units of the
    # matching case (passed to both zsc and gcc, not run as standalone cases).
    cases = sorted(p for p in tests_dir.glob("*.c") if "_aux" not in p.stem)
    failed = 0
    for src in cases:
        name = src.stem
        srcs = [src] + sorted(tests_dir.glob(f"{name}_aux*.c"))
        src_args = [str(s) for s in srcs]
        asm = OUT / f"{name}.s"
        nat = OUT / f"{name}-native{EXE}"
        ref = OUT / f"{name}-ref{EXE}"

        r_ir = run([str(BIN), "ir", *src_args])
        r_int = run([str(BIN), "interp", *src_args])
        r_asm = run([str(BIN), "asm", *src_args, str(asm)])

        problems = []
        if r_ir.returncode != 0:
            problems.append(f"ir rc={r_ir.returncode}: {brief(r_ir)}")
        if r_int.returncode not in range(0, 256):
            # runtime errors exit 125 with a diagnostic on stderr
            problems.append(f"interp rc={r_int.returncode}: {brief(r_int)}")
        if r_asm.returncode != 0 or not asm.exists():
            problems.append(f"asm rc={r_asm.returncode}: {brief(r_asm)}")
        else:
            rc = run([CC, str(asm), "-o", str(nat)])
            if rc.returncode != 0:
                problems.append(f"gcc asm: {brief(rc)}")
            else:
                rn = run([str(nat)])
                if rn.returncode != r_int.returncode:
                    problems.append(f"native rc={rn.returncode} interp rc={r_int.returncode}")
                elif rn.stdout != r_int.stdout:
                    problems.append(f"stdout mismatch native={rn.stdout!r} interp={r_int.stdout!r}")
        rr = run([CC, "-O2", "-w", "-Wno-error=implicit-function-declaration", "-I", str(tests_dir), *src_args, "-o", str(ref)])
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
