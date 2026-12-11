#!/usr/bin/env python3
"""Build gsc + rvm and run the Go-subset golden tests."""
import argparse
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
    ap = argparse.ArgumentParser()
    ap.add_argument("--x64", action="store_true",
                    help="also compile every case with `rcc --target x64` and "
                         "run the PE (needs a host C compiler)")
    ap.add_argument("--tags", action="store_true",
                    help="build tagged-string images (gsc -tags); implies "
                         "--x64 and skips the RV32 image")
    args = ap.parse_args()
    if args.tags:
        args.x64 = True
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
             "-DRCC_ARCH_X64",
             str(ROOT / "src" / "rcc" / "rcc.c"), "-o", str(rcc)])
    if p.returncode:
        print(p.stdout)
        return 1

    failed = 0
    sources = sorted((ROOT / "tests" / "gsc").glob("*.go"))
    if args.tags:
        sources += sorted((ROOT / "tests" / "gsc" / "tagged").glob("*.go"))
    for src in sources:
        name = src.stem
        img = BUILD / (name + ".rir")
        gsc_cmd = [str(gsc), "-o", str(img)]
        if args.tags:
            gsc_cmd.append("-tags")
        gsc_cmd.append(str(src))
        p = run(gsc_cmd)
        if p.returncode:
            print(f"FAIL {name}: gsc\n{p.stdout}")
            failed += 1
            continue
        p = run([str(rvm), str(img)])
        lines = [ln for ln in p.stdout.splitlines()
                 if not ln.startswith("result=")]
        got = "\n".join(lines).strip()
        summary = next((ln for ln in p.stdout.splitlines()
                        if ln.startswith("result=")), "")
        want_path = src.with_suffix(".out")
        want = want_path.read_text(encoding="utf-8-sig").strip() if want_path.exists() else ""
        if p.returncode or got != want:
            print(f"FAIL {name}")
            print("  got :", repr(got))
            print("  want:", repr(want))
            failed += 1
            continue
        # rcc RV32 now has the native collector too; the runner can only
        # validate the image, execution is the QEMU acceptance step.
        tos = BUILD / (name + ".tos")
        if tos.exists():
            tos.unlink()
        if args.tags:
            # The RV32 backend is not ported to tagged handles yet; it must
            # say so instead of emitting an image that misreads every string.
            p = run([str(rcc), str(img), str(tos)])
            if p.returncode == 0 or "tagged string images" not in p.stdout:
                print(f"FAIL {name}: rcc accepted a tagged image\n{p.stdout}")
                failed += 1
                continue
        else:
            p = run([str(rcc), str(img), str(tos)])
            if p.returncode or not tos.exists() or tos.read_bytes()[:6] != b"LZ4TOS":
                print(f"FAIL {name}: rcc\n{p.stdout}")
                failed += 1
                continue
        if args.x64:
            exe = BUILD / (name + "-x64.exe")
            p = run([str(rcc), "--target", "x64", str(img), str(exe)])
            if p.returncode or not exe.exists():
                print(f"FAIL {name}: rcc x64\n{p.stdout}")
                failed += 1
                continue
            p = run([str(exe)])
            lines = [ln for ln in p.stdout.splitlines()
                     if not ln.startswith("result=")]
            xgot = "\n".join(lines).strip()
            xsum = next((ln for ln in p.stdout.splitlines()
                         if ln.startswith("result=")), "")
            if p.returncode or xgot != want:
                print(f"FAIL {name}: x64")
                print("  got :", repr(xgot))
                print("  want:", repr(want))
                failed += 1
                continue
            if xsum.split(" exec_ms=")[0] != summary.split(" exec_ms=")[0]:
                print(f"FAIL {name}: x64 summary")
                print("  got :", repr(xsum))
                print("  want:", repr(summary))
                failed += 1
                continue
        print(f"PASS {name} (+rcc image)")
    print("GSC TESTS " + ("FAILED" if failed else "PASS"))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
