//! Optimization levels — `-O0 / -O1 / -O2 / -Os / -Oz`.
//!
//! Every knob in this compiler used to be a free-floating `pub var` that only a
//! `--no-*` flag could touch, so "what does a normal compile do" was defined by
//! whatever the defaults happened to be.  This file is now the single place
//! that answers it: one level sets every knob explicitly (nothing is left on a
//! default), and `main.zig` applies the level **before** parsing the rest of
//! the argv, so an explicit `--no-inl` etc. still overrides the level.
//!
//! `-O2` is the reference level: its knob values are exactly the defaults the
//! benchmarks in `bench/results.md` were measured with (§8.45), so `-O2`
//! output must stay byte-identical to those images.

const std = @import("std");

const codegen = @import("backend/x86/codegen.zig");
const peep = @import("backend/x86/peep.zig");
const inl = @import("ir/pass/inl.zig");
const fold = @import("ir/pass/fold.zig");
const fwd = @import("ir/pass/fwd.zig");
const cse = @import("ir/pass/cse.zig");
const memfwd = @import("ir/pass/memfwd.zig");
const thread = @import("ir/pass/thread.zig");
const reassoc = @import("ir/pass/reassoc.zig");
const fmtfold = @import("ir/pass/fmtfold.zig");
const licm = @import("ir/pass/licm.zig");

pub const Level = enum {
    O0,
    O1,
    O2,
    Os,
    Oz,

    pub fn name(l: Level) []const u8 {
        return switch (l) {
            .O0 => "-O0",
            .O1 => "-O1",
            .O2 => "-O2",
            .Os => "-Os",
            .Oz => "-Oz",
        };
    }
};

/// Active level.  Default matches what `zsc` did before levels existed.
pub var current: Level = .O2;

/// `-O0 -O1 -O -O2 -O3 -Os -Oz`; `-O` alone is `-O1` and `-O3` is `-O2`
/// (this backend has no extra passes to turn on beyond `-O2`).
pub fn parse(a: []const u8) ?Level {
    if (std.mem.eql(u8, a, "-O0")) return .O0;
    if (std.mem.eql(u8, a, "-O1") or std.mem.eql(u8, a, "-O")) return .O1;
    if (std.mem.eql(u8, a, "-O2") or std.mem.eql(u8, a, "-O3")) return .O2;
    if (std.mem.eql(u8, a, "-Os")) return .Os;
    if (std.mem.eql(u8, a, "-Oz")) return .Oz;
    return null;
}

/// Last level named on the command line wins (gcc-compatible).
pub fn prescan(args: []const []const u8) Level {
    var l: Level = .O2;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        if (parse(args[i])) |lv| l = lv;
    }
    return l;
}

pub fn apply(l: Level) void {
    current = l;

    // IR passes.  LICM stays off at every level: it is still opt-in (`--licm`)
    // until its audited cases graduate (see ir-opt-roadmap.md §9).
    inl.disabled = true;
    inl.max_insts = 24;
    inl.max_per_callee = 8;
    inl.max_per_func = 32;
    inl.prune_disabled = false;
    fold.disabled = false;
    fwd.disabled = false;
    fwd.noop_conv = true;
    thread.disabled = false;
    cse.disabled = false;
    cse.no_loads = false;
    memfwd.disabled = false;
    reassoc.disabled = false;
    fmtfold.disabled = false;
    fmtfold.simple_disabled = false;
    licm.disabled = true;
    licm.runtime_enabled = false;

    // Text-level peephole.
    peep.disabled = false;
    peep.no_drop = false;
    peep.no_move = false;
    peep.no_fold = false;
    peep.no_dse = false;
    peep.dse_lea_on = false;
    peep.no_dse_lea = true;
    peep.no_branch = false;

    // x86 codegen.
    codegen.no_align = true;
    codegen.align_loops = 5;
    codegen.align64 = false;
    codegen.rank_locals = true;
    codegen.local_prio = true;
    codegen.chaincmp = true;
    codegen.jumptable = false;
    codegen.no_rotate = false;
    codegen.pad_fn = 0;

    switch (l) {
        // No optimization at all: every pass off, no alignment padding, locals
        // in declaration order.  Fastest to compile, code is naive (and much
        // bigger) but must still pass the whole e2e suite.
        .O0 => {
            fold.disabled = true;
            fwd.disabled = true;
            memfwd.disabled = true;
            thread.disabled = true;
            cse.disabled = true;
            reassoc.disabled = true;
            fmtfold.disabled = true;
            peep.disabled = true;
            codegen.rank_locals = false;
            codegen.local_prio = false;
        },
        // Cheap, always-safe wins: store forwarding, reassociation, printf
        // folding, peephole.  No inlining.  Loop-head padding stays on: it costs
        // ~0.5 KB of image but b_loop-style hot loops lose 2x without it, so
        // turning it off belongs to the size levels (Os/Oz), not to O1.
        .O1 => {
            // New passes start on the size levels only: -O2 must stay
            // byte-identical to the §8.45 images.
            fold.disabled = true;
            codegen.no_align = false;
        },
        // Reference level == the §8.45 defaults: inlining on, loop heads
        // padded to 32 B.
        .O2 => {
            fold.disabled = true;
            inl.disabled = false;
            codegen.no_align = false;
        },
        // Size first: drop the alignment padding, inline only tiny callees.
        .Os => {
            inl.disabled = false;
            inl.max_insts = 12;
        },
        // Smallest: no inlining either (dead-code pruning still runs).
        .Oz => {},
    }
}
