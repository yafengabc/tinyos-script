#!/usr/bin/env python3
"""Byte budget of an rv32 disassembly: what the .text actually spends on what.

    riscv32-unknown-elf-objdump -d file.o > dis.txt
    python tools/dis_stats.py dis.txt

Prints bytes/instructions per class (load, store, alu, branch, imm/mv, muldiv),
the top mnemonics, and two diagnostics that are easy to lose track of: `j` whose
target is the instruction right after it (should be 0 -- the codegen drops those)
and `mv rd,rd` (a relocation site for `%lo`, not garbage, but worth knowing).
"""

import collections
import re
import sys

LOAD = {'lw', 'lh', 'lb', 'lhu', 'lbu', 'flw', 'fld', 'ld'}
STORE = {'sw', 'sh', 'sb', 'fsw', 'fsd', 'sd'}
BR = {'j', 'jal', 'jalr', 'beq', 'bne', 'blt', 'bge', 'bltu', 'bgeu', 'beqz', 'bnez',
      'ret', 'bgt', 'ble', 'bgtu', 'bleu'}
IMM = {'mv', 'li', 'lui', 'auipc'}
ALU = {'addi', 'add', 'sub', 'and', 'or', 'xor', 'sll', 'srl', 'sra', 'slt', 'sltu',
       'slli', 'srli', 'srai', 'not', 'neg'}
MUL = {'mul', 'div', 'rem', 'mulh', 'divu', 'remu'}


def classify(mn):
    base = mn[2:] if mn.startswith('c.') else mn
    if base in LOAD:
        return 'load'
    if base in STORE:
        return 'store'
    if base in BR:
        return 'branch'
    if base in IMM:
        return 'imm/mv'
    if base in ALU:
        return 'alu'
    if base in MUL:
        return 'muldiv'
    return 'other'


def main(path):
    rows = []
    for ln in open(path, encoding='latin-1'):
        m = re.match(r'^\s*([0-9a-f]+):\t([0-9a-f ]+?)\s*\t(\S+)\s*(.*)$', ln)
        if m:
            rows.append((int(m.group(1), 16), len(m.group(2).replace(' ', '')) // 2,
                         m.group(3), m.group(4)))

    tot, cnt, mnem = collections.Counter(), collections.Counter(), collections.Counter()
    selfmv = selfmv_b = 0
    for _, nb, mn, ops in rows:
        c = classify(mn)
        tot[c] += nb
        cnt[c] += 1
        mnem[mn] += nb
        if mn in ('mv', 'addi'):
            parts = [x.strip() for x in ops.split(',')]
            if len(parts) == 2 and parts[0] == parts[1]:
                selfmv += 1
                selfmv_b += nb

    tb = sum(tot.values())
    print(f"total {tb} bytes, {len(rows)} instrs, self-mv {selfmv} ({selfmv_b} B)")
    for k, v in tot.most_common():
        print(f"  {k:8s} {v:6d} B ({100 * v / tb:5.1f}%)  {cnt[k]:6d}  {v / cnt[k]:.2f} B/i")

    print("\ntop mnemonics by bytes:")
    for k, v in mnem.most_common(15):
        print(f"  {k:10s} {v:6d} B ({100 * v / tb:5.1f}%)")

    nxt = 0
    for i, (addr, _, mn, ops) in enumerate(rows):
        if mn not in ('j', 'jal'):
            continue
        m = re.search(r'([0-9a-f]+)\s*(?:<[^>]*>)?$', ops)
        if m and i + 1 < len(rows) and int(m.group(1), 16) == rows[i + 1][0]:
            nxt += 1
    print(f"\njumps to the very next instruction: {nxt}")


if __name__ == '__main__':
    main(sys.argv[1])
