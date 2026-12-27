//! Fold conversion-free `printf` literals into `puts`.
//!
//! The runtime's `printf` drags in the whole formatter: `fmt_run` (4.1 KB) plus
//! `fmt_uint` (2.0 KB) are kept by the linker's reachability pass for any call
//! site, even one whose format string contains no conversion at all.  For
//! `printf("hello, world\n")` that is 6.1 KB of the 10.2 KB image.
//!
//! When a call site's format is a plain string literal with
//!   * no `%` anywhere (so nothing to interpolate, and `%%` needs no unescaping),
//!   * a trailing `'\n'` (which `puts` appends for us), and
//!   * no variadic arguments,
//! the call becomes the `puts` builtin and the trailing newline is overwritten
//! with the terminator, so the printed bytes are identical.
//!
//! The fold is skipped unless the literal is provably private to these call
//! sites: no other `gaddr` points at it, no initialized pointer (data reloc)
//! refers to it, it is not the start of a named global, and the return value of
//! every rewritten call is unused (`printf` returns the byte count, `puts`
//! returns 0).
//!
//! It also fires only when *every* call site in the program is foldable.  One
//! surviving `printf("%d\n", x)` keeps `printf`+`fmt_run`+`fmt_uint` linked, and
//! then each `puts` we introduce is pure added code (+207 B): b_goto1 style
//! mixed programs grew by 512 B before this rule.  Folding pays exactly when it
//! removes `printf` from the image.

const std = @import("std");
const ir = @import("../ir.zig");

/// `--no-fmtfold`
pub var disabled: bool = false;

/// `--no-fmtsimple`: always link the full printf core (the differential check
/// for `bareFormat` compiles each test both ways).
pub var simple_disabled: bool = false;

/// Call sites rewritten by the last `run`, for `--fmtfold-report` style output.
pub var folded_sites: usize = 0;

const Cand = struct { fi: u32, ii: u32, off: u32, len: u32 };

/// Number of uses of value `v` inside `f` (block-linked instructions only).
fn useCount(f: *const ir.Function, v: u32) usize {
    var n: usize = 0;
    var b: u32 = 0;
    while (b < f.nblocks) : (b += 1) {
        var i = f.blocks[b].first;
        while (i != ir.NO_INST) : (i = f.insts[i].next) {
            const ins = f.insts[i];
            if (ins.a == v) n += 1;
            if (ins.b == v) n += 1;
            var k: u8 = 0;
            while (k < ins.nargs) : (k += 1) {
                if (ins.args[k] == v) n += 1;
            }
        }
    }
    return n;
}

/// First instruction that reads value `v`.
fn findUser(f: *const ir.Function, v: u32) ?u32 {
    var b: u32 = 0;
    while (b < f.nblocks) : (b += 1) {
        var i = f.blocks[b].first;
        while (i != ir.NO_INST) : (i = f.insts[i].next) {
            const ins = f.insts[i];
            if (ins.a == v or ins.b == v) return i;
            var k: u8 = 0;
            while (k < ins.nargs) : (k += 1) {
                if (ins.args[k] == v) return i;
            }
        }
    }
    return null;
}

/// Block-linked `gaddr` that defines value `v`, if any.
fn gaddrDef(f: *const ir.Function, v: u32) ?*const ir.Inst {
    var b: u32 = 0;
    while (b < f.nblocks) : (b += 1) {
        var i = f.blocks[b].first;
        while (i != ir.NO_INST) : (i = f.insts[i].next) {
            const ins = &f.insts[i];
            if (ins.op == .gaddr and ins.dst == v) return ins;
        }
    }
    return null;
}

/// Leading NUL-terminated string length at `off` inside the global image.
fn cstrLen(prog: *const ir.Program, off: u32, limit: u32) ?u32 {
    if (off >= prog.global_size) return null;
    var n: u32 = 0;
    while (off + n < prog.global_size and n < limit) : (n += 1) {
        if (prog.global_bytes[off + n] == 0) return n;
    }
    return null;
}

fn accepted(cands: []const Cand, fi: u32, ii: u32) bool {
    for (cands) |c| if (c.fi == fi and c.ii == ii) return true;
    return false;
}

/// Is the literal at `off` reachable only through the rewritten call sites?
fn refsArePrivate(prog: *const ir.Program, cands: []const Cand, off: u32) bool {
    // An initialized pointer to the literal (e.g. `char *p = "hi\n";`) means the
    // bytes are visible to code we do not rewrite.
    for (prog.relocs[0..prog.nrelocs]) |r| {
        if (r.kind == .data and @as(u32, @intCast(r.to)) == off) return false;
    }
    // A named global starting exactly here owns the bytes (e.g. `char b[] = "x\n";`).
    for (prog.gnames[0..prog.ngnames]) |g| {
        if (g.off == off) return false;
    }
    var fi: u32 = 0;
    while (fi < prog.nfuncs) : (fi += 1) {
        const f = &prog.funcs[fi];
        var b: u32 = 0;
        while (b < f.nblocks) : (b += 1) {
            var i = f.blocks[b].first;
            while (i != ir.NO_INST) : (i = f.insts[i].next) {
                const ins = f.insts[i];
                if (ins.op != .gaddr) continue;
                if (@as(u32, @intCast(ins.imm)) != off) continue;
                // The address itself must be consumed exactly once, by a site
                // this pass rewrites to `puts`.
                if (useCount(f, ins.dst) != 1) return false;
                const u = findUser(f, ins.dst) orelse return false;
                if (!accepted(cands, fi, u)) return false;
            }
        }
    }
    return true;
}

pub fn run(prog: *ir.Program) void {
    if (disabled) return;
    folded_sites = 0;
    if (prog.nfuncs == 0 or prog.global_size == 0) return;

    const a = prog.alloc;
    var cands: std.ArrayListUnmanaged(Cand) = .empty;
    defer cands.deinit(a);
    var stripped: std.ArrayListUnmanaged(u32) = .empty;
    defer stripped.deinit(a);

    var fi: u32 = 0;
    while (fi < prog.nfuncs) : (fi += 1) {
        const f = &prog.funcs[fi];
        var b: u32 = 0;
        while (b < f.nblocks) : (b += 1) {
            var i = f.blocks[b].first;
            while (i != ir.NO_INST) : (i = f.insts[i].next) {
                const ins = f.insts[i];
                if (ins.op != .printf or ins.nargs != 0) continue;
                if (ins.dst == ir.NO_VAL) continue;
                if (useCount(f, ins.dst) != 0) continue; // return value observed
                const d = gaddrDef(f, ins.a) orelse continue;
                const off: u32 = @intCast(d.imm);
                const len = cstrLen(prog, off, 4096) orelse continue;
                if (len == 0) continue;
                if (prog.global_bytes[off + len - 1] != '\n') continue;
                if (std.mem.indexOfScalar(u8, prog.global_bytes[off .. off + len], '%') != null) continue;
                cands.append(a, .{ .fi = fi, .ii = i, .off = off, .len = len }) catch return;
            }
        }
    }
    if (cands.items.len == 0) return;

    // Every surviving call site has to be foldable, or the fold is a net loss:
    // one remaining `printf` keeps `printf`/`fmt_run`/`fmt_uint` alive (~6.4 KB)
    // and each `puts` we introduce is then pure addition (+207 B).  Folding only
    // pays when it removes `printf` from the program entirely.
    var printf_sites: usize = 0;
    var adds_printf: bool = false;
    fi = 0;
    while (fi < prog.nfuncs) : (fi += 1) {
        const f = &prog.funcs[fi];
        var b: u32 = 0;
        while (b < f.nblocks) : (b += 1) {
            var i = f.blocks[b].first;
            while (i != ir.NO_INST) : (i = f.insts[i].next) {
                const ins = f.insts[i];
                switch (ins.op) {
                    .printf => printf_sites += 1,
                    .faddr => {
                        if (std.mem.eql(u8, prog.funcs[@intCast(ins.imm)].name, "printf")) adds_printf = true;
                    },
                    .gsym => {
                        if (std.mem.eql(u8, prog.exts[@intCast(ins.imm)], "printf")) adds_printf = true;
                    },
                    else => {},
                }
            }
        }
    }
    if (adds_printf) return;

    // Which candidates are actually usable (private literal, single use)?
    var usable: usize = 0;
    for (cands.items) |c| {
        if (refsArePrivate(prog, cands.items, c.off)) usable += 1;
    }
    if (usable != printf_sites) return;

    for (cands.items) |c| {
        if (!refsArePrivate(prog, cands.items, c.off)) continue;
        var have = false;
        for (stripped.items) |o| {
            if (o == c.off) have = true;
        }
        if (!have) {
            prog.global_bytes[c.off + c.len - 1] = 0; // `puts` supplies the newline
            stripped.append(a, c.off) catch return;
        }
        const inst = &prog.funcs[c.fi].insts[c.ii];
        inst.op = .puts;
        inst.nargs = 0;
        folded_sites += 1;
    }
}

/// Conversions the reduced runtime formatter understands: `%d %i %u %x %X %s
/// %c %%` with no flags, no field width, no precision and no length modifier.
fn bareFormat(buf: []const u8) bool {
    var i: usize = 0;
    while (i < buf.len) : (i += 1) {
        if (buf[i] != '%') continue;
        i += 1;
        if (i >= buf.len) return true; // trailing '%': both cores print nothing
        if (std.mem.indexOfScalar(u8, "diuxXsc%", buf[i]) == null) return false;
    }
    return true;
}

/// May the linker point the printf core at the reduced formatter?
///
/// Yes only when every `printf`/`sprintf` site in the program passes a string
/// literal whose conversions `bareFormat` accepts, and the address of either
/// function is never taken.  A call through a pointer, a parameter, or any
/// format that needs width/precision/flags/length keeps the full parser.
pub fn simpleOk(prog: *const ir.Program) bool {
    var fi: u32 = 0;
    while (fi < prog.nfuncs) : (fi += 1) {
        const f = &prog.funcs[fi];
        var b: u32 = 0;
        while (b < f.nblocks) : (b += 1) {
            var i = f.blocks[b].first;
            while (i != ir.NO_INST) : (i = f.insts[i].next) {
                const ins = f.insts[i];
                switch (ins.op) {
                    .faddr => {
                        const nm = prog.funcs[@intCast(ins.imm)].name;
                        if (isCore(nm)) return false;
                        continue;
                    },
                    .gsym => {
                        if (isCore(prog.exts[@intCast(ins.imm)])) return false;
                        continue;
                    },
                    .printf, .sprintf => {},
                    else => continue,
                }
                const fmtv: u32 = if (ins.op == .printf) ins.a else ins.b;
                const d = gaddrDef(f, fmtv) orelse return false;
                const off: u32 = @intCast(d.imm);
                const len = cstrLen(prog, off, 4096) orelse return false;
                if (!bareFormat(prog.global_bytes[off .. off + len])) return false;
            }
        }
    }
    return true;
}

fn isCore(name: []const u8) bool {
    return std.mem.eql(u8, name, "printf") or std.mem.eql(u8, name, "sprintf");
}
