//! Reassociation of loop bounds: `y < C - x`  ->  `(y + x) < C`.
//!
//! The front end turns `while (j < n - i)` into `%b = sub n, i; %c = slt j, %b`,
//! which the x64 back end emits as four instructions in the loop head:
//!
//!     mov r10d, r12d      ; copy i
//!     mov eax, n
//!     sub eax, r10d       ; n - i
//!     cmp r13d, eax       ; j < n - i
//!
//! After the rewrite the same test is `add` + `cmp reg, imm`:
//!
//!     mov eax, r13d
//!     add eax, r12d       ; j + i
//!     cmp eax, n
//!
//! The rewrite is legal because the comparison only needs the value of the
//! difference; signed overflow would be UB in the source language anyway, and
//! the transform is applied only when the `sub` has exactly one use, that use
//! is the comparison itself, and both live in the same basic block (so the
//! `add` cannot be hoisted above anything the `sub` depended on).

const std = @import("std");
const ir = @import("../ir.zig");

pub var disabled: bool = false;

fn isCmp(op: ir.Op) bool {
    return switch (op) {
        .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => true,
        else => false,
    };
}

pub fn run(f: *ir.Function) usize {
    if (disabled) return 0;
    const ni: usize = f.ninst;
    const nv: usize = f.nvals;
    if (ni == 0 or nv == 0) return 0;
    const a = f.alloc;

    const def_of = a.alloc(u32, nv) catch return 0;
    defer a.free(def_of);
    const bof = a.alloc(u32, ni) catch return 0;
    defer a.free(bof);
    const uses = a.alloc(u32, nv) catch return 0;
    defer a.free(uses);
    @memset(def_of, ir.NO_INST);
    @memset(bof, ir.NO_BLOCK);
    @memset(uses, 0);

    var b: u32 = 0;
    while (b < f.nblocks) : (b += 1) {
        var i = f.blocks[b].first;
        while (i != ir.NO_INST) {
            bof[i] = b;
            const ins = &f.insts[i];
            if (ins.dst != ir.NO_VAL and ins.dst < nv) def_of[ins.dst] = i;
            if (ins.a < nv) uses[ins.a] += 1;
            if (ins.b < nv) uses[ins.b] += 1;
            var k: u8 = 0;
            while (k < ins.nargs) : (k += 1) {
                if (ins.args[k] < nv) uses[ins.args[k]] += 1;
            }
            i = ins.next;
        }
    }

    var n: usize = 0;
    var i: u32 = 0;
    while (i < ni) : (i += 1) {
        const c = &f.insts[i];
        if (!isCmp(c.op)) continue;
        if (c.a == ir.NO_VAL or c.b == ir.NO_VAL) continue;
        if (c.a >= nv or c.b >= nv) continue;
        if (uses[c.b] != 1) continue; // the difference must have this one reader
        const d = def_of[c.b];
        if (d == ir.NO_INST) continue;
        const s = &f.insts[d];
        if (s.op != .sub) continue;
        if (s.a == ir.NO_VAL or s.b == ir.NO_VAL) continue;
        if (s.b == c.a) continue; // `y + y` would need a shift, not an add
        const ca = def_of[s.a];
        if (ca == ir.NO_INST) continue;
        if (f.insts[ca].op != .iconst) continue; // only `C - x`, not `a - x`
        if (bof[d] != bof[i]) continue; // same block: order is guaranteed
        const y = c.a; // left side of the comparison
        const x = s.b; // the subtracted value
        const cval = s.a; // the constant being subtracted from
        const sum = c.b; // the `sub` result the comparison reads
        s.op = .add;
        s.a = y;
        s.b = x;
        c.a = sum; // (y + x) ...
        c.b = cval; // ... < C
        n += 1;
    }
    return n;
}
