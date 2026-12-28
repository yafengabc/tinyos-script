//! Empty-block threading: remove the trampoline blocks the lowering leaves
//! behind (`if`/`else` joins, `&&` / `||` results, switch dispatch tails).
//!
//! A block whose whole body is `br B` costs a 4-byte `j` in the backends and
//! a label (and an extra edge for every dataflow pass) in the IR. Whenever such
//! a block has predecessors, every edge that lands on it can land on `B`
//! directly; the trampoline then has no reader and disappears.
//!
//! Chains are collapsed in one step: `rep[b]` follows `br` bodies until it hits
//! a block that is not a trampoline, so `a -> t1 -> t2 -> B` becomes
//! `a -> B`. All rewriting happens before anything is emptied, which is what
//! keeps a later trampoline in the same round from being targeted while it is
//! already empty. The entry block is never removed, and a cycle of trampolines
//! (`a -> b -> a`) keeps one of its members.

const std = @import("std");
const ir = @import("../ir.zig");

/// `--no-thread`
pub var disabled: bool = false;

pub fn run(f: *ir.Function) void {
    if (disabled) return;
    if (f.nblocks < 2) return;
    const alloc = f.alloc;
    const nb: usize = f.nblocks;

    const tramp = alloc.alloc(bool, nb) catch return;
    defer alloc.free(tramp);
    const rep = alloc.alloc(u32, nb) catch return;
    defer alloc.free(rep);

    var round: u32 = 0;
    while (round < f.nblocks + 2) : (round += 1) {
        // (1) Which blocks consist of exactly one `br`?
        var bi: usize = 0;
        while (bi < nb) : (bi += 1) {
            tramp[bi] = false;
            const first = f.blocks[bi].first;
            if (first == ir.NO_INST) continue;
            const ins = f.insts[first];
            if (ins.op != .br or ins.next != ir.NO_INST) continue;
            if (ins.target >= nb or ins.target == bi) continue;
            tramp[bi] = true;
        }

        // (2) Resolve each trampoline to the first block that is not one.
        bi = 0;
        while (bi < nb) : (bi += 1) {
            var t: u32 = @intCast(bi);
            if (tramp[bi]) {
                var hops: u32 = 0;
                while (hops < 64) : (hops += 1) {
                    const nt = f.insts[f.blocks[t].first].target;
                    if (!tramp[nt]) {
                        t = nt;
                        break;
                    }
                    if (nt == bi) { // cycle: nothing to gain, keep the original
                        t = @intCast(bi);
                        break;
                    }
                    t = nt;
                }
            }
            rep[bi] = t;
        }

        // (3) Rewrite the edges, before any block is emptied.
        var changed = false;
        bi = 0;
        while (bi < nb) : (bi += 1) {
            const last = f.blocks[bi].last;
            if (last == ir.NO_INST) continue;
            const tins = &f.insts[last];
            if (tins.op != .br and tins.op != .brcond) continue;
            if (tins.target < nb and rep[tins.target] != tins.target) {
                tins.target = rep[tins.target];
                changed = true;
            }
            if (tins.op == .brcond and tins.target2 < nb and rep[tins.target2] != tins.target2) {
                tins.target2 = rep[tins.target2];
                changed = true;
            }
        }

        // (4) The threaded trampolines now have no edges: drop their bodies.
        var emptied = false;
        bi = 1;
        while (bi < nb) : (bi += 1) {
            if (!tramp[bi] or rep[bi] == bi) continue;
            f.blocks[bi].first = ir.NO_INST;
            f.blocks[bi].last = ir.NO_INST;
            emptied = true;
        }
        if (!changed and !emptied) return;
    }
}
