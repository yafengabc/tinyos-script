//! Promote scalar locals out of memory (mem2reg), with real phi nodes.
//!
//! Every C local lowers to an `alloca` plus a `load`/`store` pair per access, so
//! a loop variable costs `lw` + op + `sw` on every iteration and the register
//! allocator can never see the value that flows between them. This pass turns a
//! local whose address is never taken into an SSA value: stores become plain
//! definitions, loads become uses of the reaching definition, and blocks where
//! definitions meet get a `phi` whose inputs are in predecessor order (the order
//! `dom.build` fills `Cfg.preds` in, i.e. ascending block index).
//!
//! Construction is the textbook one:
//!   1. collect the cells that are safe to promote (only `load`/`store` touch the
//!      alloca, a single scalar integer/pointer access type, no address escape);
//!   2. place phis at the iterated dominance frontier of the definition blocks;
//!   3. split the critical edges those phis need, so every phi input is written
//!      at the end of a predecessor that has exactly one successor;
//!   4. rename along the dominator tree, keeping one current value per cell.
//!
//! Afterwards the dead `alloca`/`load`/`store` instructions are unlinked and the
//! surviving frame slots are renumbered densely, so a function whose locals all
//! promoted ends up with no local frame at all.

const std = @import("std");
const ir = @import("../ir.zig");
const dom = @import("../dom.zig");

/// `--no-mem2reg`
pub var disabled: bool = false;

/// When set, only cells whose every load/store sits in one block are promoted:
/// no phi, no edge copy, so the rewrite can only remove work.
pub var local_only: bool = true;

const Cell = struct {
    /// Value id of the `.alloca` this cell grew out of.
    alloca: u32 = ir.NO_VAL,
    /// Original frame slot index, kept for the final compaction.
    slot: u32 = 0,
    /// Accessed type; every load/store of the cell must agree on it.
    ty: ir.Type = .i32,
    /// A load/store has been seen, so `ty` is set.
    used: bool = false,
    /// Some use other than a plain load/store: the address escapes.
    escaped: bool = false,
};

const Undo = struct { cell: u32, old: u32 };

const Ctx = struct {
    f: *ir.Function,
    a: std.mem.Allocator,
    cfg: *const dom.Cfg,
    cells: []const Cell,
    cell_of: []const u32,
    phi_at: []const u32,
    /// Block count the `phi_at` table is laid out for; blocks created by edge
    /// splitting come after it and never hold phis.
    nb: usize,
    nv: usize,
    cur: []u32,
    undo: std.ArrayListUnmanaged(Undo),
    dead: []bool,
    alias: []u32,

    fn walk(self: *Ctx, b: u32) void {
        const mark = self.undo.items.len;
        const f = self.f;

        // Phi results are the cell's value at block entry. Blocks created by
        // the edge split sit past the phi table and never hold phis.
        var ci: usize = 0;
        while (b < self.nb and ci < self.cells.len) : (ci += 1) {
            const p = self.phi_at[ci * self.nb + b];
            if (p == ir.NO_INST) continue;
            self.undo.append(self.a, .{ .cell = @intCast(ci), .old = self.cur[ci] }) catch return;
            self.cur[ci] = f.insts[p].dst;
        }

        // Body: a store redefines the cell, a load is replaced by the reaching
        // definition and disappears.
        var it = f.blocks[b].first;
        while (it != ir.NO_INST) : (it = f.insts[it].next) {
            const ins = f.insts[it];
            if (ins.a >= self.nv) continue;
            const c = self.cell_of[ins.a];
            if (c == ir.NO_VAL) continue;
            switch (ins.op) {
                .store => {
                    if (ins.b == ir.NO_VAL) continue;
                    self.undo.append(self.a, .{ .cell = c, .old = self.cur[c] }) catch return;
                    self.cur[c] = ins.b;
                    self.dead[it] = true;
                },
                .load => {
                    if (self.cur[c] == ir.NO_VAL) continue;
                    if (ins.dst != ir.NO_VAL) {
                        self.alias[ins.dst] = self.cur[c];
                        self.dead[it] = true;
                    }
                },
                else => {},
            }
        }

        // Edges: write each successor phi's input for this predecessor.
        for (self.cfg.succs[b]) |s| {
            if (s >= self.nb) continue;
            var any = false;
            ci = 0;
            while (ci < self.cells.len) : (ci += 1) {
                if (self.phi_at[ci * self.nb + s] != ir.NO_INST) any = true;
            }
            if (!any) continue;
            const idx = predIndex(f, b, s);
            ci = 0;
            while (ci < self.cells.len) : (ci += 1) {
                const p = self.phi_at[ci * self.nb + s];
                if (p == ir.NO_INST) continue;
                if (self.cur[ci] == ir.NO_VAL) continue;
                if (idx < f.insts[p].nargs) f.insts[p].args[idx] = self.cur[ci];
            }
        }

        // Children in the dominator tree.
        for (self.cfg.rpo) |xb| {
            if (xb == b) continue;
            if (self.cfg.idom[xb] == b) self.walk(xb);
        }

        while (self.undo.items.len > mark) {
            const u = self.undo.pop().?;
            self.cur[u.cell] = u.old;
        }
    }
};

pub fn run(f: *ir.Function) void {
    if (disabled) return;
    if (f.nblocks == 0 or f.ninst == 0 or f.nvals == 0) return;
    const a = f.alloc;
    const nv: usize = f.nvals;

    // ---- 1. cells that may be promoted -----------------------------------
    var cell_of = a.alloc(u32, nv) catch return;
    defer a.free(cell_of);
    @memset(cell_of, ir.NO_VAL);

    var cells: std.ArrayListUnmanaged(Cell) = .empty;
    defer cells.deinit(a);

    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = f.insts[i];
        if (ins.op != .alloca) continue;
        if (ins.dst == ir.NO_VAL or ins.dst >= nv) continue;
        if (ins.imm < 0) continue;
        cell_of[ins.dst] = @intCast(cells.items.len);
        cells.append(a, .{ .alloca = ins.dst, .slot = @intCast(ins.imm) }) catch return;
    }
    if (cells.items.len == 0) return;
    const ncells: usize = cells.items.len;

    i = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = f.insts[i];
        const is_mem = ins.op == .store or ins.op == .load;
        if (ins.a < nv and cell_of[ins.a] != ir.NO_VAL) {
            const c = cell_of[ins.a];
            if (!is_mem) {
                cells.items[c].escaped = true;
            } else {
                const t = if (ins.op == .store) ins.ty else ins.ty;
                if (cells.items[c].used and cells.items[c].ty != t) {
                    cells.items[c].ty = .void; // mixed widths: refuse
                } else if (!cells.items[c].used) {
                    cells.items[c].ty = t;
                    cells.items[c].used = true;
                }
            }
        }
        if (ins.b < nv and cell_of[ins.b] != ir.NO_VAL) cells.items[cell_of[ins.b]].escaped = true;
        var k: u8 = 0;
        while (k < ins.nargs) : (k += 1) {
            if (ins.args[k] < nv and cell_of[ins.args[k]] != ir.NO_VAL) cells.items[cell_of[ins.args[k]]].escaped = true;
        }
    }

    var keep = a.alloc(bool, ncells) catch return;
    defer a.free(keep);
    for (cells.items, 0..) |c, ci| keep[ci] = !c.escaped and c.used and promotableTy(c.ty);
    const multi = a.alloc(bool, ncells) catch return;
    defer a.free(multi);
    @memset(multi, false);
    if (local_only) {
        // Keep the promotion provably profitable: a cell touched in a single
        // block needs no phi and no edge copy, so every removed load is a win.
        const loc = a.alloc(u32, ncells) catch return;
        defer a.free(loc);
        @memset(loc, ir.NO_BLOCK);
        var bb: u32 = 0;
        while (bb < f.nblocks) : (bb += 1) {
            var it0 = f.blocks[bb].first;
            while (it0 != ir.NO_INST) : (it0 = f.insts[it0].next) {
                const z = f.insts[it0];
                if ((z.op != .store and z.op != .load) or z.a >= nv) continue;
                const c0 = cell_of[z.a];
                if (c0 == ir.NO_VAL) continue;
                if (loc[c0] == ir.NO_BLOCK) loc[c0] = bb else if (loc[c0] != bb) multi[c0] = true;
            }
        }
    }
    // ---- 2/3. control flow, phi placement, critical edges -----------------
    var cfg = dom.build(a, f) catch return;
    var cfg_live = true;
    defer if (cfg_live) cfg.deinit();

    // A phi carries one inline input per predecessor (`MAX_ARGS` of them), so a
    // join block with more predecessors than that cannot host one. Such
    // functions (huge if/else chains) keep their locals in memory.
    var wide_join = false;
    var wb: u32 = 0;
    while (wb < f.nblocks) : (wb += 1) {
        if (cfg.preds[wb].len > ir.MAX_ARGS) wide_join = true;
    }
    if (wide_join) {
        for (keep) |*k| k.* = false;
    }

    var nkeep: usize = 0;
    for (keep) |k| {
        if (k) nkeep += 1;
    }
    if (nkeep == 0) return;

    const nb: usize = f.nblocks;
    const entry: u32 = if (cfg.rpo.len != 0) cfg.rpo[0] else ir.NO_BLOCK;
    var def_cnt = a.alloc(u32, ncells * nb) catch return;
    defer a.free(def_cnt);
    @memset(def_cnt, 0);
    var use_cnt = a.alloc(u32, ncells * nb) catch return;
    defer a.free(use_cnt);
    @memset(use_cnt, 0);

    var b: u32 = 0;
    while (b < nb) : (b += 1) {
        var cur = f.blocks[b].first;
        while (cur != ir.NO_INST) : (cur = f.insts[cur].next) {
            const ins = f.insts[cur];
            if (ins.a >= nv) continue;
            const c = cell_of[ins.a];
            if (c == ir.NO_VAL) continue;
            if (ins.op == .store) def_cnt[c * nb + b] += 1;
            if (ins.op == .load) use_cnt[c * nb + b] += 1;
        }
    }

    if (local_only) {
        // Outside a single block, promotion only pays when the value is written
        // exactly once: then no phi can appear and no edge copy is needed, the
        // loads simply fold into the one definition. Anything with two or more
        // stores waits for the phi/allocator work (see `--mem2reg-full`).
        for (cells.items, 0..) |_, ci| {
            if (!keep[ci] or !multi[ci]) continue;
            var nstore: u32 = 0;
            var b2: u32 = 0;
            while (b2 < nb) : (b2 += 1) nstore += def_cnt[ci * nb + b2];
            if (nstore > 1) keep[ci] = false;
        }
    }

    // A cell can only become an SSA value if every load sees a definition on
    // every path that reaches it. A local read before it is assigned would
    // otherwise turn into a phi input with no value, so those stay in memory.
    const assign_in = a.alloc(bool, nb) catch return;
    defer a.free(assign_in);
    const assign_out = a.alloc(bool, nb) catch return;
    defer a.free(assign_out);
    {
        for (cells.items, 0..) |_, ci| {
            if (!keep[ci]) continue;
            var bi: u32 = 0;
            while (bi < nb) : (bi += 1) {
                assign_in[bi] = true;
                assign_out[bi] = true;
            }
            var rounds: u32 = 0;
            while (rounds <= nb) : (rounds += 1) {
                var changed = false;
                bi = 0;
                while (bi < nb) : (bi += 1) {
                    const wants = if (cfg.rpo_num[bi] == ir.NO_BLOCK) false else if (bi == entry) false else blk: {
                        var v = true;
                        for (cfg.preds[bi]) |p| {
                            if (!assign_out[p]) v = false;
                        }
                        break :blk v;
                    };
                    if (assign_in[bi] != wants) {
                        assign_in[bi] = wants;
                        changed = true;
                    }
                    const o = wants or def_cnt[ci * nb + bi] != 0;
                    if (assign_out[bi] != o) {
                        assign_out[bi] = o;
                        changed = true;
                    }
                }
                if (!changed) break;
            }
            bi = 0;
            while (bi < nb and keep[ci]) : (bi += 1) {
                if (cfg.rpo_num[bi] == ir.NO_BLOCK) continue;
                var defined = assign_in[bi];
                var it2 = f.blocks[bi].first;
                while (it2 != ir.NO_INST) : (it2 = f.insts[it2].next) {
                    const z = f.insts[it2];
                    if (z.a >= nv or cell_of[z.a] != ci) continue;
                    if (z.op == .store) defined = true;
                    if (z.op == .load and !defined) keep[ci] = false;
                }
            }
        }
    }
    // Rejected cells must stay invisible to the rename walk.
    for (cells.items, 0..) |c, ci| {
        if (!keep[ci]) cell_of[c.alloca] = ir.NO_VAL;
    }

    const nwords: usize = (nb + 63) / 64;
    var df = a.alloc(u64, nb * nwords) catch return;
    defer a.free(df);
    @memset(df, 0);
    b = 0;
    while (b < nb) : (b += 1) {
        if (cfg.preds[b].len < 2) continue;
        for (cfg.preds[b]) |p| {
            var runner = p;
            while (runner != ir.NO_BLOCK and runner != cfg.idom[b]) {
                // The entry block has no dominance frontier: nothing dominates
                // it, so it can never be on the path from a definition up to a
                // join point (unless the join is itself the loop header, in
                // which case `idom[b]` already stopped us).
                if (runner == entry) break;
                df[runner * nwords + b / 64] |= @as(u64, 1) << @intCast(b % 64);
                const next = cfg.idom[runner];
                if (next == runner or next == ir.NO_BLOCK) break;
                runner = next;
            }
        }
    }

    var phi_at = a.alloc(u32, ncells * nb) catch return;
    defer a.free(phi_at);
    @memset(phi_at, ir.NO_INST);

    var work: std.ArrayListUnmanaged(u32) = .empty;
    defer work.deinit(a);

    for (cells.items, 0..) |_, ci| {
        if (!keep[ci]) continue;
        work.items.len = 0;
        b = 0;
        while (b < nb) : (b += 1) {
            if (def_cnt[ci * nb + b] != 0 and cfg.rpo_num[b] != ir.NO_BLOCK) work.append(a, b) catch return;
        }
        if (work.items.len == 0) {
            keep[ci] = false; // loads with no store: nothing to promote
            continue;
        }
        while (work.items.len != 0) {
            const x = work.pop().?;
            var w: usize = 0;
            while (w < nwords) : (w += 1) {
                var bits = df[x * nwords + w];
                while (bits != 0) {
                    const tz: u6 = @intCast(@ctz(bits));
                    bits &= bits - 1;
                    const y: usize = w * 64 + tz;
                    if (y >= nb) continue;
                    if (phi_at[ci * nb + y] != ir.NO_INST) continue;
                    const idx = f.newInst(.{
                        .op = .phi,
                        .ty = cells.items[ci].ty,
                        // A placeholder dst asks `newInst` for a fresh value id.
                        .dst = 0,
                        .nargs = @intCast(cfg.preds[y].len),
                    });
                    if (idx == ir.NO_INST) return;
                    prepend(f, @intCast(y), idx);
                    phi_at[ci * nb + y] = idx;
                    work.append(a, @intCast(y)) catch return;
                }
            }
        }
    }

    // A load whose block no definition (or phi) can reach would read garbage;
    // keep such a cell in memory.
    for (cells.items, 0..) |_, ci| {
        if (!keep[ci]) continue;
        b = 0;
        while (b < nb) : (b += 1) {
            if (use_cnt[ci * nb + b] == 0) continue;
            if (cfg.rpo_num[b] == ir.NO_BLOCK) continue;
            var ok = phi_at[ci * nb + b] != ir.NO_INST;
            var d: u32 = 0;
            while (!ok and d < nb) : (d += 1) {
                if (def_cnt[ci * nb + d] == 0) continue;
                if (cfg.rpo_num[d] == ir.NO_BLOCK) continue;
                ok = cfg.dominates(d, b);
            }
            if (!ok) {
                keep[ci] = false;
                break;
            }
        }
    }

    // ---- critical edges ---------------------------------------------------
    const Split = struct { pred: u32, succ: u32, nb: u32 };
    var splits: std.ArrayListUnmanaged(Split) = .empty;
    defer splits.deinit(a);

    for (cells.items, 0..) |_, ci| {
        if (!keep[ci]) continue;
        b = 0;
        while (b < nb) : (b += 1) {
            if (phi_at[ci * nb + b] == ir.NO_INST) continue;
            for (cfg.preds[b]) |p| {
                if (cfg.succs[p].len < 2) continue;
                var seen = false;
                for (splits.items) |s| {
                    if (s.pred == p and s.succ == b) seen = true;
                }
                if (seen) continue;
                const nblk = f.nblocks;
                if (!f.ensureBlockCap(@as(usize, nblk) + 1)) return;
                f.blocks[nblk] = .{};
                f.nblocks += 1;
                if (f.append(nblk, .{ .op = .br, .target = b }) == ir.NO_INST) return;
                splits.append(a, .{ .pred = p, .succ = b, .nb = nblk }) catch return;
            }
        }
    }
    if (splits.items.len != 0) {
        for (splits.items) |s| {
            const last = f.blocks[s.pred].last;
            if (last == ir.NO_INST) return;
            const t = &f.insts[last];
            switch (t.op) {
                .br => t.target = s.nb,
                .brcond => {
                    if (t.target == s.succ) t.target = s.nb;
                    if (t.target2 == s.succ) t.target2 = s.nb;
                },
                else => {},
            }
        }
        cfg.deinit();
        cfg = dom.build(a, f) catch {
            cfg_live = false;
            return;
        };
    }

    // ---- 4. rename --------------------------------------------------------
    const nv2: usize = f.nvals;
    const alias = a.alloc(u32, nv2) catch return;
    @memset(alias, ir.NO_VAL);
    var dead = a.alloc(bool, f.ninst) catch return;
    @memset(dead, false);
    const cur = a.alloc(u32, ncells) catch return;
    @memset(cur, ir.NO_VAL);

    var ctx = Ctx{
        .f = f,
        .a = a,
        .cfg = &cfg,
        .cells = cells.items,
        .cell_of = cell_of,
        .phi_at = phi_at,
        // Stride of the phi table, which was sized for the pre-split blocks.
        .nb = nb,
        .nv = nv2,
        .cur = cur,
        .undo = .empty,
        .dead = dead,
        .alias = alias,
    };
    // The phi table is laid out for the pre-split block count; blocks created
    // by edge splitting sit past it and never hold phis (`Ctx.walk` skips them).
    if (cfg.rpo.len != 0) ctx.walk(cfg.rpo[0]);

    // ---- rewrite + unlink + compaction -----------------------------------
    var uses = a.alloc(u32, nv2) catch return;
    defer a.free(uses);
    @memset(uses, 0);
    i = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = &f.insts[i];
        if (ins.a < nv2 and alias[ins.a] != ir.NO_VAL) ins.a = resolve(alias, ins.a);
        if (ins.b < nv2 and alias[ins.b] != ir.NO_VAL) ins.b = resolve(alias, ins.b);
        var k: u8 = 0;
        while (k < ins.nargs) : (k += 1) {
            if (ins.args[k] < nv2 and alias[ins.args[k]] != ir.NO_VAL) ins.args[k] = resolve(alias, ins.args[k]);
        }
        if (dead[i]) continue;
        if (ins.a < nv2) uses[ins.a] += 1;
        if (ins.b < nv2) uses[ins.b] += 1;
        k = 0;
        while (k < ins.nargs) : (k += 1) {
            if (ins.args[k] < nv2) uses[ins.args[k]] += 1;
        }
    }

    // Drop the promoted cells' allocas too, once nothing reads them.
    for (cells.items, 0..) |c, ci| {
        if (keep[ci]) dead[findInst(f, c.alloca)] = true;
    }

    b = 0;
    while (b < f.nblocks) : (b += 1) {
        var prev: u32 = ir.NO_INST;
        var it2 = f.blocks[b].first;
        while (it2 != ir.NO_INST) {
            const nxt = f.insts[it2].next;
            if (dead[it2]) {
                if (prev == ir.NO_INST) f.blocks[b].first = nxt else f.insts[prev].next = nxt;
                if (f.blocks[b].last == it2) f.blocks[b].last = prev;
            } else {
                prev = it2;
            }
            it2 = nxt;
        }
    }

    // Coalesce trivial phis: when every incoming value is the same one, the phi
    // is just that value and disappears together with its edge copies.
    {
        var merged = true;
        while (merged) {
            merged = false;
            @memset(alias, ir.NO_VAL);
            var bi3: u32 = 0;
            while (bi3 < f.nblocks) : (bi3 += 1) {
                var it6 = f.blocks[bi3].first;
                while (it6 != ir.NO_INST) : (it6 = f.insts[it6].next) {
                    const z = f.insts[it6];
                    if (z.op != .phi or z.dst >= nv2) continue;
                    var same: u32 = ir.NO_VAL;
                    var ok = z.nargs != 0;
                    var kk: u8 = 0;
                    while (kk < z.nargs) : (kk += 1) {
                        const v = z.args[kk];
                        if (v == z.dst) continue;
                        if (v == ir.NO_VAL) {
                            ok = false;
                            break;
                        }
                        if (same == ir.NO_VAL) same = v else if (same != v) {
                            ok = false;
                            break;
                        }
                    }
                    if (ok and same != ir.NO_VAL and same != z.dst) {
                        alias[z.dst] = same;
                        dead[it6] = true;
                        merged = true;
                    }
                }
            }
            if (!merged) break;
            // Rewrite everything that read a merged value.
            var j: u32 = 0;
            while (j < f.ninst) : (j += 1) {
                const ins = &f.insts[j];
                if (ins.a < nv2 and alias[ins.a] != ir.NO_VAL) ins.a = resolve(alias, ins.a);
                if (ins.b < nv2 and alias[ins.b] != ir.NO_VAL) ins.b = resolve(alias, ins.b);
                var kk: u8 = 0;
                while (kk < ins.nargs) : (kk += 1) {
                    if (ins.args[kk] < nv2 and alias[ins.args[kk]] != ir.NO_VAL)
                        ins.args[kk] = resolve(alias, ins.args[kk]);
                }
            }
            // Unlink the merged phis.
            var bi4: u32 = 0;
            while (bi4 < f.nblocks) : (bi4 += 1) {
                var prev3: u32 = ir.NO_INST;
                var it7 = f.blocks[bi4].first;
                while (it7 != ir.NO_INST) {
                    const nxt = f.insts[it7].next;
                    if (dead[it7] and f.insts[it7].op == .phi) {
                        if (prev3 == ir.NO_INST) f.blocks[bi4].first = nxt else f.insts[prev3].next = nxt;
                        if (f.blocks[bi4].last == it7) f.blocks[bi4].last = prev3;
                    } else {
                        prev3 = it7;
                    }
                    it7 = nxt;
                }
            }
        }
    }

    // Classic phi placement also creates phis for values that are dead at the
    // join point (the variable is simply not live there), and those can have
    // an input on an edge where the cell was never written. Drop such phis:
    // nothing reads them, and their inputs would be meaningless.
    var pruned = true;
    while (pruned) {
        pruned = false;
        @memset(uses, 0);
        var bi2: u32 = 0;
        while (bi2 < f.nblocks) : (bi2 += 1) {
            var it4 = f.blocks[bi2].first;
            while (it4 != ir.NO_INST) : (it4 = f.insts[it4].next) {
                const z = f.insts[it4];
                if (z.a < nv2) uses[z.a] += 1;
                if (z.b < nv2) uses[z.b] += 1;
                var kk: u8 = 0;
                while (kk < z.nargs) : (kk += 1) {
                    if (z.args[kk] < nv2) uses[z.args[kk]] += 1;
                }
            }
        }
        bi2 = 0;
        while (bi2 < f.nblocks) : (bi2 += 1) {
            var prev2: u32 = ir.NO_INST;
            var it5 = f.blocks[bi2].first;
            while (it5 != ir.NO_INST) {
                const nxt = f.insts[it5].next;
                const z = f.insts[it5];
                if (z.op == .phi and z.dst < nv2 and uses[z.dst] == 0) {
                    if (prev2 == ir.NO_INST) f.blocks[bi2].first = nxt else f.insts[prev2].next = nxt;
                    if (f.blocks[bi2].last == it5) f.blocks[bi2].last = prev2;
                    pruned = true;
                } else {
                    prev2 = it5;
                }
                it5 = nxt;
            }
        }
    }

    // Renumber the surviving slots densely: sizes come from the gaps between
    // consecutive slot indices, which `allocMem` filled contiguously.
    var live_allocas: std.ArrayListUnmanaged(struct { inst: u32, slot: u32 }) = .empty;
    defer live_allocas.deinit(a);
    var bi: u32 = 0;
    while (bi < f.nblocks) : (bi += 1) {
        var it3 = f.blocks[bi].first;
        while (it3 != ir.NO_INST) : (it3 = f.insts[it3].next) {
            const ins = f.insts[it3];
            if (ins.op == .alloca and ins.imm >= 0) live_allocas.append(a, .{ .inst = it3, .slot = @intCast(ins.imm) }) catch return;
        }
    }
    var si: usize = 1;
    while (si < live_allocas.items.len) : (si += 1) {
        const v = live_allocas.items[si];
        var j = si;
        while (j > 0 and live_allocas.items[j - 1].slot > v.slot) : (j -= 1) {
            live_allocas.items[j] = live_allocas.items[j - 1];
        }
        live_allocas.items[j] = v;
    }
    var next: u32 = 0;
    for (live_allocas.items, 0..) |item, k2| {
        const size: u32 = if (k2 + 1 < live_allocas.items.len) live_allocas.items[k2 + 1].slot - item.slot else f.nmem - item.slot;
        f.insts[item.inst].imm = @intCast(next);
        next += if (size == 0) 1 else size;
    }
    f.nmem = next;

    // Free the scratch once the pass is done.
    a.free(alias);
    a.free(dead);
    a.free(cur);
    ctx.undo.deinit(a);
}

/// Link a freshly created instruction at the head of `blk`, which is where
/// phis belong.
fn prepend(f: *ir.Function, blk: u32, idx: u32) void {
    f.insts[idx].next = f.blocks[blk].first;
    f.blocks[blk].first = idx;
    if (f.blocks[blk].last == ir.NO_INST) f.blocks[blk].last = idx;
}

fn findInst(f: *const ir.Function, dst: u32) u32 {
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        if (f.insts[i].dst == dst) return i;
    }
    return ir.NO_INST;
}

fn promotableTy(t: ir.Type) bool {
    return switch (t) {
        .i1, .i8, .i16, .i32, .ptr => true,
        else => false,
    };
}

fn resolve(alias: []const u32, v: u32) u32 {
    var x = v;
    var guard: usize = 0;
    while (x < alias.len and alias[x] != ir.NO_VAL and guard < 32) : (guard += 1) x = alias[x];
    return x;
}

/// Position of `pred` in `succ`'s predecessor list, counted the way
/// `dom.build` fills `Cfg.preds`: ascending block index.
fn predIndex(f: *const ir.Function, pred: u32, succ: u32) u8 {
    if (pred == ir.NO_BLOCK or succ == ir.NO_BLOCK or succ >= f.nblocks) return 0;
    var idx: u8 = 0;
    var b: u32 = 0;
    while (b < f.nblocks) : (b += 1) {
        const last = f.blocks[b].last;
        if (last == ir.NO_INST) continue;
        const ins = f.insts[last];
        const is_pred = switch (ins.op) {
            .br => ins.target == succ,
            .brcond => ins.target == succ or ins.target2 == succ,
            else => false,
        };
        if (!is_pred) continue;
        if (b == pred) return idx;
        idx += 1;
    }
    return idx;
}
