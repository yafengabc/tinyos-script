//! Constant folding, algebraic identities, and the DCE that keeps a folded
//! expression from leaving dead `iconst`s behind.
//!
//! Why this pass exists: zsc had **no** folding anywhere in `src/ir/`, so a
//! program whose every operand is known at compile time still ran every
//! instruction at run time.  `a = 3; return a + 4;` cost two instructions
//! instead of one `li a0, 7`, and `if (0) ...` / `while (i < 10)` over
//! constants still emitted the whole body.  Folding turns those into one
//! constant, which is both bytes and cycles on every target.
//!
//! Scope of this version: **i32 arithmetic only**.  `src_ty`/`ty` widths below
//! 32 or `i64` operands are skipped rather than modelled — that keeps the wrap
//! and signedness rules in one place while covering the C `int` code that
//! dominates real input.  Float and pointer compares are left alone.
//!
//! Function-local, no CFG analysis: folding is order-independent, so one walk
//! over the instruction list per round is enough, and `run` repeats until the
//! round reports no change (a folded `add` can enable a parent `mul`, and the
//! identity rewrites only become visible after the replacement map is applied).
//!
//! Every rewrite either
//!   * turns the instruction into an `iconst` in place (preserving `dst` and
//!     `next`, so no use site has to change), or
//!   * records `repl[dst] = other_value`, which is applied to every operand in
//!     one final sweep (`phi` args included).
//!
//! `brcond` on a constant becomes an unconditional `br`.  That changes no block
//! predecessor set — both targets stay predecessors — so `phi` args stay valid
//! and no edge fixup is needed.  Unreachable blocks are left in place (removing
//! them, and the corresponding `phi` inputs, is a separate job).
//!
//! `--no-fold` disables the whole pass.

const std = @import("std");
const ir = @import("../ir.zig");

/// `--no-fold`
pub var disabled: bool = false;

/// A folded `add` can make a parent foldable in the next round; 8 is far more
/// than any real expression chain needs.
const MAX_ROUNDS: usize = 8;

pub fn run(f: *ir.Function) void {
    if (disabled) return;
    if (f.ninst == 0 or f.nvals == 0) return;
    var round: usize = 0;
    while (round < MAX_ROUNDS) : (round += 1) {
        if (!oneRound(f)) return;
    }
}

fn oneRound(f: *ir.Function) bool {
    const alloc = f.alloc;
    const ni: usize = f.ninst;
    const nv: usize = f.nvals;

    const vdef = alloc.alloc(u32, nv) catch return false;
    defer alloc.free(vdef);
    @memset(vdef, ir.NO_INST);

    const repl = alloc.alloc(u32, nv) catch return false;
    defer alloc.free(repl);
    @memset(repl, ir.NO_VAL);

    var i: u32 = 0;
    while (i < ni) : (i += 1) {
        const ins = f.insts[i];
        if (ins.dst < nv) vdef[ins.dst] = i;
    }

    var changed = false;

    // ---- arithmetic, bitwise, shifts, comparisons -------------------------
    i = 0;
    while (i < ni) : (i += 1) {
        const ins = f.insts[i];
        if (ins.dst >= nv) continue;
        switch (ins.op) {
            .add, .sub, .mul, .sdiv, .srem, .udiv, .urem => {},
            .b_and, .b_or, .b_xor, .shl, .ashr, .lshr => {},
            .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => {},
            .neg, .not, .bnot => {
                if (!i32Operands(ins)) continue;
                const ca = const32(vdef, f, repl, ins.a) orelse continue;
                const v = foldUn(ins.op, ca) orelse continue;
                toConst(f, i, ins, v);
                changed = true;
                continue;
            },
            .ext => {
                // Same width: the extend/round is the identity.
                if (ins.a >= nv or ins.a == ir.NO_VAL) continue;
                if (ins.dst == ins.a) continue;
                const w_src: u8 = if (ins.src_ty != .void) ir.bits(ins.src_ty) else ir.bits(ins.ty);
                if (w_src != ir.bits(ins.ty)) continue;
                if (ins.src_ty == .void or ins.src_ty == .f32 or ins.src_ty == .f64) continue;
                repl[ins.dst] = ins.a;
                changed = true;
                continue;
            },
            .phi => {
                if (ins.nargs == 0) continue;
                const first = resolve(repl, ins.args[0]);
                var all_same = true;
                var k: u8 = 1;
                while (k < ins.nargs) : (k += 1) {
                    if (resolve(repl, ins.args[k]) != first) {
                        all_same = false;
                        break;
                    }
                }
                if (!all_same) continue;
                if (first == ins.dst) continue;
                repl[ins.dst] = first;
                changed = true;
                continue;
            },
            .brcond => {
                if (!i32Operands(ins)) continue;
                const ca = const32(vdef, f, repl, ins.a) orelse continue;
                const take_true = ca != 0;
                const tgt = if (take_true) ins.target else ins.target2;
                if (tgt == ir.NO_BLOCK) continue;
                var nb = ins;
                nb.op = .br;
                nb.target = tgt;
                nb.target2 = ir.NO_BLOCK;
                nb.a = ir.NO_VAL;
                nb.b = ir.NO_VAL;
                nb.nargs = 0;
                f.insts[i] = nb;
                changed = true;
                continue;
            },
            else => continue,
        }

        if (!i32Operands(ins)) continue;
        const ca = const32(vdef, f, repl, ins.a);
        const cb = const32(vdef, f, repl, ins.b);

        // Both operands known: the whole instruction is a constant.
        if (ca != null and cb != null) {
            if (foldBin(ins.op, ca.?, cb.?)) |v| {
                toConst(f, i, ins, v);
                changed = true;
            }
            continue;
        }

        // x op x: the value cancels out regardless of what it is.
        if (ca == null and cb == null) {
            const ra = resolve(repl, ins.a);
            const rb = resolve(repl, ins.b);
            if (ra == rb and ra != ins.dst) {
                switch (ins.op) {
                    .sub, .b_xor => {
                        toConst(f, i, ins, 0);
                        changed = true;
                    },
                    .b_and => {
                        repl[ins.dst] = ra;
                        changed = true;
                    },
                    else => {},
                }
            }
            continue;
        }

        // Exactly one operand is a constant: try the identities.
        if (identity(ins.op, ca, cb)) |keep| {
            if (keep == IDENT_ZERO) {
                toConst(f, i, ins, 0);
            } else {
                const src = if (keep == IDENT_A) ins.a else ins.b;
                if (src == ins.dst) continue;
                repl[ins.dst] = src;
            }
            changed = true;
        }
    }

    // ---- apply the replacement map, then drop what nobody reads -----------
    const uses = alloc.alloc(u32, nv) catch return changed;
    defer alloc.free(uses);
    @memset(uses, 0);

    var replaced = false;
    i = 0;
    while (i < ni) : (i += 1) {
        const ins = &f.insts[i];
        if (ins.a < nv and repl[ins.a] != ir.NO_VAL) {
            ins.a = resolve(repl, ins.a);
            replaced = true;
        }
        if (ins.b < nv and repl[ins.b] != ir.NO_VAL) {
            ins.b = resolve(repl, ins.b);
            replaced = true;
        }
        var k: u8 = 0;
        while (k < ins.nargs) : (k += 1) {
            if (ins.args[k] < nv and repl[ins.args[k]] != ir.NO_VAL) {
                ins.args[k] = resolve(repl, ins.args[k]);
                replaced = true;
            }
        }
        if (ins.a < nv) uses[ins.a] += 1;
        if (ins.b < nv) uses[ins.b] += 1;
        k = 0;
        while (k < ins.nargs) : (k += 1) {
            if (ins.args[k] < nv) uses[ins.args[k]] += 1;
        }
    }
    if (!replaced and !changed) return false;

    const dead = alloc.alloc(bool, ni) catch return changed;
    defer alloc.free(dead);
    @memset(dead, false);

    // Iterate: dropping one instruction can orphan its operands in turn.
    var progress = true;
    while (progress) {
        progress = false;
        @memset(uses, 0);
        i = 0;
        while (i < ni) : (i += 1) {
            if (dead[i]) continue;
            const ins = f.insts[i];
            if (ins.a < nv) uses[ins.a] += 1;
            if (ins.b < nv) uses[ins.b] += 1;
            var k: u8 = 0;
            while (k < ins.nargs) : (k += 1) {
                if (ins.args[k] < nv) uses[ins.args[k]] += 1;
            }
        }
        i = 0;
        while (i < ni) : (i += 1) {
            if (dead[i]) continue;
            const ins = f.insts[i];
            if (ins.dst >= nv) continue;
            if (uses[ins.dst] != 0) continue;
            if (!isPure(ins.op)) continue;
            dead[i] = true;
            progress = true;
        }
    }

    // Relink every block without the dead instructions.
    const nb: usize = f.nblocks;
    var b: usize = 0;
    while (b < nb) : (b += 1) {
        var first: u32 = ir.NO_INST;
        var last: u32 = ir.NO_INST;
        var cur = f.blocks[b].first;
        while (cur != ir.NO_INST and cur < ni) : (cur = f.insts[cur].next) {
            if (dead[cur]) continue;
            if (first == ir.NO_INST) {
                first = cur;
            } else {
                f.insts[last].next = cur;
            }
            last = cur;
        }
        if (last != ir.NO_INST) f.insts[last].next = ir.NO_INST;
        f.blocks[b].first = first;
        if (first == ir.NO_INST) f.blocks[b].last = ir.NO_INST;
    }

    return true;
}

const IDENT_A = 1;
const IDENT_B = 2;
const IDENT_ZERO = 3;

/// Returns which operand survives (or IDENT_ZERO for "the result is 0"), or
/// null when this constant carries no identity.
fn identity(op: ir.Op, ca: ?i32, cb: ?i32) ?u8 {
    const zero = struct {
        fn is(v: ?i32) bool {
            return v != null and v.? == 0;
        }
    };
    const one = struct {
        fn is(v: ?i32) bool {
            return v != null and v.? == 1;
        }
    };
    const minus_one = struct {
        fn is(v: ?i32) bool {
            return v != null and v.? == -1;
        }
    };
    return switch (op) {
        .add => if (zero.is(cb)) IDENT_A else if (zero.is(ca)) IDENT_B else null,
        .sub => if (zero.is(cb)) IDENT_A else null,
        .mul => if (zero.is(ca) or zero.is(cb))
            IDENT_ZERO
        else if (one.is(cb))
            IDENT_A
        else if (one.is(ca))
            IDENT_B
        else
            null,
        .b_or => if (zero.is(cb)) IDENT_A else if (zero.is(ca)) IDENT_B else null,
        .b_xor => if (zero.is(cb)) IDENT_A else if (zero.is(ca)) IDENT_B else null,
        .b_and => if (zero.is(ca) or zero.is(cb))
            IDENT_ZERO
        else if (minus_one.is(cb))
            IDENT_A
        else if (minus_one.is(ca))
            IDENT_B
        else
            null,
        .shl, .ashr, .lshr => if (zero.is(cb)) IDENT_A else null,
        else => null,
    };
}

/// Only i32 arithmetic is folded (see the header): both the result type and the
/// operand type must be 32-bit integers, never 64-bit, never float/ptr.
fn i32Operands(ins: ir.Inst) bool {
    if (ins.ty == .i64 or ins.ty == .f32 or ins.ty == .f64) return false;
    if (ins.src_ty == .i64 or ins.src_ty == .f32 or ins.src_ty == .f64) return false;
    if (ins.src_ty != .void and ir.bits(ins.src_ty) != 32) return false;
    // Comparison results are i1 (1 bit); everything else must be i32.
    if (ins.ty != .i1 and ins.ty != .i32) return false;
    return true;
}

fn foldUn(op: ir.Op, x: i32) ?i64 {
    return switch (op) {
        .neg => @as(i64, 0 -% x),
        .not => @as(i64, if (x == 0) 1 else 0),
        .bnot => @as(i64, @as(i32, @bitCast(~@as(u32, @bitCast(x))))),
        else => null,
    };
}

/// 32-bit wrap-around fold.  Division is only folded when it cannot trap:
/// divisor zero, and the `INT_MIN / -1` overflow, are left to the target.
fn foldBin(op: ir.Op, x: i32, y: i32) ?i64 {
    const ux: u32 = @bitCast(x);
    const uy: u32 = @bitCast(y);
    return switch (op) {
        .add => @as(i64, x +% y),
        .sub => @as(i64, x -% y),
        .mul => @as(i64, x *% y),
        .sdiv => blk: {
            if (y == 0) break :blk null;
            if (x == std.math.minInt(i32) and y == -1) break :blk null;
            break :blk @as(i64, @divTrunc(x, y));
        },
        .srem => blk: {
            if (y == 0) break :blk null;
            if (x == std.math.minInt(i32) and y == -1) break :blk null;
            break :blk @as(i64, @rem(x, y));
        },
        .udiv => if (uy == 0) null else @as(i64, @as(i32, @bitCast(ux / uy))),
        .urem => if (uy == 0) null else @as(i64, @as(i32, @bitCast(ux % uy))),
        .b_and => @as(i64, @as(i32, @bitCast(ux & uy))),
        .b_or => @as(i64, @as(i32, @bitCast(ux | uy))),
        .b_xor => @as(i64, @as(i32, @bitCast(ux ^ uy))),
        .shl => blk: {
            if (y < 0 or y > 31) break :blk null;
            const amt: u5 = @intCast(y);
            break :blk @as(i64, @as(i32, @bitCast(ux << amt)));
        },
        .ashr => blk: {
            if (y < 0 or y > 31) break :blk null;
            const amt: u5 = @intCast(y);
            break :blk @as(i64, x >> amt);
        },
        .lshr => blk: {
            if (y < 0 or y > 31) break :blk null;
            const amt: u5 = @intCast(y);
            break :blk @as(i64, @as(i32, @bitCast(ux >> amt)));
        },
        .eq => @as(i64, if (ux == uy) 1 else 0),
        .ne => @as(i64, if (ux != uy) 1 else 0),
        .slt => @as(i64, if (x < y) 1 else 0),
        .sle => @as(i64, if (x <= y) 1 else 0),
        .sgt => @as(i64, if (x > y) 1 else 0),
        .sge => @as(i64, if (x >= y) 1 else 0),
        .ult => @as(i64, if (ux < uy) 1 else 0),
        .ule => @as(i64, if (ux <= uy) 1 else 0),
        .ugt => @as(i64, if (ux > uy) 1 else 0),
        .uge => @as(i64, if (ux >= uy) 1 else 0),
        else => null,
    };
}

/// Turn instruction `idx` into `iconst` in place, preserving `dst` and `next`.
fn toConst(f: *ir.Function, idx: u32, ins: ir.Inst, v: i64) void {
    var n = ins;
    n.op = .iconst;
    n.imm = v;
    n.a = ir.NO_VAL;
    n.b = ir.NO_VAL;
    n.nargs = 0;
    f.insts[idx] = n;
}

/// The i32 value of `v` if it is (after replacement) an `iconst` of <= 32 bits.
fn const32(vdef: []const u32, f: *ir.Function, repl: []const u32, v: u32) ?i32 {
    if (v == ir.NO_VAL or v >= vdef.len) return null;
    const x = resolve(repl, v);
    if (x >= vdef.len) return null;
    const idx = vdef[x];
    if (idx == ir.NO_INST) return null;
    const ins = f.insts[idx];
    if (ins.op != .iconst) return null;
    if (ins.ty == .i64 or ins.ty == .f32 or ins.ty == .f64) return null;
    return @truncate(ins.imm);
}

fn resolve(repl: []const u32, v: u32) u32 {
    var x = v;
    var guard: usize = 0;
    while (x < repl.len and repl[x] != ir.NO_VAL and guard < 16) : (guard += 1) x = repl[x];
    return x;
}

/// Instructions with no side effects: safe to drop when their `dst` is unused.
/// Stores, calls, `memcpy`, printf-family and terminators are deliberately out.
fn isPure(op: ir.Op) bool {
    return switch (op) {
        .arg, .iconst, .add, .sub, .mul, .sdiv, .srem, .neg, .not => true,
        .eq, .ne, .slt, .sle, .sgt, .sge, .zext, .phi, .load => true,
        .b_and, .b_or, .b_xor, .shl, .ashr, .bnot, .gaddr, .gsym, .gep => true,
        .peq, .pne, .plt, .ple, .pgt, .pge, .udiv, .urem, .lshr => true,
        .ult, .ule, .ugt, .uge, .ext, .pzero, .psub, .faddr => true,
        .fconst, .fadd, .fsub, .fmul, .fdiv, .fneg, .fabs, .fsqrt => true,
        .ffloor, .fceil, .feq, .fne, .flt, .fle, .fgt, .fge => true,
        .sitofp, .uitofp, .fptosi, .fptoui, .fpext, .fptrunc => true,
        else => false,
    };
}
