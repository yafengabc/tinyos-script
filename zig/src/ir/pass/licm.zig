//! Loop-invariant code motion, restricted to the shapes this IR can hoist
//! safely without SSA renaming (values live in per-value frame slots, so a def
//! may simply be moved earlier as long as it executes before the loop header).
//!
//! What is hoisted from a natural loop (header = back-edge target):
//!   * pure integer ALU / compare defs whose operands are all invariant, and
//!   * `.load` of an alloca that is never address-taken and never stored to
//!     inside the loop (promoted scalars: reading `i` in the inner loop is the
//!     common case, `299 - i` in b_sort is exactly this),
//! but only when every use of the def is also inside the loop, so a loop that
//! never runs cannot leave a value undefined for an outside user.
//!
//! The destination is the loop's unique non-loop predecessor block (no
//! preheader is synthesized: loops with 0 or 2+ outside predecessors are left
//! alone). Pure ops are speculatively safe; alloca loads cannot fault.

const std = @import("std");
const ir = @import("../ir.zig");

/// LICM is opt-in (`--licm`): measured +1.7 ms (+2%) on b_sort, because a
/// hoisted value has to live in a frame slot and the loop head then pays a
/// memory load instead of two ALU ops.  See results.md 8.19.
pub var disabled: bool = true;
/// `--licm-runtime`: also run on the embedded runtime TU.
pub var runtime_enabled: bool = false;
/// Debug aid: `--licm-trace` prints every hoist.
pub var trace: bool = false;

fn isPure(op: ir.Op) bool {
    return switch (op) {
        .add, .sub, .mul, .b_and, .b_or, .b_xor, .shl, .lshr, .ashr, .neg, .bnot, .not => true,
        .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => true,
        else => false,
    };
}

fn operandCount(op: ir.Op) u8 {
    return switch (op) {
        .neg, .bnot, .not, .zext, .load, .br, .brcond, .ret, .unreach => 1,
        else => 2,
    };
}

pub fn run(f: *ir.Function) void {
    if (disabled) return;
    const n = f.nblocks;
    if (n < 2 or f.ninst == 0 or f.nvals == 0) return;
    const a = f.alloc;
    const ni: usize = f.ninst;
    const nv: usize = f.nvals;
    const nb: usize = n;

    const bof = a.alloc(u32, ni) catch return;
    defer a.free(bof);
    const prv = a.alloc(u32, ni) catch return;
    defer a.free(prv);
    const def_of = a.alloc(u32, nv) catch return;
    defer a.free(def_of);
    const inl = a.alloc(bool, nb) catch return;
    defer a.free(inl);
    const outside_use = a.alloc(bool, nv) catch return;
    defer a.free(outside_use);
    const at = a.alloc(bool, nv) catch return;
    defer a.free(at);
    const stored = a.alloc(bool, nv) catch return;
    defer a.free(stored);

    @memset(bof, ir.NO_BLOCK);
    @memset(prv, ir.NO_INST);
    @memset(def_of, ir.NO_INST);

    // inst -> block, chain predecessor, value -> def inst.
    var b: u32 = 0;
    while (b < n) : (b += 1) {
        var i = f.blocks[b].first;
        var last: u32 = ir.NO_INST;
        while (i != ir.NO_INST) {
            bof[i] = b;
            prv[i] = last;
            if (f.insts[i].dst != ir.NO_VAL and f.insts[i].dst < nv) def_of[f.insts[i].dst] = i;
            last = i;
            i = f.insts[i].next;
        }
    }

    // Allocas whose address escapes: any direct use other than load/store, and
    // any gep at all (arrays, struct fields, out-params).
    @memset(at, false);
    {
        var i: u32 = 0;
        while (i < ni) : (i += 1) {
            const ins = &f.insts[i];
            if (ins.op == .alloca) continue;
            if (ins.op == .call) {
                var k: u8 = 0;
                while (k < ins.nargs and k < ins.args.len) : (k += 1) {
                    const v = ins.args[k];
                    if (v == ir.NO_VAL or v >= nv) continue;
                    const d = def_of[v];
                    if (d != ir.NO_INST and f.insts[d].op == .alloca) at[v] = true;
                }
                continue;
            }
            const cnt = operandCount(ins.op);
            var k: u8 = 0;
            while (k < cnt) : (k += 1) {
                const v = if (k == 0) ins.a else ins.b;
                if (v == ir.NO_VAL or v >= nv) continue;
                const d = def_of[v];
                if (d == ir.NO_INST) continue;
                if (f.insts[d].op != .alloca) continue;
                // Only the pointer operand of a load/store keeps the alloca
                // "unseen". Storing the alloca's address into another variable
                // (`char *p = buf;`) lets the loop write through that pointer,
                // so such allocas must never be treated as invariant.
                const ok = (ins.op == .load and k == 0) or (ins.op == .store and k == 0);
                if (!ok) at[v] = true;
            }
        }
    }

    b = 0;
    while (b < n) : (b += 1) {
        const term = f.blocks[b].last;
        if (term == ir.NO_INST) continue;
        var edges: [2]u32 = .{ ir.NO_BLOCK, ir.NO_BLOCK };
        var nedge: usize = 0;
        switch (f.insts[term].op) {
            .br => {
                edges[0] = f.insts[term].target;
                nedge = 1;
            },
            .brcond => {
                edges[0] = f.insts[term].target;
                edges[1] = f.insts[term].target2;
                nedge = 2;
            },
            else => {},
        }
        var e: usize = 0;
        while (e < nedge) : (e += 1) {
            const tgt = edges[e];
            if (tgt == ir.NO_BLOCK or tgt > b) continue;
            _ = hoistLoop(f, tgt, b, bof, prv, def_of, inl, outside_use, at, stored);
        }
    }
}

fn hoistLoop(
    f: *ir.Function,
    h: u32,
    latch: u32,
    bof: []u32,
    prv: []u32,
    def_of: []const u32,
    inl: []bool,
    outside_use: []bool,
    at: []const bool,
    stored: []bool,
) usize {
    const n = f.nblocks;
    const nv: usize = f.nvals;
    // Reverse DFS from the latch, stopping at the header.
    @memset(inl, false);
    inl[h] = true;
    var stack_buf: [256]u32 = undefined;
    var heap: []u32 = &.{};
    defer if (heap.len > 0) f.alloc.free(heap);
    var stack: []u32 = stack_buf[0..];
    var sp: usize = 0;
    inl[latch] = true;
    if (latch != h) {
        stack[sp] = latch;
        sp += 1;
    }
    while (sp > 0) {
        sp -= 1;
        const x = stack[sp];
        if (x < h) return 0; // non-contiguous region: give up
        var p: u32 = 0;
        while (p < n) : (p += 1) {
            if (p == x or p == h or inl[p]) continue;
            const t = f.blocks[p].last;
            if (t == ir.NO_INST) continue;
            var is_pred = false;
            switch (f.insts[t].op) {
                .br => is_pred = f.insts[t].target == x,
                .brcond => is_pred = f.insts[t].target == x or f.insts[t].target2 == x,
                else => {},
            }
            if (!is_pred) continue;
            inl[p] = true;
            if (sp == stack.len) {
                const bigger = f.alloc.alloc(u32, stack.len * 2) catch return 0;
                @memcpy(bigger[0..sp], stack[0..sp]);
                if (heap.len > 0) f.alloc.free(heap);
                heap = bigger;
                stack = bigger;
            }
            stack[sp] = p;
            sp += 1;
        }
    }

    // Unique non-loop predecessor = preheader.
    var pre: u32 = ir.NO_BLOCK;
    var np: usize = 0;
    {
        var p: u32 = 0;
        while (p < n) : (p += 1) {
            if (inl[p]) continue;
            const t = f.blocks[p].last;
            if (t == ir.NO_INST) continue;
            var is_pred = false;
            switch (f.insts[t].op) {
                .br => is_pred = f.insts[t].target == h,
                .brcond => is_pred = f.insts[t].target == h or f.insts[t].target2 == h,
                else => {},
            }
            if (!is_pred) continue;
            pre = p;
            np += 1;
        }
    }
    if (np != 1 or pre == ir.NO_BLOCK) return 0;
    if (f.blocks[pre].last == ir.NO_INST) return 0;

    // Allocas written inside the loop.
    @memset(stored, false);
    {
        var b: u32 = 0;
        while (b < n) : (b += 1) {
            if (!inl[b]) continue;
            var i = f.blocks[b].first;
            while (i != ir.NO_INST) {
                const ins = &f.insts[i];
                if (ins.op == .store and ins.a != ir.NO_VAL and ins.a < nv) stored[ins.a] = true;
                i = ins.next;
            }
        }
    }

    // Values whose def is in the loop but which are used outside it.
    @memset(outside_use, false);
    {
        var i: u32 = 0;
        while (i < f.ninst) : (i += 1) {
            const ins = &f.insts[i];
            if (ins.op == .alloca) continue;
            // an earlier pass may have unlinked this inst (fwd drops dead loads)
            if (bof[i] == ir.NO_BLOCK) continue;
            const cnt = operandCount(ins.op);
            var k: u8 = 0;
            while (k < cnt) : (k += 1) {
                const v = if (k == 0) ins.a else ins.b;
                if (v == ir.NO_VAL or v >= nv) continue;
                const d = def_of[v];
                if (d == ir.NO_INST or bof[d] == ir.NO_BLOCK) continue;
                if (inl[bof[d]] and !inl[bof[i]]) outside_use[v] = true;
            }
        }
    }

    const pt = f.blocks[pre].last;
    var cursor: u32 = prv[pt];
    var count: usize = 0;

    var b: u32 = 0;
    while (b < n) : (b += 1) {
        if (!inl[b]) continue;
        var i = f.blocks[b].first;
        while (i != ir.NO_INST) {
            const next = f.insts[i].next;
            const ins = &f.insts[i];
            if (invariant(f, ins, h, inl, bof, def_of, outside_use, at, stored)) {
                if (trace) std.debug.print("licm: h={d} pre={d} hoist %{d} {s}\n", .{ h, pre, ins.dst, @tagName(ins.op) });
                if (prv[i] != ir.NO_INST) f.insts[prv[i]].next = next else f.blocks[b].first = next;
                if (next != ir.NO_INST) prv[next] = prv[i];
                f.insts[i].next = pt;
                if (cursor == ir.NO_INST) f.blocks[pre].first = i else f.insts[cursor].next = i;
                prv[i] = cursor;
                prv[pt] = i;
                cursor = i;
                bof[i] = pre;
                count += 1;
            }
            i = next;
        }
    }
    return count;
}

fn invariant(
    f: *ir.Function,
    ins: *const ir.Inst,
    h: u32,
    inl: []const bool,
    bof: []const u32,
    def_of: []const u32,
    outside_use: []const bool,
    at: []const bool,
    stored: []const bool,
) bool {
    const nv: usize = f.nvals;
    if (ins.dst == ir.NO_VAL or ins.dst >= nv) return false;
    if (outside_use[ins.dst]) return false;
    if (ins.op == .load) {
        if (ins.a == ir.NO_VAL or ins.a >= nv) return false;
        const d = def_of[ins.a];
        if (d == ir.NO_INST) return false;
        if (f.insts[d].op != .alloca) return false;
        if (at[ins.a] or stored[ins.a]) return false;
        return true;
    }
    if (!isPure(ins.op)) return false;
    const cnt = operandCount(ins.op);
    var k: u8 = 0;
    while (k < cnt) : (k += 1) {
        const v = if (k == 0) ins.a else ins.b;
        if (v == ir.NO_VAL) continue;
        if (v >= nv) return false;
        const d = def_of[v];
        if (d == ir.NO_INST) return false;
        // Constants are never moved (the emitter folds them into immediates,
        // and a hoisted constant would turn `add eax, 1` into a slot load), but
        // they do count as invariant for the user that is being hoisted.
        if (f.insts[d].op == .iconst) continue;
        const db = bof[d];
        if (db == ir.NO_BLOCK) return false;
        if (inl[db]) return false; // still defined inside the loop
        if (db >= h) return false; // must be laid out before the header
    }
    return true;
}
