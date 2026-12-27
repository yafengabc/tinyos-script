//! Minimal assembler for zsc's own x64 dialect (GAS-compatible Intel subset).
//!
//! Understands exactly the forms `x64.zig` emits (plus a few conveniences) and
//! produces section bytes, symbols and relocations for the COFF writer and the
//! PE linker. No external `as`, `ld`, CRT or import library is involved.

const std = @import("std");
const pool = @import("../../util/pool.zig");

pub const Sec = enum(u8) { text, data };
pub const RelKind = enum(u8) { rel32, abs64 };
pub const SymKind = enum(u8) { undef, text, data };

pub const Sym = struct {
    name: []const u8,
    kind: SymKind = .undef,
    off: u32 = 0,
    global: bool = false,
};

pub const Rel = struct {
    sec: Sec,
    off: u32,
    kind: RelKind,
    sym: u32,
    addend: i64 = 0,
};

pub const Object = struct {
    name: []const u8 = "",
    text: []u8 = &.{},
    ntext: usize = 0,
    data: []u8 = &.{},
    ndata: usize = 0,
    syms: []Sym = &.{},
    nsyms: usize = 0,
    rels: []Rel = &.{},
    nrels: usize = 0,

    pub fn addSym(self: *Object, alloc: std.mem.Allocator, s: Sym) ?u32 {
        if (!pool.ensure(Sym, alloc, &self.syms, self.nsyms, self.nsyms + 1)) return null;
        self.syms[self.nsyms] = s;
        self.nsyms += 1;
        return @intCast(self.nsyms - 1);
    }

    pub fn findSym(self: *Object, name: []const u8) ?u32 {
        var i: u32 = 0;
        while (i < self.nsyms) : (i += 1) {
            if (std.mem.eql(u8, self.syms[i].name, name)) return i;
        }
        return null;
    }

    pub fn addRel(self: *Object, alloc: std.mem.Allocator, r: Rel) bool {
        if (!pool.ensure(Rel, alloc, &self.rels, self.nrels, self.nrels + 1)) return false;
        self.rels[self.nrels] = r;
        self.nrels += 1;
        return true;
    }
};

const Size = enum(u8) { none = 0, b8 = 1, b16 = 2, b32 = 4, b64 = 8 };

const Reg = struct { id: u4, size: u8 = 8, xmm: bool = false };

const Mem = struct {
    base: u4 = 0,
    has_base: bool = false,
    index: u4 = 0,
    has_index: bool = false,
    scale: u8 = 1,
    rip: bool = false,
    disp: i64 = 0,
    size: Size = .none,
    sym: ?[]const u8 = null,
    sym_add: i64 = 0,
};

const Operand = union(enum) {
    reg: Reg,
    imm: i64,
    mem: Mem,
    name: []const u8,
    numf: u8,
};

const Label = struct {
    name: []const u8,
    sec: Sec,
    off: u32,
    num_d: u8 = 0, // 1..9 for numeric local labels, 0 otherwise
    num_line: u32 = 0,
};

const Fixup = struct {
    sec: Sec,
    off: u32,
    label: ?usize = null,
    name: []const u8 = "",
    num_d: u8 = 0,
    num_after: u32 = 0,
    /// `.tbl_rel base target`: write `target - base` (jump-table entry), i.e.
    /// an offset relative to a *label* rather than to the end of the field.
    base_name: []const u8 = "",
};

/// `--no-relax`: always emit near-form jumps, as before results.md 8.31.
pub var no_relax: bool = false;
/// Debug: report how many `jmp over padding` were turned into nops.
pub var debug_pad_fold: bool = false;

pub const Asm = struct {
    alloc: std.mem.Allocator,
    obj: Object = .{},
    sec: Sec = .text,
    labels: []Label = &.{},
    nlabels: usize = 0,
    fixups: []Fixup = &.{},
    nfixups: usize = 0,
    fn_base: usize = 0, // first label index of the current function
    line_no: u32 = 0,
    failed: bool = false,
    err_msg: []const u8 = "",
    err_note: []const u8 = "",
    err_line: u32 = 0,

    pub fn init(alloc: std.mem.Allocator) Asm {
        return .{ .alloc = alloc };
    }

    fn fail(self: *Asm, msg: []const u8) void {
        if (self.failed) return;
        self.failed = true;
        self.err_msg = msg;
        self.err_line = self.line_no;
    }

    fn put(self: *Asm, b: u8) void {
        if (self.sec == .text) {
            if (!pool.ensure(u8, self.alloc, &self.obj.text, self.obj.ntext, self.obj.ntext + 1)) return;
            self.obj.text[self.obj.ntext] = b;
            self.obj.ntext += 1;
        } else {
            if (!pool.ensure(u8, self.alloc, &self.obj.data, self.obj.ndata, self.obj.ndata + 1)) return;
            self.obj.data[self.obj.ndata] = b;
            self.obj.ndata += 1;
        }
    }

    fn put32(self: *Asm, v: i64) void {
        const u: u64 = @bitCast(v);
        var i: u6 = 0;
        while (i < 4) : (i += 1) self.put(@truncate(u >> (8 * i)));
    }

    fn put64(self: *Asm, v: u64) void {
        var i: u6 = 0;
        while (i < 8) : (i += 1) self.put(@truncate(v >> (8 * i)));
    }

    fn here(self: *const Asm) u32 {
        return if (self.sec == .text) @intCast(self.obj.ntext) else @intCast(self.obj.ndata);
    }

    // ---- symbols --------------------------------------------------------

    fn normSym(self: *Asm, name: []const u8) []const u8 {
        if (std.mem.startsWith(u8, name, "fn_") and name.len > 3) {
            return self.alloc.dupe(u8, name[3..]) catch name;
        }
        return name;
    }

    fn refSym(self: *Asm, name_in: []const u8) u32 {
        const name = self.normSym(name_in);
        if (self.obj.findSym(name)) |i| return i;
        return self.obj.addSym(self.alloc, .{ .name = name }) orelse 0;
    }

    fn defineSym(self: *Asm, name_in: []const u8, kind: SymKind, off: u32, global: bool) u32 {
        const name = self.normSym(name_in);
        if (self.obj.findSym(name)) |i| {
            self.obj.syms[i].kind = kind;
            self.obj.syms[i].off = off;
            if (global) self.obj.syms[i].global = true;
            return i;
        }
        return self.obj.addSym(self.alloc, .{ .name = name, .kind = kind, .off = off, .global = global }) orelse 0;
    }

    fn relocSym(self: *Asm, kind: RelKind, name: []const u8, addend: i64) void {
        const si = self.refSym(name);
        _ = self.obj.addRel(self.alloc, .{ .sec = self.sec, .off = self.here(), .kind = kind, .sym = si, .addend = addend });
        self.put32(addend);
    }

    fn defineLabel(self: *Asm, name: []const u8, num_d: u8) void {
        if (!pool.ensure(Label, self.alloc, &self.labels, self.nlabels, self.nlabels + 1)) return;
        self.labels[self.nlabels] = .{ .name = name, .sec = self.sec, .off = self.here(), .num_d = num_d, .num_line = self.line_no };
        self.nlabels += 1;
    }

    fn findNamed(self: *Asm, name: []const u8) ?usize {
        var i: usize = self.nlabels;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.labels[i].name, name)) return i;
        }
        return null;
    }

    fn findNum(self: *Asm, d: u8, after: u32) ?usize {
        var best: ?usize = null;
        var best_line: u32 = 0xffffffff;
        var i: usize = 0;
        while (i < self.nlabels) : (i += 1) {
            const l = self.labels[i];
            if (l.num_d == d and l.num_line > after and l.num_line < best_line) {
                best = i;
                best_line = l.num_line;
            }
        }
        return best;
    }

    fn addFixup(self: *Asm, target_name: []const u8, num_d: u8, num_after: u32) void {
        if (self.findNamed(target_name)) |li| {
            self.addFixupAt(li);
            return;
        }
        if (!pool.ensure(Fixup, self.alloc, &self.fixups, self.nfixups, self.nfixups + 1)) return;
        self.fixups[self.nfixups] = .{ .sec = self.sec, .off = self.here(), .name = target_name, .num_d = num_d, .num_after = num_after };
        self.nfixups += 1;
        self.put32(0);
    }

    fn addFixupRel(self: *Asm, target_name: []const u8, base_name: []const u8) void {
        if (!pool.ensure(Fixup, self.alloc, &self.fixups, self.nfixups, self.nfixups + 1)) return;
        self.fixups[self.nfixups] = .{ .sec = self.sec, .off = self.here(), .name = target_name, .base_name = base_name };
        self.nfixups += 1;
        self.put32(0);
    }

    fn addFixupAt(self: *Asm, li: usize) void {
        if (!pool.ensure(Fixup, self.alloc, &self.fixups, self.nfixups, self.nfixups + 1)) return;
        self.fixups[self.nfixups] = .{ .sec = self.sec, .off = self.here(), .label = li };
        self.nfixups += 1;
        self.put32(0);
    }

    // ---- operand parsing ------------------------------------------------

    fn regId(name: []const u8) ?Reg {
        const table = [_]struct { n: []const u8, id: u4, size: u8 }{
            .{ .n = "al", .id = 0, .size = 1 },  .{ .n = "cl", .id = 1, .size = 1 },
            .{ .n = "dl", .id = 2, .size = 1 },  .{ .n = "bl", .id = 3, .size = 1 },
            .{ .n = "ax", .id = 0, .size = 2 },  .{ .n = "cx", .id = 1, .size = 2 },
            .{ .n = "dx", .id = 2, .size = 2 },  .{ .n = "bx", .id = 3, .size = 2 },
            .{ .n = "rax", .id = 0, .size = 8 }, .{ .n = "rcx", .id = 1, .size = 8 },
            .{ .n = "rdx", .id = 2, .size = 8 }, .{ .n = "rbx", .id = 3, .size = 8 },
            .{ .n = "rsp", .id = 4, .size = 8 }, .{ .n = "rbp", .id = 5, .size = 8 },
            .{ .n = "rsi", .id = 6, .size = 8 }, .{ .n = "rdi", .id = 7, .size = 8 },
            .{ .n = "eax", .id = 0, .size = 4 }, .{ .n = "ecx", .id = 1, .size = 4 },
            .{ .n = "edx", .id = 2, .size = 4 }, .{ .n = "ebx", .id = 3, .size = 4 },
            .{ .n = "esp", .id = 4, .size = 4 }, .{ .n = "ebp", .id = 5, .size = 4 },
            .{ .n = "esi", .id = 6, .size = 4 }, .{ .n = "edi", .id = 7, .size = 4 },
        };
        for (table) |t| if (std.mem.eql(u8, name, t.n)) return .{ .id = t.id, .size = t.size };
        if (name.len >= 2 and name[0] == 'r') {
            var i: usize = 1;
            var v: u32 = 0;
            while (i < name.len and name[i] >= '0' and name[i] <= '9') : (i += 1) v = v * 10 + (name[i] - '0');
            if (v >= 8 and v <= 15) {
                if (i == name.len) return .{ .id = @intCast(v), .size = 8 };
                if (i + 1 == name.len and name[i] == 'd') return .{ .id = @intCast(v), .size = 4 };
                if (i + 1 == name.len and name[i] == 'b') return .{ .id = @intCast(v), .size = 1 };
                if (i + 1 == name.len and name[i] == 'w') return .{ .id = @intCast(v), .size = 2 };
            }
        }
        if (std.mem.startsWith(u8, name, "xmm")) {
            var v: u32 = 0;
            if (name.len == 3) return null;
            for (name[3..]) |c| {
                if (c < '0' or c > '9') return null;
                v = v * 10 + (c - '0');
            }
            if (v <= 15) return .{ .id = @intCast(v), .size = 16, .xmm = true };
        }
        return null;
    }

    fn parseSize(p: []const u8, rest: *[]const u8) Size {
        const pairs = [_]struct { n: []const u8, s: Size }{
            .{ .n = "byte ptr", .s = .b8 },
            .{ .n = "word ptr", .s = .b16 },
            .{ .n = "dword ptr", .s = .b32 },
            .{ .n = "qword ptr", .s = .b64 },
        };
        for (pairs) |pp| {
            if (std.mem.startsWith(u8, p, pp.n)) {
                rest.* = std.mem.trimStart(u8, p[pp.n.len..], " ");
                return pp.s;
            }
        }
        rest.* = p;
        return .none;
    }

    fn parseNumber(tok: []const u8) ?i64 {
        const t = std.mem.trim(u8, tok, " ");
        if (t.len == 0) return null;
        if (std.mem.startsWith(u8, t, "0x") or std.mem.startsWith(u8, t, "0X")) {
            const v = std.fmt.parseInt(u64, t[2..], 16) catch return null;
            return @bitCast(v);
        }
        return std.fmt.parseInt(i64, t, 10) catch null;
    }

    fn parseMem(self: *Asm, p_in: []const u8) ?Mem {
        var rest: []const u8 = undefined;
        var m = Mem{};
        m.size = parseSize(p_in, &rest);
        rest = std.mem.trim(u8, rest, " ");
        if (rest.len < 2 or rest[0] != '[') {
            self.fail("bad memory operand");
            return null;
        }
        const close = std.mem.lastIndexOfScalar(u8, rest, ']') orelse rest.len;
        const inside = std.mem.trim(u8, rest[1..close], " ");
        var i: usize = 0;
        var sign: i64 = 1;
        while (i < inside.len) {
            while (i < inside.len and inside[i] == ' ') i += 1;
            if (i >= inside.len) break;
            if (inside[i] == '+') {
                sign = 1;
                i += 1;
                continue;
            }
            if (inside[i] == '-') {
                sign = -1;
                i += 1;
                continue;
            }
            const start = i;
            while (i < inside.len and inside[i] != '+' and inside[i] != '-') i += 1;
            const tok = std.mem.trim(u8, inside[start..i], " ");
            if (std.mem.eql(u8, tok, "rip")) {
                m.rip = true;
                continue;
            }
            if (regId(tok)) |r| {
                if (r.xmm) {
                    self.fail("xmm in memory operand");
                    return null;
                }
                if (!m.has_base) {
                    m.base = r.id;
                    m.has_base = true;
                } else if (!m.has_index) {
                    m.index = r.id;
                    m.has_index = true;
                } else {
                    self.fail("too many registers in memory operand");
                    return null;
                }
                continue;
            }
            if (std.mem.indexOfScalar(u8, tok, '*')) |star| {
                const l = std.mem.trim(u8, tok[0..star], " ");
                const rr = std.mem.trim(u8, tok[star + 1 ..], " ");
                var rtok: []const u8 = l;
                var ntok: []const u8 = rr;
                if (regId(l) == null) {
                    rtok = rr;
                    ntok = l;
                }
                const ir_ = regId(rtok) orelse {
                    self.fail("bad indexed operand");
                    return null;
                };
                if (ir_.xmm) {
                    self.fail("xmm in memory operand");
                    return null;
                }
                const sc = parseNumber(ntok) orelse {
                    self.fail("bad scale");
                    return null;
                };
                if (sc != 1 and sc != 2 and sc != 4 and sc != 8) {
                    self.fail("scale must be 1/2/4/8");
                    return null;
                }
                if (m.has_index) {
                    self.fail("two index registers");
                    return null;
                }
                m.index = ir_.id;
                m.has_index = true;
                m.scale = @intCast(sc);
                continue;
            }
            if (parseNumber(tok)) |n| {
                m.disp += sign * n;
                continue;
            }
            m.sym = tok;
            sign = 1;
        }
        if (m.sym != null) {
            m.sym_add = m.disp;
            m.disp = 0;
        }
        return m;
    }

    fn parseOperand(self: *Asm, p_in: []const u8) ?Operand {
        const p = std.mem.trim(u8, p_in, " ");
        if (p.len == 0) {
            self.fail("empty operand");
            return null;
        }
        if (p.len == 2 and p[0] >= '1' and p[0] <= '9' and p[1] == 'f') return .{ .numf = p[0] - '0' };
        if (std.mem.indexOfScalar(u8, p, '[') != null) {
            const m = self.parseMem(p) orelse return null;
            return .{ .mem = m };
        }
        if (regId(p)) |r| return .{ .reg = r };
        if (parseNumber(p)) |n| return .{ .imm = n };
        return .{ .name = p };
    }

    // ---- low level encoding --------------------------------------------

    const Ctx = struct { rex_w: bool = false, r: u4 = 0, b: u4 = 0 };

    fn rex(self: *Asm, ctx: Ctx) void {
        if (!(ctx.rex_w or ctx.r >= 8 or ctx.b >= 8)) return;
        var v: u8 = 0x40;
        if (ctx.rex_w) v |= 0x08;
        if (ctx.r >= 8) v |= 0x04;
        if (ctx.b >= 8) v |= 0x01;
        self.put(v);
    }

    fn modrmReg(self: *Asm, ctx: Ctx, rm: u4) void {
        self.put(0xC0 | (@as(u8, ctx.r & 7) << 3) | @as(u8, rm & 7));
    }

    fn fits8(d: i64) bool {
        return d >= -128 and d <= 127;
    }

    fn emitMem(self: *Asm, ctx: Ctx, m: Mem) void {
        if (m.rip) {
            self.put((@as(u8, ctx.r & 7) << 3) | 0x05);
            if (m.sym) |s| {
                self.relocSym(.rel32, s, m.sym_add);
            } else {
                self.put32(m.disp);
            }
            return;
        }
        if (!m.has_base) {
            if (m.has_index) {
                // [index*scale + disp32]: SIB with base=101 and no base register.
                if (m.index == 4) {
                    self.fail("rsp cannot be an index");
                    return;
                }
                const sbits: u8 = switch (m.scale) {
                    1 => 0,
                    2 => 1,
                    4 => 2,
                    8 => 3,
                    else => {
                        self.fail("bad scale");
                        return;
                    },
                };
                if (m.index >= 8) {
                    self.fail("index register needs REX.X (unsupported)");
                    return;
                }
                self.put((@as(u8, ctx.r & 7) << 3) | 0x04);
                self.put((sbits << 6) | ((@as(u8, m.index) & 7) << 3) | 0x05);
                self.put32(m.disp);
                return;
            }
            self.put((@as(u8, ctx.r & 7) << 3) | 0x04);
            self.put(0x25);
            self.put32(m.disp);
            return;
        }
        if (m.has_index) {
            // [base + index*scale (+ disp)] via a SIB byte.
            if (m.index == 4) {
                self.fail("rsp cannot be an index");
                return;
            }
            if (m.index >= 8) {
                self.fail("index register needs REX.X (unsupported)");
                return;
            }
            const sbits: u8 = switch (m.scale) {
                1 => 0,
                2 => 1,
                4 => 2,
                8 => 3,
                else => {
                    self.fail("bad scale");
                    return;
                },
            };
            const lo: u8 = @as(u8, m.base & 7);
            const d = m.disp;
            var mod: u8 = 0;
            if (d != 0) mod = if (fits8(d)) 1 else 2;
            if (lo == 5 and mod == 0) mod = 1; // [rbp+idx*s]/[r13+idx*s] needs disp
            self.put((mod << 6) | (@as(u8, ctx.r & 7) << 3) | 0x04);
            self.put((sbits << 6) | ((@as(u8, m.index) & 7) << 3) | lo);
            if (mod == 1) {
                self.put(@truncate(@as(u64, @bitCast(d))));
            } else if (mod == 2) {
                self.put32(d);
            }
            return;
        }
        const rm: u8 = @as(u8, m.base & 7);
        const d = m.disp;
        var mod: u8 = 0;
        if (d != 0) mod = if (fits8(d)) 1 else 2;
        if (rm == 5 and mod == 0) mod = 1; // [rbp]/[r13] needs disp
        if (rm == 4) {
            self.put((mod << 6) | (@as(u8, ctx.r & 7) << 3) | 0x04);
            self.put(0x24);
        } else {
            self.put((mod << 6) | (@as(u8, ctx.r & 7) << 3) | rm);
        }
        if (mod == 1) {
            self.put(@truncate(@as(u64, @bitCast(d))));
        } else if (mod == 2) {
            self.put32(d);
        }
    }

    fn opSize(o: Operand) u8 {
        return switch (o) {
            .reg => |r| r.size,
            .mem => |m| @intFromEnum(m.size),
            else => 0,
        };
    }

    /// Width of a two-operand instruction: an explicit `word ptr` / `dword ptr`
    /// / `qword ptr` on a memory operand wins over the register width, since
    /// that is what the assembler syntax says to write.
    fn pairSize(a: Operand, b: Operand) u8 {
        if (b == .mem and b.mem.size != .none) return @intFromEnum(b.mem.size);
        if (a == .mem and a.mem.size != .none) return @intFromEnum(a.mem.size);
        return opSize(a);
    }

    /// Operand-size prefix (0x66 for 16-bit) followed by any required REX byte.
    fn pre(self: *Asm, ctx: Ctx, w: u8) void {
        if (w == 2) self.put(0x66);
        self.rex(ctx);
    }

    fn put16(self: *Asm, v: i64) void {
        self.put(@truncate(@as(u64, @bitCast(v))));
        self.put(@truncate(@as(u64, @bitCast(v)) >> 8));
    }

    fn condCode(mn: []const u8) ?u4 {
        const table = [_]struct { n: []const u8, c: u4 }{
            .{ .n = "jo", .c = 0 },    .{ .n = "jno", .c = 1 },
            .{ .n = "jb", .c = 2 },    .{ .n = "jc", .c = 2 },
            .{ .n = "jnae", .c = 2 },  .{ .n = "jae", .c = 3 },
            .{ .n = "jnb", .c = 3 },   .{ .n = "jnc", .c = 3 },
            .{ .n = "je", .c = 4 },    .{ .n = "jz", .c = 4 },
            .{ .n = "jne", .c = 5 },   .{ .n = "jnz", .c = 5 },
            .{ .n = "jbe", .c = 6 },   .{ .n = "jna", .c = 6 },
            .{ .n = "ja", .c = 7 },    .{ .n = "jnbe", .c = 7 },
            .{ .n = "js", .c = 8 },    .{ .n = "jns", .c = 9 },
            .{ .n = "jp", .c = 10 },   .{ .n = "jpe", .c = 10 },
            .{ .n = "jnp", .c = 11 },  .{ .n = "jpo", .c = 11 },
            .{ .n = "jl", .c = 12 },   .{ .n = "jnge", .c = 12 },
            .{ .n = "jge", .c = 13 },  .{ .n = "jnl", .c = 13 },
            .{ .n = "jle", .c = 14 },  .{ .n = "jng", .c = 14 },
            .{ .n = "jg", .c = 15 },   .{ .n = "jnle", .c = 15 },
        };
        for (table) |t| if (std.mem.eql(u8, mn, t.n)) return t.c;
        return null;
    }

    fn setCC(mn: []const u8) ?u4 {
        if (!std.mem.startsWith(u8, mn, "set")) return null;
        const rest = mn[3..];
        if (std.mem.eql(u8, rest, "o")) return 0;
        if (std.mem.eql(u8, rest, "no")) return 1;
        if (std.mem.eql(u8, rest, "b") or std.mem.eql(u8, rest, "c") or std.mem.eql(u8, rest, "nae")) return 2;
        if (std.mem.eql(u8, rest, "ae") or std.mem.eql(u8, rest, "nb") or std.mem.eql(u8, rest, "nc")) return 3;
        if (std.mem.eql(u8, rest, "e") or std.mem.eql(u8, rest, "z")) return 4;
        if (std.mem.eql(u8, rest, "ne") or std.mem.eql(u8, rest, "nz")) return 5;
        if (std.mem.eql(u8, rest, "be") or std.mem.eql(u8, rest, "na")) return 6;
        if (std.mem.eql(u8, rest, "a") or std.mem.eql(u8, rest, "nbe")) return 7;
        if (std.mem.eql(u8, rest, "s")) return 8;
        if (std.mem.eql(u8, rest, "ns")) return 9;
        if (std.mem.eql(u8, rest, "p") or std.mem.eql(u8, rest, "pe")) return 10;
        if (std.mem.eql(u8, rest, "np") or std.mem.eql(u8, rest, "po")) return 11;
        if (std.mem.eql(u8, rest, "l") or std.mem.eql(u8, rest, "nge")) return 12;
        if (std.mem.eql(u8, rest, "ge") or std.mem.eql(u8, rest, "nl")) return 13;
        if (std.mem.eql(u8, rest, "le") or std.mem.eql(u8, rest, "ng")) return 14;
        if (std.mem.eql(u8, rest, "g") or std.mem.eql(u8, rest, "nle")) return 15;
        return null;
    }

    // ---- instructions ---------------------------------------------------

    fn inst(self: *Asm, mn: []const u8, ops: []const Operand) void {
        if (std.mem.eql(u8, mn, "jmp") or std.mem.eql(u8, mn, "call") or condCode(mn) != null) {
            return self.iJump(mn, ops);
        }
        if (setCC(mn)) |cc| {
            if (ops.len != 1) return self.fail("setcc wants 1 operand");
            const ctx = Ctx{ .r = 0 };
            switch (ops[0]) {
                .reg => |r| {
                    var c = ctx;
                    c.b = r.id;
                    self.rex(c);
                    self.put(0x0F);
                    self.put(0x90 | @as(u8, cc));
                    self.modrmReg(c, r.id);
                },
                .mem => |m| {
                    var c = ctx;
                    c.b = m.base;
                    self.rex(c);
                    self.put(0x0F);
                    self.put(0x90 | @as(u8, cc));
                    self.emitMem(c, m);
                },
                else => self.fail("bad setcc operand"),
            }
            return;
        }
        if (std.mem.eql(u8, mn, "leave")) return self.put(0xC9);
        if (std.mem.eql(u8, mn, "ret")) return self.put(0xC3);
        if (std.mem.eql(u8, mn, "nop")) return self.put(0x90);
        if (std.mem.eql(u8, mn, "ud2")) {
            self.put(0x0F);
            return self.put(0x0B);
        }
        if (std.mem.eql(u8, mn, "cld")) return self.put(0xFC);
        if (std.mem.eql(u8, mn, "movsb")) return self.put(0xA4);
        if (std.mem.eql(u8, mn, "cdq")) return self.put(0x99);
        if (std.mem.eql(u8, mn, "cqo")) {
            self.put(0x48);
            return self.put(0x99);
        }
        if (std.mem.eql(u8, mn, "movabs")) {
            if (ops.len != 2) return self.fail("movabs wants 2 operands");
            const r = switch (ops[0]) {
                .reg => |r| r,
                else => return self.fail("movabs dst"),
            };
            const v: u64 = switch (ops[1]) {
                .imm => |n| @bitCast(n),
                else => return self.fail("movabs imm"),
            };
            self.rex(.{ .rex_w = true, .b = r.id });
            self.put(0xB8 | @as(u8, r.id & 7));
            return self.put64(v);
        }
        if (std.mem.eql(u8, mn, "push") or std.mem.eql(u8, mn, "pop")) {
            if (ops.len != 1) return self.fail("push/pop wants 1");
            const r = switch (ops[0]) {
                .reg => |r| r,
                else => return self.fail("push/pop reg"),
            };
            if (r.id >= 8) self.put(0x41);
            const base: u8 = if (std.mem.eql(u8, mn, "push")) 0x50 else 0x58;
            return self.put(base | @as(u8, r.id & 7));
        }
        if (std.mem.eql(u8, mn, "mov")) return self.iMov(ops);
        if (std.mem.eql(u8, mn, "movq")) return self.iMovq(ops);
        if (std.mem.eql(u8, mn, "lea")) return self.iLea(ops);
        if (std.mem.eql(u8, mn, "movzx") or std.mem.eql(u8, mn, "movsx") or std.mem.eql(u8, mn, "movsxd")) return self.iMovExt(mn, ops);
        if (std.mem.eql(u8, mn, "test")) return self.iTest(ops);
        if (std.mem.eql(u8, mn, "imul")) return self.iImul(ops);
        if (std.mem.eql(u8, mn, "idiv") or std.mem.eql(u8, mn, "div") or std.mem.eql(u8, mn, "neg") or std.mem.eql(u8, mn, "not")) return self.iUnary(mn, ops);
        if (std.mem.eql(u8, mn, "shl") or std.mem.eql(u8, mn, "shr") or std.mem.eql(u8, mn, "sar")) return self.iShift(mn, ops);
        if (aluSub(mn)) |sub| return self.iAlu(sub, ops);
        if (std.mem.eql(u8, mn, "movss") or std.mem.eql(u8, mn, "movsd")) return self.iSseMov(mn, ops);
        if (std.mem.eql(u8, mn, "addss") or std.mem.eql(u8, mn, "addsd") or
            std.mem.eql(u8, mn, "subss") or std.mem.eql(u8, mn, "subsd") or
            std.mem.eql(u8, mn, "mulss") or std.mem.eql(u8, mn, "mulsd") or
            std.mem.eql(u8, mn, "divss") or std.mem.eql(u8, mn, "divsd") or
            std.mem.eql(u8, mn, "ucomiss") or std.mem.eql(u8, mn, "ucomisd") or
            std.mem.eql(u8, mn, "cvtss2sd") or std.mem.eql(u8, mn, "cvtsd2ss") or
            std.mem.eql(u8, mn, "cvttss2si") or std.mem.eql(u8, mn, "cvttsd2si") or
            std.mem.eql(u8, mn, "cvtsi2ss") or std.mem.eql(u8, mn, "cvtsi2sd") or
            std.mem.eql(u8, mn, "sqrtsd") or std.mem.eql(u8, mn, "roundsd")) return self.iSseArith(mn, ops);
        self.fail("unsupported mnemonic");
    }

    fn iJump(self: *Asm, mn: []const u8, ops: []const Operand) void {
        if (ops.len != 1) return self.fail("jump wants 1 operand");
        const is_call = std.mem.eql(u8, mn, "call");
        const cc = condCode(mn);
        switch (ops[0]) {
            .name => |n| {
                if (is_call) {
                    self.put(0xE8);
                    self.relocSym(.rel32, n, 0);
                } else if (cc) |c| {
                    // Backward short form when the target is already laid out
                    // and within rel8 (results.md 8.31).  A backward distance is
                    // final at emit time — the bytes between target and here are
                    // already out — so this needs no relaxation pass and never
                    // moves a byte.  Forward jumps stay near-form.
                    if (self.backRel8(n)) |rel| {
                        self.put(0x70 | @as(u8, c));
                        self.put(@bitCast(rel));
                    } else {
                        self.put(0x0F);
                        self.put(0x80 | @as(u8, c));
                        self.addFixup(n, 0, 0);
                    }
                } else {
                    if (self.backRel8(n)) |rel| {
                        self.put(0xEB);
                        self.put(@bitCast(rel));
                    } else {
                        self.put(0xE9);
                        self.addFixup(n, 0, 0);
                    }
                }
            },
            .numf => |d| {
                if (is_call) {
                    self.put(0xE8);
                } else if (cc) |c| {
                    self.put(0x0F);
                    self.put(0x80 | @as(u8, c));
                } else {
                    self.put(0xE9);
                }
                self.addFixup("", d, self.line_no);
            },
            .reg => |r| {
                if (is_call) {
                    const ctx = Ctx{ .r = 2, .b = r.id };
                    self.rex(ctx);
                    self.put(0xFF);
                    self.modrmReg(ctx, r.id);
                } else if (cc == null) {
                    const ctx = Ctx{ .r = 4, .b = r.id };
                    self.rex(ctx);
                    self.put(0xFF);
                    self.modrmReg(ctx, r.id);
                } else {
                    self.fail("bad conditional jump operand");
                }
            },
            else => self.fail("bad jump operand"),
        }
    }

    /// rel8 displacement for a backward jump whose target label is already
    /// defined in this function and close enough.  Returns null otherwise, so
    /// the caller falls back to the near form.
    fn backRel8(self: *Asm, name: []const u8) ?i8 {
        if (no_relax) return null;
        const li = self.findNamed(name) orelse return null;
        if (li < self.fn_base) return null; // stale label from an earlier function
        const lab = self.labels[li];
        if (lab.sec != self.sec) return null;
        const at = self.here();
        if (lab.off > at) return null;
        const rel = @as(i64, lab.off) - (@as(i64, at) + 2);
        if (rel < -128 or rel > 127) return null;
        return @intCast(rel);
    }

    fn iMov(self: *Asm, ops: []const Operand) void {
        if (ops.len != 2) return self.fail("mov wants 2");
        switch (ops[0]) {
            .reg => |r| {
                if (r.xmm) return self.fail("mov with xmm");
                switch (ops[1]) {
                    .reg => |r2| {
                        if (r2.xmm) return self.fail("mov gpr<-xmm");
                        const w = pairSize(ops[0], ops[1]);
                        const ctx = Ctx{ .rex_w = w == 8, .r = r2.id, .b = r.id };
                        self.pre(ctx, w);
                        self.put(if (w == 1) @as(u8, 0x88) else 0x89);
                        self.modrmReg(ctx, r.id);
                    },
                    .mem => |m| {
                        const w = pairSize(ops[0], ops[1]);
                        const ctx = Ctx{ .rex_w = w == 8, .r = r.id, .b = m.base };
                        self.pre(ctx, w);
                        self.put(if (w == 1) @as(u8, 0x8A) else 0x8B);
                        self.emitMem(ctx, m);
                    },
                    .imm => |v| {
                        const w = r.size;
                        const ctx = Ctx{ .rex_w = w == 8, .r = 0, .b = r.id };
                        self.pre(ctx, w);
                        self.put(if (w == 1) @as(u8, 0xC6) else 0xC7);
                        self.modrmReg(ctx, r.id);
                        if (w == 1) {
                            self.put(@truncate(@as(u64, @bitCast(v))));
                        } else if (w == 2) {
                            self.put16(v);
                        } else {
                            self.put32(v);
                        }
                    },
                    else => self.fail("bad mov src"),
                }
            },
            .mem => |m| {
                switch (ops[1]) {
                    .reg => |r| {
                        if (r.xmm) return self.fail("mov mem<-xmm");
                        const w = pairSize(ops[0], ops[1]);
                        const ctx = Ctx{ .rex_w = w == 8, .r = r.id, .b = m.base };
                        self.pre(ctx, w);
                        self.put(if (w == 1) @as(u8, 0x88) else 0x89);
                        self.emitMem(ctx, m);
                    },
                    .imm => |v| {
                        const w = @intFromEnum(m.size);
                        const ctx = Ctx{ .rex_w = w == 8, .r = 0, .b = m.base };
                        self.pre(ctx, w);
                        self.put(if (w == 1) @as(u8, 0xC6) else 0xC7);
                        self.emitMem(ctx, m);
                        if (w == 1) {
                            self.put(@truncate(@as(u64, @bitCast(v))));
                        } else if (w == 2) {
                            self.put16(v);
                        } else {
                            self.put32(v);
                        }
                    },
                    else => self.fail("bad mov to mem"),
                }
            },
            else => self.fail("bad mov dst"),
        }
    }

    fn iMovq(self: *Asm, ops: []const Operand) void {
        if (ops.len != 2) return self.fail("movq wants 2");
        const dst_xmm = ops[0] == .reg and ops[0].reg.xmm;
        const src_xmm = ops[1] == .reg and ops[1].reg.xmm;
        if (dst_xmm and !src_xmm) {
            const x = ops[0].reg;
            const g = switch (ops[1]) {
                .reg => |r| r,
                else => return self.fail("movq src must be gpr"),
            };
            const ctx = Ctx{ .rex_w = true, .r = x.id, .b = g.id };
            self.put(0x66);
            self.rex(ctx);
            self.put(0x0F);
            self.put(0x6E);
            self.modrmReg(ctx, g.id);
        } else if (!dst_xmm and src_xmm) {
            const g = switch (ops[0]) {
                .reg => |r| r,
                else => return self.fail("movq dst must be gpr"),
            };
            const x = ops[1].reg;
            const ctx = Ctx{ .rex_w = true, .r = x.id, .b = g.id };
            self.put(0x66);
            self.rex(ctx);
            self.put(0x0F);
            self.put(0x7E);
            self.modrmReg(ctx, g.id);
        } else {
            self.fail("movq needs gpr/xmm pair");
        }
    }

    fn iLea(self: *Asm, ops: []const Operand) void {
        if (ops.len != 2) return self.fail("lea wants 2");
        const r = switch (ops[0]) {
            .reg => |r| r,
            else => return self.fail("lea dst"),
        };
        switch (ops[1]) {
            .mem => |m| {
                const ctx = Ctx{ .rex_w = r.size == 8, .r = r.id, .b = m.base };
                self.rex(ctx);
                self.put(0x8D);
                self.emitMem(ctx, m);
            },
            else => self.fail("lea needs mem"),
        }
    }

    fn iMovExt(self: *Asm, mn: []const u8, ops: []const Operand) void {
        if (ops.len != 2) return self.fail("movx wants 2");
        const r = switch (ops[0]) {
            .reg => |r| r,
            else => return self.fail("movx dst"),
        };
        const src_size: u8 = switch (ops[1]) {
            .reg => |r2| r2.size,
            .mem => |m| @intFromEnum(m.size),
            else => 0,
        };
        if (src_size == 0) return self.fail("movx src size");
        const ctx = Ctx{ .rex_w = r.size == 8, .r = r.id, .b = switch (ops[1]) {
            .reg => |r2| r2.id,
            .mem => |m| m.base,
            else => 0,
        } };
        self.rex(ctx);
        if (std.mem.eql(u8, mn, "movsxd")) {
            self.put(0x63);
        } else {
            self.put(0x0F);
            if (std.mem.eql(u8, mn, "movzx")) {
                self.put(if (src_size == 1) @as(u8, 0xB6) else 0xB7);
            } else {
                self.put(if (src_size == 1) @as(u8, 0xBE) else 0xBF);
            }
        }
        switch (ops[1]) {
            .reg => |r2| self.modrmReg(ctx, r2.id),
            .mem => |m| self.emitMem(ctx, m),
            else => {},
        }
    }

    fn iTest(self: *Asm, ops: []const Operand) void {
        if (ops.len != 2) return self.fail("test wants 2");
        const w = opSize(ops[0]);
        const r = switch (ops[0]) {
            .reg => |r| r,
            else => return self.fail("test dst reg"),
        };
        const ctx = Ctx{ .rex_w = w == 8, .r = r.id, .b = switch (ops[1]) {
            .reg => |r2| r2.id,
            .mem => |m| m.base,
            else => 0,
        } };
        self.pre(ctx, w);
        self.put(if (w == 1) @as(u8, 0x84) else 0x85);
        switch (ops[1]) {
            .reg => |r2| self.modrmReg(ctx, r2.id),
            .mem => |m| self.emitMem(ctx, m),
            .imm => |v| {
                // test r, imm
                const c2 = Ctx{ .rex_w = w == 8, .r = 0, .b = r.id };
                // undo: we already wrote modrm for reg form; this branch is unused
                _ = c2;
                _ = v;
                self.fail("test imm unsupported");
            },
            else => self.fail("bad test"),
        }
    }

    fn iAlu(self: *Asm, sub: u3, ops: []const Operand) void {
        if (ops.len != 2) return self.fail("alu wants 2");
        switch (ops[0]) {
            .reg => |r| {
                switch (ops[1]) {
                    .reg => |r2| {
                        const w = pairSize(ops[0], ops[1]);
                        const ctx = Ctx{ .rex_w = w == 8, .r = r2.id, .b = r.id };
                        self.pre(ctx, w);
                        self.put((@as(u8, sub) << 3) | (if (w == 1) @as(u8, 0x00) else 0x01));
                        self.modrmReg(ctx, r.id);
                    },
                    .mem => |m| {
                        const w = pairSize(ops[0], ops[1]);
                        const ctx = Ctx{ .rex_w = w == 8, .r = r.id, .b = m.base };
                        self.pre(ctx, w);
                        self.put((@as(u8, sub) << 3) | (if (w == 1) @as(u8, 0x02) else 0x03));
                        self.emitMem(ctx, m);
                    },
                    .imm => |v| {
                        const w = r.size;
                        const ctx = Ctx{ .rex_w = w == 8, .r = sub, .b = r.id };
                        self.pre(ctx, w);
                        if (w == 1) {
                            self.put(0x80);
                            self.modrmReg(ctx, r.id);
                            self.put(@truncate(@as(u64, @bitCast(v))));
                        } else if (w == 2 and fits8(v)) {
                            self.put(0x83);
                            self.modrmReg(ctx, r.id);
                            self.put(@truncate(@as(u64, @bitCast(v))));
                        } else if (w == 2) {
                            self.put(0x81);
                            self.modrmReg(ctx, r.id);
                            self.put16(v);
                        } else if (fits8(v)) {
                            self.put(0x83);
                            self.modrmReg(ctx, r.id);
                            self.put(@truncate(@as(u64, @bitCast(v))));
                        } else {
                            self.put(0x81);
                            self.modrmReg(ctx, r.id);
                            self.put32(v);
                        }
                    },
                    else => self.fail("bad alu src"),
                }
            },
            .mem => |m| {
                const r = switch (ops[1]) {
                    .reg => |r2| r2,
                    else => return self.fail("alu mem<-reg"),
                };
                const w = pairSize(ops[0], ops[1]);
                const ctx = Ctx{ .rex_w = w == 8, .r = r.id, .b = m.base };
                self.pre(ctx, w);
                self.put((@as(u8, sub) << 3) | (if (w == 1) @as(u8, 0x00) else 0x01));
                self.emitMem(ctx, m);
            },
            else => self.fail("bad alu dst"),
        }
    }

    fn iImul(self: *Asm, ops: []const Operand) void {
        if (ops.len == 2) {
            const r = switch (ops[0]) {
                .reg => |r| r,
                else => return self.fail("imul dst"),
            };
            const ctx = Ctx{ .rex_w = r.size == 8, .r = r.id, .b = switch (ops[1]) {
                .reg => |r2| r2.id,
                .mem => |m| m.base,
                else => 0,
            } };
            self.pre(ctx, r.size);
            self.put(0x0F);
            self.put(0xAF);
            switch (ops[1]) {
                .reg => |r2| self.modrmReg(ctx, r2.id),
                .mem => |m| self.emitMem(ctx, m),
                else => self.fail("imul src"),
            }
            return;
        }
        if (ops.len == 3) {
            const r = switch (ops[0]) {
                .reg => |r| r,
                else => return self.fail("imul dst"),
            };
            const src = switch (ops[1]) {
                .reg => |r2| r2,
                else => return self.fail("imul src reg"),
            };
            const v = switch (ops[2]) {
                .imm => |x| x,
                else => return self.fail("imul imm"),
            };
            const ctx = Ctx{ .rex_w = r.size == 8, .r = r.id, .b = src.id };
            self.pre(ctx, r.size);
            if (fits8(v)) {
                self.put(0x6B);
                self.modrmReg(ctx, src.id);
                self.put(@truncate(@as(u64, @bitCast(v))));
            } else {
                self.put(0x69);
                self.modrmReg(ctx, src.id);
                self.put32(v);
            }
            return;
        }
        self.fail("imul arity");
    }

    fn iUnary(self: *Asm, mn: []const u8, ops: []const Operand) void {
        if (ops.len != 1) return self.fail("unary wants 1");
        const digit: u3 = if (std.mem.eql(u8, mn, "idiv")) 7 else if (std.mem.eql(u8, mn, "div")) 6 else if (std.mem.eql(u8, mn, "neg")) 3 else 2;
        const w = opSize(ops[0]);
        const ctx = Ctx{ .rex_w = w == 8, .r = digit, .b = switch (ops[0]) {
            .reg => |r| r.id,
            .mem => |m| m.base,
            else => 0,
        } };
        self.pre(ctx, w);
        self.put(if (w == 1) @as(u8, 0xF6) else 0xF7);
        switch (ops[0]) {
            .reg => |r| self.modrmReg(ctx, r.id),
            .mem => |m| self.emitMem(ctx, m),
            else => self.fail("unary operand"),
        }
    }

    fn iShift(self: *Asm, mn: []const u8, ops: []const Operand) void {
        if (ops.len != 2) return self.fail("shift wants 2");
        const digit: u3 = if (std.mem.eql(u8, mn, "shl")) 4 else if (std.mem.eql(u8, mn, "shr")) 5 else 7;
        const r = switch (ops[0]) {
            .reg => |r| r,
            else => return self.fail("shift dst"),
        };
        const ctx = Ctx{ .rex_w = r.size == 8, .r = digit, .b = r.id };
        const by_cl = ops[1] == .reg and ops[1].reg.id == 1 and ops[1].reg.size == 1;
        if (by_cl) {
            self.pre(ctx, r.size);
            self.put(if (r.size == 1) @as(u8, 0xD2) else 0xD3);
            self.modrmReg(ctx, r.id);
        } else {
            const n: u8 = switch (ops[1]) {
                .imm => |v| @truncate(@as(u64, @bitCast(v))),
                else => return self.fail("shift count"),
            };
            self.pre(ctx, r.size);
            if (n == 1) {
                // short form: D0/D1 /digit shifts by one
                self.put(if (r.size == 1) @as(u8, 0xD0) else 0xD1);
                self.modrmReg(ctx, r.id);
            } else {
                self.put(if (r.size == 1) @as(u8, 0xC0) else 0xC1);
                self.modrmReg(ctx, r.id);
                self.put(n);
            }
        }
    }

    fn ssePrefixOp(mn: []const u8, prefix: *u8, op2: *u8, w: *u8) bool {
        const table = [_]struct { n: []const u8, p: u8, o: u8, s: u8 }{
            .{ .n = "addss", .p = 0xF3, .o = 0x58, .s = 4 },
            .{ .n = "addsd", .p = 0xF2, .o = 0x58, .s = 8 },
            .{ .n = "subss", .p = 0xF3, .o = 0x5C, .s = 4 },
            .{ .n = "subsd", .p = 0xF2, .o = 0x5C, .s = 8 },
            .{ .n = "mulss", .p = 0xF3, .o = 0x59, .s = 4 },
            .{ .n = "mulsd", .p = 0xF2, .o = 0x59, .s = 8 },
            .{ .n = "divss", .p = 0xF3, .o = 0x5E, .s = 4 },
            .{ .n = "divsd", .p = 0xF2, .o = 0x5E, .s = 8 },
            .{ .n = "ucomiss", .p = 0x00, .o = 0x2E, .s = 4 },
            .{ .n = "ucomisd", .p = 0x66, .o = 0x2E, .s = 8 },
            .{ .n = "cvtss2sd", .p = 0xF3, .o = 0x5A, .s = 4 },
            .{ .n = "cvtsd2ss", .p = 0xF2, .o = 0x5A, .s = 8 },
            .{ .n = "cvttss2si", .p = 0xF3, .o = 0x2C, .s = 4 },
            .{ .n = "cvttsd2si", .p = 0xF2, .o = 0x2C, .s = 8 },
            .{ .n = "cvtsi2ss", .p = 0xF3, .o = 0x2A, .s = 4 },
            .{ .n = "cvtsi2sd", .p = 0xF2, .o = 0x2A, .s = 8 },
            .{ .n = "sqrtsd", .p = 0xF2, .o = 0x51, .s = 8 },
        };
        for (table) |t| {
            if (std.mem.eql(u8, mn, t.n)) {
                prefix.* = t.p;
                op2.* = t.o;
                w.* = t.s;
                return true;
            }
        }
        return false;
    }

    fn iSseMov(self: *Asm, mn: []const u8, ops: []const Operand) void {
        if (ops.len != 2) return self.fail("sse mov wants 2");
        const prefix: u8 = if (std.mem.eql(u8, mn, "movss")) 0xF3 else 0xF2;
        const to_mem = ops[0] == .mem;
        const x = if (to_mem) switch (ops[1]) {
            .reg => |r| r,
            else => return self.fail("movss src"),
        } else switch (ops[0]) {
            .reg => |r| r,
            else => return self.fail("movss dst"),
        };
        if (!x.xmm) return self.fail("movss needs xmm");
        const other = if (to_mem) ops[0] else ops[1];
        const ctx = Ctx{ .r = x.id, .b = switch (other) {
            .reg => |r| r.id,
            .mem => |m| m.base,
            else => 0,
        } };
        self.put(prefix);
        if (x.id >= 8) self.put(0x44);
        self.put(0x0F);
        self.put(if (to_mem) @as(u8, 0x11) else 0x10);
        switch (other) {
            .reg => |r| self.modrmReg(ctx, r.id),
            .mem => |m| self.emitMem(ctx, m),
            else => self.fail("movss operand"),
        }
    }

    fn iSseArith(self: *Asm, mn: []const u8, ops: []const Operand) void {
        if (std.mem.eql(u8, mn, "roundsd")) {
            if (ops.len != 3) return self.fail("roundsd wants 3");
            const x = switch (ops[0]) {
                .reg => |r| r,
                else => return self.fail("roundsd dst"),
            };
            const ctx = Ctx{ .r = x.id, .b = switch (ops[1]) {
                .reg => |r| r.id,
                .mem => |m| m.base,
                else => 0,
            } };
            self.put(0x66);
            if (x.id >= 8) self.put(0x44);
            self.put(0x0F);
            self.put(0x3A);
            self.put(0x0B);
            switch (ops[1]) {
                .reg => |r| self.modrmReg(ctx, r.id),
                .mem => |m| self.emitMem(ctx, m),
                else => self.fail("roundsd src"),
            }
            const imm = switch (ops[2]) {
                .imm => |v| v,
                else => 0,
            };
            return self.put(@truncate(@as(u64, @bitCast(imm))));
        }
        var prefix: u8 = 0;
        var op2: u8 = 0;
        var sz: u8 = 8;
        if (!ssePrefixOp(mn, &prefix, &op2, &sz)) return self.fail("sse unsupported");
        if (ops.len < 2) return self.fail("sse wants 2");
        const x = switch (ops[0]) {
            .reg => |r| r,
            else => return self.fail("sse dst"),
        };
        const src = ops[1];
        const rex_w = (std.mem.startsWith(u8, mn, "cvtsi2") and opSize(src) == 8) or
            ((std.mem.startsWith(u8, mn, "cvtt")) and opSize(ops[0]) == 8);
        const ctx = Ctx{ .rex_w = rex_w, .r = x.id, .b = switch (src) {
            .reg => |r| r.id,
            .mem => |m| m.base,
            else => 0,
        } };
        if (prefix != 0) self.put(prefix);
        self.rex(ctx);
        self.put(0x0F);
        self.put(op2);
        switch (src) {
            .reg => |r| self.modrmReg(ctx, r.id),
            .mem => |m| self.emitMem(ctx, m),
            else => self.fail("sse src operand"),
        }
    }

    fn aluSub(mn: []const u8) ?u3 {
        if (std.mem.eql(u8, mn, "add")) return 0;
        if (std.mem.eql(u8, mn, "or")) return 1;
        if (std.mem.eql(u8, mn, "and")) return 4;
        if (std.mem.eql(u8, mn, "sub")) return 5;
        if (std.mem.eql(u8, mn, "xor")) return 6;
        if (std.mem.eql(u8, mn, "cmp")) return 7;
        return null;
    }

    // ---- driver ---------------------------------------------------------

    pub fn assemble(self: *Asm, name: []const u8, src: []const u8) bool {
        self.obj.name = name;
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |raw_line| {
            self.line_no += 1;
            const line = std.mem.trimEnd(u8, raw_line, " \r");
            const t = std.mem.trimStart(u8, line, " ");
            if (t.len == 0) continue;
            if (std.mem.lastIndexOfScalar(u8, t, ':')) |colon| {
                if (colon == t.len - 1) {
                    const nm = std.mem.trim(u8, t[0..colon], " ");
                    if (nm.len == 0) return self.finish();
                    if (isAllDigits(nm)) {
                        const d: u8 = @intCast(std.fmt.parseInt(u8, nm, 10) catch 1);
                        self.defineLabel(nm, d);
                    } else {
                        self.defineLabel(nm, 0);
                        _ = self.defineSym(nm, if (self.sec == .text) .text else .data, self.here(), false);
                    }
                    continue;
                }
            }
            if (t[0] == '.') {
                self.directive(t);
                continue;
            }
            self.instruction(t);
            if (self.failed) return false;
        }
        return self.finish();
    }

    fn finish(self: *Asm) bool {
        self.applyFixups();
        if (!no_relax and !self.failed) self.padJmpToNop();
        return !self.failed;
    }

    fn isAllDigits(s: []const u8) bool {
        if (s.len == 0) return false;
        for (s) |c| if (c < '0' or c > '9') return false;
        return true;
    }

    fn directive(self: *Asm, t: []const u8) void {
        if (std.mem.startsWith(u8, t, ".intel_syntax")) return;
        if (std.mem.eql(u8, t, ".text")) {
            self.sec = .text;
            return;
        }
        if (std.mem.eql(u8, t, ".data")) {
            self.sec = .data;
            return;
        }
        if (std.mem.startsWith(u8, t, ".p2align")) {
            // GAS-compatible: pad the current section to a 2^n boundary. Code
            // pads with 0x90 (single-byte nops) so the instruction stream stays
            // equivalent to GNU as's multi-byte nop padding.
            var p = std.mem.splitScalar(u8, t, ' ');
            _ = p.next();
            const e = std.fmt.parseInt(u5, std.mem.trim(u8, p.next() orelse "4", " ,"), 10) catch 4;
            const n: u32 = @as(u32, 1) << e;
            const fill: u8 = if (self.sec == .text) 0x90 else 0;
            if (n > 1) while (self.here() % n != 0) self.put(fill);
            return;
        }
        if (std.mem.startsWith(u8, t, ".align")) {
            var p = std.mem.splitScalar(u8, t, ' ');
            _ = p.next();
            const n = std.fmt.parseInt(u32, std.mem.trim(u8, p.next() orelse "8", " "), 10) catch 8;
            if (n > 1) while (self.here() % n != 0) self.put(0);
            return;
        }
        if (std.mem.startsWith(u8, t, ".globl")) {
            self.fn_base = self.nlabels; // a new function's labels start here
            const nm = self.normSym(std.mem.trim(u8, t[6..], " "));
            if (self.obj.findSym(nm)) |i| {
                self.obj.syms[i].global = true;
            } else {
                _ = self.obj.addSym(self.alloc, .{ .name = nm, .global = true });
            }
            return;
        }
        if (std.mem.startsWith(u8, t, ".tbl_rel")) {
            var it = std.mem.tokenizeAny(u8, t[8..], " ,\t");
            const a1 = it.next() orelse {
                self.fail(".tbl_rel needs base and target");
                return;
            };
            const a2 = it.next() orelse {
                self.fail(".tbl_rel needs base and target");
                return;
            };
            self.addFixupRel(a2, a1);
            return;
        }
        if (std.mem.startsWith(u8, t, ".long")) {
            if (parseNumber(std.mem.trim(u8, t[5..], " "))) |n| self.put32(n);
            return;
        }
        if (std.mem.startsWith(u8, t, ".byte")) {
            if (parseNumber(std.mem.trim(u8, t[5..], " "))) |n| self.put(@truncate(@as(u64, @bitCast(n))));
            return;
        }
        if (std.mem.startsWith(u8, t, ".quad")) {
            const v = std.mem.trim(u8, t[5..], " ");
            // plain number, or `symbol`, or `symbol +/- constant`
            if (parseNumber(v)) |n| {
                self.put64(@bitCast(n));
                return;
            }
            var sym: []const u8 = v;
            var add: i64 = 0;
            if (std.mem.indexOfScalar(u8, v, '+')) |plus| {
                sym = std.mem.trim(u8, v[0..plus], " ");
                add = parseNumber(v[plus + 1 ..]) orelse 0;
            } else if (std.mem.indexOfScalar(u8, v, '-')) |minus| {
                if (minus > 0) {
                    sym = std.mem.trim(u8, v[0..minus], " ");
                    add = -(parseNumber(v[minus + 1 ..]) orelse 0);
                }
            }
            _ = self.obj.addRel(self.alloc, .{ .sec = self.sec, .off = self.here(), .kind = .abs64, .sym = self.refSym(sym), .addend = add });
            self.put64(@bitCast(add));
            return;
        }
        self.fail("unsupported directive");
    }

    fn instruction(self: *Asm, t: []const u8) void {
        var p = std.mem.splitScalar(u8, t, ' ');
        var mn = p.next() orelse return;
        var prefixed = false;
        if (std.mem.eql(u8, mn, "rep")) {
            prefixed = true;
            mn = p.next() orelse return;
        }
        const idx = std.mem.indexOf(u8, t, mn) orelse return;
        const rest = std.mem.trim(u8, t[idx + mn.len ..], " ");
        if (prefixed) self.put(0xF3);
        if (rest.len == 0) {
            self.inst(mn, &.{});
            return;
        }
        var ops_buf: [4]Operand = undefined;
        var nops: usize = 0;
        var oit = std.mem.splitScalar(u8, rest, ',');
        while (oit.next()) |os| {
            if (nops >= ops_buf.len) break;
            const op = self.parseOperand(os) orelse return;
            ops_buf[nops] = op;
            nops += 1;
        }
        self.inst(mn, ops_buf[0..nops]);
    }

    /// Rewrite `jmp L` into 5 nops when nothing but alignment padding sits
    /// between the end of the jmp and `L` (target == end + k, bytes end..k all
    /// 0x90).  Falling through is the same thing as jumping there, the size does
    /// not change, so no relayout is needed — but a *taken* jump leaves the hot
    /// path.  `--align`/`--align64` used to cost up to 38% purely because the
    /// padding stopped `peep` from folding this jmp and the branch ended up
    /// executed once per loop iteration (results.md 8.33 / 8.34).
    fn padJmpToNop(self: *Asm) void {
        const buf = self.obj.text;
        var hits: u32 = 0;
        var i: usize = 0;
        while (i < self.nfixups) : (i += 1) {
            const f = self.fixups[i];
            if (f.sec != .text or f.off == 0 or f.off + 4 > buf.len) continue;
            if (buf[f.off - 1] != 0xE9) continue; // only `jmp rel32`
            const d32: u32 = @as(u32, buf[f.off]) |
                (@as(u32, buf[f.off + 1]) << 8) |
                (@as(u32, buf[f.off + 2]) << 16) |
                (@as(u32, buf[f.off + 3]) << 24);
            const disp: i32 = @bitCast(d32);
            const end: i64 = @as(i64, @intCast(f.off)) + 4;
            const tgt: i64 = end + disp;
            if (tgt <= end or tgt > @as(i64, @intCast(buf.len))) continue;
            var k: usize = @intCast(end);
            const te: usize = @intCast(tgt);
            var ok = true;
            while (k < te) : (k += 1) {
                if (buf[k] != 0x90) {
                    ok = false;
                    break;
                }
            }
            if (!ok) continue;
            var j: usize = f.off - 1;
            while (j < te) : (j += 1) buf[j] = 0x90;
            hits += 1;
        }
        if (debug_pad_fold) std.debug.print("[padfold] hits={d} nfixups={d}\n", .{ hits, self.nfixups });
    }

    fn applyFixups(self: *Asm) void {
        var i: usize = 0;
        while (i < self.nfixups) : (i += 1) {
            const f = self.fixups[i];
            var li = f.label;
            if (li == null) {
                if (f.num_d != 0) {
                    li = self.findNum(f.num_d, f.num_after);
                } else {
                    li = self.findNamed(f.name);
                }
            }
            if (li == null) {
                self.err_note = f.name;
                self.fail("unresolved label");
                continue;
            }
            const lab = self.labels[li.?];
            if (lab.sec != f.sec) {
                self.fail("cross-section local jump");
                continue;
            }
            const disp: i64 = if (f.base_name.len != 0) blk: {
                const bi2 = self.findNamed(f.base_name) orelse {
                    self.fail("unresolved .tbl_rel base");
                    break :blk 0;
                };
                const base = self.labels[bi2];
                if (base.sec != f.sec) {
                    self.fail(".tbl_rel base in another section");
                    break :blk 0;
                }
                break :blk @as(i64, lab.off) - @as(i64, base.off);
            } else @as(i64, lab.off) - (@as(i64, f.off) + 4);
            const buf = if (f.sec == .text) self.obj.text else self.obj.data;
            const u: u64 = @bitCast(disp);
            buf[f.off] = @truncate(u);
            buf[f.off + 1] = @truncate(u >> 8);
            buf[f.off + 2] = @truncate(u >> 16);
            buf[f.off + 3] = @truncate(u >> 24);
        }
    }
};
