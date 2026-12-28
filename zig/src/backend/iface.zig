//! Backend interface: the only surface the driver is allowed to see.
//!
//! A backend turns one `ir.Program` into one relocatable `obj.module.Object`.
//! Everything ISA-specific (register assignment, instruction selection, text
//! peepholes, the assembler) lives behind this interface; everything format
//! specific (COFF, PE) lives in `obj/` and only sees `obj/module.zig` types.
//!
//! Adding a target:
//!   1. `backend/<isa>/` — codegen + assembler (+ peephole) for that ISA
//!   2. `backend/<isa>.zig` — a `pub const backend: Backend` adapter
//!   3. `iface.zig` — a `Target` variant + its `name()`
//!   4. `mod.zig`   — one line in `get()`
//!   5. `obj/` — a writer if the object format is new (ELF, Mach-O, ...)

const std = @import("std");
const ir = @import("../ir/ir.zig");
const om = @import("../obj/module.zig");

pub const Target = enum {
    /// x86-64 SysV-flavoured code, Windows COFF/PE object format.  The host
    /// test bed, not a deployment target.
    x86_64_windows,
    /// RV32IMC for TinyOS on ESP32-C3.  The real target; x86 exists only so
    /// the front end has something cheap to be tested against.
    rv32_tinyos,

    pub fn name(self: Target) []const u8 {
        return switch (self) {
            .x86_64_windows => "x86_64-windows",
            .rv32_tinyos => "rv32-tinyos",
        };
    }

    /// Pointer width of this target's C ABI, in bits.  Applied once per
    /// compile; the parser, the IR and the interpreter read `target.ptr_bits`.
    pub fn ptrBits(self: Target) u8 {
        return switch (self) {
            .x86_64_windows => 64,
            .rv32_tinyos => 32,
        };
    }
};

pub fn parseTarget(s: []const u8) ?Target {
    if (std.mem.eql(u8, s, "x86_64-windows")) return .x86_64_windows;
    if (std.mem.eql(u8, s, "rv32") or std.mem.eql(u8, s, "rv32-tinyos")) return .rv32_tinyos;
    return null;
}

pub const EmitResult = struct { text: []const u8, ok: bool };

pub const Backend = struct {
    target: Target,

    /// IR -> assembly text.  Used by `-S` and as the input of `assemble`.
    emitText: *const fn (prog: *const ir.Program, buf: []u8) EmitResult,

    /// Assembly text -> relocatable object (any text peephole stage runs here).
    assemble: *const fn (
        alloc: std.mem.Allocator,
        name: []const u8,
        text: []const u8,
        out: *om.Object,
    ) bool,

    /// Optional hook just before the image is emitted: the backend may
    /// specialize code or runtime for the final image (e.g. pick the reduced
    /// printf when no foreign object can call into it).  `foreign_objects` is
    /// true when the link includes objects the backend did not produce.
    prepareLink: ?*const fn (prog: *const ir.Program, foreign_objects: bool) void = null,
};
