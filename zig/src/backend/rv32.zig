//! RV32IMC backend for TinyOS (ESP32-C3).
//!
//! State: the encoder (`enc.zig`) and the ELF32 writer (`obj/elf32.zig`) are
//! done and tested; codegen is not written yet, so this adapter reports a
//! clear failure instead of emitting something that would silently miscompile.
//! Selection of the target also pins the front-end pointer width to 32 bits
//! (`driver.setTargetWidths`), so the IR handed to codegen will already be
//! ilp32.

const std = @import("std");
const iface = @import("iface.zig");
const ir = @import("../ir/ir.zig");
const om = @import("../obj/module.zig");

pub const backend: iface.Backend = .{
    .target = .rv32_tinyos,
    .emitText = emitText,
    .assemble = assemble,
};

fn emitText(prog: *const ir.Program, buf: []u8) iface.EmitResult {
    _ = prog;
    _ = buf;
    std.debug.print("zsc: rv32: codegen not implemented yet (target wired, pointer width 32)\n", .{});
    return .{ .text = &.{}, .ok = false };
}

fn assemble(alloc: std.mem.Allocator, name: []const u8, text: []const u8, out: *om.Object) bool {
    _ = alloc;
    _ = name;
    _ = text;
    _ = out;
    std.debug.print("zsc: rv32: assembler not implemented yet\n", .{});
    return false;
}
