//! Call inlining: clone a small, non-recursive callee body into its call site.
//!
//! Only the shape the C front end produces for a leaf helper is targeted
//! (`static int mix(int a, int b) { return ...; }`): a handful of instructions,
//! no variadics, no `main`.  The clone keeps the callee's own value numbering
//! by re-appending every instruction to the caller (which hands out fresh
//! value ids for free), then rewrites operands through a value/block map.
//!
//! Frame details that matter:
//!  - `alloca imm` is a slot index, so every cloned alloca is rebased by the
//!    caller's current `nmem` and `nmem` is bumped by the callee's usage;
//!  - the call result gets one fresh slot in the caller: each cloned `ret`
//!    stores into it and jumps to the continuation block, where a `load`
//!    produces the value every former use of the call now reads.
//!
//! `--no-inl` turns the pass off, `--inl-max=N` moves the size cap.
const std = @import("std");
const ir = @import("../ir.zig");

pub var disabled: bool = false;
/// Instructions in the callee body above which it is not cloned.
pub var max_insts: u32 = 24;
/// Cap on how many times one callee may be cloned into a single function.
pub var max_per_callee: u32 = 8;
/// Cap on the total number of clone sites per function (code-size guard).
pub var max_per_func: u32 = 32;
pub var report: bool = false;
/// Keep `static` bodies that lost their last call site to a clone.
pub var prune_disabled: bool = false;

const MAX_VALS = 96;
const MAX_BLOCKS = 32;
const MAX_CLONES = 256;

pub fn run(prog: *ir.Program) void {
    if (disabled) {
        // `-Oz` / `--no-inl` still want unused functions swept.
        if (!prune_disabled) pruneDead(prog);
        return;
    }
    const counts = prog.alloc.alloc(u32, @max(prog.nfuncs, 1)) catch return;
    defer prog.alloc.free(counts);
    var fi: u32 = 0;
    while (fi < prog.nfuncs) : (fi += 1) {
        @memset(counts, 0);
        var ntot: u32 = 0;
        var ii: u32 = 0;
        while (true) {
            const f = &prog.funcs[fi];
            if (ii >= f.ninst) break;
            const ins = f.insts[ii];
            defer ii += 1;
            if (ins.op != .call or ins.imm < 0) continue;
            const gi: u32 = @intCast(ins.imm);
            if (gi >= prog.nfuncs) continue;
            if (!canInline(prog, fi, gi)) continue;
            if (counts[gi] >= max_per_callee or ntot >= max_per_func) continue;
            if (inlineAt(prog, fi, ii)) {
                counts[gi] += 1;
                ntot += 1;
                if (report) {
                    const f2 = &prog.funcs[fi];
                    std.debug.print("zsc: inlined {s}@{d} into {s} ({d} insts)\n", .{ prog.funcs[gi].name, ii, f2.name, prog.funcs[gi].ninst });
                }
            }
        }
    }
    if (!prune_disabled) pruneDead(prog);
}

/// Drop `static` helpers whose every call site was cloned: the clone makes the
/// original body unreachable, and keeping it would grow the image for nothing
/// (`b_fib` otherwise carries one extra code page).
pub fn pruneDead(prog: *ir.Program) void {
    const n = prog.nfuncs;
    if (n == 0) return;
    const calls = prog.alloc.alloc(u32, n) catch return;
    defer prog.alloc.free(calls);
    const addrs = prog.alloc.alloc(u32, n) catch return;
    defer prog.alloc.free(addrs);
    @memset(calls, 0);
    @memset(addrs, 0);
    var fi: u32 = 0;
    while (fi < n) : (fi += 1) {
        const f = &prog.funcs[fi];
        if (!f.defined) continue;
        var i: u32 = 0;
        while (i < f.ninst) : (i += 1) {
            const ins = f.insts[i];
            const tgt: i64 = switch (ins.op) {
                .call, .faddr => ins.imm,
                else => continue,
            };
            if (tgt < 0 or @as(u32, @intCast(tgt)) >= n) continue;
            if (ins.op == .call) calls[@intCast(tgt)] += 1 else addrs[@intCast(tgt)] += 1;
        }
    }
    fi = 0;
    while (fi < n) : (fi += 1) {
        const f = &prog.funcs[fi];
        // `local` = `static`: no other translation unit can name it, so an
        // un-called, un-addressed body is dead.
        if (!f.defined or !f.local or f.nblocks == 0) continue;
        if (std.mem.eql(u8, f.name, "main")) continue;
        if (calls[fi] != 0 or addrs[fi] != 0) continue;
        f.defined = false;
        if (report) std.debug.print("zsc: dropped {s} (no call site left)\n", .{f.name});
    }
}

fn canInline(prog: *ir.Program, fi: u32, gi: u32) bool {
    if (gi == fi) return false; // self recursion: never worth it at this size
    const c = &prog.funcs[gi];
    if (!c.defined or c.variadic) return false;
    // A recursive body cannot be flattened, and cloning it once per call site
    // only multiplies the code: `fib` would be copied 8 times into `main` for
    // no gain, because the clone still recurses.
    if (selfCalls(c, gi)) return false;
    if (c.nblocks == 0 or c.nblocks > MAX_BLOCKS) return false;
    if (c.ninst > max_insts or c.nvals > MAX_VALS) return false;
    // A clone that itself contains calls is fine, but a body that never
    // returns (infinite loop) would leave the continuation unreachable.
    return hasRet(c);
}

fn selfCalls(f: *const ir.Function, gi: u32) bool {
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = f.insts[i];
        if (ins.op == .call and ins.imm >= 0 and @as(u32, @intCast(ins.imm)) == gi) return true;
    }
    return false;
}

fn hasRet(f: *const ir.Function) bool {
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) if (f.insts[i].op == .ret) return true;
    return false;
}

fn findBlock(f: *const ir.Function, idx: u32) ?u32 {
    var b: u32 = 0;
    while (b < f.nblocks) : (b += 1) {
        var it = f.blocks[b].first;
        while (it != ir.NO_INST) : (it = f.insts[it].next) {
            if (it == idx) return b;
        }
    }
    return null;
}

fn prevIn(f: *const ir.Function, b: u32, idx: u32) u32 {
    var it = f.blocks[b].first;
    var pv: u32 = ir.NO_INST;
    while (it != ir.NO_INST) : (it = f.insts[it].next) {
        if (it == idx) return pv;
        pv = it;
    }
    return ir.NO_INST;
}

fn subst(f: *ir.Function, old: u32, new: u32) void {
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const p = &f.insts[i];
        if (p.a == old) p.a = new;
        if (p.b == old) p.b = new;
        var k: u32 = 0;
        while (k < p.nargs) : (k += 1) {
            if (p.args[k] == old) p.args[k] = new;
        }
    }
}

fn mapVal(vmap: *const [MAX_VALS]u32, v: u32) u32 {
    if (v == ir.NO_VAL or v >= MAX_VALS) return v;
    const m = vmap[v];
    return if (m == ir.NO_VAL) v else m;
}

fn inlineAt(prog: *ir.Program, fi: u32, ii: u32) bool {
    const call = prog.funcs[fi].insts[ii];
    const gi: u32 = @intCast(call.imm);
    if (call.next == ir.NO_INST) return false;
    const b = findBlock(&prog.funcs[fi], ii) orelse return false;
    var f = &prog.funcs[fi];

    if (call.nargs < prog.funcs[gi].nparams) return false;
    const ret_void = prog.funcs[gi].ret_void;
    const want_result = call.dst != ir.NO_VAL and !ret_void;

    // 1. Result slot in the caller's frame, linked in front of the call so the
    //    cloned `ret`s can store into it.
    var slot_ptr: u32 = ir.NO_VAL;
    if (want_result) {
        // `.dst = 0` is the "this instruction produces a value" marker:
        // `newInst` only allocates a value id when dst != NO_VAL, then
        // overwrites the field with the real id.
        const si = f.newInst(.{ .op = .alloca, .ty = .ptr, .dst = 0, .imm = @intCast(f.nmem) });
        if (si == ir.NO_INST) return false;
        f.nmem += 1;
        slot_ptr = f.insts[si].dst;
        const pv = prevIn(f, b, ii);
        f.insts[si].next = ii;
        if (pv == ir.NO_INST) f.blocks[b].first = si else f.insts[pv].next = si;
    }

    // 2. Split the block: everything after the call moves to `cont`.
    const cont = f.newBlock();
    if (cont == ir.NO_BLOCK) return false;
    f.blocks[cont] = .{ .first = f.insts[ii].next, .last = f.blocks[b].last };
    f.blocks[b].last = ii;
    f.insts[ii].next = ir.NO_INST;

    const alloca_base = f.nmem;
    f.nmem += prog.funcs[gi].nmem;

    // 3. Fresh blocks for the clone.
    var bmap: [MAX_BLOCKS]u32 = @splat(ir.NO_BLOCK);
    var vmap: [MAX_VALS]u32 = @splat(ir.NO_VAL);
    var gb: u32 = 0;
    while (gb < prog.funcs[gi].nblocks) : (gb += 1) {
        bmap[gb] = f.newBlock();
        if (bmap[gb] == ir.NO_BLOCK) return false;
    }

    // 4. Clone the body (values get fresh ids from `append`).
    var newi: [MAX_CLONES]u32 = undefined;
    var nk: usize = 0;
    gb = 0;
    while (gb < prog.funcs[gi].nblocks) : (gb += 1) {
        const g = &prog.funcs[gi];
        var it = g.blocks[gb].first;
        while (it != ir.NO_INST) : (it = g.insts[it].next) {
            const ci = &g.insts[it];
            if (ci.op == .arg) {
                const k: u32 = @intCast(ci.imm);
                vmap[ci.dst] = if (k < call.nargs) call.args[k] else ir.NO_VAL;
                continue;
            }
            var nc = ci.*;
            nc.next = ir.NO_INST;
            // Keep the original dst as the "has a value" marker: `append`
            // hands out the real id and writes it back.
            nc.dst = ci.dst;
            if (nc.op == .alloca) nc.imm += @intCast(alloca_base);
            const ni = f.append(bmap[gb], nc);
            if (ni == ir.NO_INST) return false;
            if (ci.dst != ir.NO_VAL) vmap[ci.dst] = f.insts[ni].dst;
            if (nk < MAX_CLONES) {
                newi[nk] = ni;
                nk += 1;
            }
        }
    }

    // 5. Rewrite operands now that every value id is known (a use may appear
    //    in an earlier block than its def, e.g. a loop back edge).
    var k: usize = 0;
    while (k < nk) : (k += 1) {
        const p = &f.insts[newi[k]];
        p.a = mapVal(&vmap, p.a);
        p.b = mapVal(&vmap, p.b);
        var j: u32 = 0;
        while (j < p.nargs) : (j += 1) p.args[j] = mapVal(&vmap, p.args[j]);
        if (p.target != ir.NO_BLOCK and p.target < MAX_BLOCKS and bmap[p.target] != ir.NO_BLOCK) p.target = bmap[p.target];
        if (p.target2 != ir.NO_BLOCK and p.target2 < MAX_BLOCKS and bmap[p.target2] != ir.NO_BLOCK) p.target2 = bmap[p.target2];
    }

    // 6. Turn every `ret` into `[slot] = v; br cont`.
    k = 0;
    while (k < nk) : (k += 1) {
        const ni = newi[k];
        if (f.insts[ni].op != .ret) continue;
        const rty = f.insts[ni].ty;
        const rv = f.insts[ni].a;
        if (rv != ir.NO_VAL and slot_ptr != ir.NO_VAL) {
            const st = f.newInst(.{ .op = .store, .ty = rty, .a = slot_ptr, .b = rv });
            if (st == ir.NO_INST) return false;
            const rblk = findBlock(f, ni) orelse return false;
            const pv = prevIn(f, rblk, ni);
            f.insts[st].next = ni;
            if (pv == ir.NO_INST) f.blocks[rblk].first = st else f.insts[pv].next = st;
        }
        f.insts[ni].op = .br;
        f.insts[ni].a = ir.NO_VAL;
        f.insts[ni].b = ir.NO_VAL;
        f.insts[ni].ty = .void;
        f.insts[ni].target = cont;
        f.insts[ni].target2 = ir.NO_BLOCK;
    }

    // 7. The call itself becomes the jump into the cloned entry block.
    f.insts[ii].op = .br;
    f.insts[ii].dst = ir.NO_VAL;
    f.insts[ii].a = ir.NO_VAL;
    f.insts[ii].b = ir.NO_VAL;
    f.insts[ii].ty = .void;
    f.insts[ii].target = bmap[0];
    f.insts[ii].target2 = ir.NO_BLOCK;

    // 8. Continuation re-loads the result, and former uses of the call value
    //    read the load instead.
    if (want_result) {
        const ld = f.newInst(.{ .op = .load, .ty = call.ty, .src_ty = call.ty, .dst = 0, .a = slot_ptr });
        if (ld == ir.NO_INST) return false;
        f.insts[ld].next = f.blocks[cont].first;
        f.blocks[cont].first = ld;
        subst(f, call.dst, f.insts[ld].dst);
    }
    return true;
}
