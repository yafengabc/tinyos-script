#!/usr/bin/env python3
"""RV32IMC emulator for the zsc rv32 backend's functional tests.

Loads a linked ELF (program headers), runs from the entry point until a store
to 0xFF000000 (the exit halo the test crt uses) or `ebreak`, and prints the
value that was stored (the C `main` return).

Only what the backend emits is implemented: RV32I + M + C, byte-aligned to
32 KiB pages.  Loads/stores outside the mapped RAM are an error.
"""
import struct
import sys

MASK = 0xFFFFFFFF
MEM_SIZE = 1 << 20
HALO = 0xFF000000


def sx(v, bits):
    m = 1 << (bits - 1)
    return (v & (m - 1)) - (v & m)


class CPU:
    def __init__(self, mem):
        self.mem = mem
        self.x = [0] * 32
        self.pc = 0
        self.steps = 0
        self.exit_code = None
        self.out = bytearray()

    # ---- syscalls (a7 = number, a0.. = args, first return value in a0)
    def syscall(self):
        num = self.x[17]
        if num == 64:  # write(fd, buf, len)
            fd = self.x[10]
            buf = self.x[11]
            ln = self.x[12]
            data = bytes(self.rb(buf + i) for i in range(ln))
            if fd in (1, 2):
                self.out += data
            self.x[10] = ln
        elif num == 93:  # exit(code)
            self.exit_code = self.x[10] & 0xFF
        else:
            raise RuntimeError(f"ecall {num} unsupported (pc=0x{self.pc:08x})")

    # ---- memory
    def rb(self, a):
        a &= MASK
        if a >= MEM_SIZE:
            raise RuntimeError(f"load from unmapped 0x{a:08x} (pc=0x{self.pc:08x})")
        return self.mem[a]

    def wb(self, a, v):
        a &= MASK
        if a >= HALO:
            if self.exit_code is None:
                self.exit_code = v & 0xFF
            return
        if a >= MEM_SIZE:
            raise RuntimeError(f"store to unmapped 0x{a:08x} (pc=0x{self.pc:08x})")
        self.mem[a] = v & 0xFF

    def rw(self, a, bits):
        n = bits // 8
        v = 0
        for i in range(n):
            v |= self.rb(a + i) << (8 * i)
        if bits == 8:
            return sx(v, 8) if False else v
        return v

    def ww(self, a, v, bits):
        n = bits // 8
        for i in range(n):
            self.wb(a + i, (v >> (8 * i)) & 0xFF)

    # ---- fetch
    def fetch(self):
        h = self.rb(self.pc) | (self.rb(self.pc + 1) << 8)
        if (h & 3) != 3:
            return h, 2
        h2 = self.rb(self.pc + 2) | (self.rb(self.pc + 3) << 8)
        return h | (h2 << 16), 4

    def run(self, entry):
        self.pc = entry
        while self.exit_code is None:
            w, n = self.fetch()
            npc = self.pc + n
            if n == 2:
                npc = self.c_step(w, npc)
            else:
                npc = self.step(w, npc)
            self.pc = npc & MASK
            self.x[0] = 0
            self.steps += 1
            if self.steps > 200_000_000:
                raise RuntimeError("step limit")
        return self.exit_code

    # ---- 32-bit instructions
    def step(self, w, npc):
        op = w & 0x7F
        rd = (w >> 7) & 31
        f3 = (w >> 12) & 7
        rs1 = (w >> 15) & 31
        rs2 = (w >> 20) & 31
        f7 = w >> 25
        if op == 0x37:  # lui
            self.x[rd] = w & 0xFFFFF000
        elif op == 0x17:  # auipc
            self.x[rd] = (self.pc + (w & 0xFFFFF000)) & MASK
        elif op == 0x6F:  # jal
            imm = (((w >> 31) & 1) << 20) | (((w >> 12) & 0xFF) << 12) | \
                  (((w >> 20) & 1) << 11) | (((w >> 21) & 0x3FF) << 1)
            self.x[rd] = npc
            return (self.pc + sx(imm, 21)) & MASK
        elif op == 0x67:  # jalr
            t = npc
            npc = (self.x[rs1] + sx((w >> 20) & 0xFFF, 12)) & ~1 & MASK
            self.x[rd] = t
            return npc
        elif op == 0x63:  # branch
            imm = (((w >> 31) & 1) << 12) | (((w >> 7) & 1) << 11) | \
                  (((w >> 25) & 0x3F) << 5) | (((w >> 8) & 0xF) << 1)
            a, b = self.x[rs1], self.x[rs2]
            take = {
                0: a == b,
                1: a != b,
                4: sx(a, 32) < sx(b, 32),
                5: sx(a, 32) >= sx(b, 32),
                6: a < b,
                7: a >= b,
            }[f3]
            if take:
                return (self.pc + sx(imm, 13)) & MASK
        elif op == 0x03:  # load
            addr = (self.x[rs1] + sx((w >> 20) & 0xFFF, 12)) & MASK
            if f3 == 0:
                self.x[rd] = sx(self.rb(addr), 8)
            elif f3 == 1:
                self.x[rd] = sx(self.rw(addr, 16), 16)
            elif f3 == 2:
                self.x[rd] = self.rw(addr, 32)
            elif f3 == 4:
                self.x[rd] = self.rb(addr)
            elif f3 == 5:
                self.x[rd] = self.rw(addr, 16)
            else:
                raise RuntimeError(f"load f3={f3}")
        elif op == 0x23:  # store
            addr = (self.x[rs1] + sx(((w >> 25) << 5) | ((w >> 7) & 0x1F), 12)) & MASK
            v = self.x[rs2]
            if f3 == 0:
                self.wb(addr, v)
            elif f3 == 1:
                self.ww(addr, v, 16)
            elif f3 == 2:
                self.ww(addr, v, 32)
            else:
                raise RuntimeError(f"store f3={f3}")
        elif op == 0x13:  # op-imm
            imm = sx((w >> 20) & 0xFFF, 12)
            a = self.x[rs1]
            if f3 == 0:
                self.x[rd] = (a + imm) & MASK
            elif f3 == 2:
                self.x[rd] = 1 if sx(a, 32) < imm else 0
            elif f3 == 3:
                self.x[rd] = 1 if a < (imm & MASK) else 0
            elif f3 == 4:
                self.x[rd] = a ^ (imm & MASK)
            elif f3 == 6:
                self.x[rd] = a | (imm & MASK)
            elif f3 == 7:
                self.x[rd] = a & (imm & MASK)
            elif f3 == 1:
                sh = (w >> 20) & 31
                self.x[rd] = (a << sh) & MASK
            elif f3 == 5:
                sh = (w >> 20) & 31
                if f7 & 0x20:
                    self.x[rd] = (sx(a, 32) >> sh) & MASK
                else:
                    self.x[rd] = a >> sh
        elif op == 0x33:  # op
            a, b = self.x[rs1], self.x[rs2]
            if f7 == 0x01:
                r = {
                    0: (a * b),
                    1: ((sx(a, 32) * sx(b, 32)) >> 32),
                    4: 0 if b == 0 else int(sx(a, 32) / sx(b, 32)),
                    5: MASK if b == 0 else (a // b),
                    6: sx(a, 32) if b == 0 else sx(a, 32) - int(sx(a, 32) / sx(b, 32)) * sx(b, 32),
                    7: a if b == 0 else a % b,
                }[f3]
                self.x[rd] = r & MASK
                return npc
            if f3 == 0:
                self.x[rd] = (a - b) & MASK if f7 & 0x20 else (a + b) & MASK
            elif f3 == 1:
                self.x[rd] = (a << (b & 31)) & MASK
            elif f3 == 2:
                self.x[rd] = 1 if sx(a, 32) < sx(b, 32) else 0
            elif f3 == 3:
                self.x[rd] = 1 if a < b else 0
            elif f3 == 4:
                self.x[rd] = a ^ b
            elif f3 == 5:
                self.x[rd] = ((sx(a, 32) >> (b & 31)) if f7 & 0x20 else (a >> (b & 31))) & MASK
            elif f3 == 6:
                self.x[rd] = a | b
            elif f3 == 7:
                self.x[rd] = a & b
        elif op == 0x0F:
            pass
        elif op == 0x73:
            if (w >> 20) == 0:  # ecall
                self.syscall()
            else:  # ebreak
                raise RuntimeError(f"ebreak at 0x{self.pc:08x}")
        else:
            raise RuntimeError(f"bad opcode 0x{op:02x} at 0x{self.pc:08x}")
        return npc

    # ---- compressed
    def c_step(self, w, npc):
        q = w & 3
        f3 = (w >> 13) & 7
        if q == 0:
            rd = 8 + ((w >> 2) & 7)
            rs1 = 8 + ((w >> 7) & 7)
            if f3 == 0:  # c.addi4spn
                imm = (((w >> 11) & 3) << 4) | (((w >> 7) & 0xF) << 6) | \
                      (((w >> 6) & 1) << 2) | (((w >> 5) & 1) << 3)
                self.x[rd] = (self.x[2] + imm) & MASK
            elif f3 == 2:  # c.lw
                imm = (((w >> 10) & 7) << 3) | (((w >> 6) & 1) << 2) | (((w >> 5) & 1) << 6)
                self.x[rd] = self.rw((self.x[rs1] + imm) & MASK, 32)
            elif f3 == 6:  # c.sw
                imm = (((w >> 10) & 7) << 3) | (((w >> 6) & 1) << 2) | (((w >> 5) & 1) << 6)
                self.ww((self.x[rs1] + imm) & MASK, self.x[rd], 32)
            else:
                raise RuntimeError(f"c.q0 f3={f3} at 0x{self.pc:08x}")
        elif q == 1:
            rd = (w >> 7) & 31
            if f3 == 0:  # c.addi
                imm = sx((((w >> 12) & 1) << 5) | ((w >> 2) & 0x1F), 6)
                self.x[rd] = (self.x[rd] + imm) & MASK
            elif f3 == 1:  # c.jal (RV32): link into x1
                self.x[1] = npc
                return (self.pc + self.c_jimm(w)) & MASK
            elif f3 == 2:  # c.li
                imm = sx((((w >> 12) & 1) << 5) | ((w >> 2) & 0x1F), 6)
                self.x[rd] = imm & MASK
            elif f3 == 3:  # c.addi16sp / c.lui
                if rd == 2:
                    imm = sx((((w >> 12) & 1) << 9) | (((w >> 6) & 1) << 4) |
                             (((w >> 5) & 1) << 6) | (((w >> 3) & 3) << 7) |
                             (((w >> 2) & 1) << 5), 10)
                    self.x[2] = (self.x[2] + imm) & MASK
                else:
                    imm = sx((((w >> 12) & 1) << 17) | (((w >> 2) & 0x1F) << 12), 18)
                    self.x[rd] = imm & MASK
            elif f3 == 4:
                # c.srli / c.srai / c.andi / c.sub / c.xor / c.or / c.and all
                # use the 3-bit rd' / rs2' register fields.
                rd = 8 + ((w >> 7) & 7)
                rs2 = 8 + ((w >> 2) & 7)
                f2 = (w >> 10) & 3
                bit12 = (w >> 12) & 1
                if bit12 == 0:
                    if f2 == 0:  # c.srli
                        self.x[rd] = self.x[rd] >> ((bit12 << 5) | ((w >> 2) & 0x1F))
                    elif f2 == 1:  # c.srai
                        self.x[rd] = (sx(self.x[rd], 32) >> ((bit12 << 5) | ((w >> 2) & 0x1F))) & MASK
                    elif f2 == 2:  # c.andi
                        self.x[rd] = self.x[rd] & sx((bit12 << 5) | ((w >> 2) & 0x1F), 6)
                    else:
                        a = self.x[rd] - self.x[rs2]
                        if a >= 0:
                            self.x[rd] = a
                        else:
                            self.x[rd] = 0
                else:
                    a, b = self.x[rd], self.x[rs2]
                    self.x[rd] = [a - b, a ^ b, a | b, a & b][f2] & MASK
            elif f3 == 5:  # c.j
                imm = self.c_jimm(w)
                return (self.pc + imm) & MASK
            elif f3 == 6:  # c.beqz
                rs1 = 8 + ((w >> 7) & 7)
                if self.x[rs1] == 0:
                    return (self.pc + self.c_brimm(w)) & MASK
            elif f3 == 7:  # c.bnez
                rs1 = 8 + ((w >> 7) & 7)
                if self.x[rs1] != 0:
                    return (self.pc + self.c_brimm(w)) & MASK
        elif q == 2:
            rd = (w >> 7) & 31
            if f3 == 0:  # c.slli
                sh = (((w >> 12) & 1) << 5) | ((w >> 2) & 0x1F)
                self.x[rd] = (self.x[rd] << sh) & MASK
            elif f3 == 2:  # c.lwsp
                imm = (((w >> 12) & 1) << 5) | (((w >> 4) & 7) << 2) | (((w >> 2) & 3) << 6)
                self.x[rd] = self.rw((self.x[2] + imm) & MASK, 32)
            elif f3 == 4:
                rs2 = (w >> 2) & 31
                if (w >> 12) & 1:
                    if rs2 == 0:
                        t = npc
                        npc = self.x[rd] & ~1 & MASK
                        self.x[1] = t
                        return npc
                    self.x[rd] = (self.x[rd] + self.x[rs2]) & MASK
                else:
                    if rs2 == 0:
                        return self.x[rd] & MASK
                    self.x[rd] = self.x[rs2]
            elif f3 == 6:  # c.swsp
                rs2 = (w >> 2) & 31
                imm = (((w >> 7) & 3) << 6) | (((w >> 9) & 0xF) << 2)
                self.ww((self.x[2] + imm) & MASK, self.x[rs2], 32)
            else:
                raise RuntimeError(f"c.q2 f3={f3} at 0x{self.pc:08x}")
        else:
            raise RuntimeError(f"bad 16-bit 0x{w:04x} at 0x{self.pc:08x}")
        return npc

    @staticmethod
    def c_brimm(w):
        # CB-format: imm[8]=inst[12], [4:3]=inst[11:10], [7:6]=inst[6:5],
        #            [2:1]=inst[4:3], [5]=inst[2]
        imm = (((w >> 12) & 1) << 8) | (((w >> 5) & 3) << 6) | \
              (((w >> 2) & 1) << 5) | (((w >> 10) & 3) << 3) | (((w >> 3) & 3) << 1)
        return sx(imm, 9)

    @staticmethod
    def c_jimm(w):
        imm = (((w >> 12) & 1) << 11) | (((w >> 8) & 1) << 10) | (((w >> 9) & 3) << 8) | \
              (((w >> 6) & 1) << 7) | (((w >> 7) & 1) << 6) | (((w >> 2) & 1) << 5) | \
              (((w >> 11) & 1) << 4) | (((w >> 3) & 7) << 1)
        return sx(imm, 12)


def load_elf(path):
    data = open(path, "rb").read()
    if data[:4] != b"\x7fELF":
        raise SystemExit("not an ELF")
    if data[4] != 1:
        raise SystemExit("not ELF32")
    e_entry, e_phoff = struct.unpack_from("<II", data, 24)
    e_phentsize, e_phnum = struct.unpack_from("<HH", data, 42)
    mem = bytearray(MEM_SIZE)
    for i in range(e_phnum):
        off = e_phoff + i * e_phentsize
        p_type, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz = struct.unpack_from("<IIIIII", data, off)
        if p_type == 1 and p_filesz:
            if p_paddr >= MEM_SIZE:
                raise SystemExit(f"segment 0x{p_paddr:x} outside RAM")
            mem[p_paddr:p_paddr + p_filesz] = data[p_offset:p_offset + p_filesz]
    return mem, e_entry


def main():
    if len(sys.argv) < 2:
        print("usage: rv32run.py <elf>")
        return 2
    mem, entry = load_elf(sys.argv[1])
    cpu = CPU(mem)
    try:
        code = cpu.run(entry)
    except RuntimeError as e:
        print(f"EMU ERROR: {e}", file=sys.stderr)
        return 3
    print(code)
    return 0


if __name__ == "__main__":
    sys.exit(main())
