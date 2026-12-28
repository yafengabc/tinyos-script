//! Stack-slot assignment for the rv32 backend.
//!
//! The emitter gives every value its own frame slot, which makes the frames of
//! larger functions grow into the kilobytes. Most of those values are
//! short-lived, though, so two values that are never live at the same point can
//! share a slot. This module computes that packing:
//!
//!   * live ranges come from a backward dataflow over the block CFG (`live_in`
//!     = use ∪ (live_out − def), `live_out` = ∪ live_in of the successors). The
//!     IR is single-assignment and has no phis, so this is exact;
//!   * an interference graph is built from the live sets (values live at a block
//!     entry all conflict) and from a per-block backward walk (a definition
//!     conflicts with everything the block still has to read);
//!   * greedy colouring over that graph packs the values into as few slots as
//!     possible.
//!
//! Only values that actually reach memory take part (`touched`): the rest never
//! occupy a slot, so they cannot conflict with anything.

const std = @import("std");
const ir = @import("../../ir/ir.zig");

/// Whether values that live across block boundaries take part in the packing.
/// Their ranges need the CFG dataflow, and getting that wrong is a silent
/// miscompile, so this is a switch rather than a hard-coded choice.
const pack_across_blocks = true;

pub const Plan = struct {
    /// Colour of each value; `ncolors` means "no slot" (the value never reaches
    /// memory, it lives only in registers).
    color: []u32,
    ncolors: u32,
};

fn setBit(s: []u64, i: usize) void {
    s[i >> 6] |= @as(u64, 1) << @intCast(i & 63);
}

fn clearBit(s: []u64, i: usize) void {
    s[i >> 6] &= ~(@as(u64, 1) << @intCast(i & 63));
}

fn hasBit(s: []const u64, i: usize) bool {
    return (s[i >> 6] >> @intCast(i & 63)) & 1 != 0;
}

/// `dst |= src`, returns whether anything changed.
fn orInto(dst: []u64, src: []const u64) bool {
    var changed = false;
    for (dst, src) |*d, s| {
        const n = d.* | s;
        if (n != d.*) {
            d.* = n;
            changed = true;
        }
    }
    return changed;
}

/// `dst &= ~src`, returns whether anything changed.
fn andNotInto(dst: []u64, src: []const u64) bool {
    var changed = false;
    for (dst, src) |*d, s| {
        const n = d.* & ~s;
        if (n != d.*) {
            d.* = n;
            changed = true;
        }
    }
    return changed;
}

pub fn build(alloc: std.mem.Allocator, f: *const ir.Function, touched: []const bool) !Plan {
    const nv = if (f.nvals == 0) 1 else f.nvals;
    const nb = if (f.nblocks == 0) 1 else f.nblocks;
    const color = try alloc.alloc(u32, nv);
    @memset(color, nv);

    // Compact the values that are candidates for a slot into `idx`, so the
    // bitsets are as small as the problem actually is.
    const idx = try alloc.alloc(u32, nv);
    @memset(idx, ir.NO_VAL);
    // A value is *local* when all of its reads sit in the block that defines it;
    // those are the ones the packing merges, because their lifetime never
    // crosses a control transfer.
    const local = try alloc.alloc(bool, nv);
    @memset(local, false);
    {
        const def_blk = try alloc.alloc(u32, nv);
        @memset(def_blk, ir.NO_BLOCK);
        const escaped = try alloc.alloc(bool, nv);
        @memset(escaped, false);
        var b2: u32 = 0;
        while (b2 < nb) : (b2 += 1) {
            var ii = f.blocks[b2].first;
            while (ii != ir.NO_INST and ii < f.ninst) {
                const ins = f.insts[ii];
                if (ins.dst != ir.NO_VAL and ins.dst < nv) def_blk[ins.dst] = b2;
                markReads(&ins, b2, def_blk, escaped, nv);
                ii = ins.next;
            }
        }
        for (local, 0..) |*l, v| l.* = touched[v] and def_blk[v] != ir.NO_BLOCK and (!escaped[v] or pack_across_blocks);
    }
    const orig = try alloc.alloc(u32, nv);
    var nlive: usize = 0;
    for (local, 0..) |l, v| {
        if (!l or v >= nv) continue;
        idx[v] = @intCast(nlive);
        orig[nlive] = @intCast(v);
        nlive += 1;
    }
    if (nlive == 0) {
        // Nothing to pack; still hand out one slot per touched value.
        var c: u32 = 0;
        for (touched, 0..) |t, v| {
            if (!t) continue;
            color[v] = c;
            c += 1;
        }
        return .{ .color = color, .ncolors = c };
    }

    const nw = (nlive + 63) / 64;
    const use = try alloc.alloc(u64, nb * nw);
    const def = try alloc.alloc(u64, nb * nw);
    const lin = try alloc.alloc(u64, nb * nw);
    const lout = try alloc.alloc(u64, nb * nw);
    @memset(use, 0);
    @memset(def, 0);
    @memset(lin, 0);
    @memset(lout, 0);

    // Block-local use/def sets. `use` is "read before written in this block",
    // which is exactly what the dataflow needs as its boundary condition.
    var bi: u32 = 0;
    while (bi < nb) : (bi += 1) {
        const uw = use[bi * nw ..][0..nw];
        const dw = def[bi * nw ..][0..nw];
        var ii = f.blocks[bi].first;
        while (ii != ir.NO_INST and ii < f.ninst) {
            const ins = f.insts[ii];
            if (ins.dst != ir.NO_VAL and ins.dst < nv and idx[ins.dst] != ir.NO_VAL) {
                setBit(dw, idx[ins.dst]);
            }
            useOperands(&ins, uw, dw, idx);
            ii = ins.next;
        }
    }

    // Backward dataflow to a fixed point. Blocks are tiny, and the sets are
    // over values, so a plain round-robin iteration converges quickly.
    var changed = true;
    var rounds: u32 = 0;
    while (changed and rounds < 64) : (rounds += 1) {
        changed = false;
        bi = nb;
        while (bi > 0) {
            bi -= 1;
            const outw = lout[bi * nw ..][0..nw];
            @memset(outw, 0);
            const last = f.blocks[bi].last;
            if (last != ir.NO_INST and last < f.ninst) {
                const term = f.insts[last];
                switch (term.op) {
                    .br => {
                        if (term.target < nb) _ = orInto(outw, lin[term.target * nw ..][0..nw]);
                    },
                    .brcond => {
                        if (term.target < nb) _ = orInto(outw, lin[term.target * nw ..][0..nw]);
                        if (term.target2 < nb) _ = orInto(outw, lin[term.target2 * nw ..][0..nw]);
                    },
                    else => {},
                }
            }
            const inw = lin[bi * nw ..][0..nw];
            const next = try alloc.dupe(u64, outw);
            defer alloc.free(next);
            _ = andNotInto(next, def[bi * nw ..][0..nw]);
            if (orInto(next, use[bi * nw ..][0..nw])) {}
            if (!std.mem.eql(u64, next, inw)) {
                @memcpy(inw, next);
                changed = true;
            }
        }
    }

    // Interference: a bit matrix over the compacted value ids.
    const nbw = nw; // one row per value, same word count
    const conf = try alloc.alloc(u64, nlive * nbw);
    @memset(conf, 0);

    // (1) everything live at a block entry is live together.
    bi = 0;
    while (bi < nb) : (bi += 1) {
        const inw = lin[bi * nw ..][0..nw];
        var i: usize = 0;
        while (i < nlive) : (i += 1) {
            if (!hasBit(inw, i)) continue;
            var j: usize = i + 1;
            while (j < nlive) : (j += 1) {
                if (!hasBit(inw, j)) continue;
                setBit(conf[i * nbw ..][0..nbw], j);
                setBit(conf[j * nbw ..][0..nbw], i);
            }
        }
    }

    // (2) inside a block: a definition conflicts with whatever the block still
    // has to read, and the reads themselves are live from their use backwards.
    const live = try alloc.alloc(u64, nw);
    const order = try alloc.alloc(u32, f.ninst);
    bi = 0;
    while (bi < nb) : (bi += 1) {
        @memcpy(live, lout[bi * nw ..][0..nw]);
        var n: usize = 0;
        var ii = f.blocks[bi].first;
        while (ii != ir.NO_INST and ii < f.ninst) {
            order[n] = ii;
            n += 1;
            ii = f.insts[ii].next;
        }
        while (n > 0) {
            n -= 1;
            const ins = f.insts[order[n]];
            if (ins.dst != ir.NO_VAL and ins.dst < nv and idx[ins.dst] != ir.NO_VAL) {
                const d = idx[ins.dst];
                var j: usize = 0;
                while (j < nlive) : (j += 1) {
                    if (j == d or !hasBit(live, j)) continue;
                    setBit(conf[d * nbw ..][0..nbw], j);
                    setBit(conf[j * nbw ..][0..nbw], d);
                }
                clearBit(live, d);
            }
            addOperands(&ins, live, idx);
        }
    }

    // Greedy colouring, densest values first — the usual order for a graph
    // that comes out of a register allocator.
    const deg = try alloc.alloc(u32, nlive);
    for (deg) |*d| d.* = 0;
    var i: usize = 0;
    while (i < nlive) : (i += 1) {
        var c: u32 = 0;
        for (conf[i * nbw ..][0..nbw]) |wd| c += @popCount(wd);
        deg[i] = c;
    }
    const seq = try alloc.alloc(u32, nlive);
    for (seq, 0..) |*s, k| s.* = @intCast(k);
    // Insertion sort, descending by degree: stable, allocation free, and these
    // graphs are small.
    var k: usize = 1;
    while (k < nlive) : (k += 1) {
        const v = seq[k];
        var j = k;
        while (j > 0 and deg[seq[j - 1]] < deg[v]) : (j -= 1) seq[j] = seq[j - 1];
        seq[j] = v;
    }

    const taken = try alloc.alloc(bool, nlive);
    @memset(taken, false);
    const marks = try alloc.alloc(u32, nlive);
    var ncolors: u32 = 0;
    for (seq) |v| {
        var nm: usize = 0;
        const row = conf[v * nbw ..][0..nbw];
        var wi: usize = 0;
        while (wi < nbw) : (wi += 1) {
            var wd = row[wi];
            while (wd != 0) {
                const b: u6 = @intCast(@ctz(wd));
                wd &= wd - 1;
                const nb_i = wi * 64 + @as(usize, b);
                if (nb_i >= nlive) continue;
                const c = color[orig[nb_i]];
                if (c >= nlive or taken[c]) continue;
                taken[c] = true;
                marks[nm] = c;
                nm += 1;
            }
        }
        var c: u32 = 0;
        while (c < nlive and taken[c]) c += 1;
        color[orig[v]] = c;
        ncolors = @max(ncolors, c + 1);
        for (marks[0..nm]) |m| taken[m] = false;
    }

    // Values that live across block boundaries do not take part in the packing
    // (their liveness has to span the CFG); they simply get a slot each.
    var total: u32 = ncolors;
    for (local, 0..) |l, v| {
        if (pack_across_blocks or l or !touched[v]) continue;
        color[v] = total;
        total += 1;
    }
    return .{ .color = color, .ncolors = total };
}

/// Flag every read of a value that happens outside its defining block.
fn markReads(ins: *const ir.Inst, blk: u32, def_blk: []const u32, escaped: []bool, nv: u32) void {
    const ops = [_]u32{ ins.a, ins.b };
    for (ops) |v| {
        if (v == ir.NO_VAL or v >= nv) continue;
        if (def_blk[v] != blk) escaped[v] = true;
    }
    for (ins.args[0..ins.nargs]) |v| {
        if (v == ir.NO_VAL or v >= nv) continue;
        if (def_blk[v] != blk) escaped[v] = true;
    }
}

fn useOperands(ins: *const ir.Inst, uw: []u64, dw: []const u64, idx: []const u32) void {
    if (ins.a != ir.NO_VAL and ins.a < idx.len and idx[ins.a] != ir.NO_VAL and !hasBit(dw, idx[ins.a])) {
        setBit(uw, idx[ins.a]);
    }
    if (ins.b != ir.NO_VAL and ins.b < idx.len and idx[ins.b] != ir.NO_VAL and !hasBit(dw, idx[ins.b])) {
        setBit(uw, idx[ins.b]);
    }
    for (ins.args[0..ins.nargs]) |a| {
        if (a != ir.NO_VAL and a < idx.len and idx[a] != ir.NO_VAL and !hasBit(dw, idx[a])) {
            setBit(uw, idx[a]);
        }
    }
}

fn addOperands(ins: *const ir.Inst, live: []u64, idx: []const u32) void {
    if (ins.a != ir.NO_VAL and ins.a < idx.len and idx[ins.a] != ir.NO_VAL) setBit(live, idx[ins.a]);
    if (ins.b != ir.NO_VAL and ins.b < idx.len and idx[ins.b] != ir.NO_VAL) setBit(live, idx[ins.b]);
    for (ins.args[0..ins.nargs]) |a| {
        if (a != ir.NO_VAL and a < idx.len and idx[a] != ir.NO_VAL) setBit(live, idx[a]);
    }
}
