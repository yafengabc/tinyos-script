//! COFF (AMD64) object writer and reader for zsc's own backend.
//!
//! The writer emits a plain, spec-conforming little object: `.text` + `.data`,
//! 10-byte relocations (REL32 / ADDR64), 18-byte symbol table entries and a
//! string table. The reader parses exactly that subset back, so `-c` output can
//! be linked later without any binutils.

const std = @import("std");
const asmz = @import("../backend/x86/asm.zig");

pub const REL32: u16 = 0x0004;
pub const ADDR64: u16 = 0x0001;

const C_EXT: u8 = 2;
const C_STAT: u8 = 3;

const IMAGE_SCN_CNT_CODE: u32 = 0x00000020;
const IMAGE_SCN_CNT_INITIALIZED_DATA: u32 = 0x00000040;
const IMAGE_SCN_MEM_EXECUTE: u32 = 0x20000000;
const IMAGE_SCN_MEM_READ: u32 = 0x40000000;
const IMAGE_SCN_MEM_WRITE: u32 = 0x80000000;

const HDR = 20 + 40 * 2;

fn alignUp(v: usize, a: usize) usize {
    return (v + a - 1) & ~(a - 1);
}

pub fn build(alloc: std.mem.Allocator, obj: *const asmz.Object) ![]u8 {
    var ntext_rel: usize = 0;
    var ndata_rel: usize = 0;
    var i: usize = 0;
    while (i < obj.nrels) : (i += 1) {
        if (obj.rels[i].sec == .text) ntext_rel += 1 else ndata_rel += 1;
    }
    // string table
    var str_len: usize = 0;
    i = 0;
    while (i < obj.nsyms) : (i += 1) {
        const n = obj.syms[i].name;
        if (n.len > 8) str_len += n.len + 1;
    }
    const text_off = HDR;
    const text_rel_off = text_off + obj.ntext;
    const data_off = alignUp(text_rel_off + 10 * ntext_rel, 4);
    const data_rel_off = data_off + obj.ndata;
    const sym_off = alignUp(data_rel_off + 10 * ndata_rel, 4);
    const str_off = sym_off + 18 * obj.nsyms;
    const total = str_off + 4 + str_len;
    const buf = try alloc.alloc(u8, total);
    @memset(buf, 0);

    // file header
    wr16(buf, 0, 0x8664);
    wr16(buf, 2, 2);
    wr32(buf, 4, 0);
    wr32(buf, 8, @intCast(sym_off));
    wr32(buf, 12, @intCast(obj.nsyms));
    wr16(buf, 16, 0);
    wr16(buf, 18, 0);

    // section headers
    secHdr(buf, 20, ".text", obj.ntext, text_off, ntext_rel, text_rel_off, IMAGE_SCN_CNT_CODE | IMAGE_SCN_MEM_EXECUTE | IMAGE_SCN_MEM_READ);
    secHdr(buf, 60, ".data", obj.ndata, data_off, ndata_rel, data_rel_off, IMAGE_SCN_CNT_INITIALIZED_DATA | IMAGE_SCN_MEM_READ | IMAGE_SCN_MEM_WRITE);

    @memcpy(buf[text_off .. text_off + obj.ntext], obj.text[0..obj.ntext]);
    @memcpy(buf[data_off .. data_off + obj.ndata], obj.data[0..obj.ndata]);

    // relocations (two runs, matching each section's PointerToRelocations)
    var tp: usize = text_rel_off;
    var dp: usize = data_rel_off;
    i = 0;
    while (i < obj.nrels) : (i += 1) {
        const r = obj.rels[i];
        const p = if (r.sec == .text) blk: {
            const q = tp;
            tp += 10;
            break :blk q;
        } else blk: {
            const q = dp;
            dp += 10;
            break :blk q;
        };
        wr32(buf, p, r.off);
        wr32(buf, p + 4, r.sym);
        wr16(buf, p + 8, if (r.kind == .rel32) REL32 else ADDR64);
    }

    // symbols
    var sp: usize = sym_off;
    var strp: usize = 0;
    i = 0;
    while (i < obj.nsyms) : (i += 1) {
        const s = obj.syms[i];
        if (s.name.len <= 8) {
            @memcpy(buf[sp .. sp + s.name.len], s.name);
        } else {
            wr32(buf, sp + 4, @intCast(4 + strp));
            const at = str_off + 4 + strp;
            @memcpy(buf[at .. at + s.name.len], s.name);
            buf[at + s.name.len] = 0;
            strp += s.name.len + 1;
        }
        wr32(buf, sp + 8, s.off);
        const secno: i16 = switch (s.kind) {
            .text => 1,
            .data => 2,
            .undef => 0,
        };
        wr16(buf, sp + 12, @bitCast(secno));
        wr16(buf, sp + 14, if (s.kind == .text) 0x20 else 0);
        buf[sp + 16] = if (s.global) C_EXT else C_STAT;
        buf[sp + 17] = 0;
        sp += 18;
    }
    wr32(buf, str_off, @intCast(4 + str_len));
    return buf;
}

fn secHdr(buf: []u8, at: usize, name: []const u8, vsize: usize, raw_off: usize, nrel: usize, rel_off: usize, chars: u32) void {
    @memcpy(buf[at .. at + name.len], name);
    wr32(buf, at + 8, @intCast(vsize));
    wr32(buf, at + 12, 0); // VirtualAddress (objects use 0)
    wr32(buf, at + 16, @intCast(vsize));
    wr32(buf, at + 20, @intCast(raw_off));
    wr32(buf, at + 24, @intCast(if (nrel > 0) rel_off else 0));
    wr32(buf, at + 28, 0);
    wr16(buf, at + 32, @intCast(nrel));
    wr16(buf, at + 34, 0);
    wr32(buf, at + 36, chars);
}

fn wr16(buf: []u8, at: usize, v: u16) void {
    buf[at] = @truncate(v);
    buf[at + 1] = @truncate(v >> 8);
}

fn wr32(buf: []u8, at: usize, v: u32) void {
    buf[at] = @truncate(v);
    buf[at + 1] = @truncate(v >> 8);
    buf[at + 2] = @truncate(v >> 16);
    buf[at + 3] = @truncate(v >> 24);
}

fn rd16(buf: []const u8, at: usize) u16 {
    return @as(u16, buf[at]) | (@as(u16, buf[at + 1]) << 8);
}

fn rd32(buf: []const u8, at: usize) u32 {
    return @as(u32, buf[at]) | (@as(u32, buf[at + 1]) << 8) | (@as(u32, buf[at + 2]) << 16) | (@as(u32, buf[at + 3]) << 24);
}

pub const ReadError = error{ BadCoff, OutOfMemory, Unsupported };

pub fn read(alloc: std.mem.Allocator, data: []const u8, name: []const u8) ReadError!asmz.Object {
    if (data.len < HDR or rd16(data, 0) != 0x8664) return error.BadCoff;
    const nsec = rd16(data, 2);
    const sym_off = rd32(data, 8);
    const nsyms = rd32(data, 12);
    var obj = asmz.Object{ .name = name };
    obj.syms = try alloc.alloc(asmz.Sym, nsyms);
    obj.nsyms = 0;

    // symbols (their order defines relocation indices)
    var str_base: usize = 0;
    if (nsyms > 0) {
        str_base = @as(usize, sym_off) + 18 * @as(usize, nsyms);
        if (str_base + 4 > data.len) return error.BadCoff;
        str_base += 4; // skip size field
    }
    var si: usize = 0;
    while (si < nsyms) : (si += 1) {
        const p = @as(usize, sym_off) + 18 * si;
        if (p + 18 > data.len) return error.BadCoff;
        var nm: []const u8 = undefined;
        if (rd32(data, p) == 0 and rd32(data, p + 4) != 0) {
            const off = @as(usize, rd32(data, p + 4));
            const at = str_base - 4 + off;
            if (at >= data.len) return error.BadCoff;
            var e = at;
            while (e < data.len and data[e] != 0) e += 1;
            nm = data[at..e];
        } else {
            var e: usize = p;
            while (e < p + 8 and data[e] != 0) e += 1;
            nm = data[p..e];
        }
        const secno: i16 = @bitCast(rd16(data, p + 12));
        const kind: asmz.SymKind = if (secno == 0) .undef else if (secno == 1) .text else .data;
        obj.syms[si] = .{ .name = nm, .kind = kind, .off = rd32(data, p + 8), .global = data[p + 16] == C_EXT };
        si += data[p + 17]; // skip aux records
    }
    obj.nsyms = nsyms;

    // sections + relocations
    var k: usize = 0;
    while (k < nsec) : (k += 1) {
        const sh = 20 + 40 * k;
        if (sh + 40 > data.len) return error.BadCoff;
        var e: usize = sh;
        while (e < sh + 8 and data[e] != 0) e += 1;
        const sname = data[sh..e];
        const raw_size = rd32(data, sh + 16);
        const raw_off = rd32(data, sh + 20);
        const rel_off = rd32(data, sh + 24);
        const nrel = rd16(data, sh + 32);
        if (std.mem.eql(u8, sname, ".text") or std.mem.eql(u8, sname, ".data")) {
            const is_text = std.mem.eql(u8, sname, ".text");
            if (@as(usize, raw_off) + raw_size > data.len) return error.BadCoff;
            if (is_text) {
                obj.text = try alloc.dupe(u8, data[raw_off .. raw_off + raw_size]);
                obj.ntext = raw_size;
            } else {
                obj.data = try alloc.dupe(u8, data[raw_off .. raw_off + raw_size]);
                obj.ndata = raw_size;
            }
            var r: usize = 0;
            while (r < nrel) : (r += 1) {
                const rp = @as(usize, rel_off) + 10 * r;
                if (rp + 10 > data.len) return error.BadCoff;
                const off = rd32(data, rp);
                const symi = rd32(data, rp + 4);
                const ty = rd16(data, rp + 8);
                const kind: asmz.RelKind = if (ty == REL32) .rel32 else if (ty == ADDR64) .abs64 else return error.Unsupported;
                var add: i64 = 0;
                if (kind == .rel32) {
                    add = @as(i64, @as(i32, @bitCast(rd32(data, raw_off + off))));
                } else {
                    const lo = rd32(data, raw_off + off);
                    const hi = rd32(data, raw_off + off + 4);
                    add = @bitCast(@as(u64, lo) | (@as(u64, hi) << 32));
                }
                if (symi >= obj.nsyms) return error.BadCoff;
                _ = obj.addRel(alloc, .{ .sec = if (is_text) .text else .data, .off = off, .kind = kind, .sym = symi, .addend = add });
            }
        }
    }
    return obj;
}
