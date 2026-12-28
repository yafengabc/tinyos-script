//! RV32IMC backend for TinyOS (ESP32-C3).
//!
//! Unlike x86, the rv32 backend does not go through an assembly text round
//! trip: `codegen.zig` emits machine code directly (one pass, local branches
//! patched at the end of each function) and the ELF32 object is written from
//! those bytes.  Selecting the target also pins the front-end pointer width to
//! 32 bits (`driver.setTargetWidths`), so the IR handed here is already ilp32.

const std = @import("std");
const iface = @import("iface.zig");
const ir = @import("../ir/ir.zig");
const om = @import("../obj/module.zig");
const codegen = @import("rv32/codegen.zig");

pub const backend: iface.Backend = .{
    .target = .rv32_tinyos,
    .emitText = emitText,
    .assemble = assemble,
};

/// `-c` for rv32: IR -> ELF32 relocatable object.
pub fn objectBytes(alloc: std.mem.Allocator, name: []const u8, prog: *const ir.Program) ?[]const u8 {
    return codegen.build(alloc, name, prog) catch null;
}

fn emitText(prog: *const ir.Program, buf: []u8) iface.EmitResult {
    _ = prog;
    _ = buf;
    std.debug.print("zsc: rv32: -S is not available (the backend emits machine code directly); use -c\n", .{});
    return .{ .text = &.{}, .ok = false };
}

fn assemble(alloc: std.mem.Allocator, name: []const u8, text: []const u8, out: *om.Object) bool {
    _ = alloc;
    _ = name;
    _ = text;
    _ = out;
    std.debug.print("zsc: rv32: assembly text assembly is not supported; use -c\n", .{});
    return false;
}
