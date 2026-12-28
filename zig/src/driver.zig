//! Compilation pipeline: C sources (or objects) -> .o / .s / .exe.
//!
//! Everything ISA- or format-specific is reached through `backend` and `obj`;
//! this file only sequences the stages and never names a register or a section.
//! `main.zig` owns argv parsing and the per-backend debug knobs, and calls in
//! here with a `Ctx` (io + arena + selected target).

const std = @import("std");
const Io = std.Io;

const lexer = @import("c/lexer.zig");
const astm = @import("c/ast.zig");
const pp_mod = @import("c/pp.zig");
const parser_mod = @import("c/parser.zig");
const ir = @import("ir/ir.zig");
const lower_mod = @import("ir/lower.zig");
const inl = @import("ir/pass/inl.zig");
const fold = @import("ir/pass/fold.zig");
const fwd = @import("ir/pass/fwd.zig");
const cse = @import("ir/pass/cse.zig");
const memfwd = @import("ir/pass/memfwd.zig");
const thread = @import("ir/pass/thread.zig");
const reassoc = @import("ir/pass/reassoc.zig");
const licm = @import("ir/pass/licm.zig");
const mem2reg = @import("ir/pass/mem2reg.zig");
const fmtfold = @import("ir/pass/fmtfold.zig");
const om = @import("obj/module.zig");
const coff = @import("obj/coff.zig");
const pe = @import("obj/pe.zig");
const backend = @import("backend/mod.zig");
const rv32_backend = @import("backend/rv32.zig");
const target_mod = @import("target.zig");

/// Everything a pipeline stage needs to know about the invocation.
pub const Ctx = struct {
    io: Io,
    arena: std.mem.Allocator,
    target: backend.Target = .x86_64_windows,
    /// `-I` include search directories, handed to the preprocessor.
    incdirs: []const []const u8 = &.{},
    /// `-D` macros, already spelled as `#define` lines for the preprocessor.
    prelude: []const []const u8 = &.{},

    pub fn be(self: Ctx) *const backend.Backend {
        return backend.get(self.target);
    }
};

/// Pin the front-end widths to the selected target.  Called once, before any
/// source is parsed: `CTy` sizes, struct layout and `ir.bits(.ptr)` are baked
/// in at parse time, so this cannot change afterwards.
pub fn setTargetWidths(t: backend.Target) void {
    target_mod.ptr_bits = t.ptrBits();
}

const runtime_src = @embedFile("runtime/runtime.c");

pub fn diag(prefix: []const u8, line: u32, msg: []const u8) void {
    if (line != 0) {
        std.debug.print("{s}: line {d}: {s}\n", .{ prefix, line, msg });
    } else {
        std.debug.print("{s}: {s}\n", .{ prefix, msg });
    }
}

pub fn allocPpOut(ctx: Ctx, path: []const u8) ?[]u8 {
    const raw = Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(64 << 20)) catch return null;
    const cap: usize = @as(usize, @intCast(raw.len)) * 16 + (8 << 20);
    return ctx.arena.alloc(u8, cap) catch null;
}

fn tokenize(ctx: Ctx, src: []const u8, toks_out: *[]lexer.Token) ?usize {
    var toks = ctx.arena.alloc(lexer.Token, src.len / 2 + 1024) catch {
        diag("zsc", 0, "out of memory");
        return null;
    };
    var lex_err: u32 = 0;
    var ntok = lexer.tokenize(src, toks, &lex_err);
    if (lex_err == 0 and ntok == toks.len and ntok != 0 and toks[ntok - 1].kind != .eof) {
        // Token buffer was exactly full and the last token is not EOF: retry
        // with one token per byte, which is the worst case for this lexer.
        toks = ctx.arena.alloc(lexer.Token, src.len + 16) catch {
            diag("zsc", 0, "out of memory");
            return null;
        };
        lex_err = 0;
        ntok = lexer.tokenize(src, toks, &lex_err);
    }
    if (lex_err != 0) {
        diag("zsc", lex_err, "illegal character");
        return null;
    }
    toks_out.* = toks;
    return ntok;
}

/// Preprocess + parse + lower all sources into `prog`.
pub fn compileInto(
    ctx: Ctx,
    prog: *ir.Program,
    paths: []const []const u8,
    allow_undef: bool,
    lib_mode: bool,
) bool {
    const tus = ctx.arena.alloc(lower_mod.TuInput, paths.len) catch {
        diag("zsc", 0, "out of memory");
        return false;
    };
    prog.* = .{ .alloc = ctx.arena };
    var ntu: u32 = 0;
    for (paths) |path| {
        const outbuf = allocPpOut(ctx, path) orelse {
            diag("zsc", 0, "cannot read input or out of memory");
            return false;
        };
        var pp = pp_mod.Pp.init(ctx.io, ctx.arena, outbuf);
        pp.incdirs = ctx.incdirs;
        pp.prelude = targetMacros(ctx);
        pp.ptr_bits = target_mod.ptr_bits;
        const src = pp.run(path) orelse return false;

        var toks: []lexer.Token = &.{};
        const ntok = tokenize(ctx, src, &toks) orelse return false;

        const ast = ctx.arena.create(astm.Ast) catch {
            diag("zsc", 0, "out of memory");
            return false;
        };
        ast.* = .{ .alloc = ctx.arena };

        var p = parser_mod.Parser{ .src = src, .toks = toks[0..ntok], .ast = ast };
        p.parseProgram();
        if (p.failed) {
            diag("zsc", p.err_line, p.errText());
            return false;
        }
        tus[ntu] = .{ .src = src, .ast = ast };
        ntu += 1;
    }

    var lw = lower_mod.Lower{ .prog = prog, .allow_undef = allow_undef, .lib_mode = lib_mode };
    lw.lowerTus(tus[0..ntu]);
    if (lw.failed) {
        diag("zsc", lw.err_line, lw.errText());
        return false;
    }
    runPasses(prog);
    return true;
}

/// Builtin macros for the selected target, as a prelude ahead of the user's
/// `-D` list.
///
/// Portable code branches on these: TinyOS sizes its tables with
/// `#if defined(__riscv)` (12 KiB label tables on the board, 512 KiB on the
/// host), so without them every rv32 build silently took the host path.
/// clang defines this family for the same reason; the front end has no
/// builtin table of its own, so the driver spells them out.
fn targetMacros(ctx: Ctx) []const []const u8 {
    const builtin: []const []const u8 = if (target_mod.ptr_bits == 32) &.{
        "#define __riscv 1",
        "#define __riscv_xlen 32",
        "#define __riscv_float_abi_soft 1",
        "#define __SIZEOF_POINTER__ 4",
        "#define __SIZEOF_INT__ 4",
        "#define __SIZEOF_LONG__ 4",
        "#define __SIZEOF_LONG_LONG__ 8",
        "#define __SIZEOF_SIZE_T__ 4",
    } else &.{
        "#define __SIZEOF_POINTER__ 8",
        "#define __SIZEOF_INT__ 4",
        "#define __SIZEOF_LONG__ 8",
        "#define __SIZEOF_LONG_LONG__ 8",
        "#define __SIZEOF_SIZE_T__ 8",
    };
    if (ctx.prelude.len == 0) return builtin;
    const all = ctx.arena.alloc([]const u8, builtin.len + ctx.prelude.len) catch return builtin;
    @memcpy(all[0..builtin.len], builtin);
    @memcpy(all[builtin.len..], ctx.prelude);
    return all;
}

/// Object/assembly mode: a translation unit does not need `main` (it may be a
/// library part) and may reference symbols that another object defines.
pub fn compileSource(ctx: Ctx, prog: *ir.Program, path: []const u8) bool {
    return compileInto(ctx, prog, &.{path}, true, true);
}

/// Same pipeline but for in-memory source text (used for the embedded runtime).
pub fn compileText(
    ctx: Ctx,
    prog: *ir.Program,
    name: []const u8,
    text: []const u8,
    lib: bool,
) bool {
    const cap: usize = @as(usize, text.len) * 8 + (4 << 20);
    const outbuf = ctx.arena.alloc(u8, cap) catch {
        diag("zsc", 0, "out of memory");
        return false;
    };
    var pp = pp_mod.Pp.init(ctx.io, ctx.arena, outbuf);
    pp.incdirs = ctx.incdirs;
    pp.ptr_bits = target_mod.ptr_bits;
    pp.prelude = targetMacros(ctx);
    const src = pp.runText(name, text) orelse return false;

    var toks: []lexer.Token = &.{};
    const ntok = tokenize(ctx, src, &toks) orelse return false;

    const ast = ctx.arena.create(astm.Ast) catch return false;
    ast.* = .{ .alloc = ctx.arena };
    var p = parser_mod.Parser{ .src = src, .toks = toks[0..ntok], .ast = ast };
    p.parseProgram();
    if (p.failed) {
        diag("zsc", p.err_line, p.errText());
        return false;
    }
    const tus = ctx.arena.alloc(lower_mod.TuInput, 1) catch return false;
    tus[0] = .{ .src = src, .ast = ast };
    prog.* = .{ .alloc = ctx.arena };
    var lw = lower_mod.Lower{ .prog = prog, .lib_mode = lib };
    lw.lowerTus(tus);
    if (lw.failed) {
        diag("zsc", lw.err_line, lw.errText());
        return false;
    }
    // The embedded runtime is C too, but it keeps the historic pass set: only
    // LICM, and only when `--licm-runtime` says its pointer loops are audited.
    // Running the full pipeline on it is a size win (~48 B today) but it means
    // every pipeline tweak also moves runtime codegen, so it stays opt-in.
    if (!licm.disabled and licm.runtime_enabled) for (prog.funcs[0..prog.nfuncs]) |*f| licm.run(f);
    return true;
}

/// IR-level optimization passes, in the one order that is known to be correct
/// (inlining first: it clones bodies that the later passes then see).
fn runPasses(prog: *ir.Program) void {
    // rv32 materialises a constant at each use, so CSE may merge equal ones;
    // the x86 backend folds a constant into its single consumer and cannot.
    cse.merge_consts = target_mod.ptr_bits == 32;
    inl.run(prog); // self-guarded; also prunes when inlining is off
    if (!thread.disabled) for (prog.funcs[0..prog.nfuncs]) |*f| thread.run(f);
    if (!fwd.disabled) for (prog.funcs[0..prog.nfuncs]) |*f| fwd.run(f);
    if (!memfwd.disabled) for (prog.funcs[0..prog.nfuncs]) |*f| memfwd.run(f);
    if (!cse.disabled) for (prog.funcs[0..prog.nfuncs]) |*f| cse.run(f);
    if (!reassoc.disabled) {
        for (prog.funcs[0..prog.nfuncs]) |*f| {
            _ = reassoc.run(f);
        }
    }
    if (!licm.disabled) for (prog.funcs[0..prog.nfuncs]) |*f| licm.run(f);
    // Last, so every slot-based pass above still sees plain load/store locals
    // and only codegen has to understand phis. rv32 only for now: the x86
    // backend's local/register passes are built on the slot model.
    if (target_mod.ptr_bits == 32 and !mem2reg.disabled) for (prog.funcs[0..prog.nfuncs]) |*f| mem2reg.run(f);
    // Folding goes last so it sees what every rewrite above produced: before
    // mem2reg a local is a `load` of its slot, and a `load` is not a constant, so
    // folding there matched almost nothing. After mem2reg (and after the
    // forwarding passes on targets that keep slots) the operands really are
    // `iconst`s. Its own DCE then drops what the rewrites orphaned.
    if (!fold.disabled) for (prog.funcs[0..prog.nfuncs]) |*f| fold.run(f);
    if (!fmtfold.disabled) fmtfold.run(prog);
}

pub fn emitAsm(ctx: Ctx, prog: *const ir.Program, out: *[]const u8) bool {
    var total_inst: usize = 0;
    for (prog.funcs[0..prog.nfuncs]) |f| total_inst += f.ninst;
    const buf = ctx.arena.alloc(u8, @max(@as(usize, 8 << 20), total_inst * 128 + (4 << 20))) catch return false;
    const r = ctx.be().emitText(prog, buf);
    if (!r.ok) {
        diag("zsc", 0, "asm output buffer overflow");
        return false;
    }
    out.* = r.text;
    return true;
}

fn assembleText(ctx: Ctx, name: []const u8, text: []const u8, out: *om.Object) bool {
    return ctx.be().assemble(ctx.arena, name, text, out);
}

pub fn objectFrom(ctx: Ctx, prog: *const ir.Program, name: []const u8) ?om.Object {
    var asm_text: []const u8 = &.{};
    if (!emitAsm(ctx, prog, &asm_text)) return null;
    var obj: om.Object = .{};
    if (!assembleText(ctx, name, asm_text, &obj)) return null;
    // Export every non-static global as a COFF data symbol so that a separately
    // compiled translation unit can reference it by name (`extern T x;`).
    var gi: u32 = 0;
    while (gi < prog.ngnames) : (gi += 1) {
        const g = prog.gnames[gi];
        if (obj.findSym(g.name) != null) continue;
        _ = obj.addSym(ctx.arena, .{ .name = g.name, .kind = .data, .off = g.off, .global = true });
    }
    return obj;
}

/// Whole object file bytes for `-c`.  x86 goes through asm text and COFF; rv32
/// encodes machine code directly and writes ELF32 (no text round trip).
pub fn objectBytes(ctx: Ctx, prog: *const ir.Program, name: []const u8) ?[]const u8 {
    switch (ctx.target) {
        .rv32_tinyos => return rv32_backend.objectBytes(ctx.arena, name, prog),
        .x86_64_windows => {
            const obj = objectFrom(ctx, prog, name) orelse return null;
            return coff.build(ctx.arena, &obj) catch null;
        },
    }
}

pub fn runtimeObject(ctx: Ctx) ?om.Object {
    var prog: ir.Program = undefined;
    if (!compileText(ctx, &prog, "runtime.c", runtime_src, true)) return null;
    return objectFrom(ctx, &prog, "runtime.c");
}

/// Link `objs` (plus the embedded runtime, plus `prog` if given) into `out_path`.
pub fn link(
    ctx: Ctx,
    prog: ?*const ir.Program,
    prog_name: []const u8,
    objs: []const om.Object,
    out_path: []const u8,
) bool {
    const be = ctx.be();
    if (prog) |p| {
        if (be.prepareLink) |hook| hook(p, objs.len != 0);
    }

    var n: usize = objs.len;
    if (prog != null) n += 1;
    n += 1; // runtime
    const all = ctx.arena.alloc(om.Object, n) catch return false;
    var k: usize = 0;
    for (objs) |o| {
        all[k] = o;
        k += 1;
    }
    if (prog) |p| {
        all[k] = objectFrom(ctx, p, prog_name) orelse return false;
        k += 1;
    }
    all[k] = runtimeObject(ctx) orelse return false;

    var err_name: []const u8 = "";
    const img = pe.link(ctx.arena, all, &err_name) catch |err| {
        switch (err) {
            error.UndefinedSymbol => std.debug.print("zsc: undefined reference to '{s}'\n", .{err_name}),
            error.DuplicateSymbol => std.debug.print("zsc: duplicate symbol '{s}'\n", .{err_name}),
            error.NoMain => std.debug.print("zsc: no 'main' function defined\n", .{}),
            else => std.debug.print("zsc: link failed: {s}\n", .{@errorName(err)}),
        }
        return false;
    };
    return writeFile(ctx, out_path, img);
}

pub fn writeFile(ctx: Ctx, path: []const u8, data: []const u8) bool {
    Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err| {
        std.debug.print("zsc: cannot write '{s}': {s}\n", .{ path, @errorName(err) });
        return false;
    };
    return true;
}

pub fn readFile(ctx: Ctx, path: []const u8) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.arena, .limited(256 << 20)) catch |err| {
        std.debug.print("zsc: cannot read '{s}': {s}\n", .{ path, @errorName(err) });
        return null;
    };
}

pub fn isObjectPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".o") or std.mem.endsWith(u8, path, ".obj");
}

pub fn isSourcePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".c");
}

/// a/b/c.c -> a/b/c.o
pub fn objectNameFor(ctx: Ctx, src: []const u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, src, '.')) |dot| src[0..dot] else src;
    return std.fmt.allocPrint(ctx.arena, "{s}.o", .{base}) catch src;
}

pub fn appendSlice(arena: std.mem.Allocator, list: []const []const u8, n: usize, v: []const u8) ![]const []const u8 {
    const ns = try arena.alloc([]const u8, n + 1);
    @memcpy(ns[0..n], list[0..n]);
    ns[n] = v;
    return ns;
}

pub fn appendBytes(arena: std.mem.Allocator, buf: []u8, n: usize, v: []const u8) ![]u8 {
    const ns = try arena.alloc(u8, n + v.len);
    @memcpy(ns[0..n], buf[0..n]);
    @memcpy(ns[n..], v);
    return ns;
}

pub fn appendObj(arena: std.mem.Allocator, list: []om.Object, n: usize, v: om.Object) ![]om.Object {
    const ns = try arena.alloc(om.Object, n + 1);
    @memcpy(ns[0..n], list[0..n]);
    ns[n] = v;
    return ns;
}
