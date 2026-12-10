#!/usr/bin/env python3
"""Build gsc + rvm and run the Go-subset golden tests."""
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / "build"
CC = os.environ.get("CC", "gcc")
EXE = ".exe" if os.name == "nt" else ""


def run(cmd, cwd=None):
    return subprocess.run(cmd, cwd=cwd, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True,
                          errors="replace")


def main() -> int:
    BUILD.mkdir(exist_ok=True)
    gsc = BUILD / ("gsc" + EXE)
    rvm = BUILD / ("rvm-gsc" + EXE)
    print("building gsc ...")
    p = run(["go", "build", "-o", str(gsc), "."], cwd=ROOT / "tools" / "gsc")
    if p.returncode:
        print(p.stdout)
        return 1
    print("building rvm ...")
    p = run([CC, "-std=gnu11", "-O2", "-I", str(ROOT / "include"),
             str(ROOT / "src" / "rvm.c"), "-o", str(rvm)])
    if p.returncode:
        print(p.stdout)
        return 1
    print("building rcc (RV32) ...")
    rcc = BUILD / ("rcc-gsc" + EXE)
    p = run([CC, "-std=gnu11", "-O2", "-I", str(ROOT / "include"),
             "-I", str(ROOT / "src" / "rcc"), "-DRCC_ARCH_RV32",
             str(ROOT / "src" / "rcc" / "rcc.c"), "-o", str(rcc)])
    if p.returncode:
        print(p.stdout)
        return 1

    failed = 0
    for src in sorted((ROOT / "tests" / "gsc").glob("*.go")):
        name = src.stem
        img = BUILD / (name + ".rir")
        p = run([str(gsc), "-o", str(img), str(src)])
        if p.returncode:
            print(f"FAIL {name}: gsc\n{p.stdout}")
            failed += 1
            continue
        p = run([str(rvm), str(img)])
        lines = [ln for ln in p.stdout.splitlines()
                 if not ln.startswith("result=")]
        got = "\n".join(lines).strip()
        want_path = src.with_suffix(".out")
        want = want_path.read_text(encoding="utf-8-sig").strip() if want_path.exists() else ""
        if p.returncode or got != want:
            print(f"FAIL {name}")
            print("  got :", repr(got))
            print("  want:", repr(want))
            failed += 1
            continue
        # The RV32 native backend has a bump allocator but no collector yet;
        # GC-reuse cases are rvm-only.  Still verify that non-GC images link.
        if name in {"hello", "arith", "lang", "slice", "append"}:
            tos = BUILD / (name + ".tos")
            if tos.exists():
                tos.unlink()
            p = run([str(rcc), str(img), str(tos)])
            if p.returncode or not tos.exists() or tos.read_bytes()[:6] != b"LZ4TOS":
                print(f"FAIL {name}: rcc\n{p.stdout}")
                failed += 1
                continue
            print(f"PASS {name} (+rcc)")
        else:
            print(f"PASS {name} (rvm-only: native GC pending)")
    print("GSC TESTS " + ("FAILED" if failed else "PASS"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
