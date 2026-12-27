//! PE32+ (x86-64) linker for zsc's own object format.
//!
//! Merges `.text`/`.data` from any number of objects, resolves symbols, builds
//! the import table for a handful of kernel32 entry points (so no import
//! library, no msvcrt, no CRT startup is needed), applies REL32/ADDR64
//! relocations, emits a `.reloc` section and writes a runnable `.exe`.

const std = @import("std");
const asmz = @import("../backend/x86/asm.zig");

pub const Error = error{ OutOfMemory, UndefinedSymbol, DuplicateSymbol, NoMain, TooBig, BadReloc };

const IMAGE_BASE: u64 = 0x140000000;
const SEC_ALIGN: u32 = 0x1000;
const FILE_ALIGN: u32 = 0x200;
/// Headers end at 0x40 (DOS stub) + 4 (PE\0\0) + 20 (COFF) + 240 (optional) +
/// 40*sections; with three sections that is 0x1E8, so one file-alignment block
/// (0x200) is enough — the old 0x400 wasted a whole 512 B block.
const HDR_SIZE: u32 = 0x200;
/// Offset of the PE signature: the DOS header is only 0x40 bytes here.
const PE_OFF: u32 = 0x40;
const TEXT_RVA: u32 = 0x1000;
const TEXT_RAW: u32 = HDR_SIZE;

const k32_names = [_][]const u8{
    "ExitProcess",
    "GetStdHandle",
    "WriteFile",
    "VirtualAlloc",
    "VirtualFree",
};

/// Entry stub, 17 bytes:
///   xor ecx, ecx      ; argc = 0
///   xor edx, edx      ; argv = NULL
///   call main
///   mov ecx, eax
///   call ExitProcess
///   ud2
const entry_code = [_]u8{
    0x31, 0xC9,
    0x31, 0xD2,
    0xE8, 0x00, 0x00, 0x00, 0x00,
    0x89, 0xC1,
    0xE8, 0x00, 0x00, 0x00, 0x00,
    0x0F, 0x0B,
};
const ENTRY_MAIN_DISP: usize = 5; // disp32 of `call main`, next-insn offset 9
const ENTRY_EXIT_DISP: usize = 12; // disp32 of `call ExitProcess`, next-insn offset 16

const Import = struct {
    name: []const u8,
    hn_rva: u32 = 0, // hint/name entry (rdata)
    iat_rva: u32 = 0, // IAT slot (data)
    stub_va: u64 = 0, // jmp [iat] thunk (text)
};

const Def = struct { obj: usize, sym: usize };

/// Set from `--no-gc`; when false every byte of every object is linked as-is.
pub var gc_enabled: bool = true;
/// Emit a `.reloc` section (and the DYNAMIC_BASE flag). Off by default: without
/// it the image is bound to IMAGE_BASE and loads with no relocation pass, which
/// saves one section; `--reloc` turns it back on for ASLR-capable output.
pub var emit_reloc: bool = false;
/// Per-link statistics of the reachability pass (kept/dropped functions & bytes).
pub var last_gc_kept: usize = 0;
pub var last_gc_dropped: usize = 0;
pub var last_gc_bytes: usize = 0;

/// Set from `--gc-report`: lists every kept function with its size.
pub var gc_verbose: bool = false;
/// Float formatting policy: null = auto (scan the program's own string data for
/// a float conversion), true/false = forced by `--float-fmt` / `--no-float-fmt`.
pub var float_fmt_force: ?bool = null;
/// Reports whether this link kept the float formatter (for `--gc-report`).
pub var float_linked: bool = true;

/// Name of the runtime's float formatter entry point (the object symbol, i.e.
/// without the `fn_` prefix the back end puts on call labels).
const float_impl = "zsc_ffmt_impl";
/// Tiny always-linked stand-in that prints `<float?>`; the pointer's relocation
/// is retargeted here when the real formatter is dropped.
const float_none = "zsc_ffmt_none";

/// True when some `%...` specifier in `buf` selects a floating-point conversion.
fn hasFloatConv(buf: []const u8) bool {
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        if (buf[i] != '%') continue;
        var j = i + 1;
        if (j >= buf.len) return false;
        if (buf[j] == '%') { // literal "%%"
            i = j;
            continue;
        }
        while (j < buf.len and (buf[j] == '-' or buf[j] == '+' or buf[j] == ' ' or
            buf[j] == '#' or buf[j] == '0')) : (j += 1) {}
        while (j < buf.len and (buf[j] >= '0' and buf[j] <= '9')) : (j += 1) {}
        if (j < buf.len and buf[j] == '*') j += 1;
        if (j < buf.len and buf[j] == '.') {
            j += 1;
            while (j < buf.len and (buf[j] >= '0' and buf[j] <= '9')) : (j += 1) {}
            if (j < buf.len and buf[j] == '*') j += 1;
        }
        var nm: usize = 0;
        while (j < buf.len and nm < 2 and (buf[j] == 'h' or buf[j] == 'l' or
            buf[j] == 'L' or buf[j] == 'q' or buf[j] == 'j' or buf[j] == 'z' or buf[j] == 't')) : (j += 1)
        {
            nm += 1;
        }
        if (j >= buf.len) return false;
        switch (buf[j]) {
            'f', 'F', 'e', 'E', 'g', 'G', 'a', 'A' => return true,
            else => {},
        }
        i = j;
    }
    return false;
}

/// Does any translation unit other than the runtime mention a float conversion?
/// Literal format strings live in `.data`, so this is a plain byte scan.
fn scanNeedsFloat(objs: []const asmz.Object) bool {
    if (float_fmt_force) |v| return v;
    for (objs) |o| {
        if (std.mem.eql(u8, o.name, "runtime.c")) continue;
        if (hasFloatConv(o.data[0..o.ndata])) return true;
    }
    return false;
}

/// One function inside an object: `[start, end)` covers its code *plus* the
/// internal `.L` labels that follow it, up to the next function.
const FnInfo = struct { sym: usize, start: u32, end: u32 };

fn alignUp(v: u32, a: u32) u32 {
    return (v + a - 1) & ~(a - 1);
}

fn collectFns(alloc: std.mem.Allocator, o: asmz.Object) Error![]FnInfo {
    var list: std.ArrayListUnmanaged(FnInfo) = .empty;
    var si: usize = 0;
    while (si < o.nsyms) : (si += 1) {
        const s = o.syms[si];
        if (s.kind != .text) continue;
        if (s.name.len > 0 and s.name[0] == '.') continue; // `.L*` are labels, not functions
        try list.append(alloc, .{ .sym = si, .start = s.off, .end = 0 });
    }
    // insertion sort by start offset (function counts are small)
    var i: usize = 1;
    while (i < list.items.len) : (i += 1) {
        const v = list.items[i];
        var j = i;
        while (j > 0 and list.items[j - 1].start > v.start) : (j -= 1) list.items[j] = list.items[j - 1];
        list.items[j] = v;
    }
    for (list.items, 0..) |*f, k| {
        f.end = if (k + 1 < list.items.len) list.items[k + 1].start else @intCast(o.ntext);
    }
    return list.items;
}

fn fnAt(fns: []const FnInfo, off: u32) ?usize {
    for (fns, 0..) |f, k| if (off >= f.start and off < f.end) return k;
    return null;
}

fn mapOff(fns: []const FnInfo, keep: []const bool, newstart: []const u32, off: u32) ?u32 {
    for (fns, 0..) |f, k| {
        if (off >= f.start and off < f.end) {
            if (!keep[k]) return null;
            return newstart[k] + (off - f.start);
        }
    }
    var k: usize = fns.len;
    while (k > 0) {
        k -= 1;
        if (fns[k].start <= off) {
            if (!keep[k]) return null;
            return newstart[k] + (fns[k].end - fns[k].start);
        }
    }
    return null;
}

/// Drops every `.text` byte that is not reachable from `main` (direct calls) or
/// from a data relocation (function pointers / tables). Keeps `.data` intact.
/// Returns freshly packed objects with remapped symbol and relocation offsets.
fn gcObjects(
    alloc: std.mem.Allocator,
    objs: []const asmz.Object,
    gnames: []const []const u8,
    gdefs: []const Def,
    err_out: *[]const u8,
    need_float: bool,
) Error![]asmz.Object {
    const nof = objs.len;
    const fns = try alloc.alloc([]FnInfo, nof);
    for (objs, 0..) |o, i| fns[i] = try collectFns(alloc, o);

    const keep = try alloc.alloc([]bool, nof);
    for (0..nof) |i| {
        keep[i] = try alloc.alloc(bool, fns[i].len);
        @memset(keep[i], false);
    }

    var qo: std.ArrayListUnmanaged(usize) = .empty;
    var qf: std.ArrayListUnmanaged(usize) = .empty;

    const Resolve = struct {
        fn get(ob: []const asmz.Object, nm: []const []const u8, df: []const Def, oi: usize, si: usize) ?Def {
            const s = ob[oi].syms[si];
            if (s.kind != .undef) return Def{ .obj = oi, .sym = si };
            return lookupGlobal(nm, df, s.name);
        }
    };

    for (0..nof) |oi| {
        // every data relocation that points at code keeps that function alive
        var ri: usize = 0;
        while (ri < objs[oi].nrels) : (ri += 1) {
            const r = objs[oi].rels[ri];
            if (r.sec != .data) continue;
            const d = Resolve.get(objs, gnames, gdefs, oi, r.sym) orelse continue;
            const ts = objs[d.obj].syms[d.sym];
            if (ts.kind != .text) continue;
            // The float formatter is only held alive by the runtime's own
            // pointer slot; when it is not needed the slot is retargeted at the
            // `<float?>` stand-in, which then becomes the root instead.
            if (!need_float and std.mem.eql(u8, ts.name, float_impl)) {
                var sti: usize = 0;
                while (sti < objs[d.obj].nsyms) : (sti += 1) {
                    if (std.mem.eql(u8, objs[d.obj].syms[sti].name, float_none)) break;
                }
                if (sti < objs[d.obj].nsyms) {
                    const soff = objs[d.obj].syms[sti].off;
                    if (fnAt(fns[d.obj], soff)) |k| {
                        if (!keep[d.obj][k]) {
                            keep[d.obj][k] = true;
                            try qo.append(alloc, d.obj);
                            try qf.append(alloc, k);
                        }
                    }
                }
                continue;
            }
            const off = ts.off;
            if (fnAt(fns[d.obj], off)) |k| {
                if (!keep[d.obj][k]) {
                    keep[d.obj][k] = true;
                    try qo.append(alloc, d.obj);
                    try qf.append(alloc, k);
                }
            }
        }
    }
    if (lookupGlobal(gnames, gdefs, "main")) |d| {
        if (objs[d.obj].syms[d.sym].kind == .text) {
            if (fnAt(fns[d.obj], objs[d.obj].syms[d.sym].off)) |k| {
                if (!keep[d.obj][k]) {
                    keep[d.obj][k] = true;
                    try qo.append(alloc, d.obj);
                    try qf.append(alloc, k);
                }
            }
        }
    }

    var head: usize = 0;
    while (head < qo.items.len) : (head += 1) {
        const oi = qo.items[head];
        const f = fns[oi][qf.items[head]];
        var ri: usize = 0;
        while (ri < objs[oi].nrels) : (ri += 1) {
            const r = objs[oi].rels[ri];
            if (r.sec != .text) continue;
            if (r.off < f.start or r.off >= f.end) continue;
            const d = Resolve.get(objs, gnames, gdefs, oi, r.sym) orelse continue;
            if (objs[d.obj].syms[d.sym].kind != .text) continue;
            const off = objs[d.obj].syms[d.sym].off;
            if (fnAt(fns[d.obj], off)) |k| {
                if (!keep[d.obj][k]) {
                    keep[d.obj][k] = true;
                    try qo.append(alloc, d.obj);
                    try qf.append(alloc, k);
                }
            }
        }
    }

    // ---- rebuild --------------------------------------------------------
    const out = try alloc.alloc(asmz.Object, nof);
    last_gc_kept = 0;
    last_gc_dropped = 0;
    last_gc_bytes = 0;
    for (objs, 0..) |o, oi| {
        var ntext: u32 = 0;
        const newstart = try alloc.alloc(u32, fns[oi].len);
        for (fns[oi], 0..) |f, k| {
            if (!keep[oi][k]) {
                newstart[k] = 0;
                last_gc_dropped += 1;
                last_gc_bytes += f.end - f.start;
                continue;
            }
            ntext = alignUp(ntext, 16);
            newstart[k] = ntext;
            ntext += f.end - f.start;
            last_gc_kept += 1;
        }
        const newtext = try alloc.alloc(u8, ntext);
        @memset(newtext, 0x90);
        for (fns[oi], 0..) |f, k| {
            if (!keep[oi][k]) continue;
            @memcpy(newtext[newstart[k] .. newstart[k] + (f.end - f.start)], o.text[f.start..f.end]);
            if (gc_verbose) std.debug.print("gc: keep {s:<28} {d} B\n", .{ o.syms[f.sym].name, f.end - f.start });
        }

        const symmap = try alloc.alloc(?u32, o.nsyms);
        var outsyms: std.ArrayListUnmanaged(asmz.Sym) = .empty;
        for (o.syms[0..o.nsyms], 0..) |s, si| {
            if (s.kind == .text) {
                if (mapOff(fns[oi], keep[oi], newstart, s.off)) |noff| {
                    symmap[si] = @intCast(outsyms.items.len);
                    var ns = s;
                    ns.off = noff;
                    try outsyms.append(alloc, ns);
                } else {
                    symmap[si] = null;
                }
            } else {
                symmap[si] = @intCast(outsyms.items.len);
                try outsyms.append(alloc, s);
            }
        }

        // Float formatter dropped: retarget every data slot that held its
        // address at the tiny `<float?>` stand-in instead.
        const retarget = try alloc.alloc(?usize, o.nrels);
        @memset(retarget, null);
        if (!need_float) {
            var i: usize = 0;
            while (i < o.nrels) : (i += 1) {
                const r = o.rels[i];
                if (r.sec != .data) continue;
                const d = Resolve.get(objs, gnames, gdefs, oi, r.sym) orelse continue;
                const ts = objs[d.obj].syms[d.sym];
                if (ts.kind != .text or !std.mem.eql(u8, ts.name, float_impl)) continue;
                // find the stub inside this object
                var sti: usize = 0;
                while (sti < o.nsyms) : (sti += 1) {
                    if (std.mem.eql(u8, o.syms[sti].name, float_none)) break;
                }
                if (sti < o.nsyms) retarget[i] = sti;
            }
        }

        var outrels: std.ArrayListUnmanaged(asmz.Rel) = .empty;
        for (o.rels[0..o.nrels], 0..) |r, ri2| {
            var nr = r;
            if (r.sec == .text) {
                const noff = mapOff(fns[oi], keep[oi], newstart, r.off) orelse continue;
                nr.off = noff;
            }
            if (retarget[ri2]) |ts| nr.sym = @intCast(ts);
            const ns = symmap[nr.sym] orelse {
                err_out.* = o.syms[r.sym].name;
                return error.UndefinedSymbol;
            };
            nr.sym = ns;
            try outrels.append(alloc, nr);
        }

        out[oi] = .{
            .name = o.name,
            .text = newtext,
            .ntext = ntext,
            .data = o.data,
            .ndata = o.ndata,
            .syms = outsyms.items,
            .nsyms = outsyms.items.len,
            .rels = outrels.items,
            .nrels = outrels.items.len,
        };
    }
    return out;
}

const Globals = struct { names: [][]const u8 = &.{}, defs: []Def = &.{}, n: usize = 0 };

fn collectGlobals(alloc: std.mem.Allocator, objs: []const asmz.Object, err_out: *[]const u8) Error!Globals {
    var g: Globals = .{};
    for (objs, 0..) |o, oi| {
        var si: usize = 0;
        while (si < o.nsyms) : (si += 1) {
            const s = o.syms[si];
            if (s.kind == .undef or !s.global) continue;
            var found = false;
            var gi: usize = 0;
            while (gi < g.n) : (gi += 1) {
                if (std.mem.eql(u8, g.names[gi], s.name)) {
                    found = true;
                    break;
                }
            }
            if (found) {
                err_out.* = s.name;
                return error.DuplicateSymbol;
            }
            if (!poolPush([]const u8, alloc, &g.names, g.n, s.name)) return error.OutOfMemory;
            if (!poolPush(Def, alloc, &g.defs, g.n, .{ .obj = oi, .sym = si })) return error.OutOfMemory;
            g.n += 1;
        }
    }
    return g;
}

pub fn link(
    alloc: std.mem.Allocator,
    objs_in: []const asmz.Object,
    err_out: *[]const u8,
) Error![]u8 {
    if (!gc_enabled) {
        last_gc_kept = 0;
        last_gc_dropped = 0;
        last_gc_bytes = 0;
    }

    // ---- global symbol table -------------------------------------------
    // Built twice when gc is on: once over the raw objects (the gc pass needs
    // names to resolve undefined references) and once over the survivors.
    var g = try collectGlobals(alloc, objs_in, err_out);
    const need_float = scanNeedsFloat(objs_in);
    const objs = if (gc_enabled) blk: {
        const survivors = try gcObjects(alloc, objs_in, g.names[0..g.n], g.defs[0..g.n], err_out, need_float);
        g = try collectGlobals(alloc, survivors, err_out);
        break :blk survivors;
    } else objs_in;
    float_linked = need_float;
    const gnames = g.names;
    const gdefs = g.defs;
    const nglob = g.n;
    const nof = objs.len;

    // ---- imports --------------------------------------------------------
    var imps: []Import = &.{};
    var nimp: usize = 0;
    for (objs, 0..) |o, oi| {
        var si: usize = 0;
        while (si < o.nsyms) : (si += 1) {
            const s = o.syms[si];
            if (s.kind != .undef) continue;
            if (lookupGlobal(gnames[0..nglob], gdefs, s.name) != null) continue;
            if (!isK32(s.name)) {
                err_out.* = s.name;
                return error.UndefinedSymbol;
            }
            if (findImport(imps[0..nimp], s.name) != null) continue;
            if (!poolPush(Import, alloc, &imps, nimp, .{ .name = s.name })) return error.OutOfMemory;
            nimp += 1;
            _ = oi;
        }
    }
    if (findImport(imps[0..nimp], "ExitProcess") == null) {
        if (!poolPush(Import, alloc, &imps, nimp, .{ .name = "ExitProcess" })) return error.OutOfMemory;
        nimp += 1;
    }

    // ---- text layout ----------------------------------------------------
    var off_text = try alloc.alloc(u32, nof);
    var off_data = try alloc.alloc(u32, nof);
    var t: u32 = @intCast(entry_code.len);
    for (objs, 0..) |o, i| {
        t = alignUp(t, 16);
        off_text[i] = t;
        t += @intCast(o.ntext);
    }
    const stubs_off = alignUp(t, 16);
    const text_size = alignUp(stubs_off + 16 * @as(u32, @intCast(nimp)), 16);

    // ---- import data layout (at the head of .data) ----------------------
    // The import descriptor, ILT, hint/name table and DLL name used to live in a
    // separate `.rdata` section, which cost a whole 4 KiB page plus a file
    // alignment block. They are read-only data for one small table, so they are
    // simply placed in front of `.data` and share the section.
    const desc_size: u32 = 40; // one descriptor + null terminator
    const ilt_off: u32 = desc_size;
    var hn: u32 = ilt_off + 8 * (@as(u32, @intCast(nimp)) + 1);
    for (imps[0..nimp]) |*imp| {
        hn = alignUp(hn, 2);
        imp.hn_rva = hn;
        hn += 2 + @as(u32, @intCast(imp.name.len)) + 1;
    }
    const dll_name_off = alignUp(hn, 2);
    const rdata_size = alignUp(dll_name_off + 12 + 1, 8);

    // ---- data layout ----------------------------------------------------
    var d: u32 = rdata_size;
    for (objs, 0..) |o, i| {
        d = alignUp(d, 16);
        off_data[i] = d;
        d += @intCast(o.ndata);
    }
    const iat_off = alignUp(d, 16);
    const data_size = iat_off + 8 * @as(u32, @intCast(nimp));

    // ---- section RVAs ---------------------------------------------------
    const text_va: u64 = IMAGE_BASE + TEXT_RVA;
    const rdata_rva: u32 = alignUp(TEXT_RVA + text_size, SEC_ALIGN);
    const data_rva: u32 = rdata_rva; // one section: import data then objects' data then IAT
    const reloc_rva: u32 = alignUp(data_rva + data_size, SEC_ALIGN);
    const data_va: u64 = IMAGE_BASE + data_rva;

    // stubs + iat addresses
    for (imps[0..nimp], 0..) |*imp, j| {
        imp.stub_va = text_va + stubs_off + 16 * @as(u32, @intCast(j));
        imp.iat_rva = data_rva + iat_off + 8 * @as(u32, @intCast(j));
    }

    // ---- buffers --------------------------------------------------------
    const text = try alloc.alloc(u8, text_size);
    @memset(text, 0x90);
    const data = try alloc.alloc(u8, data_size);
    @memset(data, 0);

    @memcpy(text[0..entry_code.len], &entry_code);
    for (objs, 0..) |o, i| @memcpy(text[off_text[i] .. off_text[i] + o.ntext], o.text[0..o.ntext]);
    for (objs, 0..) |o, i| @memcpy(data[off_data[i] .. off_data[i] + o.ndata], o.data[0..o.ndata]);

    // stubs: jmp qword ptr [rip + disp32]
    for (imps[0..nimp], 0..) |imp, j| {
        const at: u32 = stubs_off + 16 * @as(u32, @intCast(j));
        text[at] = 0xFF;
        text[at + 1] = 0x25;
        const disp: i64 = @as(i64, @intCast(imp.iat_rva)) + @as(i64, @intCast(IMAGE_BASE)) -
            @as(i64, @intCast(imp.stub_va + 6));
        wr32(text, at + 2, @bitCast(@as(i32, @intCast(disp))));
    }
    // IAT payload
    for (imps[0..nimp], 0..) |imp, j| {
        wr64(data, iat_off + 8 * @as(u32, @intCast(j)), rdata_rva + imp.hn_rva);
    }

    // import directory (lives at the head of `.data`)
    wr32(data, 0, rdata_rva + ilt_off); // OriginalFirstThunk
    wr32(data, 4, 0); // TimeDateStamp
    wr32(data, 8, 0); // ForwarderChain
    wr32(data, 12, rdata_rva + dll_name_off);
    wr32(data, 16, data_rva + iat_off); // FirstThunk
    for (imps[0..nimp], 0..) |imp, j| {
        wr64(data, ilt_off + 8 * @as(u32, @intCast(j)), rdata_rva + imp.hn_rva);
        const at: u32 = imp.hn_rva;
        data[at] = 0;
        data[at + 1] = 0;
        @memcpy(data[at + 2 .. at + 2 + imp.name.len], imp.name);
        data[at + 2 + imp.name.len] = 0;
    }
    @memcpy(data[dll_name_off .. dll_name_off + 12], "kernel32.dll");

    // ---- relocations ----------------------------------------------------
    var sites: []u64 = &.{};
    var nsites: usize = 0;

    for (objs, 0..) |o, i| {
        var ri: usize = 0;
        while (ri < o.nrels) : (ri += 1) {
            const r = o.rels[ri];
            const s = o.syms[r.sym];
            var target: u64 = 0;
            if (s.kind != .undef) {
                target = symVA(s, off_text[i], off_data[i], text_va, data_va);
            } else if (lookupGlobal(gnames[0..nglob], gdefs, s.name)) |def| {
                const tgt = objs[def.obj];
                target = symVA(tgt.syms[def.sym], off_text[def.obj], off_data[def.obj], text_va, data_va);
            } else if (findImport(imps[0..nimp], s.name)) |imp| {
                target = imp.stub_va;
            } else {
                err_out.* = s.name;
                return error.UndefinedSymbol;
            }
            const in_text = r.sec == .text;
            const base_off: u32 = if (in_text) off_text[i] else off_data[i];
            const site_va: u64 = (if (in_text) text_va else data_va) + base_off + r.off;
            const buf = if (in_text) text else data;
            const at: u32 = base_off + r.off;
            if (at + 4 > buf.len) return error.BadReloc;
            const with_add: u64 = target +% @as(u64, @bitCast(r.addend));
            if (r.kind == .rel32) {
                const v: i64 = @as(i64, @bitCast(with_add)) - @as(i64, @bitCast(site_va + 4));
                if (v < -(1 << 31) or v > (1 << 31) - 1) return error.TooBig;
                wr32(buf, at, @bitCast(@as(i32, @intCast(v))));
            } else {
                if (at + 8 > buf.len) return error.BadReloc;
                wr64(buf, at, with_add);
                // ADDR64 sites only need recording when a .reloc table is emitted.
                if (emit_reloc) {
                    if (!poolPush(u64, alloc, &sites, nsites, site_va)) return error.OutOfMemory;
                    nsites += 1;
                }
            }
        }
    }

    // entry stub fixups
    if (lookupGlobal(gnames[0..nglob], gdefs, "main")) |def| {
        const mv = symVA(objs[def.obj].syms[def.sym], off_text[def.obj], off_data[def.obj], text_va, data_va);
        const disp: i64 = @as(i64, @bitCast(mv)) - @as(i64, @bitCast(text_va + 9));
        wr32(text, ENTRY_MAIN_DISP, @bitCast(@as(i32, @intCast(disp))));
    } else {
        err_out.* = "main";
        return error.NoMain;
    }
    const exit_stub = findImport(imps[0..nimp], "ExitProcess").?.stub_va;
    const edisp: i64 = @as(i64, @bitCast(exit_stub)) - @as(i64, @bitCast(text_va + 16));
    wr32(text, ENTRY_EXIT_DISP, @bitCast(@as(i32, @intCast(edisp))));

    // ---- .reloc (only with --reloc) -------------------------------------
    const want_reloc: bool = emit_reloc and nsites > 0;
    var reloc_size: u32 = 0;
    if (want_reloc) {
        var i: usize = 0;
        while (i < nsites) {
            const page = sites[i] & ~@as(u64, 0xFFF);
            var n: u32 = 0;
            while (i < nsites and (sites[i] & ~@as(u64, 0xFFF)) == page) : (i += 1) n += 1;
            reloc_size += 8 + 2 * n;
            reloc_size = alignUp(reloc_size, 4);
        }
    }
    const relocbuf = try alloc.alloc(u8, @max(reloc_size, 4));
    @memset(relocbuf, 0);
    if (want_reloc) {
        var i: usize = 0;
        var p: u32 = 0;
        while (i < nsites) {
            const page = sites[i] & ~@as(u64, 0xFFF);
            var start = i;
            while (i < nsites and (sites[i] & ~@as(u64, 0xFFF)) == page) : (i += 1) {}
            const n: u32 = @intCast(i - start);
            wr32(relocbuf, p, @intCast(page - IMAGE_BASE));
            wr32(relocbuf, p + 4, 8 + 2 * n);
            var k: u32 = 0;
            while (k < n) : (k += 1) {
                const off: u16 = @intCast(sites[start + k] & 0xFFF);
                wr16(relocbuf, p + 8 + 2 * k, (10 << 12) | off);
            }
            p += 8 + 2 * n;
            p = alignUp(p, 4);
            start = i;
        }
    }

    // ---- headers --------------------------------------------------------
    const raw_text = alignUp(text_size, FILE_ALIGN);
    const raw_data = alignUp(data_size, FILE_ALIGN);
    const raw_reloc = alignUp(reloc_size, FILE_ALIGN);
    const data_raw = TEXT_RAW + raw_text;
    const reloc_raw = data_raw + raw_data;
    const file_size = reloc_raw + (if (want_reloc) raw_reloc else 0);
    const image_size = if (want_reloc)
        alignUp(reloc_rva + reloc_size, SEC_ALIGN)
    else
        alignUp(data_rva + data_size, SEC_ALIGN);
    const sec_count: u16 = if (want_reloc) 3 else 2;

    const img = try alloc.alloc(u8, file_size);
    @memset(img, 0);

    // DOS header (0x40 bytes; the PE signature follows immediately)
    img[0] = 'M';
    img[1] = 'Z';
    wr32(img, 0x3C, PE_OFF);
    // PE signature
    @memcpy(img[PE_OFF .. PE_OFF + 4], "PE\x00\x00");
    const coff = PE_OFF + 4;
    wr16(img, coff + 0, 0x8664);
    wr16(img, coff + 2, sec_count); // sections
    wr32(img, coff + 4, 0);
    wr32(img, coff + 8, 0);
    wr32(img, coff + 12, 0);
    wr16(img, coff + 16, 240);
    wr16(img, coff + 18, 0x0022); // EXECUTABLE_IMAGE | LARGE_ADDRESS_AWARE

    const opt = coff + 20;
    wr16(img, opt + 0, 0x20B);
    img[opt + 2] = 1; // linker major
    img[opt + 3] = 0;
    wr32(img, opt + 4, raw_text);
    wr32(img, opt + 8, raw_data + (if (want_reloc) raw_reloc else 0));
    wr32(img, opt + 12, 0);
    wr32(img, opt + 16, TEXT_RVA); // entry = start of our stub
    wr32(img, opt + 20, TEXT_RVA);
    wr64(img, opt + 24, IMAGE_BASE);
    wr32(img, opt + 32, SEC_ALIGN);
    wr32(img, opt + 36, FILE_ALIGN);
    wr16(img, opt + 40, 6);
    wr16(img, opt + 42, 0);
    wr16(img, opt + 44, 0);
    wr16(img, opt + 46, 0);
    wr16(img, opt + 48, 6);
    wr16(img, opt + 50, 0);
    wr32(img, opt + 52, 0);
    wr32(img, opt + 56, image_size);
    wr32(img, opt + 60, HDR_SIZE);
    wr32(img, opt + 64, 0);
    wr16(img, opt + 68, 3); // console
    // DYNAMIC_BASE only makes sense when a relocation table exists.
    wr16(img, opt + 70, if (want_reloc) 0x0140 else 0x0100);
    wr64(img, opt + 72, 1 << 20);
    wr64(img, opt + 80, 1 << 12);
    wr64(img, opt + 88, 1 << 20);
    wr64(img, opt + 96, 1 << 12);
    wr32(img, opt + 104, 0);
    wr32(img, opt + 108, 16);
    // data directories: [1] import (inside .data), [5] reloc
    wr32(img, opt + 112 + 8, rdata_rva);
    wr32(img, opt + 112 + 12, desc_size);
    if (want_reloc) {
        wr32(img, opt + 112 + 5 * 8, reloc_rva);
        wr32(img, opt + 112 + 5 * 8 + 4, reloc_size);
    }

    const sec = opt + 240;
    secHdr(img, sec + 0, ".text", text_size, TEXT_RVA, raw_text, TEXT_RAW, 0x60000020);
    secHdr(img, sec + 40, ".data", data_size, data_rva, raw_data, data_raw, 0xC0000040);
    if (want_reloc) {
        secHdr(img, sec + 80, ".reloc", reloc_size, reloc_rva, raw_reloc, reloc_raw, 0x42000040);
    }

    @memcpy(img[TEXT_RAW .. TEXT_RAW + text_size], text);
    @memcpy(img[data_raw .. data_raw + data_size], data);
    if (want_reloc) @memcpy(img[reloc_raw .. reloc_raw + reloc_size], relocbuf[0..reloc_size]);

    return img;
}

fn symVA(s: asmz.Sym, text_off: u32, data_off: u32, text_va: u64, data_va: u64) u64 {
    return switch (s.kind) {
        .text => text_va + text_off + s.off,
        .data => data_va + data_off + s.off,
        .undef => 0,
    };
}

fn isK32(name: []const u8) bool {
    for (k32_names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

fn lookupGlobal(names: []const []const u8, defs: []const Def, name: []const u8) ?Def {
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return defs[i];
    return null;
}

fn findImport(imps: []Import, name: []const u8) ?*Import {
    for (imps) |*i| if (std.mem.eql(u8, i.name, name)) return i;
    return null;
}

fn poolPush(comptime T: type, alloc: std.mem.Allocator, list: *[]T, n: usize, v: T) bool {
    if (n == list.len) {
        const cap = if (n == 0) 16 else n * 2;
        const ns = alloc.alloc(T, cap) catch return false;
        @memcpy(ns[0..n], list.*[0..n]);
        list.* = ns;
    }
    list.*[n] = v;
    return true;
}

fn wr16(buf: []u8, at: u32, v: u16) void {
    buf[at] = @truncate(v);
    buf[at + 1] = @truncate(v >> 8);
}

fn wr32(buf: []u8, at: u32, v: u32) void {
    buf[at] = @truncate(v);
    buf[at + 1] = @truncate(v >> 8);
    buf[at + 2] = @truncate(v >> 16);
    buf[at + 3] = @truncate(v >> 24);
}

fn wr64(buf: []u8, at: u32, v: u64) void {
    wr32(buf, at, @truncate(v));
    wr32(buf, at + 4, @truncate(v >> 32));
}

fn secHdr(img: []u8, at: u32, name: []const u8, vsize: u32, rva: u32, raw_size: u32, raw_ptr: u32, chars: u32) void {
    @memcpy(img[at .. at + name.len], name);
    wr32(img, at + 8, vsize);
    wr32(img, at + 12, rva);
    wr32(img, at + 16, raw_size);
    wr32(img, at + 20, raw_ptr);
    wr32(img, at + 24, 0);
    wr32(img, at + 28, 0);
    wr16(img, at + 32, 0);
    wr16(img, at + 34, 0);
    wr32(img, at + 36, chars);
}
