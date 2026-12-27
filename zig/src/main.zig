//! zsc — prototype driver for the rewritten C toolchain.
//!
//! Compiler-style driver (no gcc / as / ld / CRT involved):
//!   zsc -c a.c b.c            compile to a.o / b.o (native COFF objects)
//!   zsc a.c b.c -o app.exe    compile + link into a PE executable
//!   zsc a.o b.o -o app.exe    link objects
//!   zsc -S a.c -o a.s         emit x86-64 assembly
//!   zsc -E a.c                preprocess to stdout
//!
//! Legacy/debug subcommands: pp, ir, interp, asm (asm output is assembled and
//! linked with gcc for cross-checking).

const std = @import("std");
const Io = std.Io;

const lexer = @import("c/lexer.zig");
const astm = @import("c/ast.zig");
const pp_mod = @import("c/pp.zig");
const parser_mod = @import("c/parser.zig");
const ir = @import("ir/ir.zig");
const lower_mod = @import("ir/lower.zig");
const interp = @import("ir/interp.zig");
const x64 = @import("backend/x86/codegen.zig");
const peep = @import("backend/x86/peep.zig");
const licm = @import("ir/pass/licm.zig");
const reassoc = @import("ir/pass/reassoc.zig");
const fwd = @import("ir/pass/fwd.zig");
const fmtfold = @import("ir/pass/fmtfold.zig");
const inl = @import("ir/pass/inl.zig");
const asmz = @import("backend/x86/asm.zig");
const backend = @import("backend/mod.zig");
const coff = @import("obj/coff.zig");
const pe = @import("obj/pe.zig");

var g_prog: ir.Program = undefined;

/// Selected backend.  Only `x86_64-windows` exists today; `--target=` picks one
/// through `backend/mod.zig`, so the rest of the driver never names an ISA.
var target: backend.Target = .x86_64_windows;

const runtime_src = @embedFile("runtime/runtime.c");

fn usage() void {
    std.debug.print(
        \\zsc — C subset compiler with its own COFF/PE backend
        \\usage:
        \\  zsc [options] file...
        \\options:
        \\  -c              compile to object files (.o), no linking
        \\  -S              emit x86-64 assembly (.s)
        \\  -E              preprocess only, to stdout
        \\  -o <path>       output file (object, assembly or executable)
        \\  -O0             accepted for compatibility
        \\  --version       print version
        \\  -h, --help      this help
        \\  files: *.c source, *.o/*.obj objects (link mode)
        \\legacy:
        \\  zsc pp|ir|interp|asm ...
        \\
    , .{});
}

fn diag(prefix: []const u8, line: u32, msg: []const u8) void {
    if (line != 0) {
        std.debug.print("{s}: line {d}: {s}\n", .{ prefix, line, msg });
    } else {
        std.debug.print("{s}: {s}\n", .{ prefix, msg });
    }
}

fn allocPpOut(io: Io, arena: std.mem.Allocator, path: []const u8) ?[]u8 {
    const raw = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 << 20)) catch return null;
    const cap: usize = @as(usize, @intCast(raw.len)) * 16 + (8 << 20);
    return arena.alloc(u8, cap) catch null;
}

/// Preprocess + parse + lower all sources into `prog`.
fn compileInto(io: Io, arena: std.mem.Allocator, prog: *ir.Program, paths: []const []const u8, allow_undef: bool, lib_mode: bool) bool {
    const tus = arena.alloc(lower_mod.TuInput, paths.len) catch {
        diag("zsc", 0, "out of memory");
        return false;
    };
    prog.* = .{ .alloc = arena };
    var ntu: u32 = 0;
    for (paths) |path| {
        const outbuf = allocPpOut(io, arena, path) orelse {
            diag("zsc", 0, "cannot read input or out of memory");
            return false;
        };
        var pp = pp_mod.Pp.init(io, arena, outbuf);
        const src = pp.run(path) orelse return false;

        var toks = arena.alloc(lexer.Token, src.len / 2 + 1024) catch {
            diag("zsc", 0, "out of memory");
            return false;
        };
        var lex_err: u32 = 0;
        var ntok = lexer.tokenize(src, toks, &lex_err);
        if (lex_err == 0 and ntok == toks.len and toks[ntok - 1].kind != .eof) {
            toks = arena.alloc(lexer.Token, src.len + 16) catch {
                diag("zsc", 0, "out of memory");
                return false;
            };
            lex_err = 0;
            ntok = lexer.tokenize(src, toks, &lex_err);
        }
        if (lex_err != 0) {
            diag("zsc", lex_err, "illegal character");
            return false;
        }
        const ast = arena.create(astm.Ast) catch {
            diag("zsc", 0, "out of memory");
            return false;
        };
        ast.* = .{ .alloc = arena };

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
    if (!inl.disabled) inl.run(prog);
    if (!fwd.disabled) for (prog.funcs[0..prog.nfuncs]) |*f| fwd.run(f);
    if (!reassoc.disabled) {
        for (prog.funcs[0..prog.nfuncs]) |*f| {
            _ = reassoc.run(f);
        }
    }
    if (!licm.disabled) for (prog.funcs[0..prog.nfuncs]) |*f| licm.run(f);
    if (!fmtfold.disabled) fmtfold.run(prog);
    return true;
}

/// Object/assembly mode: a translation unit does not need `main` (it may be a
/// library part) and may reference symbols that another object defines.
fn compileSources(io: Io, arena: std.mem.Allocator, paths: []const []const u8, allow_undef: bool) bool {
    return compileInto(io, arena, &g_prog, paths, allow_undef, allow_undef);
}

/// Same pipeline but for in-memory source text (used for the embedded runtime).
fn compileText(io: Io, arena: std.mem.Allocator, prog: *ir.Program, name: []const u8, text: []const u8, lib: bool) bool {
    const cap: usize = @as(usize, text.len) * 8 + (4 << 20);
    const outbuf = arena.alloc(u8, cap) catch {
        diag("zsc", 0, "out of memory");
        return false;
    };
    var pp = pp_mod.Pp.init(io, arena, outbuf);
    const src = pp.runText(name, text) orelse return false;

    var toks = arena.alloc(lexer.Token, src.len / 2 + 1024) catch {
        diag("zsc", 0, "out of memory");
        return false;
    };
    var lex_err: u32 = 0;
    const ntok = lexer.tokenize(src, toks, &lex_err);
    if (lex_err != 0) {
        diag("zsc", lex_err, "illegal character");
        return false;
    }
    const ast = arena.create(astm.Ast) catch return false;
    ast.* = .{ .alloc = arena };
    var p = parser_mod.Parser{ .src = src, .toks = toks[0..ntok], .ast = ast };
    p.parseProgram();
    if (p.failed) {
        diag("zsc", p.err_line, p.errText());
        return false;
    }
    const tus = arena.alloc(lower_mod.TuInput, 1) catch return false;
    tus[0] = .{ .src = src, .ast = ast };
    prog.* = .{ .alloc = arena };
    var lw = lower_mod.Lower{ .prog = prog, .lib_mode = lib };
    lw.lowerTus(tus);
    if (lw.failed) {
        diag("zsc", lw.err_line, lw.errText());
        return false;
    }
    // The embedded runtime is C too; LICM on it stays opt-in
    // (`--licm-runtime`) until its pointer-heavy loops are audited.
    if (!licm.disabled and licm.runtime_enabled) for (prog.funcs[0..prog.nfuncs]) |*f| licm.run(f);
    return true;
}

fn emitAsm(arena: std.mem.Allocator, prog: *const ir.Program, out: *[]const u8) bool {
    var total_inst: usize = 0;
    for (prog.funcs[0..prog.nfuncs]) |f| total_inst += f.ninst;
    const buf = arena.alloc(u8, @max(@as(usize, 8 << 20), total_inst * 128 + (4 << 20))) catch return false;
    const r = backend.get(target).emitText(prog, buf);
    if (!r.ok) {
        diag("zsc", 0, "asm output buffer overflow");
        return false;
    }
    out.* = r.text;
    return true;
}

fn assembleText(arena: std.mem.Allocator, name: []const u8, text: []const u8, out: *asmz.Object) bool {
    return backend.get(target).assemble(arena, name, text, out);
}

fn objectFromProgram(arena: std.mem.Allocator, prog: *const ir.Program, name: []const u8) ?asmz.Object {
    var asm_text: []const u8 = &.{};
    if (!emitAsm(arena, prog, &asm_text)) return null;
    var obj: asmz.Object = .{};
    if (!assembleText(arena, name, asm_text, &obj)) return null;
    // Export every non-static global as a COFF data symbol so that a separately
    // compiled translation unit can reference it by name (`extern T x;`).
    var gi: u32 = 0;
    while (gi < prog.ngnames) : (gi += 1) {
        const g = prog.gnames[gi];
        if (obj.findSym(g.name) != null) continue;
        _ = obj.addSym(arena, .{ .name = g.name, .kind = .data, .off = g.off, .global = true });
    }
    return obj;
}

fn runtimeObject(io: Io, arena: std.mem.Allocator) ?asmz.Object {
    var prog: ir.Program = undefined;
    if (!compileText(io, arena, &prog, "runtime.c", runtime_src, true)) return null;
    return objectFromProgram(arena, &prog, "runtime.c");
}

fn writeFile(io: Io, path: []const u8, data: []const u8) bool {
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch |err| {
        std.debug.print("zsc: cannot write '{s}': {s}\n", .{ path, @errorName(err) });
        return false;
    };
    return true;
}

fn readFile(io: Io, arena: std.mem.Allocator, path: []const u8) ?[]u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 << 20)) catch |err| {
        std.debug.print("zsc: cannot read '{s}': {s}\n", .{ path, @errorName(err) });
        return null;
    };
}

fn isObjectPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".o") or std.mem.endsWith(u8, path, ".obj");
}

fn isSourcePath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".c");
}

/// a/b/c.c -> a/b/c.o
fn objectNameFor(arena: std.mem.Allocator, src: []const u8) []const u8 {
    const base = if (std.mem.lastIndexOfScalar(u8, src, '.')) |dot| src[0..dot] else src;
    return std.fmt.allocPrint(arena, "{s}.o", .{base}) catch src;
}

fn linkObjects(io: Io, arena: std.mem.Allocator, objs: []asmz.Object, out_path: []const u8) bool {
    const rt = runtimeObject(io, arena) orelse return false;
    const all = arena.alloc(asmz.Object, objs.len + 1) catch return false;
    @memcpy(all[0..objs.len], objs);
    all[objs.len] = rt;
    var err_name: []const u8 = "";
    const img = pe.link(arena, all, &err_name) catch |err| {
        switch (err) {
            error.UndefinedSymbol => std.debug.print("zsc: undefined reference to '{s}'\n", .{err_name}),
            error.DuplicateSymbol => std.debug.print("zsc: duplicate symbol '{s}'\n", .{err_name}),
            error.NoMain => std.debug.print("zsc: no 'main' function defined\n", .{}),
            else => std.debug.print("zsc: link failed: {s}\n", .{@errorName(err)}),
        }
        return false;
    };
    return writeFile(io, out_path, img);
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    if (args.len < 2) {
        usage();
        std.process.exit(2);
    }

    // ---- legacy subcommands -------------------------------------------
    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "pp") or std.mem.eql(u8, cmd, "ir") or
        std.mem.eql(u8, cmd, "interp") or std.mem.eql(u8, cmd, "asm"))
    {
        return legacy(io, arena, args);
    }

    // ---- compiler-style driver ----------------------------------------
    var sources: []const []const u8 = &.{};
    var objects: []const []const u8 = &.{};
    var nsrc: usize = 0;
    var nobj: usize = 0;
    var out_path: []const u8 = "";
    var do_compile = false;
    var do_asm = false;
    var dump_asm: []const u8 = "";
    var do_pp = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "-c")) {
            do_compile = true;
        } else if (std.mem.eql(u8, a, "-S")) {
            do_asm = true;
        } else if (std.mem.eql(u8, a, "-E")) {
            do_pp = true;
        } else if (std.mem.eql(u8, a, "-o")) {
            i += 1;
            if (i >= args.len) {
                diag("zsc", 0, "missing argument after -o");
                std.process.exit(2);
            }
            out_path = args[i];
        } else if (std.mem.eql(u8, a, "--no-peep")) {
            peep.disabled = true;
        } else if (std.mem.eql(u8, a, "--no-gep-fold")) {
            x64.no_gep_fold = true;
        } else if (std.mem.eql(u8, a, "--no-load-inline")) {
            x64.no_load_inline = true;
        } else if (std.mem.eql(u8, a, "--no-locals")) {
            x64.no_locals = true;
        } else if (std.mem.eql(u8, a, "--no-vloc")) {
            x64.no_vloc = true;
        } else if (std.mem.eql(u8, a, "--vloc")) {
            x64.no_vloc = false;
        } else if (std.mem.eql(u8, a, "--no-idx-disp")) {
            x64.no_idx_disp = true;
        } else if (std.mem.eql(u8, a, "--no-rip-mem")) {
            x64.no_rip_mem = true;
        } else if (std.mem.eql(u8, a, "--no-promoted-b")) {
            x64.no_promoted_b = true;
        } else if (std.mem.eql(u8, a, "--no-breg-b")) {
            x64.no_breg_b = true;
        } else if (std.mem.eql(u8, a, "--no-acc-reuse")) {
            x64.no_acc_reuse = true;
        } else if (std.mem.eql(u8, a, "--no-gbase")) {
            x64.no_gbase = true;
        } else if (std.mem.eql(u8, a, "--gbase")) {
            x64.no_gbase = false;
        } else if (std.mem.eql(u8, a, "--no-licm")) {
            licm.disabled = true;
        } else if (std.mem.eql(u8, a, "--no-reassoc")) {
            reassoc.disabled = true;
        } else if (std.mem.eql(u8, a, "--no-layout")) {
            x64.no_layout = true;
        } else if (std.mem.eql(u8, a, "--no-gaddr-fold")) {
            x64.no_gaddr_fold = true;
        } else if (std.mem.eql(u8, a, "--no-relax")) {
            asmz.no_relax = true;
        } else if (std.mem.eql(u8, a, "--no-bhome")) {
            x64.no_bhome = true;
        } else if (std.mem.eql(u8, a, "--no-bhome-reuse")) {
            x64.no_bhome_reuse = true;
        } else if (std.mem.eql(u8, a, "--jumptable")) {
            x64.jumptable = true;
        } else if (std.mem.eql(u8, a, "--no-chaincmp")) {
            x64.chaincmp = false;
        } else if (std.mem.eql(u8, a, "--no-shift-imm")) {
            x64.no_shift_imm = true;
        } else if (std.mem.eql(u8, a, "--no-dead-alloca")) {
            x64.no_dead_alloca = true;
        } else if (std.mem.eql(u8, a, "--no-rank-locals")) {
            x64.rank_locals = false;
        } else if (std.mem.eql(u8, a, "--zero-all-locals")) {
            x64.zero_all_locals = true;
        } else if (std.mem.eql(u8, a, "--no-local-prio")) {
            x64.local_prio = false;
        } else if (std.mem.eql(u8, a, "--jt-trace")) {
            x64.jt_trace = true;
        } else if (std.mem.eql(u8, a, "--debug-pad-fold")) {
            asmz.debug_pad_fold = true;
        } else if (std.mem.eql(u8, a, "--rotate")) {
            x64.no_rotate = false;
        } else if (std.mem.eql(u8, a, "--no-rotate")) {
            x64.no_rotate = true;
        } else if (std.mem.eql(u8, a, "--licm")) {
            licm.disabled = false;
        } else if (std.mem.eql(u8, a, "--licm-trace")) {
            licm.disabled = false;
            licm.trace = true;
        } else if (std.mem.eql(u8, a, "--no-fwd")) {
            fwd.disabled = true;
        } else if (std.mem.eql(u8, a, "--dbg-bhome")) {
            x64.dbg_bhome = true;
        } else if (std.mem.startsWith(u8, a, "--dump-asm=")) {
            // Debug: write the link-mode assembly (one Program for all TUs)
            // somewhere, since -S compiles each TU on its own.
            dump_asm = a["--dump-asm=".len..];
        } else if (std.mem.startsWith(u8, a, "--target=")) {
            const want = a["--target=".len..];
            target = backend.parseTarget(want) orelse {
                std.debug.print("zsc: unsupported target '{s}' (have: x86_64-windows)\n", .{want});
                std.process.exit(2);
            };
        } else if (std.mem.eql(u8, a, "--no-inl")) {
            inl.disabled = true;
        } else if (std.mem.eql(u8, a, "--no-inl-prune")) {
            inl.prune_disabled = true;
        } else if (std.mem.startsWith(u8, a, "--inl-max=")) {
            inl.max_insts = std.fmt.parseInt(u32, a["--inl-max=".len..], 10) catch inl.max_insts;
        } else if (std.mem.eql(u8, a, "--inl-report")) {
            inl.report = true;
        } else if (std.mem.eql(u8, a, "--no-noopconv")) {
            fwd.noop_conv = false;
        } else if (std.mem.eql(u8, a, "--licm-runtime")) {
            licm.runtime_enabled = true;
        } else if (std.mem.eql(u8, a, "--no-align")) {
            x64.no_align = true;
        } else if (std.mem.startsWith(u8, a, "--pad-fn=")) {
            // Debug knob: shift every function by N bytes (nop sled) so a code
            // placement effect can be told apart from a real one (8.33).
            x64.pad_fn = std.fmt.parseInt(u32, a["--pad-fn=".len..], 10) catch 0;
        } else if (std.mem.eql(u8, a, "--align64")) {
            // Pad loop headers to 64 B: a small frontend-bound loop that does not
            // fit in one 64-byte fetch line runs ~2x slower (results.md 8.34).
            x64.no_align = false;
            x64.align64 = true;
        } else if (std.mem.startsWith(u8, a, "--align=")) {
            // N is in BYTES (16 / 32 / 64); we store its log2.  The old `u4`
            // parse silently mapped anything > 15 to 16 B, so --align=32 and
            // --align=64 measured exactly the same thing (results.md 8.32).
            const nb = std.fmt.parseInt(u32, a["--align=".len..], 10) catch 16;
            x64.align_loops = if (nb >= 64) 6 else if (nb >= 32) 5 else 4;
            // `no_align` defaults to true, so without this the flag was a no-op
            // and every earlier alignment sweep measured nothing (8.18, 8.28).
            x64.no_align = false;
        } else if (std.mem.eql(u8, a, "--no-gc")) {
            pe.gc_enabled = false;
        } else if (std.mem.eql(u8, a, "--reloc")) {
            pe.emit_reloc = true;
        } else if (std.mem.eql(u8, a, "--no-fmtfold")) {
            fmtfold.disabled = true;
        } else if (std.mem.eql(u8, a, "--no-fmtsimple")) {
            fmtfold.simple_disabled = true;
        } else if (std.mem.eql(u8, a, "--gc-report")) {
            pe.gc_verbose = true;
        } else if (std.mem.eql(u8, a, "--float-fmt")) {
            pe.float_fmt_force = true;
        } else if (std.mem.eql(u8, a, "--no-float-fmt")) {
            pe.float_fmt_force = false;
        } else if (std.mem.eql(u8, a, "--peep-no-drop")) {
            peep.no_drop = true;
        } else if (std.mem.eql(u8, a, "--peep-no-move")) {
            peep.no_move = true;
        } else if (std.mem.eql(u8, a, "--peep-no-fold")) {
            peep.no_fold = true;
        } else if (std.mem.eql(u8, a, "--peep-no-dse")) {
            peep.no_dse = true;
        } else if (std.mem.eql(u8, a, "--peep-dse-lea")) {
            peep.dse_lea_on = true;
            peep.no_dse_lea = false;
        } else if (std.mem.eql(u8, a, "--peep-no-dse-lea")) {
            peep.no_dse_lea = true;
        } else if (std.mem.eql(u8, a, "--peep-dead-mov")) {
            peep.dead_mov_on = true;
        } else if (std.mem.eql(u8, a, "--peep-no-branch")) {
            peep.no_branch = true;
        } else if (std.mem.eql(u8, a, "--peep-trace")) {
            peep.trace = true;
        } else if (std.mem.startsWith(u8, a, "--peep-fold-max=")) {
            peep.fold_max = std.fmt.parseInt(i64, a["--peep-fold-max=".len..], 10) catch -1;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            usage();
            return;
        } else if (std.mem.eql(u8, a, "--version")) {
            std.debug.print("zsc 0.3 (self-hosted COFF/PE backend)\n", .{});
            return;
        } else if (std.mem.eql(u8, a, "-O0") or std.mem.eql(u8, a, "-O1") or
            std.mem.eql(u8, a, "-O2") or std.mem.eql(u8, a, "-g") or
            std.mem.eql(u8, a, "-Wall") or std.mem.eql(u8, a, "-w"))
        {
            // accepted, no effect
        } else if (a.len > 1 and a[0] == '-') {
            std.debug.print("zsc: unknown option '{s}'\n", .{a});
            std.process.exit(2);
        } else if (isObjectPath(a)) {
            objects = try appendSlice(arena, objects, nobj, a);
            nobj += 1;
        } else {
            sources = try appendSlice(arena, sources, nsrc, a);
            nsrc += 1;
        }
    }

    if (do_pp) {
        for (sources[0..nsrc]) |path| {
            const outbuf = allocPpOut(io, arena, path) orelse {
                diag("zsc", 0, "cannot read input or out of memory");
                std.process.exit(1);
            };
            var pp = pp_mod.Pp.init(io, arena, outbuf);
            const src = pp.run(path) orelse std.process.exit(1);
            Io.File.stdout().writeStreamingAll(io, src) catch {};
        }
        return;
    }

    if (do_asm) {
        var asm_all: []u8 = &.{};
        var alen: usize = 0;
        for (sources[0..nsrc]) |path| {
            if (!compileSources(io, arena, &.{path}, true)) std.process.exit(1);
            var text: []const u8 = &.{};
            if (!emitAsm(arena, &g_prog, &text)) std.process.exit(1);
            asm_all = try appendBytes(arena, asm_all, alen, text);
            alen += text.len;
        }
        const dst = if (out_path.len > 0) out_path else "a.s";
        if (!writeFile(io, dst, asm_all[0..alen])) std.process.exit(1);
        return;
    }

    if (do_compile) {
        if (nsrc == 0) {
            diag("zsc", 0, "no input files");
            std.process.exit(2);
        }
        if (nsrc > 1 and out_path.len > 0) {
            diag("zsc", 0, "cannot use -o with -c and multiple sources");
            std.process.exit(2);
        }
        for (sources[0..nsrc]) |path| {
            if (!compileSources(io, arena, &.{path}, true)) std.process.exit(1);
            const obj = objectFromProgram(arena, &g_prog, path) orelse std.process.exit(1);
            const bytes = coff.build(arena, &obj) catch {
                diag("zsc", 0, "out of memory");
                std.process.exit(1);
            };
            const dst = if (out_path.len > 0) out_path else objectNameFor(arena, path);
            if (!writeFile(io, dst, bytes)) std.process.exit(1);
        }
        return;
    }

    // link mode: compile sources individually, then link with any objects
    if (nsrc == 0 and nobj == 0) {
        usage();
        std.process.exit(2);
    }
    var objs: []asmz.Object = &.{};
    var n: usize = 0;
    if (nsrc > 0) {
        // All translation units go through one Program so that extern globals in
        // one file resolve to the definition in another (single .Lglobals image),
        // which is what the IR/PE link model expects.
        if (!compileInto(io, arena, &g_prog, sources[0..nsrc], true, true)) std.process.exit(1);
        if (dump_asm.len > 0) {
            var dt: []const u8 = &.{};
            if (!emitAsm(arena, &g_prog, &dt)) std.process.exit(1);
            _ = writeFile(io, dump_asm, dt);
        }
        // One printf core for the whole image: the reduced one only when every
        // format literal here stays inside its subset and no object file (whose
        // `printf` calls we cannot see) is linked in alongside.
        x64.fmt_simple = nobj == 0 and !fmtfold.simple_disabled and fmtfold.simpleOk(&g_prog);
        const obj = objectFromProgram(arena, &g_prog, sources[0]) orelse std.process.exit(1);
        objs = try appendObj(arena, objs, n, obj);
        n += 1;
    }
    for (objects[0..nobj]) |path| {
        const bytes = readFile(io, arena, path) orelse std.process.exit(1);
        const obj = coff.read(arena, bytes, path) catch |err| {
            std.debug.print("zsc: '{s}': bad object file ({s})\n", .{ path, @errorName(err) });
            std.process.exit(1);
        };
        objs = try appendObj(arena, objs, n, obj);
        n += 1;
    }
    var dst: []const u8 = out_path;
    if (dst.len == 0) {
        if (nsrc > 0) {
            const base = if (std.mem.lastIndexOfScalar(u8, sources[0], '.')) |dot| sources[0][0..dot] else sources[0];
            dst = std.fmt.allocPrint(arena, "{s}.exe", .{base}) catch "a.exe";
        } else {
            dst = "a.exe";
        }
    }
    if (!linkObjects(io, arena, objs[0..n], dst)) std.process.exit(1);
}

fn appendSlice(arena: std.mem.Allocator, list: []const []const u8, n: usize, v: []const u8) ![]const []const u8 {
    const ns = try arena.alloc([]const u8, n + 1);
    @memcpy(ns[0..n], list[0..n]);
    ns[n] = v;
    return ns;
}

fn appendBytes(arena: std.mem.Allocator, buf: []u8, n: usize, v: []const u8) ![]u8 {
    const ns = try arena.alloc(u8, n + v.len);
    @memcpy(ns[0..n], buf[0..n]);
    @memcpy(ns[n..], v);
    return ns;
}

fn appendObj(arena: std.mem.Allocator, list: []asmz.Object, n: usize, v: asmz.Object) ![]asmz.Object {
    const ns = try arena.alloc(asmz.Object, n + 1);
    @memcpy(ns[0..n], list[0..n]);
    ns[n] = v;
    return ns;
}

fn legacy(io: Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    const cmd = args[1];
    const paths = try arena.alloc([]const u8, args.len);
    var nsrc: usize = 0;
    var out_path: []const u8 = "";
    if (std.mem.eql(u8, cmd, "asm")) {
        if (args.len < 4) {
            usage();
            std.process.exit(2);
        }
        out_path = args[args.len - 1];
        var i: usize = 2;
        while (i + 1 < args.len) : (i += 1) {
            paths[nsrc] = args[i];
            nsrc += 1;
        }
    } else {
        var i: usize = 2;
        while (i < args.len) : (i += 1) {
            paths[nsrc] = args[i];
            nsrc += 1;
        }
    }
    if (nsrc == 0) {
        usage();
        std.process.exit(2);
    }

    if (std.mem.eql(u8, cmd, "pp")) {
        for (paths[0..nsrc]) |path| {
            const outbuf = allocPpOut(io, arena, path) orelse {
                diag("zsc", 0, "cannot read input or out of memory");
                std.process.exit(1);
            };
            var pp = pp_mod.Pp.init(io, arena, outbuf);
            const src = pp.run(path) orelse std.process.exit(1);
            Io.File.stdout().writeStreamingAll(io, src) catch {};
        }
        return;
    }
    if (!compileSources(io, arena, paths[0..nsrc], false)) std.process.exit(1);

    if (std.mem.eql(u8, cmd, "ir")) {
        var total_inst: usize = 0;
        for (g_prog.funcs[0..g_prog.nfuncs]) |f| total_inst += f.ninst;
        const buf = try arena.alloc(u8, @max(@as(usize, 4 << 20), total_inst * 80 + (1 << 20)));
        const text = ir.dump(&g_prog, buf);
        Io.File.stdout().writeStreamingAll(io, text) catch {};
        return;
    }
    if (std.mem.eql(u8, cmd, "interp")) {
        interp.setIo(io);
        const result = interp.run(&g_prog);
        if (interp.out_len > 0) {
            Io.File.stdout().writeStreamingAll(io, interp.out_buf[0..interp.out_len]) catch {};
        }
        const res = result catch |err| {
            std.debug.print("zsc: runtime error: {s} (steps={d})\n", .{ @errorName(err), interp.steps });
            std.process.exit(125);
        };
        const code: u32 = @bitCast(res);
        std.process.exit(@intCast(code & 0xff));
    }
    if (std.mem.eql(u8, cmd, "asm")) {
        var text: []const u8 = &.{};
        if (!emitAsm(arena, &g_prog, &text)) std.process.exit(1);
        if (!writeFile(io, out_path, text)) std.process.exit(2);
        return;
    }
    usage();
    std.process.exit(2);
}
// dbg
