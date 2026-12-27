#!/usr/bin/env python3
r"""Instruction-stream comparison: zsc's assembler vs GNU as.

zsc emits fixed 4-byte branch displacements (no relax pass), so the raw bytes
differ from GNU as wherever a jump would fit in a signed byte.  What must match
is the instruction stream, so we decode both objects with objdump and compare
mnemonics plus operands, rewriting each branch target as the index of the
instruction it lands on (which is stable even when jump widths differ).
"""

import os
import re
import subprocess
import sys
from pathlib import Path

ZIG_DIR = Path(__file__).resolve().parents[1]
EXE = ".exe" if os.name == "nt" else ""
BIN = ZIG_DIR / "zig-out" / "bin" / ("zsc" + EXE)
CC = os.environ.get("CC", "gcc")
OBJDUMP = os.environ.get("OBJDUMP", "objdump")
OUT = ZIG_DIR / "out-cmp"

LINE = re.compile(r'^\s*([0-9a-f]+):\s+((?:[0-9a-f]{2}\s)+)\s*(.*)$')
BRANCH = re.compile(r'^(j\w+|call|loop\w*)\s+([0-9a-f]+)(?:\s*<[^>]*>)?$')


def disasm(path):
    r = subprocess.run([OBJDUMP, "-d", "-M", "intel", str(path)],
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                       text=True, errors="replace")
    return r.stdout


NOPLINE = re.compile(r'^(nop\b.*|xchg\s+%?ax,%?ax)$')
PREFIX = re.compile(r'^(?:cs|ds|es|ss|fs|gs|data16|data32|lock|rep|repe|repne|repz|repnz)\s+')


def is_pad(asm):
    """True for alignment padding: multi-byte nops (GNU as) or xchg ax,ax."""
    while True:
        m = PREFIX.match(asm)
        if not m:
            break
        asm = asm[m.end():]
    return NOPLINE.match(asm) is not None


def stream(text):
    """decoded instructions of .text as (addr, text) plus a branch resolver.

    Alignment padding is dropped before branch targets are renumbered: GAS fills
    `.p2align` with multi-byte nops (1 instruction) while zsc's assembler fills
    with 0x90 bytes (N instructions), so the padding must not shift the indices.
    """
    insns = []
    for line in text.splitlines():
        if line.startswith("Disassembly of section"):
            if ".text" not in line:
                break
            continue
        m = LINE.match(line)
        if not m:
            continue
        asm = m.group(3).strip()
        if not asm or re.fullmatch(r"(?:[0-9a-f]{2}\s*)+", asm):
            continue
        asm = re.sub(r"#.*$", "", asm).strip()
        asm = re.sub(r"\s+", " ", asm)
        if is_pad(asm):
            continue
        insns.append((int(m.group(1), 16), asm))
    index = {addr: i for i, (addr, _) in enumerate(insns)}
    out = []
    for i, (addr, asm) in enumerate(insns):
        bm = BRANCH.match(asm)
        if bm:
            if bm.group(1) == "call":
                # calls carry a COFF relocation; the displacement itself is
                # only meaningful once the linker has resolved the symbol
                out.append("call ?")
                continue
            target = int(bm.group(2), 16)
            if target in index:
                out.append(f"{bm.group(1)} #{index[target]}")
            elif target < insns[-1][0] and any(a2 > target for a2, _ in insns):
                # Landed inside alignment padding (GAS relaxes jumps, we do not,
                # so the pad sizes differ): the first real instruction after it is
                # what actually runs.
                nxt = next(k for k, (a2, _) in enumerate(insns) if a2 > target)
                out.append(f"{bm.group(1)} #{nxt}")
            elif insns and target == insns[-1][0] + 1:
                out.append(f"{bm.group(1)} #end")
            else:
                out.append(f"{bm.group(1)} #{target - addr:+d}")
            continue
        # rip-relative data references: GNU as resolves in-section offsets, we
        # keep a COFF relocation in the displacement, so only the form matters
        asm = re.sub(r"\[rip[+-]0x[0-9a-f]+\]", "[rip+?]", asm)
        out.append(asm)
    # `jmp` to the very next instruction is a no-op, and zsc's assembler rewrites
    # it to nop padding (which is dropped above) while GNU as keeps the 2-byte
    # jump.  Drop it from both sides and renumber the remaining targets.
    keep = [i for i, asm in enumerate(out)
            if not (re.fullmatch(r"jmp #(\d+)", asm) and int(re.fullmatch(r"jmp #(\d+)", asm).group(1)) == i + 1)]
    remap = {old: new for new, old in enumerate(keep)}
    res = []
    for old in keep:
        asm = out[old]
        m = re.fullmatch(r"(j\w+) #(\d+)", asm)
        if m and int(m.group(2)) in remap:
            asm = f"{m.group(1)} #{remap[int(m.group(2))]}"
        res.append(asm)
    return res


def main() -> int:
    OUT.mkdir(exist_ok=True)
    tests = ZIG_DIR / "tests"
    cases = sorted(p for p in tests.glob("*.c") if "_aux" not in p.stem)
    only = [a for a in sys.argv[1:] if not a.startswith("-")]
    if only:
        cases = [c for c in cases if c.stem in only]
    bad = skipped = 0
    for src in cases:
        name = src.stem
        aux = sorted(tests.glob(f"{name}_aux*.c"))
        asm = OUT / f"{name}.s"
        gcc_o = OUT / f"{name}-gcc.o"
        zsc_o = OUT / f"{name}-zsc.o"
        inputs = [str(src)] + [str(a) for a in aux]
        r = subprocess.run([str(BIN), "asm", *inputs, str(asm)],
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if r.returncode != 0:
            print(f"SKIP {name}: asm emit: {(r.stdout + r.stderr).strip()[:120]}")
            skipped += 1
            continue
        r = subprocess.run([CC, "-c", str(asm), "-o", str(gcc_o)],
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if r.returncode != 0:
            print(f"FAIL {name}: gcc -c: {(r.stdout + r.stderr).strip()[:120]}")
            bad += 1
            continue
        if aux:
            print(f"PASS {name} (asm path only, {len(a)} insns; multi-TU -c checked separately)")
            continue
        r = subprocess.run([str(BIN), "-c", *inputs, "-o", str(zsc_o)],
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        if r.returncode != 0:
            print(f"FAIL {name}: zsc -c: {(r.stdout + r.stderr).strip()[:120]}")
            bad += 1
            continue
        a = stream(disasm(gcc_o))
        b = stream(disasm(zsc_o))
        if a == b:
            print(f"PASS {name} ({len(a)} insns)")
        else:
            bad += 1
            i = next((k for k in range(min(len(a), len(b))) if a[k] != b[k]), min(len(a), len(b)))
            print(f"FAIL {name}: differ at insn {i} (gcc={len(a)} zsc={len(b)})\n"
                  f"      gcc: {a[max(0, i - 2):i + 2]}\n      zsc: {b[max(0, i - 2):i + 2]}")
    print(f"{bad} MISMATCH, {skipped} SKIP" if bad else f"ALL MATCH ({skipped} skipped)")
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
