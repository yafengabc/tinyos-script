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
const tg = @import("target.zig");
const ir = @import("ir/ir.zig");const dom = @import("ir/dom.zig");
const lower_mod = @import("ir/lower.zig");
const interp = @import("ir/interp.zig");
const x64 = @import("backend/x86/codegen.zig");
const peep = @import("backend/x86/peep.zig");
const licm = @import("ir/pass/licm.zig");
const mem2reg = @import("ir/pass/mem2reg.zig");
const reassoc = @import("ir/pass/reassoc.zig");
const fwd = @import("ir/pass/fwd.zig");
const cse = @import("ir/pass/cse.zig");
const memfwd = @import("ir/pass/memfwd.zig");
const thread = @import("ir/pass/thread.zig");
const fold = @import("ir/pass/fold.zig");
const fmtfold = @import("ir/pass/fmtfold.zig");
const inl = @import("ir/pass/inl.zig");
const asmz = @import("backend/x86/asm.zig");
const backend = @import("backend/mod.zig");
const rv32_codegen = @import("backend/rv32/codegen.zig");
const rv32_regalloc = @import("backend/rv32/regalloc.zig");
const driver = @import("driver.zig");
const opt = @import("opt.zig");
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
        \\  -O0 -O1 -O2 -Os -Oz   optimization level (default -O2)
        \\  --version       print version
        \\  -h, --help      this help
        \\  files: *.c source, *.o/*.obj objects (link mode)
        \\legacy:
        \\  zsc pp|ir|interp|asm ...
        \\
    , .{});
}

const diag = driver.diag;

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
        std.mem.eql(u8, cmd, "cfg") or
        std.mem.eql(u8, cmd, "interp") or std.mem.eql(u8, cmd, "asm"))
    {
        return legacy(io, arena, args);
    }

    // ---- compiler-style driver ----------------------------------------
    // Levels come first: an explicit `--no-*` later in the argv must be able to
    // override whatever the level set (see opt.zig).
    opt.apply(opt.prescan(args));

    var sources: []const []const u8 = &.{};
    var objects: []const []const u8 = &.{};
    var nsrc: usize = 0;
    var nobj: usize = 0;
    var out_path: []const u8 = "";
    var do_compile = false;
    var do_asm = false;
    var dump_asm: []const u8 = "";
    var do_pp = false;
    // `-I` search directories for #include; C sources are limited to a few
    // hundred translation units, so a fixed table is plenty.
    var incdirs_buf: [64][]const u8 = undefined;
    var ninc: usize = 0;
    // `-D NAME[=VALUE]` becomes a `#define` line fed to the preprocessor.
    var defs_buf: [64][]const u8 = undefined;
    var ndef: usize = 0;

    const addDefine = struct {
        fn call(alloc: std.mem.Allocator, buf: *[64][]const u8, n: *usize, spec: []const u8) void {
            if (spec.len == 0 or n.* >= buf.len) return;
            const eq = std.mem.indexOfScalar(u8, spec, '=');
            const line = if (eq) |p|
                std.fmt.allocPrint(alloc, "#define {s} {s}", .{ spec[0..p], spec[p + 1 ..] }) catch return
            else
                std.fmt.allocPrint(alloc, "#define {s} 1", .{spec}) catch return;
            buf[n.*] = line;
            n.* += 1;
        }
    }.call;

    const addIncDir = struct {
        fn call(buf: *[64][]const u8, n: *usize, dir: []const u8) void {
            if (dir.len == 0) return;
            if (n.* >= buf.len) return;
            buf[n.*] = dir;
            n.* += 1;
        }
    }.call;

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
        } else if (std.mem.eql(u8, a, "-I")) {
            i += 1;
            if (i >= args.len) {
                diag("zsc", 0, "missing argument after -I");
                std.process.exit(2);
            }
            addIncDir(&incdirs_buf, &ninc, args[i]);
        } else if (std.mem.startsWith(u8, a, "-I") and a.len > 2) {
            addIncDir(&incdirs_buf, &ninc, a[2..]);
        } else if (std.mem.eql(u8, a, "-D")) {
            i += 1;
            if (i >= args.len) {
                diag("zsc", 0, "missing argument after -D");
                std.process.exit(2);
            }
            addDefine(arena, &defs_buf, &ndef, args[i]);
        } else if (std.mem.startsWith(u8, a, "-D") and a.len > 2) {
            addDefine(arena, &defs_buf, &ndef, a[2..]);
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
        } else if (std.mem.eql(u8, a, "--no-mem2reg")) {
            mem2reg.disabled = true;
        } else if (std.mem.eql(u8, a, "--mem2reg-full")) {
            // Full SSA promotion: phis plus critical-edge splitting. It is off
            // by default because the rv32 allocator still spills phi values
            // into fresh slots, which costs more than the loads it removes.
            mem2reg.local_only = false;
        } else if (std.mem.eql(u8, a, "--no-reassoc")) {
            reassoc.disabled = true;
        } else if (std.mem.eql(u8, a, "--no-layout")) {
            x64.no_layout = true;
        } else if (std.mem.eql(u8, a, "--no-gaddr-fold")) {
            x64.no_gaddr_fold = true;
        } else if (std.mem.eql(u8, a, "--trace-strings")) {
            lower_mod.trace_strings = true;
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
        } else if (std.mem.eql(u8, a, "--no-memfwd")) {
            memfwd.disabled = true;
        } else if (std.mem.eql(u8, a, "--no-thread")) {
            thread.disabled = true;
        } else if (std.mem.eql(u8, a, "--no-fold")) {
            fold.disabled = true;
        } else if (std.mem.eql(u8, a, "--no-cse")) {
            cse.disabled = true;
        } else if (std.mem.eql(u8, a, "--regalloc-trace")) {
            rv32_regalloc.verbose = true;
        } else if (std.mem.eql(u8, a, "--no-regalloc")) {
            rv32_codegen.regalloc_on = false;
            std.debug.print("zsc: rv32 register allocation off\n", .{});
        } else if (std.mem.eql(u8, a, "--no-cse-loads")) {
            cse.no_loads = true;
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
        } else if (std.mem.eql(u8, a, "--i64-narrow")) {
            tg.narrow_i64 = true;
        } else if (std.mem.eql(u8, a, "--no-inl")) {
            inl.disabled = true;        } else if (std.mem.eql(u8, a, "--no-inl-prune")) {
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
        } else if (std.mem.eql(u8, a, "--peep-no-cmp0")) {
            peep.no_cmp0 = true;
        } else if (std.mem.eql(u8, a, "--peep-dse-lea")) {
            peep.dse_lea_on = true;
            peep.no_dse_lea = false;
        } else if (std.mem.eql(u8, a, "--peep-no-dse-lea")) {
            peep.no_dse_lea = true;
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
        } else if (opt.parse(a) != null) {
            // Already applied in the pre-scan above.
        } else if (std.mem.eql(u8, a, "-g") or std.mem.eql(u8, a, "-Wall") or
            std.mem.eql(u8, a, "-w"))
        {
            // accepted, no effect
        } else if (a.len > 1 and a[0] == '-') {
            std.debug.print("zsc: unknown option '{s}'\n", .{a});
            std.process.exit(2);
        } else if (driver.isObjectPath(a)) {
            objects = try driver.appendSlice(arena, objects, nobj, a);
            nobj += 1;
        } else {
            sources = try driver.appendSlice(arena, sources, nsrc, a);
            nsrc += 1;
        }
    }

    const dctx = driver.Ctx{ .io = io, .arena = arena, .target = target, .incdirs = incdirs_buf[0..ninc], .prelude = defs_buf[0..ndef] };
    driver.setTargetWidths(target);

    if (do_pp) {
        for (sources[0..nsrc]) |path| {
            const outbuf = driver.allocPpOut(dctx, path) orelse {
                diag("zsc", 0, "cannot read input or out of memory");
                std.process.exit(1);
            };
            var pp = pp_mod.Pp.init(io, arena, outbuf);
            pp.incdirs = dctx.incdirs;
            pp.ptr_bits = target.ptrBits();
            const src = pp.run(path) orelse std.process.exit(1);
            Io.File.stdout().writeStreamingAll(io, src) catch {};
        }
        return;
    }

    if (do_asm) {
        var asm_all: []u8 = &.{};
        var alen: usize = 0;
        for (sources[0..nsrc]) |path| {
            if (!driver.compileSource(dctx, &g_prog, path)) std.process.exit(1);
            var text: []const u8 = &.{};
            if (!driver.emitAsm(dctx, &g_prog, &text)) std.process.exit(1);
            asm_all = try driver.appendBytes(arena, asm_all, alen, text);
            alen += text.len;
        }
        const dst = if (out_path.len > 0) out_path else "a.s";
        if (!driver.writeFile(dctx, dst, asm_all[0..alen])) std.process.exit(1);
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
            if (!driver.compileSource(dctx, &g_prog, path)) std.process.exit(1);
            const obj_bytes = driver.objectBytes(dctx, &g_prog, path) orelse {
                diag("zsc", 0, "object emission failed");
                std.process.exit(1);
            };
            const dst = if (out_path.len > 0) out_path else driver.objectNameFor(dctx, path);
            if (!driver.writeFile(dctx, dst, obj_bytes)) std.process.exit(1);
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
        if (!driver.compileInto(dctx, &g_prog, sources[0..nsrc], true, true)) std.process.exit(1);
        if (dump_asm.len > 0) {
            var dt: []const u8 = &.{};
            if (!driver.emitAsm(dctx, &g_prog, &dt)) std.process.exit(1);
            _ = driver.writeFile(dctx, dump_asm, dt);
        }
    }
    for (objects[0..nobj]) |path| {
        const bytes = driver.readFile(dctx, path) orelse std.process.exit(1);
        const obj = coff.read(arena, bytes, path) catch |err| {
            std.debug.print("zsc: '{s}': bad object file ({s})\n", .{ path, @errorName(err) });
            std.process.exit(1);
        };
        objs = try driver.appendObj(arena, objs, n, obj);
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
    const prog: ?*const ir.Program = if (nsrc > 0) &g_prog else null;
    const prog_name: []const u8 = if (nsrc > 0) sources[0] else "";
    if (!driver.link(dctx, prog, prog_name, objs[0..n], dst)) std.process.exit(1);
}

fn legacy(io: Io, arena: std.mem.Allocator, args: []const []const u8) !void {
    const cmd = args[1];
    const paths = try arena.alloc([]const u8, args.len);
    var nsrc: usize = 0;
    var out_path: []const u8 = "";
    // The debug subcommands share the driver's `-I`/`--target=` spelling so a
    // rv32 translation unit can be dumped with exactly the same flags as `-c`.
    var incdirs_buf: [64][]const u8 = undefined;
    var ninc: usize = 0;
    var defs_buf: [64][]const u8 = undefined;
    var ndef: usize = 0;
    var first_src: usize = 2;
    var k: usize = 2;
    while (k < args.len) : (k += 1) {
        const a = args[k];
        if (std.mem.eql(u8, a, "-I")) {
            if (k + 1 < args.len) {
                k += 1;
                if (ninc < incdirs_buf.len) {
                    incdirs_buf[ninc] = args[k];
                    ninc += 1;
                }
            }
            continue;
        }
        if (std.mem.startsWith(u8, a, "-I") and a.len > 2) {
            if (ninc < incdirs_buf.len) {
                incdirs_buf[ninc] = a[2..];
                ninc += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, a, "-D")) {
            if (k + 1 < args.len) {
                k += 1;
                if (ndef < defs_buf.len and args[k].len > 0) {
                    defs_buf[ndef] = std.fmt.allocPrint(arena, "#define {s}", .{args[k]}) catch continue;
                    ndef += 1;
                }
            }
            continue;
        }
        if (std.mem.startsWith(u8, a, "-D") and a.len > 2) {
            if (ndef < defs_buf.len) {
                defs_buf[ndef] = std.fmt.allocPrint(arena, "#define {s}", .{a[2..]}) catch continue;
                ndef += 1;
            }
            continue;
        }
        if (std.mem.eql(u8, a, "--i64-narrow")) {
            tg.narrow_i64 = true;
            continue;
        }
        if (std.mem.startsWith(u8, a, "--target=")) {
            const want = a["--target=".len..];
            target = backend.parseTarget(want) orelse {
                std.debug.print("zsc: unsupported target '{s}'\n", .{want});
                std.process.exit(2);
            };
            continue;
        }
        break;
    }
    first_src = k;
    const dctx = driver.Ctx{ .io = io, .arena = arena, .target = target, .incdirs = incdirs_buf[0..ninc], .prelude = defs_buf[0..ndef] };
    driver.setTargetWidths(target);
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
        var i: usize = first_src;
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
            const outbuf = driver.allocPpOut(dctx, path) orelse {
                diag("zsc", 0, "cannot read input or out of memory");
                std.process.exit(1);
            };
            var pp = pp_mod.Pp.init(io, arena, outbuf);
            pp.incdirs = dctx.incdirs;
            pp.ptr_bits = target.ptrBits();
            const src = pp.run(path) orelse std.process.exit(1);
            Io.File.stdout().writeStreamingAll(io, src) catch {};
        }
        return;
    }
    if (!driver.compileInto(dctx, &g_prog, paths[0..nsrc], true, false)) std.process.exit(1);

    if (std.mem.eql(u8, cmd, "ir")) {
        var total_inst: usize = 0;
        for (g_prog.funcs[0..g_prog.nfuncs]) |f| total_inst += f.ninst;
        const buf = try arena.alloc(u8, @max(@as(usize, 4 << 20), total_inst * 80 + (1 << 20)));
        const text = ir.dump(&g_prog, buf);
        Io.File.stdout().writeStreamingAll(io, text) catch {};
        return;
    }
    if (std.mem.eql(u8, cmd, "cfg")) {
        var total_inst: usize = 0;
        for (g_prog.funcs[0..g_prog.nfuncs]) |f| total_inst += f.ninst;
        const buf = try arena.alloc(u8, @max(@as(usize, 8 << 20), total_inst * 160 + (1 << 20)));
        const text = dom.dumpCfg(&g_prog, buf);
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
        if (!driver.emitAsm(dctx, &g_prog, &text)) std.process.exit(1);
        if (!driver.writeFile(dctx, out_path, text)) std.process.exit(2);
        return;
    }
    usage();
    std.process.exit(2);
}
// dbg

