//! Global register allocation for the rv32 backend (v1: linear scan).
//!
//! The emitter gives every IR value a stack slot: `load` fetches it before every
//! read and `store` writes it after every definition. On rv32 that is nearly the
//! whole difference against clang -Oz — a compressed `c.lwsp`/`c.swsp` is only
//! 2 B, but a value read three times pays three loads plus one store, and the
//! loads never disappear.
//!
//! This module decides, before emission, which values can live in a register for
//! their whole live range ("home"). The emitter then reads them straight out of
//! that register (`add s2, s3, t2` instead of `lw a0..; lw t2..; add a0,a0,t2;
//! sw a0..`), and a value with a home never touches memory at all, so it also
//! stops occupying a frame slot.
//!
//! Model and its limits, all of which are deliberate:
//!
//!   * live ranges are intervals over the linear emission order (blocks in index
//!     order, which is exactly what `emitFunc` walks). A range that would have
//!     to *wrap* (a value defined in a loop body and read in the header, i.e.
//!     loop-carried) cannot be expressed as an interval and keeps its slot. Those
//!     are the values a phi/SSA pass would handle.
//!   * a value whose interval contains a call site can only use a callee-saved
//!     register (`s1..s11`), because calls clobber `a*`/`t*`. Saving an `s`
//!     register costs two instructions per function, so only values with at least
//!     two reads qualify.
//!   * everything else prefers the caller-saved pool (`a1..a5`, `t4..t6`), which
//!     is free of prologue cost. `x8..x15` come first because `c.mv`/`c.lw`/
//!     `c.sw` only encode those.
//!
//! Allocation is greedy over intervals sorted by start position; a value that
//! finds no free register simply keeps the old behaviour (a slot).

const std = @import("std");
const ir = @import("../../ir/ir.zig");

pub const NONE: u8 = 0xff;

/// Diagnostics switch (set by `--regalloc-trace`).
pub var verbose: bool = false;

const NO_POS: u32 = 0xffff_ffff;

/// Callee-saved pool, in encoding order: `s1` = x9 is inside the `c.*` range.
pub const saved_pool = [_]u8{ 8, 9, 18, 19 };
/// Caller-saved pool: call-argument registers past a0 and the untouched
/// temporaries. `x11..x15` are compressed-friendly, `x29..x31` need 4 B moves.
pub const free_pool = [_]u8{ 11, 12, 13, 14, 15 };
/// Incoming arguments: a home in `a1..a5` would overwrite an argument that has
/// not been moved out yet, so only the untouched temporaries are available.
pub const arg_pool = [_]u8{ 29, 30, 31 };

pub const Plan = struct {
    home: []u8,
    /// Bits over `saved_pool`: bit i means `saved_pool[i]` is used, so the
    /// prologue has to save it and the epilogue has to restore it.
    sused: u16 = 0,
    nhome: u32 = 0,
    nspill: u32 = 0,
};

/// Instruction that defines a value without ever putting it in memory, or whose
/// value is rebuilt at each use: a home would only duplicate that.
fn skipOp(op: ir.Op) bool {
    return switch (op) {
        .iconst, .fconst, .pzero, .alloca => true,
        else => false,
    };
}

fn isCall(op: ir.Op) bool {
    return switch (op) {
        .call, .call_ind, .printf, .sprintf, .libcall, .puts, .putchar, .memcpy => true,
        else => false,
    };
}

const WS = struct {
    inline fn set(bits: []u64, i: u32) void {
        bits[i / 64] |= @as(u64, 1) << @intCast(i % 64);
    }
    inline fn get(bits: []const u64, i: u32) bool {
        return (bits[i / 64] & (@as(u64, 1) << @intCast(i % 64))) != 0;
    }
    inline fn any(a: []const u64, b: []const u64) bool {
        for (a, b) |x, y| if ((x & y) != 0) return true;
        return false;
    }
};

fn noteRead(
    v: u32,
    nv: u32,
    pos: u32,
    blk: u32,
    end_pos: []u32,
    nuse: []u32,
    min_blk: []u32,
    use_blk: []u64,
    words: u32,
) void {
    if (v == ir.NO_VAL or v >= nv) return;
    if (pos > end_pos[v]) end_pos[v] = pos;
    nuse[v] += 1;
    if (min_blk[v] == ir.NO_BLOCK or blk < min_blk[v]) min_blk[v] = blk;
    WS.set(use_blk[@as(usize, v) * words ..][0..words], blk);
}

/// `k`-th predecessor of `succ`, counted by ascending block index (the order
/// `dom.build` and therefore the `phi` inputs use).
fn predAt(f: *const ir.Function, succ: u32, k: u32) u32 {
    var idx: u32 = 0;
    var b: u32 = 0;
    while (b < f.nblocks) : (b += 1) {
        const last = f.blocks[b].last;
        if (last == ir.NO_INST) continue;
        const t = f.insts[last];
        const hit = switch (t.op) {
            .br => t.target == succ,
            .brcond => t.target == succ or t.target2 == succ,
            else => false,
        };
        if (!hit) continue;
        if (idx == k) return b;
        idx += 1;
    }
    return ir.NO_BLOCK;
}

pub fn build(alloc: std.mem.Allocator, f: *const ir.Function) !Plan {
    const nv: u32 = if (f.nvals == 0) 1 else f.nvals;
    const home = try alloc.alloc(u8, nv);
    @memset(home, NONE);
    const nb = f.nblocks;
    if (nb == 0 or f.ninst == 0) return .{ .home = home };

    const def_pos = try alloc.alloc(u32, nv);
    const end_pos = try alloc.alloc(u32, nv);
    const def_blk = try alloc.alloc(u32, nv);
    const def_op = try alloc.alloc(u8, nv);
    const nuse = try alloc.alloc(u32, nv);
    const min_blk = try alloc.alloc(u32, nv);
    const arg_low = try alloc.alloc(bool, nv);
    defer alloc.free(def_pos);
    defer alloc.free(end_pos);
    defer alloc.free(def_blk);
    defer alloc.free(def_op);
    defer alloc.free(nuse);
    defer alloc.free(min_blk);
    defer alloc.free(arg_low);
    @memset(def_pos, NO_POS);
    @memset(end_pos, 0);
    @memset(def_blk, ir.NO_BLOCK);
    @memset(def_op, 0xff);
    @memset(nuse, 0);
    @memset(min_blk, ir.NO_BLOCK);
    @memset(arg_low, false);

    var call_blk: std.ArrayListUnmanaged(u32) = .empty;
    defer call_blk.deinit(alloc);
    const words: u32 = (nb + 63) / 64;
    const use_blk = try alloc.alloc(u64, @as(usize, nv) * words);
    defer alloc.free(use_blk);
    @memset(use_blk, 0);

    // CFG reachability. A value whose interval would have to *wrap* around a
    // back edge is not an interval at all: the read in the loop header happens
    // again after the body, so a caller-saved home would be clobbered by a call
    // in the body even though the linear order puts the read first.
    // `reach[b]` is the set of blocks `b` can reach (itself included).
    const succ = try alloc.alloc(u32, nb * 2);
    defer alloc.free(succ);
    const reach = try alloc.alloc(u64, @as(usize, nb) * words);
    defer alloc.free(reach);
    @memset(succ, ir.NO_BLOCK);
    @memset(reach, 0);
    {
        var b: u32 = 0;
        while (b < nb) : (b += 1) {
            WS.set(reach[@as(usize, b) * words ..][0..words], b);
            if (f.blocks[b].last == ir.NO_INST) continue;
            const t = f.insts[f.blocks[b].last];
            switch (t.op) {
                .br => if (t.target != ir.NO_BLOCK and t.target < nb) {
                    succ[b * 2] = t.target;
                },
                .brcond => {
                    if (t.target != ir.NO_BLOCK and t.target < nb) succ[b * 2] = t.target;
                    if (t.target2 != ir.NO_BLOCK and t.target2 < nb) succ[b * 2 + 1] = t.target2;
                },
                else => {},
            }
        }
        var changed = true;
        while (changed) {
            changed = false;
            b = 0;
            while (b < nb) : (b += 1) {
                var s: u32 = 0;
                while (s < 2) : (s += 1) {
                    const nx = succ[b * 2 + s];
                    if (nx == ir.NO_BLOCK) continue;
                    const dst = reach[@as(usize, b) * words ..][0..words];
                    const src = reach[@as(usize, nx) * words ..][0..words];
                    var w: u32 = 0;
                    while (w < words) : (w += 1) {
                        const merged = dst[w] | src[w];
                        if (merged != dst[w]) {
                            dst[w] = merged;
                            changed = true;
                        }
                    }
                }
            }
        }
    }

    // Blocks on a cycle: a read there happens again on the next iteration, so a
    // value defined outside the cycle is live around the back edge.
    const incyc = try alloc.alloc(bool, nb);
    defer alloc.free(incyc);
    @memset(incyc, false);
    {
        var b: u32 = 0;
        while (b < nb) : (b += 1) {
            var s: u32 = 0;
            while (s < 2) : (s += 1) {
                const nx = succ[b * 2 + s];
                if (nx != ir.NO_BLOCK and WS.get(reach[@as(usize, nx) * words ..][0..words], b)) incyc[b] = true;
            }
        }
    }

    // Position of each block's last instruction: a `phi` input is consumed at
    // the end of its predecessor, not where the phi itself sits.
    const bend = try alloc.alloc(u32, nb);
    defer alloc.free(bend);
    @memset(bend, 0);
    {
        var p2: u32 = 0;
        var b2: u32 = 0;
        while (b2 < nb) : (b2 += 1) {
            var ii2 = f.blocks[b2].first;
            while (ii2 != ir.NO_INST and ii2 < f.ninst) : (ii2 = f.insts[ii2].next) {
                p2 += 1;
                bend[b2] = p2;
            }
        }
    }

    var pos: u32 = 0;
    var bi: u32 = 0;
    while (bi < nb) : (bi += 1) {
        var saw_call = false;
        var ii = f.blocks[bi].first;
        while (ii != ir.NO_INST and ii < f.ninst) {
            const ins = f.insts[ii];
            pos += 1;
            if (ins.op == .phi) {
                // Inputs are read at the end of their predecessor; the result is
                // live from the earliest of those writes to the latest (the back
                // edge included), so the range stays a plain interval.
                var kmin: u32 = NO_POS;
                var kminb: u32 = ir.NO_BLOCK;
                var kmax: u32 = 0;
                var pk: u32 = 0;
                while (pk < ins.nargs) : (pk += 1) {
                    const p = predAt(f, bi, pk);
                    if (p == ir.NO_BLOCK) continue;
                    noteRead(ins.args[pk], nv, bend[p], p, end_pos, nuse, min_blk, use_blk, words);
                    if (bend[p] < kmin) {
                        kmin = bend[p];
                        kminb = p;
                    }
                    if (bend[p] > kmax) kmax = bend[p];
                }
                if (ins.dst != ir.NO_VAL and ins.dst < nv) {
                    if (kmin != NO_POS and def_pos[ins.dst] == NO_POS) {
                        def_pos[ins.dst] = kmin;
                        def_blk[ins.dst] = kminb;
                        def_op[ins.dst] = @intFromEnum(ins.op);
                    }
                    if (kmax > end_pos[ins.dst]) end_pos[ins.dst] = kmax;
                }
                ii = ins.next;
                continue;
            }
            if (ins.dst != ir.NO_VAL and ins.dst < nv and def_pos[ins.dst] == NO_POS) {
                def_pos[ins.dst] = pos;
                def_blk[ins.dst] = bi;
                def_op[ins.dst] = @intFromEnum(ins.op);
            }
            noteRead(ins.a, nv, pos, bi, end_pos, nuse, min_blk, use_blk, words);
            noteRead(ins.b, nv, pos, bi, end_pos, nuse, min_blk, use_blk, words);
            var k: u32 = 0;
            while (k < ins.nargs) : (k += 1) noteRead(ins.args[k], nv, pos, bi, end_pos, nuse, min_blk, use_blk, words);
            if (isCall(ins.op)) saw_call = true;
            // `mv home, a<i>` for an incoming argument: the argument registers
            // are consumed in order, so a home inside a1..a5 would clobber an
            // argument that has not been moved yet (a parallel-move problem).
            if (ins.op == .arg and ins.imm >= 0 and ins.imm < 8 and ins.dst != ir.NO_VAL and ins.dst < nv) {
                arg_low[ins.dst] = true;
            }
            ii = ins.next;
        }
        if (saw_call) try call_blk.append(alloc, bi);
    }

    // Second pass: is the value read inside a cycle while being defined outside
    // it? Then it is live around the back edge, its interval wraps, and it has
    // to keep its slot (a caller-saved home would die in the loop body's call).
    const wrap = try alloc.alloc(bool, nv);
    defer alloc.free(wrap);
    @memset(wrap, false);
    bi = 0;
    while (bi < nb) : (bi += 1) {
        const read_loop = incyc[bi];
        var ii = f.blocks[bi].first;
        while (ii != ir.NO_INST and ii < f.ninst) {
            const ins = f.insts[ii];
            if (ins.op == .phi) {
                ii = ins.next;
                continue;
            }
            const vs = [_]u32{ ins.a, ins.b };
            for (vs) |v0| {
                if (v0 == ir.NO_VAL or v0 >= nv) continue;
                const d = def_blk[v0];
                if (d == ir.NO_BLOCK or !read_loop) continue;
                // A phi redefines its value at the end of *every* predecessor,
                // the back edge included, so it is written inside the cycle and
                // never wraps; its interval already covers all of those writes.
                if (def_op[v0] == @intFromEnum(ir.Op.phi)) continue;
                // Define and use inside the same cycle is one iteration's worth
                // of live range (`min_blk < def_blk` catches the header reads),
                // so only an outside definition wraps.
                if (WS.get(reach[@as(usize, bi) * words ..][0..words], d) and
                    WS.get(reach[@as(usize, d) * words ..][0..words], bi)) continue;
                wrap[v0] = true;
            }
            var k: u32 = 0;
            while (k < ins.nargs) : (k += 1) {
                const v0 = ins.args[k];
                if (v0 == ir.NO_VAL or v0 >= nv) continue;
                const d = def_blk[v0];
                if (d == ir.NO_BLOCK or !read_loop) continue;
                if (def_op[v0] == @intFromEnum(ir.Op.phi)) continue;
                if (WS.get(reach[@as(usize, bi) * words ..][0..words], d) and
                    WS.get(reach[@as(usize, d) * words ..][0..words], bi)) continue;
                wrap[v0] = true;
            }
            ii = ins.next;
        }
    }

    // Candidates, ordered by start position (insertion sort: the lists here are
    // a few hundred entries at most).
    const cand = try alloc.alloc(u32, nv);
    defer alloc.free(cand);
    var nc: usize = 0;
    var v: u32 = 0;
    while (v < nv) : (v += 1) {
        if (def_pos[v] == NO_POS or nuse[v] == 0) continue;
        const op: ir.Op = @enumFromInt(def_op[v]);
        if (skipOp(op)) continue;
        // Wrapping (loop-carried) range: not an interval, keep the slot.
        if (wrap[v]) continue;
        if (min_blk[v] < def_blk[v]) continue;
        if (end_pos[v] < def_pos[v]) continue;
        var k: usize = nc;
        while (k > 0 and def_pos[cand[k - 1]] > def_pos[v]) : (k -= 1) cand[k] = cand[k - 1];
        cand[k] = v;
        nc += 1;
    }

    const Active = struct { reg: u8, end: u32 };
    var act: [saved_pool.len + free_pool.len + arg_pool.len]Active = undefined;
    var nact: usize = 0;
    var sused: u16 = 0;
    var nhome: u32 = 0;
    var nspill: u32 = 0;

    var ci: usize = 0;
    while (ci < nc) : (ci += 1) {
        const cv = cand[ci];
        const start = def_pos[cv];
        const end = end_pos[cv];
        // Expire finished ranges.
        var k: usize = 0;
        while (k < nact) {
            if (act[k].end < start) {
                var m = k;
                while (m + 1 < nact) : (m += 1) act[m] = act[m + 1];
                nact -= 1;
            } else k += 1;
        }
        // Is the value live across any call? Linear positions are not execution
        // order (a block reached by a jump can sit earlier in the list), so ask
        // the CFG instead: a call in block `c` can clobber this value when `c`
        // is reachable from the def block and some read follows `c`.
        const db = def_blk[cv];
        const uses = use_blk[@as(usize, cv) * words ..][0..words];
        var crossing = false;
        for (call_blk.items) |c| {
            if (!(c == db or WS.get(reach[@as(usize, db) * words ..][0..words], c))) continue;
            if (WS.any(uses, reach[@as(usize, c) * words ..][0..words])) {
                crossing = true;
                break;
            }
        }
        // Incoming arguments may not take a1..a5 (see `arg_low`); anything that
        // survives a call needs a callee-saved register.
        const pool: []const u8 = if (crossing) saved_pool[0..] else if (arg_low[cv]) arg_pool[0..] else free_pool[0..];
        // Cost gate: a value with a single read only pays off when the read is
        // far away; `s` registers additionally cost a save/restore pair.
        const span = end - start;
        if (crossing) {
            if (nuse[cv] < 2) continue;
        } else if (nuse[cv] < 2 and span <= 4) continue;

        var picked: u8 = NONE;
        for (pool) |r| {
            var used = false;
            for (act[0..nact]) |e| {
                if (e.reg == r) {
                    used = true;
                    break;
                }
            }
            if (!used) {
                picked = r;
                break;
            }
        }
        if (picked == NONE) {
            nspill += 1;
            continue;
        }
        home[cv] = picked;
        nhome += 1;
        {
            var pi: u4 = 0;
            while (pi < saved_pool.len) : (pi += 1) {
                if (saved_pool[pi] == picked) {
                    sused |= @as(u16, 1) << pi;
                    break;
                }
            }
        }
        act[nact] = .{ .reg = picked, .end = end };
        nact += 1;
    }

    // A callee-saved home is not free: the prologue saves it and the epilogue
    // restores it, eight bytes per register and per function. Only keep the
    // registers whose values give that back; a function that touches eleven `s`
    // registers to serve a handful of two-read values pays more than it saves.
    {
        var gain: [saved_pool.len]u32 = @splat(0);
        var vv: u32 = 0;
        while (vv < nv) : (vv += 1) {
            const h = home[vv];
            if (h == NONE or nuse[vv] == 0) continue;
            var pi: u4 = 0;
            while (pi < saved_pool.len) : (pi += 1) {
                if (saved_pool[pi] == h) {
                    gain[pi] += 2 * nuse[vv] + 2;
                    break;
                }
            }
        }
        vv = 0;
        while (vv < nv) : (vv += 1) {
            const h = home[vv];
            if (h == NONE) continue;
            var pi: u4 = 0;
            while (pi < saved_pool.len) : (pi += 1) {
                if (saved_pool[pi] != h) continue;
                if (gain[pi] <= 10) {
                    home[vv] = NONE;
                    nhome -= 1;
                    sused &= ~(@as(u16, 1) << pi);
                }
                break;
            }
        }
    }

    if (verbose) {
        std.debug.print("regalloc {s}: {d} homes, {d} spilled of {d} cands, saved 0x{x:0>3}\n", .{ f.name, nhome, nspill, nc, sused });
        var vv: u32 = 0;
        while (vv < nv) : (vv += 1) {
            if (home[vv] == NONE) continue;
            std.debug.print("  %{d} [{d}..{d}] -> x{d}\n", .{ vv, def_pos[vv], end_pos[vv], home[vv] });
        }
    }

    return .{ .home = home, .sused = sused, .nhome = nhome, .nspill = nspill };
}

