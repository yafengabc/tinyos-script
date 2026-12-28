//! Cross-block store-to-load forwarding for locals that never escape.
//!
//! `fwd.zig` only forwards a store into a load inside one block.  That leaves
//! the commonest shape in real code untouched: a local assigned once in a
//! prologue (or in a loop body) and then read from several blocks.  Every such
//! read is a full slot round-trip (`c.lwsp` of the address, `lw`, `c.swsp` of
//! the result), so forwarding them is the cheapest instruction-count win the
//! slot model has left.
//!
//! A load is replaced by the value of the store that dominates it.  The alloca
//! must hold exactly **one** store in the whole function: with a second store
//! anywhere, the value at the load can come from a previous loop iteration
//! through the back edge, which dominance alone cannot see (`for (i = 0; ...)`
//! reads `i` in the header, after the body has already bumped it).  Dominance
//! plus "single assignment" is the cheap sound subset; the general case needs
//! phis, which this IR does not have.
//!
//!   * the alloca must never be address-taken, so no other instruction can
//!     write through it (a call cannot reach it either — that is what escape
//!     status buys us, and why no "no call in between" rule is needed here);
//!   * the store must dominate the load — in another block via the dominator
//!     tree, inside one block by program order;
//!   * value width must match exactly, so no implicit conversion is hidden.
//!
//! Once no load of an alloca is left, its stores are dead, and with them the
//! `alloca` itself: the frame slot goes away too, which is RAM as well as code.

const std = @import("std");
const ir = @import("../ir.zig");
const dom = @import("../dom.zig");

/// `--no-memfwd`
pub var disabled: bool = false;

const AMBIGUOUS: u32 = 0xFFFF_FFFE;

pub fn run(f: *ir.Function) void {
    if (disabled) return;
    if (f.ninst == 0 or f.nvals == 0 or f.nblocks == 0) return;
    const alloc = f.alloc;
    const ni: usize = f.ninst;
    const nv: usize = f.nvals;
    const nb: usize = f.nblocks;

    const is_alloca = alloc.alloc(bool, nv) catch return;
    defer alloc.free(is_alloca);
    const esc = alloc.alloc(bool, nv) catch return;
    defer alloc.free(esc);
    const read = alloc.alloc(bool, nv) catch return;
    defer alloc.free(read);
    const blk = alloc.alloc(u32, ni) catch return;
    defer alloc.free(blk);
    const pos = alloc.alloc(u32, ni) catch return;
    defer alloc.free(pos);
    const alias = alloc.alloc(u32, nv) catch return;
    defer alloc.free(alias);
    const keep = alloc.alloc(bool, ni) catch return;
    defer alloc.free(keep);

    @memset(is_alloca, false);
    @memset(esc, false);
    @memset(read, false);
    @memset(blk, ir.NO_BLOCK);
    @memset(pos, 0);
    @memset(alias, ir.NO_VAL);
    @memset(keep, true);

    var i: u32 = 0;
    while (i < ni) : (i += 1) {
        const ins = f.insts[i];
        if (ins.op == .alloca and ins.dst < nv) is_alloca[ins.dst] = true;
    }

    // Block map, in-block position, and escape analysis, in one walk.
    var b: u32 = 0;
    while (b < nb) : (b += 1) {
        var p: u32 = 0;
        var cur = f.blocks[b].first;
        while (cur != ir.NO_INST and cur < ni) : (cur = f.insts[cur].next) {
            blk[cur] = b;
            pos[cur] = p;
            p += 1;
            const ins = f.insts[cur];
            // A load or store *through* the alloca's own address is the use we
            // want; anything else hands the address out.
            if (ins.a < nv and is_alloca[ins.a] and ins.op != .load and ins.op != .store) esc[ins.a] = true;
            if (ins.b < nv and is_alloca[ins.b]) esc[ins.b] = true;
            var k: u8 = 0;
            while (k < ins.nargs) : (k += 1) {
                if (ins.args[k] < nv and is_alloca[ins.args[k]]) esc[ins.args[k]] = true;
            }
        }
    }

    // The single store of each alloca, and how many it has (only a
    // single-assignment alloca may be forwarded — see the header).
    const sfirst = alloc.alloc(u32, nv) catch return;
    defer alloc.free(sfirst);
    const nstores = alloc.alloc(u32, nv) catch return;
    defer alloc.free(nstores);
    @memset(sfirst, ir.NO_INST);
    @memset(nstores, 0);
    i = 0;
    while (i < ni) : (i += 1) {
        const ins = f.insts[i];
        if (ins.op != .store or blk[i] == ir.NO_BLOCK) continue;
        const p = ins.a;
        if (p >= nv or !is_alloca[p] or esc[p]) continue;
        if (ins.ty == .void or ins.b == ir.NO_VAL) continue;
        sfirst[p] = i;
        nstores[p] += 1;
    }

    var cfg = dom.build(f.alloc, f) catch return;
    defer cfg.deinit();

    var changes: usize = 0;
    i = 0;
    while (i < ni) : (i += 1) {
        const ins = f.insts[i];
        if (ins.op != .load) continue;
        if (blk[i] == ir.NO_BLOCK or ins.dst >= nv) continue;
        const p = ins.a;
        if (p >= nv or !is_alloca[p] or esc[p]) continue;
        if (nstores[p] != 1) continue;
        const s = sfirst[p];
        if (s == ir.NO_INST or f.insts[s].ty != ins.ty) continue;
        if (!before(&cfg, blk, pos, s, i)) continue;
        alias[ins.dst] = f.insts[s].b;
        changes += 1;
    }
    if (changes == 0) return;

    // Rewrite operands, then decide what survives.
    const uses = alloc.alloc(u32, nv) catch return;
    defer alloc.free(uses);
    @memset(uses, 0);
    i = 0;
    while (i < ni) : (i += 1) {
        const ins = &f.insts[i];
        if (ins.a < nv and alias[ins.a] != ir.NO_VAL) ins.a = resolve(alias, ins.a);
        if (ins.b < nv and alias[ins.b] != ir.NO_VAL) ins.b = resolve(alias, ins.b);
        var k: u8 = 0;
        while (k < ins.nargs) : (k += 1) {
            if (ins.args[k] < nv and alias[ins.args[k]] != ir.NO_VAL) ins.args[k] = resolve(alias, ins.args[k]);
        }
        if (ins.a < nv) uses[ins.a] += 1;
        if (ins.b < nv) uses[ins.b] += 1;
        k = 0;
        while (k < ins.nargs) : (k += 1) {
            if (ins.args[k] < nv) uses[ins.args[k]] += 1;
        }
    }

    // A forwarded load whose result nobody reads is dead.
    i = 0;
    while (i < ni) : (i += 1) {
        const ins = f.insts[i];
        if (ins.op != .load) continue;
        if (ins.dst == ir.NO_VAL or ins.dst >= nv) continue;
        if (alias[ins.dst] == ir.NO_VAL or uses[ins.dst] != 0) continue;
        keep[i] = false;
    }
    // Whatever load is left keeps its alloca alive.
    b = 0;
    while (b < nb) : (b += 1) {
        var cur = f.blocks[b].first;
        while (cur != ir.NO_INST and cur < ni) : (cur = f.insts[cur].next) {
            const ins = f.insts[cur];
            if (ins.op != .load or !keep[cur]) continue;
            if (ins.a < nv and is_alloca[ins.a]) read[ins.a] = true;
        }
    }
    // An alloca with no reader left: its slot, its stores and itself all go.
    i = 0;
    while (i < ni) : (i += 1) {
        const ins = f.insts[i];
        if (ins.op == .store) {
            const p = ins.a;
            if (p < nv and is_alloca[p] and !esc[p] and !read[p]) keep[i] = false;
        } else if (ins.op == .alloca) {
            const p = ins.dst;
            if (p < nv and !esc[p] and !read[p]) keep[i] = false;
        }
    }

    // Relink every block from the keep map.
    b = 0;
    while (b < nb) : (b += 1) {
        var first: u32 = ir.NO_INST;
        var last: u32 = ir.NO_INST;
        var cur = f.blocks[b].first;
        while (cur != ir.NO_INST and cur < ni) : (cur = f.insts[cur].next) {
            if (!keep[cur]) continue;
            if (first == ir.NO_INST) first = cur else f.insts[last].next = cur;
            last = cur;
        }
        if (last != ir.NO_INST) f.insts[last].next = ir.NO_INST;
        f.blocks[b].first = first;
        if (first == ir.NO_INST) f.blocks[b].last = ir.NO_INST;
    }
}

fn before(cfg: *const dom.Cfg, blk: []const u32, pos: []const u32, s: u32, l: u32) bool {
    const bs = blk[s];
    const bl = blk[l];
    if (bs == ir.NO_BLOCK or bl == ir.NO_BLOCK) return false;
    if (bs == bl) return pos[s] < pos[l];
    return cfg.dominates(bs, bl);
}

fn resolve(alias: []const u32, v: u32) u32 {
    var x = v;
    var guard: usize = 0;
    while (x < alias.len and alias[x] != ir.NO_VAL and guard < 16) : (guard += 1) x = alias[x];
    return x;
}
