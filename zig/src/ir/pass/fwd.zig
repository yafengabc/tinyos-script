//! Intra-block store-to-load forwarding.
//!
//! The IR keeps every value in its own frame slot, so `j = i;` followed by a
//! read of `j` in the same block emits `mov [rbp-x],eax` + `movsxd rcx,[rbp-x]`
//! (b_sort's inner loop pays exactly this pair).  When the store and the load
//! touch the same non-address-taken alloca, the load result is the stored
//! value, so every use of the load can be rewritten to the stored value and the
//! load becomes dead.
//!
//! Constraints (deliberately narrow):
//!   * same basic block, store strictly before the load, no call in between
//!     (a callee could write through a pointer we cannot rule out);
//!   * the stored value and the load result share the same IR type, so no
//!     implicit width change is hidden;
//!   * the alloca is never address-taken, so no aliasing store exists.
//!
//! Slots are never reused, so a rewritten operand keeps its meaning across
//! block boundaries.

const std = @import("std");
const ir = @import("../ir.zig");

/// `--no-fwd`
pub var disabled: bool = false;

/// `--no-noopconv`: keep `ext` nodes that convert a value to its own width.
///
/// The C frontend emits `ext` for every usual-arithmetic conversion, including
/// `int -> int` on a literal, so a loop such as `for (i = 0; i < 500000000;
/// i++)` carries `%k = iconst 5e8` + `%k2 = ext %k, 32`.  Each IR value owns a
/// frame slot, so that identity convert costs a store, a reload and a second
/// slot, and it also defeats the peephole's immediate fold (the constant never
/// reaches the consumer).  Aliasing `%k2 -> %k` removes all three.
pub var noop_conv: bool = true;

pub fn run(f: *ir.Function) void {
    if (disabled) return;
    if (f.ninst == 0 or f.nvals == 0) return;
    const a = f.alloc;
    const ni: usize = f.ninst;
    const nv: usize = f.nvals;
    const nb: usize = f.nblocks;

    const bof = a.alloc(u32, ni) catch return;
    defer a.free(bof);
    const prv = a.alloc(u32, ni) catch return;
    defer a.free(prv);
    const at = a.alloc(bool, nv) catch return;
    defer a.free(at);
    const alias = a.alloc(u32, nv) catch return;
    defer a.free(alias);
    const is_alloca = a.alloc(bool, nv) catch return;
    defer a.free(is_alloca);
    const pending = a.alloc(u32, nv) catch return;
    defer a.free(pending);
    const pending_ty = a.alloc(ir.Type, nv) catch return;
    defer a.free(pending_ty);

    @memset(bof, 0);
    @memset(prv, ir.NO_INST);
    @memset(at, false);
    @memset(alias, ir.NO_VAL);
    @memset(is_alloca, false);
    @memset(pending, ir.NO_VAL);
    @memset(pending_ty, .void);

    // pass 1: address-taken analysis + global instruction -> block map.
    var i: u32 = 0;
    while (i < ni) : (i += 1) {
        const ins = f.insts[i];
        if (ins.op == .alloca) is_alloca[ins.dst] = true;
    }
    var b: u32 = 0;
    while (b < nb) : (b += 1) {
        var prev: u32 = ir.NO_INST;
        var cur = f.blocks[b].first;
        while (cur != ir.NO_INST) : (cur = f.insts[cur].next) {
            bof[cur] = b;
            prv[cur] = prev;
            prev = cur;
            const ins = f.insts[cur];
            switch (ins.op) {
                .load => {
                    if (ins.a < nv and !is_alloca[ins.a]) at[ins.a] = true;
                },
                .store => {
                    if (ins.a < nv and !is_alloca[ins.a]) at[ins.a] = true;
                    if (ins.b < nv and is_alloca[ins.b]) at[ins.b] = true;
                },
                else => {
                    if (ins.a < nv and is_alloca[ins.a]) at[ins.a] = true;
                    if (ins.b < nv and is_alloca[ins.b]) at[ins.b] = true;
                },
            }
            var k: u8 = 0;
            while (k < ins.nargs) : (k += 1) {
                const v = ins.args[k];
                if (v < nv and is_alloca[v]) at[v] = true;
            }
        }
    }

    // pass 2: per block, forward stores into later loads of the same slot.
    var changes: usize = 0;
    b = 0;
    while (b < nb) : (b += 1) {
        @memset(pending, ir.NO_VAL);
        var cur = f.blocks[b].first;
        while (cur != ir.NO_INST) : (cur = f.insts[cur].next) {
            const ins = f.insts[cur];
            switch (ins.op) {
                .call => @memset(pending, ir.NO_VAL),
                .store => {
                    const p = ins.a;
                    if (p < nv and is_alloca[p] and !at[p] and ins.b != ir.NO_VAL and ins.ty != .void) {
                        pending[p] = ins.b;
                        pending_ty[p] = ins.ty;
                    } else if (p < nv and is_alloca[p]) {
                        pending[p] = ir.NO_VAL;
                    }
                },
                .load => {
                    const p = ins.a;
                    if (p < nv and is_alloca[p] and !at[p] and ins.dst != ir.NO_VAL) {
                        const v = pending[p];
                        if (v != ir.NO_VAL and pending_ty[p] == ins.ty) {
                            alias[ins.dst] = v;
                            changes += 1;
                        }
                    }
                },
                else => {},
            }
        }
    }
    // pass 2b: an `ext` that neither widens nor narrows is a register copy.
    // Alias its result to the operand so every use reads the source value and
    // the convert (plus its slot traffic) disappears.
    if (noop_conv) {
        i = 0;
        while (i < ni) : (i += 1) {
            const ins = f.insts[i];
            if (ins.op != .ext) continue;
            if (ins.dst == ir.NO_VAL or ins.a == ir.NO_VAL) continue;
            const dst64 = ins.ty == .i64 or ins.ty == .ptr;
            const bits: u16 = if (ins.imm < 1) 1 else if (ins.imm > 64) 64 else @intCast(ins.imm);
            const noop = if (dst64) bits == 64 else bits == 32;
            if (!noop) continue;
            alias[ins.dst] = ins.a;
            changes += 1;
        }
    }
    if (changes == 0) return;

    // pass 3: rewrite operands, then drop loads whose result is now unused.
    const uses = a.alloc(u32, nv) catch return;
    defer a.free(uses);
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
    i = 0;
    while (i < ni) : (i += 1) {
        const ins = f.insts[i];
        if (ins.op != .load and ins.op != .ext) continue;
        if (ins.dst == ir.NO_VAL) continue;
        if (alias[ins.dst] == ir.NO_VAL) continue;
        if (uses[ins.dst] != 0) continue;
        if (prv[i] == ir.NO_INST) {
            f.blocks[bof[i]].first = ins.next;
        } else {
            f.insts[prv[i]].next = ins.next;
        }
        if (ins.next != ir.NO_INST) prv[ins.next] = prv[i];
    }
}

fn resolve(alias: []const u32, v: u32) u32 {
    var x = v;
    var guard: usize = 0;
    while (x < alias.len and alias[x] != ir.NO_VAL and guard < 16) : (guard += 1) x = alias[x];
    return x;
}
