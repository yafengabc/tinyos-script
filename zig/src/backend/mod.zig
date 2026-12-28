//! Backend registry: `Target` -> `Backend`.

const iface = @import("iface.zig");

pub const Target = iface.Target;
pub const Backend = iface.Backend;
pub const EmitResult = iface.EmitResult;
pub const parseTarget = iface.parseTarget;

pub fn get(t: Target) *const Backend {
    return switch (t) {
        .x86_64_windows => &@import("x86.zig").backend,
        .rv32_tinyos => &@import("rv32.zig").backend,
    };
}
