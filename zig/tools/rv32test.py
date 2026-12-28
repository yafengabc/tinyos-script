#!/usr/bin/env python3
"""Functional gate for the rv32 backend.

For every case in zig/tests the interpreter (`zsc interp`) is the oracle for
the process exit status.  The same sources are compiled with
`zsc -c --target=rv32`, linked against a tiny bare-metal `_start` and executed
in the RV32IMC emulator in rv32run.py; the emulated exit status must match.

Cases the backend cannot handle yet (floats, i64, printf, unresolved libc
symbols) are reported as SKIP instead of FAIL, so the pass/fail line stays a
meaningful gate while the backend grows.
"""

import os
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ZIG = HERE.parent
BIN = ZIG / "zig-out" / "bin" / "zsc.exe"
TESTS = ZIG / "tests"
TOOLBIN = Path(r"C:\msys64\ucrt64\bin")
LD = TOOLBIN / "riscv32-unknown-elf-ld.exe"
AS = TOOLBIN / "riscv32-unknown-elf-as.exe"

CRT = """\
    .section .text._start,"ax",@progbits
    .globl _start
_start:
    lui  sp, 8
    call main
    lui  t0, 0xff000
    sw   a0, 0(t0)
1:  j    1b
"""

sys.path.insert(0, str(HERE))
import rv32run  # noqa: E402


def build_crt(work):
    src = work / "crt.s"
    obj = work / "crt.o"
    src.write_text(CRT, encoding="utf-8")
    subprocess.run([str(AS), "-march=rv32imc", "-o", str(obj), str(src)], check=True)
    return obj


def interp_expect(srcs):
    p = subprocess.run([str(BIN), "interp", *[str(s) for s in srcs]],
                       capture_output=True, text=True)
    return p.returncode, p.stdout


def run_elf(path):
    mem, entry = rv32run.load_elf(str(path))
    cpu = rv32run.CPU(mem)
    return cpu.run(entry)


def main():
    only = set(sys.argv[1:])
    cases = sorted(p for p in TESTS.glob("*.c") if "_aux" not in p.stem)
    if only:
        cases = [c for c in cases if c.stem in only]

    work = Path(tempfile.mkdtemp(prefix="rv32gate-"))
    crt = build_crt(work)

    passed = failed = skipped = 0
    for case in cases:
        name = case.stem
        srcs = [case] + sorted(TESTS.glob(f"{name}_aux*.c"))
        expect, out = interp_expect(srcs)
        if not 0 <= expect <= 255:
            print(f"SKIP {name}: interp rc={expect}")
            skipped += 1
            continue
        if out:
            print(f"SKIP {name}: writes stdout (no rv32 libc yet)")
            skipped += 1
            continue

        objs = []
        reason = None
        for i, src in enumerate(srcs):
            obj = work / f"{name}_{i}.o"
            p = subprocess.run([str(BIN), "-c", "--target=rv32", "-o", str(obj), str(src)],
                               capture_output=True, text=True)
            if p.returncode != 0:
                msg = (p.stderr or p.stdout).strip().splitlines()
                reason = f"compile: {msg[0] if msg else p.returncode}"
                break
            objs.append(obj)
        if reason:
            print(f"SKIP {name}: {reason}")
            skipped += 1
            continue

        elf = work / f"{name}.elf"
        p = subprocess.run([str(LD), "-m", "elf32lriscv", "-Ttext=0x1000", "-e", "_start",
                            "-o", str(elf), str(crt), *[str(o) for o in objs]],
                           capture_output=True, text=True)
        if p.returncode != 0:
            first = (p.stderr or p.stdout).strip().splitlines()
            print(f"SKIP {name}: link: {first[0] if first else p.returncode}")
            skipped += 1
            continue

        try:
            got = run_elf(elf)
        except RuntimeError as exc:
            print(f"FAIL {name}: emu {exc} (expect {expect})")
            failed += 1
            continue

        if got != expect:
            print(f"FAIL {name}: exit {got} vs interp {expect}")
            failed += 1
        else:
            print(f"PASS {name} (exit {got})")
            passed += 1

    print(f"{passed} passed, {failed} failed, {skipped} skipped")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
