//! CFG analyses the SSA work needs: predecessors/successors, reverse postorder,
//! the dominator tree (Cooper–Harvey–Kennedy) and dominator depth.
//!
//! This is the analysis layer LLVM puts in `DominatorTree`; `mem2reg` (phi
//! placement by dominance frontier) is built on top of it.

const std = @import("std");
const ir = @import("ir.zig");

pub const Cfg = struct {
    alloc: std.mem.Allocator,
    nblocks: u32,
    succs: [][]u32,
    preds: [][]u32,
    /// Blocks in reverse postorder; `rpo[0]` is the entry block.
    rpo: []u32,
    /// Block -> index in `rpo`, `ir.NO_BLOCK` when unreachable.
    rpo_num: []u32,
    /// Immediate dominator, `ir.NO_BLOCK` for the entry and unreachable blocks.
    idom: []u32,
    /// Dominator-tree depth, `ir.NO_BLOCK` when unreachable.
    depth: []u32,

    pub fn deinit(self: *Cfg) void {
        for (self.succs) |s| self.alloc.free(s);
        for (self.preds) |p| self.alloc.free(p);
        self.alloc.free(self.succs);
        self.alloc.free(self.preds);
        self.alloc.free(self.rpo);
        self.alloc.free(self.rpo_num);
        self.alloc.free(self.idom);
        self.alloc.free(self.depth);
    }

    /// `a` dominates `b` (reflexive).
    pub fn dominates(self: *const Cfg, a: u32, b: u32) bool {
        if (a == ir.NO_BLOCK or b == ir.NO_BLOCK) return false;
        if (a == b) return true;
        if (self.rpo_num[b] == ir.NO_BLOCK) return false;
        var x = b;
        while (x != ir.NO_BLOCK) {
            if (x == a) return true;
            const d = self.idom[x];
            if (d == x or d == ir.NO_BLOCK) return false;
            x = d;
        }
        return false;
    }

    fn num(self: *const Cfg, b: u32) u32 {
        return self.rpo_num[b];
    }

    fn intersect(self: *const Cfg, a0: u32, b0: u32) u32 {
        var a = a0;
        var b = b0;
        while (a != b) {
            while (self.num(a) > self.num(b)) a = self.idom[a];
            while (self.num(b) > self.num(a)) b = self.idom[b];
        }
        return a;
    }
};

/// Terminator successors of one block. `br` has one, `brcond` two, everything
/// else (ret/unreach) none.
fn termSuccs(out: *[2]u32, f: *const ir.Function, b: u32) usize {
    const last = f.blocks[b].last;
    if (last == ir.NO_INST) return 0;
    const ins = f.insts[last];
    switch (ins.op) {
        .br => {
            if (ins.target >= f.nblocks) return 0;
            out[0] = ins.target;
            return 1;
        },
        .brcond => {
            var n: usize = 0;
            if (ins.target < f.nblocks) {
                out[0] = ins.target;
                n = 1;
            }
            if (ins.target2 < f.nblocks) {
                out[n] = ins.target2;
                n += 1;
            }
            return n;
        },
        else => return 0,
    }
}

pub fn build(alloc: std.mem.Allocator, f: *const ir.Function) !Cfg {
    const nb: usize = f.nblocks;
    var cfg: Cfg = .{
        .alloc = alloc,
        .nblocks = f.nblocks,
        .succs = &.{},
        .preds = &.{},
        .rpo = &.{},
        .rpo_num = &.{},
        .idom = &.{},
        .depth = &.{},
    };

    // Successors.
    cfg.succs = try alloc.alloc([]u32, nb);
    for (0..nb) |b| cfg.succs[b] = &.{};
    for (0..nb) |b| {
        var tmp: [2]u32 = undefined;
        const n = termSuccs(&tmp, f, @intCast(b));
        if (n == 0) continue;
        const s = try alloc.alloc(u32, n);
        @memcpy(s, tmp[0..n]);
        cfg.succs[b] = s;
    }

    // Predecessors: count, allocate, fill.
    const counts = try alloc.alloc(u32, nb);
    defer alloc.free(counts);
    @memset(counts, 0);
    for (cfg.succs) |ss| {
        for (ss) |s| counts[s] += 1;
    }
    cfg.preds = try alloc.alloc([]u32, nb);
    for (0..nb) |b| cfg.preds[b] = &.{};
    for (0..nb) |b| {
        if (counts[b] == 0) continue;
        cfg.preds[b] = try alloc.alloc(u32, counts[b]);
    }
    @memset(counts, 0);
    for (0..nb) |b| {
        for (cfg.succs[b]) |s| {
            cfg.preds[s][counts[s]] = @intCast(b);
            counts[s] += 1;
        }
    }

    // Reverse postorder by an explicit-stack DFS from block 0.
    var visited = try alloc.alloc(bool, nb);
    defer alloc.free(visited);
    @memset(visited, false);
    const post = try alloc.alloc(u32, nb);
    defer alloc.free(post);
    cfg.rpo = try alloc.alloc(u32, nb);
    cfg.rpo_num = try alloc.alloc(u32, nb);
    cfg.idom = try alloc.alloc(u32, nb);
    cfg.depth = try alloc.alloc(u32, nb);
    @memset(cfg.rpo_num, ir.NO_BLOCK);
    @memset(cfg.idom, ir.NO_BLOCK);
    @memset(cfg.depth, ir.NO_BLOCK);

    var npost: usize = 0;
    if (nb != 0) {
        const stk_b = try alloc.alloc(u32, nb);
        defer alloc.free(stk_b);
        const stk_i = try alloc.alloc(u32, nb);
        defer alloc.free(stk_i);
        var sp: usize = 0;
        stk_b[0] = 0;
        stk_i[0] = 0;
        sp = 1;
        visited[0] = true;
        while (sp > 0) {
            const b = stk_b[sp - 1];
            const i = stk_i[sp - 1];
            if (i < cfg.succs[b].len) {
                stk_i[sp - 1] = i + 1;
                const s = cfg.succs[b][i];
                if (!visited[s]) {
                    visited[s] = true;
                    stk_b[sp] = s;
                    stk_i[sp] = 0;
                    sp += 1;
                }
            } else {
                post[npost] = b;
                npost += 1;
                sp -= 1;
            }
        }
    }
    var k: usize = 0;
    while (k < npost) : (k += 1) {
        const b = post[npost - 1 - k];
        cfg.rpo[k] = b;
        cfg.rpo_num[b] = @intCast(k);
    }
    // Blocks the DFS never reached keep NO_BLOCK in rpo_num; shrink rpo so
    // callers only see reachable ones.
    cfg.rpo = cfg.rpo[0..npost];

    // Dominator tree, Cooper–Harvey–Kennedy: iterate until stable.
    if (npost != 0) {
        const entry = cfg.rpo[0];
        cfg.idom[entry] = entry;
        var changed = true;
        while (changed) {
            changed = false;
            for (cfg.rpo[1..]) |b| {
                var new_idom: u32 = ir.NO_BLOCK;
                for (cfg.preds[b]) |p| {
                    if (cfg.rpo_num[p] == ir.NO_BLOCK) continue; // unreachable pred
                    if (cfg.idom[p] == ir.NO_BLOCK) continue; // not processed yet
                    new_idom = if (new_idom == ir.NO_BLOCK) p else cfg.intersect(p, new_idom);
                }
                if (new_idom != ir.NO_BLOCK and cfg.idom[b] != new_idom) {
                    cfg.idom[b] = new_idom;
                    changed = true;
                }
            }
        }
        // Depth in one pass: idom always sits earlier in RPO order.
        for (cfg.rpo, 0..) |b, idx| {
            if (idx == 0) {
                cfg.depth[b] = 0;
                continue;
            }
            const d = cfg.idom[b];
            if (d == ir.NO_BLOCK or d == b or cfg.depth[d] == ir.NO_BLOCK) {
                cfg.depth[b] = ir.NO_BLOCK;
            } else {
                cfg.depth[b] = cfg.depth[d] + 1;
            }
        }
    }
    return cfg;
}

/// `zsc cfg file.c`: per-function preds/succs/idom table, plus the join blocks
/// (2+ predecessors) that a phi has to merge.
pub fn dumpCfg(prog: *const ir.Program, buf: []u8) []const u8 {
    var w = ir.Writer{ .buf = buf };
    var fi: u32 = 0;
    while (fi < prog.nfuncs) : (fi += 1) {
        const f = &prog.funcs[fi];
        if (!f.defined or f.nblocks == 0) continue;
        var cfg = build(prog.alloc, f) catch {
            w.print("func {s}: cfg build failed\n", .{f.name});
            continue;
        };
        defer cfg.deinit();
        var joins: u32 = 0;
        var bi: u32 = 0;
        while (bi < f.nblocks) : (bi += 1) {
            if (cfg.preds[bi].len > 1) joins += 1;
        }
        w.print("func {s}: {d} blocks, {d} joins\n", .{ f.name, f.nblocks, joins });
        bi = 0;
        while (bi < f.nblocks) : (bi += 1) {
            w.print("  bb{d}", .{bi});
            if (cfg.rpo_num[bi] == ir.NO_BLOCK) {
                w.print(" unreachable\n", .{});
                continue;
            }
            w.print(" rpo {d}", .{cfg.rpo_num[bi]});
            if (cfg.idom[bi] == bi) {
                w.print(" idom -", .{});
            } else {
                w.print(" idom bb{d}", .{cfg.idom[bi]});
            }
            w.print(" depth {d} preds", .{cfg.depth[bi]});
            for (cfg.preds[bi]) |p| w.print(" {d}", .{p});
            w.print(" succs", .{});
            for (cfg.succs[bi]) |s| w.print(" {d}", .{s});
            if (cfg.preds[bi].len > 1) w.print("  <- join", .{});
            w.print("\n", .{});
        }
    }
    return w.buf[0..w.len];
}
