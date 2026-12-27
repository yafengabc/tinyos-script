//! x86-64 backend adapter: binds the IR↔asm emitter, the text peephole stage
//! and the assembler into one `iface.Backend`.

const std = @import("std");
const ir = @import("../ir/ir.zig");
const om = @import("../obj/module.zig");
const iface = @import("iface.zig");
const codegen = @import("x86/codegen.zig");
const asmz = @import("x86/asm.zig");
const fmtfold = @import("../ir/pass/fmtfold.zig");

fn emitText(prog: *const ir.Program, buf: []u8) iface.EmitResult {
    const r = codegen.emitProgram(prog, buf);
    return .{ .text = r.text, .ok = r.ok };
}

fn assemble(alloc: std.mem.Allocator, name: []const u8, text: []const u8, out: *om.Object) bool {
    var a = asmz.Asm.init(alloc);
    if (!a.assemble(name, text)) {
        if (a.err_note.len != 0)
            std.debug.print("zsc: {s}:{d}: assembler: {s} [{s}]\n", .{ name, a.err_line, a.err_msg, a.err_note })
        else
            std.debug.print("zsc: {s}:{d}: assembler: {s}\n", .{ name, a.err_line, a.err_msg });
        return false;
    }
    out.* = a.obj;
    return true;
}

/// One printf core for the whole image: the reduced one only when every format
/// literal here stays inside its subset and no object file (whose `printf`
/// calls we cannot see) is linked in alongside.
fn prepareLink(prog: *const ir.Program, foreign_objects: bool) void {
    codegen.fmt_simple = !foreign_objects and !fmtfold.simple_disabled and fmtfold.simpleOk(prog);
}

pub const backend: iface.Backend = .{
    .target = .x86_64_windows,
    .emitText = emitText,
    .assemble = assemble,
    .prepareLink = prepareLink,
};

/// Debug knobs owned by this backend; the CLI sets them directly.
pub const flags = codegen;
pub const asm_flags = asmz;
