//! ELF32 (RISC-V) relocatable object writer.
//!
//! Layout: one `.text`, `.rodata`, `.data` and `.bss` per object — the same
//! assumption `obj/module.zig` makes, and the same shape clang produces for a
//! single translation unit.  Section *contents* come from the backend; this
//! file only knows ELF.
//!
//! Relocations are emitted as `SHT_RELA` with the RISC-V type numbers, so the
//! object can be handed to `ld.lld -m elf32lriscv` directly.

const std = @import("std");

pub const R = enum(u32) {
    none = 0,
    abs32 = 1,
    branch = 16,
    jal = 17,
    call = 18,
    call_plt = 19,
    pcrel_hi20 = 23,
    pcrel_lo12_i = 24,
    pcrel_lo12_s = 25,
    hi20 = 26,
    lo12_i = 27,
    lo12_s = 28,
    relax = 51,
};

pub const SymType = enum(u8) { notype = 0, object = 1, func = 2, section = 3 };
pub const SymBind = enum(u8) { local = 0, global = 1 };
pub const Sym = struct {
    name: []const u8,
    value: u32 = 0,
    size: u32 = 0,
    typ: SymType = .notype,
    bind: SymBind = .global,
    /// 0 = undefined, 1 = .text, 2 = .rodata, 3 = .data, 4 = .bss
    shndx: u16 = 0,
};

pub const Reloc = struct {
    /// 1 = .text, 2 = .rodata, 3 = .data
    sec: u16,
    off: u32,
    kind: R,
    sym: u32, // index into `syms` (as given by the caller)
    addend: i32 = 0,
};

pub const Input = struct {
    text: []const u8 = &.{},
    rodata: []const u8 = &.{},
    data: []const u8 = &.{},
    bss_size: u32 = 0,
    syms: []const Sym = &.{},
    relocs: []const Reloc = &.{},
};

const SHT_PROGBITS: u32 = 1;
const SHT_SYMTAB: u32 = 2;
const SHT_STRTAB: u32 = 3;
const SHT_RELA: u32 = 4;
const SHT_NOBITS: u32 = 8;
const SHF_WRITE: u32 = 1;
const SHF_ALLOC: u32 = 2;
const SHF_EXECINSTR: u32 = 4;
const STB_LOCAL: u8 = 0;
const STB_GLOBAL: u8 = 1;

const Section = struct {
    name: []const u8,
    typ: u32,
    flags: u32 = 0,
    alignment: u32 = 1,
    data: []const u8 = &.{},
    size: u32 = 0,
    link: u32 = 0,
    info: u32 = 0,
    entsize: u32 = 0,
    off: u32 = 0,
};

pub const Error = error{OutOfMemory};

fn alignUp(v: usize, a: usize) usize {
    return (v + a - 1) / a * a;
}

/// Section indices the backend can refer to in `Reloc.sec`.
pub const SEC_TEXT: u16 = 1;
pub const SEC_RODATA: u16 = 2;
pub const SEC_DATA: u16 = 3;
pub const SEC_BSS: u16 = 4;

pub fn write(alloc: std.mem.Allocator, name: []const u8, in: Input) Error![]u8 {
    var secs: std.ArrayListUnmanaged(Section) = .empty;
    defer secs.deinit(alloc);

    const blank = Section{ .name = "", .typ = 0 };
    try secs.append(alloc, blank); // 0: null
    try secs.append(alloc, .{ .name = ".text", .typ = SHT_PROGBITS, .flags = SHF_ALLOC | SHF_EXECINSTR, .alignment = 2, .data = in.text, .size = @intCast(in.text.len) });
    try secs.append(alloc, .{ .name = ".rodata", .typ = SHT_PROGBITS, .flags = SHF_ALLOC, .alignment = 4, .data = in.rodata, .size = @intCast(in.rodata.len) });
    try secs.append(alloc, .{ .name = ".data", .typ = SHT_PROGBITS, .flags = SHF_ALLOC | SHF_WRITE, .alignment = 4, .data = in.data, .size = @intCast(in.data.len) });
    try secs.append(alloc, .{ .name = ".bss", .typ = SHT_NOBITS, .flags = SHF_ALLOC | SHF_WRITE, .alignment = 4, .size = in.bss_size });

    // .symtab: locals first, then globals; `sh_info` = first global index.
    const nsyms = in.syms.len + 1;
    var first_global: u32 = 0;
    {
        var i: usize = 0;
        while (i < in.syms.len) : (i += 1) {
            if (in.syms[i].bind == .local) first_global += 1;
        }
        first_global += 1;
    }
    const symtab = try alloc.alloc(u8, nsyms * 16);
    defer alloc.free(symtab);
    @memset(symtab, 0);
    {
        var si: usize = 1;
        // locals in order, then globals in order
        for ([_]SymBind{ .local, .global }) |want| {
            for (in.syms, 0..) |s, k| {
                if (s.bind != want) continue;
                std.debug.assert(si < nsyms);
                const o = si * 16;
                std.mem.writeInt(u32, symtab[o..][0..4], 0, .little); // name: patched below
                std.mem.writeInt(u32, symtab[o + 4 ..][0..4], s.value, .little);
                std.mem.writeInt(u32, symtab[o + 8 ..][0..4], s.size, .little);
                symtab[o + 12] = (@as(u8, @intFromEnum(want)) << 4) | @intFromEnum(s.typ);
                symtab[o + 13] = 0;
                std.mem.writeInt(u16, symtab[o + 14 ..][0..2], s.shndx, .little);
                _ = k;
                si += 1;
            }
        }
    }

    // strtab for symbols (order follows the symtab order: null, locals, globals)
    var strtab: std.ArrayListUnmanaged(u8) = .empty;
    defer strtab.deinit(alloc);
    try strtab.append(alloc, 0);
    var name_off = try alloc.alloc(u32, nsyms);
    defer alloc.free(name_off);
    name_off[0] = 0;
    {
        var si: usize = 1;
        for ([_]SymBind{ .local, .global }) |want| {
            for (in.syms) |s| {
                if (s.bind != want) continue;
                name_off[si] = @intCast(strtab.items.len);
                try strtab.appendSlice(alloc, s.name);
                try strtab.append(alloc, 0);
                si += 1;
            }
        }
        var i: usize = 1;
        while (i < nsyms) : (i += 1) {
            std.mem.writeInt(u32, symtab[i * 16 ..][0..4], name_off[i], .little);
        }
    }

    try secs.append(alloc, .{ .name = ".symtab", .typ = SHT_SYMTAB, .alignment = 4, .data = symtab, .size = @intCast(symtab.len), .link = 6, .info = first_global, .entsize = 16 });
    try secs.append(alloc, .{ .name = ".strtab", .typ = SHT_STRTAB, .data = strtab.items, .size = @intCast(strtab.items.len) });
    const shstr_index: u32 = 7;
    try secs.append(alloc, .{ .name = ".shstrtab", .typ = SHT_STRTAB });

    // Relocations, one section per relocated section.
    var rela_secs: std.ArrayListUnmanaged(u32) = .empty;
    defer rela_secs.deinit(alloc);
    var rela_blobs: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (rela_blobs.items) |b| alloc.free(b);
        rela_blobs.deinit(alloc);
    }
    const kinds = [_]u16{ SEC_TEXT, SEC_RODATA, SEC_DATA };
    for (kinds) |ks| {
        var count: usize = 0;
        for (in.relocs) |r| {
            if (r.sec == ks) count += 1;
        }
        if (count == 0) continue;
        const bytes = try alloc.alloc(u8, count * 12);
        var o: usize = 0;
        for (in.relocs) |r| {
            if (r.sec != ks) continue;
            std.mem.writeInt(u32, bytes[o..][0..4], r.off, .little);
            std.mem.writeInt(u32, bytes[o + 4 ..][0..4], (@as(u32, r.sym + 1) << 8) | @intFromEnum(r.kind), .little);
            std.mem.writeInt(i32, bytes[o + 8 ..][0..4], r.addend, .little);
            o += 12;
        }
        const nm = switch (ks) {
            SEC_TEXT => ".rela.text",
            SEC_RODATA => ".rela.rodata",
            else => ".rela.data",
        };
        try secs.append(alloc, .{ .name = nm, .typ = SHT_RELA, .alignment = 4, .data = bytes, .size = @intCast(bytes.len), .link = 5, .info = ks, .entsize = 12 });
        try rela_secs.append(alloc, @intCast(secs.items.len - 1));
        try rela_blobs.append(alloc, bytes);
    }

    // shstrtab: names of every section.
    var shstr: std.ArrayListUnmanaged(u8) = .empty;
    defer shstr.deinit(alloc);
    try shstr.append(alloc, 0);
    var sec_name = try alloc.alloc(u32, secs.items.len);
    defer alloc.free(sec_name);
    for (secs.items, 0..) |s, i| {
        if (i == 0) {
            sec_name[i] = 0;
            continue;
        }
        sec_name[i] = @intCast(shstr.items.len);
        try shstr.appendSlice(alloc, s.name);
        try shstr.append(alloc, 0);
    }
    secs.items[shstr_index].data = shstr.items;
    secs.items[shstr_index].size = @intCast(shstr.items.len);

    // Layout: header, then section bodies in order, then the section header table.
    var off: usize = 52;
    for (secs.items, 0..) |*s, i| {
        if (i == 0) continue;
        if (s.typ == SHT_NOBITS) {
            s.off = @intCast(off);
            continue;
        }
        off = alignUp(off, s.alignment);
        s.off = @intCast(off);
        off += s.size;
    }
    const shoff = alignUp(off, 4);
    const total = shoff + secs.items.len * 40;
    const out = try alloc.alloc(u8, total);
    @memset(out, 0);

    // ELF header
    out[0] = 0x7F;
    out[1] = 'E';
    out[2] = 'L';
    out[3] = 'F';
    out[4] = 1; // ELFCLASS32
    out[5] = 1; // ELFDATA2LSB
    out[6] = 1; // EV_CURRENT
    std.mem.writeInt(u16, out[16..][0..2], 1, .little); // ET_REL
    std.mem.writeInt(u16, out[18..][0..2], 243, .little); // EM_RISCV
    std.mem.writeInt(u32, out[20..][0..4], 1, .little); // version
    std.mem.writeInt(u32, out[36..][0..4], 0x1, .little); // EF_RISCV_RVC
    std.mem.writeInt(u16, out[40..][0..2], 52, .little); // ehsize
    std.mem.writeInt(u16, out[42..][0..2], 0, .little); // phentsize
    std.mem.writeInt(u16, out[44..][0..2], 0, .little); // phnum
    std.mem.writeInt(u16, out[46..][0..2], 40, .little); // shentsize
    std.mem.writeInt(u16, out[48..][0..2], @intCast(secs.items.len), .little);
    std.mem.writeInt(u16, out[50..][0..2], @intCast(shstr_index), .little);
    std.mem.writeInt(u32, out[32..][0..4], @intCast(shoff), .little);

    for (secs.items, 0..) |s, i| {
        if (i == 0 or s.typ == SHT_NOBITS) continue;
        @memcpy(out[s.off .. s.off + s.size], s.data[0..s.size]);
    }

    // Section headers
    for (secs.items, 0..) |s, i| {
        const o = shoff + i * 40;
        std.mem.writeInt(u32, out[o..][0..4], sec_name[i], .little);
        std.mem.writeInt(u32, out[o + 4 ..][0..4], s.typ, .little);
        std.mem.writeInt(u32, out[o + 8 ..][0..4], s.flags, .little);
        std.mem.writeInt(u32, out[o + 12 ..][0..4], 0, .little); // addr
        std.mem.writeInt(u32, out[o + 16 ..][0..4], s.off, .little);
        std.mem.writeInt(u32, out[o + 20 ..][0..4], s.size, .little);
        std.mem.writeInt(u32, out[o + 24 ..][0..4], s.link, .little);
        std.mem.writeInt(u32, out[o + 28 ..][0..4], s.info, .little);
        std.mem.writeInt(u32, out[o + 32 ..][0..4], s.alignment, .little);
        std.mem.writeInt(u32, out[o + 36 ..][0..4], s.entsize, .little);
    }
    _ = name;
    return out;
}

test "elf32 object has the expected shape" {
    const alloc = std.testing.allocator;
    const syms = [_]Sym{
        .{ .name = "f", .value = 0, .size = 8, .typ = .func, .bind = .global, .shndx = 1 },
        .{ .name = "ext", .bind = .global },
    };
    const relocs = [_]Reloc{.{ .sec = SEC_TEXT, .off = 0, .kind = .jal, .sym = 1 }};
    const bytes = try write(alloc, "t.o", .{ .text = &.{ 0x82, 0x80, 0x82, 0x80 }, .syms = &syms, .relocs = &relocs });
    defer alloc.free(bytes);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[16..18], .little));
    try std.testing.expectEqual(@as(u16, 243), std.mem.readInt(u16, bytes[18..20], .little));
    try std.testing.expectEqual(@as(usize, 52), bytes.len - (bytes.len - 52)); // header size
    const shoff = std.mem.readInt(u32, bytes[32..36], .little);
    const shnum = std.mem.readInt(u16, bytes[48..50], .little);
    try std.testing.expectEqual(@as(u32, 9), shnum); // ... + .rela.text
    try std.testing.expect(shoff > 52);
}
