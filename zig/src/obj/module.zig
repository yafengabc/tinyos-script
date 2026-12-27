//! Target-neutral relocatable object model.
//!
//! A backend encoder (e.g. `backend/x86/asm.zig`) fills this in; the object
//! writers and the linker (`obj/coff.zig`, `obj/pe.zig`) consume it.  Both ends
//! therefore depend only on this file, not on each other — which is what lets
//! a second backend reuse the same writers once its section/symbol model fits.
//!
//! Layout assumed here: at most one `.text` and one `.data` section per object
//! (fine for the single-section-per-kind outputs zsc produces today; a future
//! backend needing more sections would extend `Sec` to a section table).

const std = @import("std");
const pool = @import("../util/pool.zig");

pub const Sec = enum(u8) { text, data };
pub const RelKind = enum(u8) { rel32, abs64 };
pub const SymKind = enum(u8) { undef, text, data };

pub const Sym = struct {
    name: []const u8,
    kind: SymKind = .undef,
    off: u32 = 0,
    global: bool = false,
};

pub const Rel = struct {
    sec: Sec,
    off: u32,
    kind: RelKind,
    sym: u32,
    addend: i64 = 0,
};

pub const Object = struct {
    name: []const u8 = "",
    text: []u8 = &.{},
    ntext: usize = 0,
    data: []u8 = &.{},
    ndata: usize = 0,
    syms: []Sym = &.{},
    nsyms: usize = 0,
    rels: []Rel = &.{},
    nrels: usize = 0,

    pub fn addSym(self: *Object, alloc: std.mem.Allocator, s: Sym) ?u32 {
        if (!pool.ensure(Sym, alloc, &self.syms, self.nsyms, self.nsyms + 1)) return null;
        self.syms[self.nsyms] = s;
        self.nsyms += 1;
        return @intCast(self.nsyms - 1);
    }

    pub fn findSym(self: *Object, name: []const u8) ?u32 {
        var i: u32 = 0;
        while (i < self.nsyms) : (i += 1) {
            if (std.mem.eql(u8, self.syms[i].name, name)) return i;
        }
        return null;
    }

    pub fn addRel(self: *Object, alloc: std.mem.Allocator, r: Rel) bool {
        if (!pool.ensure(Rel, alloc, &self.rels, self.nrels, self.nrels + 1)) return false;
        self.rels[self.nrels] = r;
        self.nrels += 1;
        return true;
    }
};
