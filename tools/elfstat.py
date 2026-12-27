#!/usr/bin/env python3
"""elfstat.py - report the size that actually occupies a TinyOS memory window.

The loader maps PT_LOAD segments into a RAM window and rounds the span up to
4 KiB, so the number that matters is not the file size (a default lld layout
spends ~4.9 KiB of headers and padding to place 100 bytes of code) but:

  loaded  = sum(PT_LOAD p_filesz)      bytes read from the file
  span    = max(p_vaddr + p_memsz) - min(p_vaddr)   bytes touched in RAM
  window  = span rounded up to 4 KiB   what the kernel has to reserve

Section sizes are printed too when the file has a section table; our own
output deliberately has none, so they fall back to per-segment figures.

Usage: python tools/elfstat.py file.elf [...]
"""

import struct
import sys

PT_LOAD = 1
ET = {0: "NONE", 1: "REL", 2: "EXEC", 3: "DYN", 4: "CORE"}
EM = {40: "ARM", 243: "RISCV", 62: "X86_64"}


def u16(b, o):
    return struct.unpack_from("<H", b, o)[0]


def u32(b, o):
    return struct.unpack_from("<I", b, o)[0]


def stat(path):
    with open(path, "rb") as f:
        b = f.read()
    if b[:4] != b"\x7fELF":
        return "%-28s not an ELF" % path
    if b[4] != 1:
        return "%-28s ELF64 (only ELF32 is used by TinyOS)" % path

    e_type = u16(b, 16)
    e_machine = u16(b, 18)
    e_entry = u32(b, 24)
    e_phoff = u32(b, 28)
    e_shoff = u32(b, 32)
    e_phentsize = u16(b, 42)
    e_phnum = u16(b, 44)
    e_shentsize = u16(b, 46)
    e_shnum = u16(b, 48)
    e_shstrndx = u16(b, 50)

    loads = []
    for i in range(e_phnum):
        o = e_phoff + i * e_phentsize
        if u32(b, o) != PT_LOAD:
            continue
        p_offset = u32(b, o + 4)
        p_vaddr = u32(b, o + 8)
        p_filesz = u32(b, o + 16)
        p_memsz = u32(b, o + 20)
        p_flags = u32(b, o + 24)
        loads.append((p_vaddr, p_offset, p_filesz, p_memsz, p_flags))

    loaded = sum(l[2] for l in loads)
    if loads:
        lo = min(l[0] for l in loads)
        hi = max(l[0] + l[3] for l in loads)
        span = hi - lo
    else:
        span = 0
    window = (span + 4095) // 4096 * 4096

    text = rodata = data = bss = None
    if e_shoff and e_shnum and e_shstrndx < e_shnum:
        names_off = u32(b, e_shoff + e_shstrndx * e_shentsize + 16)
        for i in range(e_shnum):
            o = e_shoff + i * e_shentsize
            nm = u32(b, o)
            end = b.index(b"\0", names_off + nm)
            name = b[names_off + nm:end].decode("latin-1")
            size = u32(b, o + 20)
            if name == ".text":
                text = size
            elif name == ".rodata":
                rodata = size
            elif name == ".data":
                data = size
            elif name == ".bss":
                bss = size

    def perm(f):
        return ("r" if f & 4 else "-") + ("w" if f & 2 else "-") + ("x" if f & 1 else "-")

    segs = " ".join(
        "[%08x..%08x %s off=%d]" % (l[0], l[0] + l[3], perm(l[4]), l[1]) for l in loads
    )

    return (
        "%-28s %s/%-6s entry=0x%x  PT_LOAD=%d  file=%d  loaded=%d  span=%d  window=%d"
        "  text=%s rodata=%s data=%s bss=%s  segs=%s"
        % (
            path,
            ET.get(e_type, str(e_type)),
            EM.get(e_machine, str(e_machine)),
            e_entry,
            len(loads),
            len(b),
            loaded,
            span,
            window,
            _n(text),
            _n(rodata),
            _n(data),
            _n(bss),
            segs if loads else "-",
        )
    )


def _n(v):
    return "-" if v is None else str(v)


def main(argv):
    if len(argv) < 2:
        print(__doc__.strip().splitlines()[0])
        print("usage: python tools/elfstat.py file.elf [...]")
        return 1
    for p in argv[1:]:
        try:
            print(stat(p))
        except Exception as e:  # noqa: BLE001 - one bad file must not stop the batch
            print("%-28s error: %s" % (p, e))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
