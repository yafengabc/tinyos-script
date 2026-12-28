//! RV32IMC encoder.
//!
//! Every instruction returns an `Inst { bits, len }`: `len` is 4 for a full
//! word and 2 for a compressed form.  The choice between the two is made
//! *here*, not by a later pass, because branch displacements and stack
//! offsets are measured in bytes and therefore depend on how long the
//! instructions around them turn out to be.  A later "compress this" pass
//! would have to redo every offset it touches.
//!
//! Encodings in the tests are taken from clang's integrated assembler
//! (see out-r/rv32/enc/probe*.s), not from memory.

const std = @import("std");

pub const Inst = struct {
    bits: u32,
    len: u8, // 2 or 4

    pub fn isEmpty(self: Inst) bool {
        return self.len == 0;
    }
};

pub const none: Inst = .{ .bits = 0, .len = 0 };

/// Compressed forms on.  One switch, because turning them off changes the
/// size of everything downstream (offsets, align).
pub var rvc: bool = true;

pub const Reg = u5;

pub const zero: Reg = 0;
pub const ra: Reg = 1;
pub const sp: Reg = 2;
pub const gp: Reg = 3;
pub const tp: Reg = 4;
pub const t0: Reg = 5;
pub const t1: Reg = 6;
pub const t2: Reg = 7;
pub const s0: Reg = 8; // fp
pub const s1: Reg = 9;
pub const a0: Reg = 10;
pub const a1: Reg = 11;
pub const a2: Reg = 12;
pub const a3: Reg = 13;
pub const a4: Reg = 14;
pub const a5: Reg = 15;
pub const a6: Reg = 16;
pub const a7: Reg = 17;
pub const s2: Reg = 18;
pub const s3: Reg = 19;
pub const s4: Reg = 20;
pub const s5: Reg = 21;
pub const s6: Reg = 22;
pub const s7: Reg = 23;
pub const s8: Reg = 24;
pub const s9: Reg = 25;
pub const s10: Reg = 26;
pub const s11: Reg = 27;
pub const t3: Reg = 28;
pub const t4: Reg = 29;
pub const t5: Reg = 30;
pub const t6: Reg = 31;

// ---------------------------------------------------------------- packing

fn w(x: u32) Inst {
    return .{ .bits = x, .len = 4 };
}

fn h(x: u32) Inst {
    return .{ .bits = x & 0xFFFF, .len = 2 };
}

fn rtype(f7: u32, rs2: Reg, rs1: Reg, f3: u32, rd: Reg, op: u32) u32 {
    return (f7 << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) |
        (f3 << 12) | (@as(u32, rd) << 7) | op;
}

fn itype(imm: i32, rs1: Reg, f3: u32, rd: Reg, op: u32) u32 {
    const u: u32 = @bitCast(imm);
    return ((u & 0xFFF) << 20) | (@as(u32, rs1) << 15) | (f3 << 12) |
        (@as(u32, rd) << 7) | op;
}

fn stype(imm: i32, rs2: Reg, rs1: Reg, f3: u32, op: u32) u32 {
    const u: u32 = @bitCast(imm);
    return (((u >> 5) & 0x7F) << 25) | (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) |
        (f3 << 12) | ((u & 0x1F) << 7) | op;
}

fn btype(imm: i32, rs2: Reg, rs1: Reg, f3: u32, op: u32) u32 {
    const u: u32 = @bitCast(imm);
    return (((u >> 12) & 1) << 31) | (((u >> 5) & 0x3F) << 25) |
        (@as(u32, rs2) << 20) | (@as(u32, rs1) << 15) | (f3 << 12) |
        (((u >> 1) & 0xF) << 8) | (((u >> 11) & 1) << 7) | op;
}

fn utype(hi20: u32, rd: Reg, op: u32) u32 {
    return ((hi20 & 0xFFFFF) << 12) | (@as(u32, rd) << 7) | op;
}

fn jtype(imm: i32, rd: Reg, op: u32) u32 {
    const u: u32 = @bitCast(imm);
    return (((u >> 20) & 1) << 31) | (((u >> 1) & 0x3FF) << 21) |
        (((u >> 11) & 1) << 20) | (((u >> 12) & 0xFF) << 12) |
        (@as(u32, rd) << 7) | op;
}

fn fits(imm: i32, comptime bits: u5) bool {
    const lim = @as(i32, 1) << (bits - 1);
    return imm >= -lim and imm < lim;
}

fn fitsU(imm: i32, comptime bits: u5) bool {
    return imm >= 0 and imm < (@as(i32, 1) << bits);
}

fn isEven(imm: i32) bool {
    return (imm & 1) == 0;
}

fn compressibleReg(r: Reg) bool {
    // x8..x15 have 3-bit names in the compressed formats.
    return r >= 8 and r <= 15;
}

// ------------------------------------------------------- RV32I base (32-bit)

pub fn add(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x00, rs2, rs1, 0x0, rd, 0x33));
}
pub fn sub(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x20, rs2, rs1, 0x0, rd, 0x33));
}
pub fn sll(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x00, rs2, rs1, 0x1, rd, 0x33));
}
pub fn slt(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x00, rs2, rs1, 0x2, rd, 0x33));
}
pub fn sltu(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x00, rs2, rs1, 0x3, rd, 0x33));
}
pub fn xor(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x00, rs2, rs1, 0x4, rd, 0x33));
}
pub fn srl(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x00, rs2, rs1, 0x5, rd, 0x33));
}
pub fn sra(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x20, rs2, rs1, 0x5, rd, 0x33));
}
pub fn bitOr(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x00, rs2, rs1, 0x6, rd, 0x33));
}
pub fn bitAnd(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x00, rs2, rs1, 0x7, rd, 0x33));
}

pub fn addi(rd: Reg, rs1: Reg, imm: i32) Inst {
    if (rvc and rd == rs1 and rd != 0 and imm >= -32 and imm <= 31 and imm != 0)
        return cAddi(rd, imm);
    return w(itype(imm, rs1, 0x0, rd, 0x13));
}

pub fn slti(rd: Reg, rs1: Reg, imm: i32) Inst {
    return w(itype(imm, rs1, 0x2, rd, 0x13));
}
pub fn sltiu(rd: Reg, rs1: Reg, imm: i32) Inst {
    // The immediate is sign-extended by the hardware; -1 means "compare with
    // the largest unsigned value", which is what callers pass for 0xFFFFFFFF.
    return w(itype(imm, rs1, 0x3, rd, 0x13));
}
pub fn xori(rd: Reg, rs1: Reg, imm: i32) Inst {
    return w(itype(imm, rs1, 0x4, rd, 0x13));
}
pub fn ori(rd: Reg, rs1: Reg, imm: i32) Inst {
    return w(itype(imm, rs1, 0x6, rd, 0x13));
}
pub fn andi(rd: Reg, rs1: Reg, imm: i32) Inst {
    // `c.andi` only encodes one register: it is `andi rd, rd, imm`. Requiring
    // rd == rs1 keeps the compressed form honest now that the emitter can pick
    // a destination that differs from its source (register allocation).
    if (rvc and rd == rs1 and compressibleReg(rd) and imm >= -32 and imm <= 31)
        return h(0x8001 | (0b10 << 10) | (@as(u32, rd - 8) << 7) |
            (@as(u32, @bitCast(imm & 0x1F)) << 2) | (@as(u32, @bitCast((imm >> 5) & 1)) << 12));
    return w(itype(imm, rs1, 0x7, rd, 0x13));
}

pub fn slli(rd: Reg, rs1: Reg, sh: u5) Inst {
    if (rvc and rd == rs1 and rd != 0 and sh != 0 and rd != sp and rd != zero)
        return h(0x0002 | (@as(u32, rd) << 7) | (@as(u32, sh) << 2));
    return w(itype(@as(i32, sh), rs1, 0x1, rd, 0x13));
}

pub fn srli(rd: Reg, rs1: Reg, sh: u5) Inst {
    return w(itype(@as(i32, sh), rs1, 0x5, rd, 0x13));
}

pub fn srai(rd: Reg, rs1: Reg, sh: u5) Inst {
    return w(itype(@as(i32, 0x400 | @as(i32, sh)), rs1, 0x5, rd, 0x13));
}

pub fn lui(rd: Reg, hi20: u32) Inst {
    return w(utype(hi20, rd, 0x37));
}

pub fn auipc(rd: Reg, hi20: u32) Inst {
    return w(utype(hi20, rd, 0x17));
}

pub const Load = enum { lb, lh, lw, lbu, lhu };
pub fn load(rd: Reg, rs1: Reg, disp: i32, kind: Load) Inst {
    const f3: u32 = switch (kind) {
        .lb => 0x0,
        .lh => 0x1,
        .lw => 0x2,
        .lbu => 0x4,
        .lhu => 0x5,
    };
    return w(itype(disp, rs1, f3, rd, 0x03));
}

pub const Store = enum { sb, sh, sw };
pub fn store(rs2: Reg, rs1: Reg, disp: i32, kind: Store) Inst {
    const f3: u32 = switch (kind) {
        .sb => 0x0,
        .sh => 0x1,
        .sw => 0x2,
    };
    return w(stype(disp, rs2, rs1, f3, 0x23));
}

pub const Cond = enum { beq, bne, blt, bge, bltu, bgeu };
fn condF3(c: Cond) u32 {
    return switch (c) {
        .beq => 0x0,
        .bne => 0x1,
        .blt => 0x4,
        .bge => 0x5,
        .bltu => 0x6,
        .bgeu => 0x7,
    };
}

pub fn branch(c: Cond, rs1: Reg, rs2: Reg, disp: i32) Inst {
    return w(btype(disp, rs2, rs1, condF3(c), 0x63));
}

pub fn jal(rd: Reg, disp: i32) Inst {
    return w(jtype(disp, rd, 0x6F));
}

pub fn jalr(rd: Reg, rs1: Reg, imm: i32) Inst {
    return w(itype(imm, rs1, 0x0, rd, 0x67));
}

// M extension

pub fn mul(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x01, rs2, rs1, 0x0, rd, 0x33));
}
pub fn mulh(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x01, rs2, rs1, 0x1, rd, 0x33));
}
pub fn div(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x01, rs2, rs1, 0x4, rd, 0x33));
}
pub fn divu(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x01, rs2, rs1, 0x5, rd, 0x33));
}
pub fn rem(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x01, rs2, rs1, 0x6, rd, 0x33));
}
pub fn remu(rd: Reg, rs1: Reg, rs2: Reg) Inst {
    return w(rtype(0x01, rs2, rs1, 0x7, rd, 0x33));
}

pub const ecall: Inst = .{ .bits = 0x00000073, .len = 4 };
pub const ebreak: Inst = .{ .bits = 0x00100073, .len = 4 };
pub const fence: Inst = .{ .bits = 0x0FF0000F, .len = 4 };

// ----------------------------------------------------- compressed (RV32C)

pub fn cNop() Inst {
    return h(0x0001);
}
pub fn cRet() Inst {
    return h(0x8082);
}

pub fn cMv(rd: Reg, rs: Reg) Inst {
    return h(0x8002 | (@as(u32, rd) << 7) | (@as(u32, rs) << 2));
}
pub fn cAdd(rd: Reg, rs: Reg) Inst {
    return h(0x9002 | (@as(u32, rd) << 7) | (@as(u32, rs) << 2));
}
pub fn cJr(rs: Reg) Inst {
    return h(0x8002 | (@as(u32, rs) << 7));
}
pub fn cJalr(rs: Reg) Inst {
    return h(0x9002 | (@as(u32, rs) << 7));
}

pub fn cAddi(rd: Reg, imm: i32) Inst {
    return h(0x0001 | (@as(u32, rd) << 7) |
        (@as(u32, @bitCast(imm & 0x1F)) << 2) |
        (@as(u32, @bitCast((imm >> 5) & 1)) << 12));
}
pub fn cLi(rd: Reg, imm: i32) Inst {
    return h(0x4001 | (@as(u32, rd) << 7) |
        (@as(u32, @bitCast(imm & 0x1F)) << 2) |
        (@as(u32, @bitCast((imm >> 5) & 1)) << 12));
}

fn cjBits(disp: i32) u32 {
    const u: u32 = @bitCast(disp);
    return (((u >> 11) & 1) << 12) | (((u >> 4) & 1) << 11) |
        (((u >> 8) & 0x3) << 9) | (((u >> 10) & 1) << 8) |
        (((u >> 6) & 1) << 7) | (((u >> 7) & 1) << 6) |
        (((u >> 1) & 0x7) << 3) | (((u >> 5) & 1) << 2);
}

pub fn cJ(disp: i32) Inst {
    return h(0xA001 | cjBits(disp));
}

fn cbBits(disp: i32) u32 {
    const u: u32 = @bitCast(disp);
    return (((u >> 8) & 1) << 12) | (((u >> 3) & 0x3) << 10) |
        (((u >> 6) & 0x3) << 5) | (((u >> 1) & 0x3) << 2);
}

pub fn cBeqz(rs: Reg, disp: i32) Inst {
    return h(0xC001 | cbBits(disp) | (@as(u32, rs - 8) << 7));
}
pub fn cBnez(rs: Reg, disp: i32) Inst {
    return h(0xE001 | cbBits(disp) | (@as(u32, rs - 8) << 7));
}

fn clUimm(disp: i32) u32 {
    const u: u32 = @bitCast(disp);
    return (((u >> 3) & 0x7) << 10) | (((u >> 2) & 1) << 6) | (((u >> 6) & 1) << 5);
}

pub fn cLw(rd: Reg, rs1: Reg, disp: i32) Inst {
    return h(0x4000 | clUimm(disp) | (@as(u32, rs1 - 8) << 7) | (@as(u32, rd - 8) << 2));
}
pub fn cSw(rs2: Reg, rs1: Reg, disp: i32) Inst {
    return h(0xC000 | clUimm(disp) | (@as(u32, rs1 - 8) << 7) | (@as(u32, rs2 - 8) << 2));
}

/// c.lwsp: disp multiple of 4 in 0..252, rd != 0.
pub fn cLwsp(rd: Reg, disp: i32) Inst {
    const u: u32 = @bitCast(disp);
    return h(0x4002 | (((u >> 2) & 0x7) << 4) | (((u >> 6) & 0x3) << 2) |
        (((u >> 5) & 1) << 12) | (@as(u32, rd) << 7));
}

/// c.swsp: disp multiple of 4 in 0..252.
pub fn cSwsp(rs2: Reg, disp: i32) Inst {
    const u: u32 = @bitCast(disp);
    return h(0xC002 | (((u >> 2) & 0xF) << 9) | (((u >> 6) & 0x3) << 7) |
        (@as(u32, rs2) << 2));
}

// ------------------------------------------------------------- combinators
//
// These pick a compressed form when one exists, otherwise fall back to the
// 32-bit encoding.  They are what the code generator calls.

/// `addi rd, rd, imm` with the compressed form when the register and the
/// immediate allow it.
pub fn addiTo(rd: Reg, imm: i32) Inst {
    return addi(rd, rd, imm);
}

/// `mv rd, rs`, compressed (c.mv needs both operands non-zero and distinct).
/// A move onto itself emits nothing at all.
pub fn mv(rd: Reg, rs: Reg) Inst {
    if (rd == rs) return none;
    if (rvc and rd != 0 and rs != 0) return cMv(rd, rs);
    return addi(rd, rs, 0);
}

/// `add rd, rd, rs` -> c.add when possible.
pub fn addInto(rd: Reg, rs: Reg) Inst {
    if (rvc and rd != 0 and rs != 0 and rd != rs) return cAdd(rd, rs);
    return add(rd, rd, rs);
}

pub fn li(rd: Reg, imm: i32) Inst {
    if (rvc and rd != 0 and imm >= -32 and imm <= 31) {
        if (imm == 0) return cLi(rd, 0);
        return cLi(rd, imm);
    }
    if (fits(imm, 12)) return addi(rd, zero, imm);
    // Callers that can produce arbitrary 32-bit constants use liWide().
    return addi(rd, zero, imm);
}

pub const Pair = struct { a: Inst, b: Inst = none };

/// Full 32-bit constant: `lui` + `addi`, with the low 12 bits adjusted when
/// they set the sign bit (the classic +0x800 carry fix).
pub fn liWide(rd: Reg, v: i32) Pair {
    if (rvc and rd != 0 and v >= -32 and v <= 31) return .{ .a = cLi(rd, v) };
    if (fits(v, 12)) return .{ .a = addi(rd, zero, v) };
    // 64-bit intermediate so the +0x800 carry does not overflow near INT_MAX.
    const wide: i64 = @as(i64, v) + 0x800;
    const hi: i32 = @intCast(wide >> 12);
    const lo: i32 = @intCast(@as(i64, v) - (@as(i64, hi) << 12));
    var out = Pair{ .a = lui(rd, @as(u32, @bitCast(hi)) & 0xFFFFF) };
    if (lo != 0) out.b = addi(rd, rd, lo);
    return out;
}

/// Load with the compressed forms: c.lw for x8..x15 bases, c.lwsp for sp.
pub fn lwTo(rd: Reg, rs1: Reg, disp: i32) Inst {
    if (rvc and isEven(disp) and disp >= 0) {
        // c.lwsp reaches 0..252; c.lw only 0..124.
        if (rs1 == sp and rd != 0 and disp <= 252) return cLwsp(rd, disp);
        if (disp <= 124 and compressibleReg(rd) and compressibleReg(rs1)) return cLw(rd, rs1, disp);
    }
    return load(rd, rs1, disp, .lw);
}

pub fn swTo(rs2: Reg, rs1: Reg, disp: i32) Inst {
    if (rvc and isEven(disp) and disp >= 0) {
        // c.swsp reaches 0..252; c.sw only 0..124.
        if (rs1 == sp and disp <= 252) return cSwsp(rs2, disp);
        if (disp <= 124 and compressibleReg(rs2) and compressibleReg(rs1)) return cSw(rs2, rs1, disp);
    }
    return store(rs2, rs1, disp, .sw);
}

/// Unconditional jump, c.j when the displacement fits its ±2 KiB range.
pub fn jTo(disp: i32) Inst {
    if (rvc and isEven(disp) and disp >= -2048 and disp <= 2046) return cJ(disp);
    return jal(zero, disp);
}

pub fn jalTo(rd: Reg, disp: i32) Inst {
    return jal(rd, disp);
}

/// `beqz rs, disp` / `bnez rs, disp`, using the compressed forms when the
/// register has a 3-bit encoding and the range fits.
pub fn branchZero(c: enum { beq, bne }, rs: Reg, disp: i32) Inst {
    if (rvc and compressibleReg(rs) and isEven(disp) and disp >= -256 and disp <= 254) {
        return switch (c) {
            .beq => cBeqz(rs, disp),
            .bne => cBnez(rs, disp),
        };
    }
    return branch(if (c == .beq) .beq else .bne, rs, zero, disp);
}

pub fn ret() Inst {
    return cRet();
}

// ---------------------------------------------------------------- byte buffer

pub const Code = struct {
    buf: std.ArrayListUnmanaged(u8) = .empty,
    alloc: std.mem.Allocator,

    pub fn init(alloc: std.mem.Allocator) Code {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *Code) void {
        self.buf.deinit(self.alloc);
    }

    pub fn add(self: *Code, inst: Inst) !void {
        if (inst.len == 0) return;
        try self.buf.append(self.alloc, @truncate(inst.bits));
        try self.buf.append(self.alloc, @truncate(inst.bits >> 8));
        if (inst.len == 4) {
            try self.buf.append(self.alloc, @truncate(inst.bits >> 16));
            try self.buf.append(self.alloc, @truncate(inst.bits >> 24));
        }
    }

    pub fn addPair(self: *Code, p: Pair) !void {
        try self.add(p.a);
        try self.add(p.b);
    }

    pub fn len(self: *const Code) usize {
        return self.buf.items.len;
    }

    pub fn bytes(self: *const Code) []const u8 {
        return self.buf.items;
    }
};

// -------------------------------------------------------------------- tests
//
// Expected values are the bytes clang's assembler produced for the same
// mnemonics (out-r/rv32/enc/probe.o, probe2.o).

test "RV32I base encodings match clang" {
    rvc = false;
    defer rvc = true;
    const cases = [_]struct { inst: Inst, want: u32 }{
        .{ .inst = add(a0, a1, a2), .want = 0x00C58533 },
        .{ .inst = sub(a0, a1, a2), .want = 0x40C58533 },
        .{ .inst = sll(a0, a1, a2), .want = 0x00C59533 },
        .{ .inst = slt(a0, a1, a2), .want = 0x00C5A533 },
        .{ .inst = sltu(a0, a1, a2), .want = 0x00C5B533 },
        .{ .inst = xor(a0, a1, a2), .want = 0x00C5C533 },
        .{ .inst = srl(a0, a1, a2), .want = 0x00C5D533 },
        .{ .inst = sra(a0, a1, a2), .want = 0x40C5D533 },
        .{ .inst = bitOr(a0, a1, a2), .want = 0x00C5E533 },
        .{ .inst = bitAnd(a0, a1, a2), .want = 0x00C5F533 },
        .{ .inst = addi(a0, a1, 5), .want = 0x00558513 },
        .{ .inst = addi(a0, a1, -1), .want = 0xFFF58513 },
        .{ .inst = slti(a0, a1, 5), .want = 0x0055A513 },
        .{ .inst = sltiu(a0, a1, -1), .want = 0xFFF5B513 },
        .{ .inst = xori(a0, a1, 5), .want = 0x0055C513 },
        .{ .inst = ori(a0, a1, 5), .want = 0x0055E513 },
        .{ .inst = andi(a0, a1, 5), .want = 0x0055F513 },
        .{ .inst = slli(a0, a1, 3), .want = 0x00359513 },
        .{ .inst = srli(a0, a1, 3), .want = 0x0035D513 },
        .{ .inst = srai(a0, a1, 3), .want = 0x4035D513 },
        .{ .inst = lui(a0, 0x12345), .want = 0x12345537 },
        .{ .inst = auipc(a0, 1), .want = 0x00001517 },
        .{ .inst = load(a0, a1, 12, .lw), .want = 0x00C5A503 },
        .{ .inst = store(a0, a1, 12, .sw), .want = 0x00A5A623 },
        .{ .inst = load(a0, a1, -4, .lb), .want = 0xFFC58503 },
        .{ .inst = load(a0, a1, -4, .lbu), .want = 0xFFC5C503 },
        .{ .inst = load(a0, a1, -4, .lh), .want = 0xFFC59503 },
        .{ .inst = load(a0, a1, -4, .lhu), .want = 0xFFC5D503 },
        .{ .inst = store(a0, a1, -4, .sb), .want = 0xFEA58E23 },
        .{ .inst = store(a0, a1, -4, .sh), .want = 0xFEA59E23 },
        .{ .inst = branch(.beq, a0, a1, 8), .want = 0x00B50463 },
        .{ .inst = branch(.bne, a0, a1, 8), .want = 0x00B51463 },
        .{ .inst = branch(.blt, a0, a1, 8), .want = 0x00B54463 },
        .{ .inst = branch(.bge, a0, a1, 8), .want = 0x00B55463 },
        .{ .inst = branch(.bltu, a0, a1, 8), .want = 0x00B56463 },
        .{ .inst = branch(.bgeu, a0, a1, 8), .want = 0x00B57463 },
        .{ .inst = jal(ra, 16), .want = 0x010000EF },
        .{ .inst = jalr(ra, a1, 4), .want = 0x004580E7 },
        .{ .inst = mul(a0, a1, a2), .want = 0x02C58533 },
        .{ .inst = mulh(a0, a1, a2), .want = 0x02C59533 },
        .{ .inst = div(a0, a1, a2), .want = 0x02C5C533 },
        .{ .inst = divu(a0, a1, a2), .want = 0x02C5D533 },
        .{ .inst = rem(a0, a1, a2), .want = 0x02C5E533 },
        .{ .inst = remu(a0, a1, a2), .want = 0x02C5F533 },
        .{ .inst = ecall, .want = 0x00000073 },
        .{ .inst = ebreak, .want = 0x00100073 },
        .{ .inst = fence, .want = 0x0FF0000F },
    };
    for (cases) |c| {
        try std.testing.expectEqual(@as(u8, 4), c.inst.len);
        try std.testing.expectEqual(c.want, c.inst.bits);
    }
}

test "RV32C encodings match clang" {
    const cases = [_]struct { inst: Inst, want: u32 }{
        .{ .inst = cAddi(a0, 1), .want = 0x0505 },
        .{ .inst = cLi(a0, 5), .want = 0x4515 },
        .{ .inst = cMv(a0, a1), .want = 0x852E },
        .{ .inst = cAdd(a0, a1), .want = 0x952E },
        .{ .inst = cJr(a0), .want = 0x8502 },
        .{ .inst = cJalr(a0), .want = 0x9502 },
        .{ .inst = cJ(8), .want = 0xA021 },
        .{ .inst = cBeqz(a0, 8), .want = 0xC501 },
        .{ .inst = cBnez(a0, 8), .want = 0xE501 },
        .{ .inst = cLw(a0, a1, 4), .want = 0x41C8 },
        .{ .inst = cSw(a0, a1, 4), .want = 0xC1C8 },
        .{ .inst = cNop(), .want = 0x0001 },
        .{ .inst = cRet(), .want = 0x8082 },
        .{ .inst = slli(a0, a0, 3), .want = 0x050E },
        .{ .inst = andi(a0, a0, 5), .want = 0x8915 },
        .{ .inst = cLwsp(a0, 4), .want = 0x4512 },
        .{ .inst = cSwsp(a0, 4), .want = 0xC22A },
    };
    for (cases) |c| {
        try std.testing.expectEqual(@as(u8, 2), c.inst.len);
        try std.testing.expectEqual(c.want & 0xFFFF, c.inst.bits);
    }
}

test "compressed forms are only chosen when legal" {
    // rd != rs1: no c.addi.
    try std.testing.expectEqual(@as(u8, 4), addi(a0, a1, 1).len);
    // out of the 6-bit immediate range
    try std.testing.expectEqual(@as(u8, 4), addi(a0, a0, 32).len);
    // c.lw needs x8..x15 on both sides
    try std.testing.expectEqual(@as(u8, 4), lwTo(a0, t0, 4).len);
    try std.testing.expectEqual(@as(u8, 2), lwTo(a0, a1, 4).len);
    try std.testing.expectEqual(@as(u8, 2), lwTo(a0, sp, 4).len);
}

test "liWide carries the sign bit correctly" {
    const p = liWide(a0, 0x12345678);
    rvc = false;
    const hi: i32 = (0x12345678 + 0x800) >> 12;
    try std.testing.expectEqual(lui(a0, @as(u32, @bitCast(hi)) & 0xFFFFF).bits, p.a.bits);
    try std.testing.expectEqual(addi(a0, a0, 0x678).bits, p.b.bits);
    try std.testing.expectEqual(@as(u8, 4), p.b.len);
    // a low part that fits but would sign-extend wrongly must stay separate
    const q = liWide(a0, -3000);
    try std.testing.expectEqual(@as(u8, 4), q.a.len);
}
