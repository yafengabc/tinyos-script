//! Intra-block common-subexpression elimination, and with it redundant loads.
//!
//! Every IR value owns a frame slot, so a repeated computation costs three
//! things: the instruction itself, a store into the slot, and a load out of it.
//! When the same pure operation is evaluated twice in one block with the same
//! operands, the second result can simply *be* the first value: every use is
//! rewritten, and the duplicate (plus both of its slot accesses) disappears.
//! The same holds for a `load` that repeats an earlier `load` of the same
//! pointer and type with nothing that could have written memory in between.
//!
//! Block-local only, deliberately: values flow across blocks through slots, so
//! a cross-block version needs the same dataflow `slots.zig` does and carries
//! the same silent-miscompile risk. This pass has no analysis at all — it reads
//! one block forwards and forgets everything at the terminator.
//!
//! Soundness notes:
//!   * only operations with no side effect and no identity (`alloca`, `arg`)
//!     take part in the pure table;
//!   * the load table is dropped by any store, call or builtin, so a load is
//!     only ever reused when provably nothing could have written through it.

const std = @import("std");
const ir = @import("../ir.zig");

/// `--no-cse`
pub var disabled: bool = false;

/// `--no-cse-loads`: keep repeated loads (pure CSE only).
pub var no_loads: bool = false;

/// Whether an `iconst` may be merged with an earlier equal one.  Off by
/// default: the x86 backend's register pass assumes a constant is folded into
/// its *single* consumer (`peep` folds `%c = iconst` into the operand, so the
/// slot is never written), and giving a constant a second reader makes that
/// reader pick up whatever the reused slot happens to hold.  The driver turns
/// this on for rv32, which materialises a constant at every use and has no such
/// assumption — there the merge saves a whole `li`.
pub var merge_consts: bool = false;

const Key = struct {
    op: ir.Op,
    ty: ir.Type,
    src_ty: ir.Type,
    a: u32,
    b: u32,
    imm: i64,
};

fn pure(op: ir.Op) bool {
    if (op == .iconst) return merge_consts;
    return switch (op) {
        // `iconst`/`fconst` stay out: the x86 backend folds a constant into its
        // single consumer, so a constant with two readers is not its shape.
        .add, .sub, .mul, .sdiv, .srem, .neg, .not, .eq, .ne, .slt, .sle, .sgt, .sge,
        .zext, .b_and, .b_or, .b_xor, .shl, .ashr, .bnot, .gep, .peq, .pne, .plt, .ple, .pgt,
        .pge, .udiv, .urem, .lshr, .ult, .ule, .ugt, .uge, .ext, .psub, .faddr, .gsym, .gaddr,
        .pzero, .fconst, .fadd, .fsub, .fmul, .fdiv, .fneg, .fabs, .fsqrt, .ffloor, .fceil,
        .feq, .fne, .flt, .fle, .fgt, .fge, .sitofp, .uitofp, .fptosi, .fptoui, .fpext,
        .fptrunc,
        => true,
        else => false,
    };
}

/// Anything that may write memory, call out, or move control.
fn barrier(op: ir.Op) bool {
    return switch (op) {
        .store, .call, .call_ind, .memcpy, .printf, .sprintf, .libcall, .puts, .putchar, .va_start, .va_arg => true,
        else => false,
    };
}

pub fn run(f: *ir.Function) void {
    if (disabled) return;
    if (f.ninst == 0 or f.nvals == 0 or f.nblocks == 0) return;
    const a = f.alloc;
    const ni: usize = f.ninst;
    const nv: usize = f.nvals;
    const nb: usize = f.nblocks;

    const bof = a.alloc(u32, ni) catch return;
    defer a.free(bof);
    const prv = a.alloc(u32, ni) catch return;
    defer a.free(prv);
    const alias = a.alloc(u32, nv) catch return;
    defer a.free(alias);
    @memset(bof, 0);
    @memset(prv, ir.NO_INST);
    @memset(alias, ir.NO_VAL);

    // Key/value tables, one pair of arrays for the whole function: a block only
    // ever reads the prefix it filled itself (`np` for pure, `nl` for loads).
    const kcap: usize = ni;
    const keys = a.alloc(Key, kcap) catch return;
    defer a.free(keys);
    const vals = a.alloc(u32, kcap) catch return;
    defer a.free(vals);

    var changes: usize = 0;
    var b: u32 = 0;
    while (b < nb) : (b += 1) {
        var np: usize = 0;
        var nl: usize = 0; // load keys live in [0, np) and [kcap - nl, kcap)
        var prev: u32 = ir.NO_INST;
        var cur = f.blocks[b].first;
        while (cur != ir.NO_INST and cur < ni) : (cur = f.insts[cur].next) {
            bof[cur] = b;
            prv[cur] = prev;
            prev = cur;
            const ins = f.insts[cur];
            // A store has no result, so this has to come before the `dst` test:
            // the load table must be dropped by *any* memory writer, including
            // the ones that define nothing.
            if (barrier(ins.op)) {
                nl = 0;
                continue;
            }
            if (ins.dst == ir.NO_VAL or ins.dst >= nv) continue;
            if (ins.op == .load) {
                if (no_loads) continue;
                const k = Key{ .op = ins.op, .ty = ins.ty, .src_ty = ins.src_ty, .a = resolve(alias, ins.a), .b = ins.b, .imm = ins.imm };
                var found: ?u32 = null;
                var i: usize = 0;
                while (i < nl) : (i += 1) {
                    const slot = kcap - 1 - i;
                    if (keyEq(keys[slot], k)) {
                        found = vals[slot];
                        break;
                    }
                }
                if (found) |v| {
                    if (v != ins.dst) {
                        alias[ins.dst] = v;
                        changes += 1;
                    }
                } else if (np < kcap and nl < kcap) {
                    keys[kcap - 1 - nl] = k;
                    vals[kcap - 1 - nl] = ins.dst;
                    nl += 1;
                }
                continue;
            }
            if (!pure(ins.op)) continue;
            const k = Key{ .op = ins.op, .ty = ins.ty, .src_ty = ins.src_ty, .a = resolve(alias, ins.a), .b = resolve(alias, ins.b), .imm = ins.imm };
            var found: ?u32 = null;
            var i: usize = 0;
            while (i < np) : (i += 1) {
                if (keyEq(keys[i], k)) {
                    found = vals[i];
                    break;
                }
            }
            if (found) |v| {
                if (v != ins.dst) {
                    alias[ins.dst] = v;
                    changes += 1;
                }
            } else if (np < kcap and np + nl < kcap) {
                keys[np] = k;
                vals[np] = ins.dst;
                np += 1;
            }
        }
    }
    if (changes == 0) return;

    // Rewrite every operand, then unlink the instructions whose result is now
    // unused (that is exactly the duplicates: nobody reads them any more).
    const uses = a.alloc(u32, nv) catch return;
    defer a.free(uses);
    @memset(uses, 0);
    var i: u32 = 0;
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
        if (ins.dst == ir.NO_VAL or ins.dst >= nv) continue;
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

fn keyEq(x: Key, y: Key) bool {
    return x.op == y.op and x.ty == y.ty and x.src_ty == y.src_ty and
        x.a == y.a and x.b == y.b and x.imm == y.imm;
}

fn resolve(alias: []const u32, v: u32) u32 {
    var x = v;
    var guard: usize = 0;
    while (x < alias.len and alias[x] != ir.NO_VAL and guard < 16) : (guard += 1) x = alias[x];
    return x;
}
