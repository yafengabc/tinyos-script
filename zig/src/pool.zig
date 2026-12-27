//! Arena-style slice growth helper: allocates a larger block and copies the
//! existing items. Never frees the old block, so with an arena allocator (or
//! non-freeing owner) any previously taken element pointers stay valid.

const std = @import("std");

pub fn grow(comptime T: type, alloc: std.mem.Allocator, old: []T, used: usize, min_cap: usize) ?[]T {
    var cap: usize = if (old.len == 0) @max(min_cap, 64) else old.len * 2;
    while (cap < min_cap) cap *= 2;
    const ns = alloc.alloc(T, cap) catch return null;
    if (used > 0) @memcpy(ns[0..used], old[0..used]);
    return ns;
}

pub fn ensure(comptime T: type, alloc: std.mem.Allocator, slice: *[]T, used: usize, need: usize) bool {
    if (slice.*.len >= need) return true;
    const target = @max(need, if (slice.*.len == 0) need else slice.*.len);
    const ns = grow(T, alloc, slice.*, used, target) orelse return false;
    slice.* = ns;
    return true;
}
