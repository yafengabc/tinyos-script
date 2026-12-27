//! Prototype x86-64 backend: emits Win64 ABI assembly (GAS Intel syntax).
//! Values live in frame slots; ops honour the IR width (i32/i64) and the
//! signedness encoded in the opcode (sdiv/udiv, ashr/lshr, slt/ult, ...).

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const peep = @import("peep.zig");

pub const EmitResult = struct { text: []const u8, ok: bool };

/// P1: one folded address computation. A `.gep` whose only consumer is a
/// load/store never materialises the pointer in a slot; the consumer folds
/// base + index << scale (or base + constant displacement) into its operand.
const FoldKind = enum { val, gaddr, gsym };

const AddrFold = struct {
    kind: FoldKind = .val,
    base: u32 = ir.NO_VAL, // slot holding the base pointer (kind == .val)
    sym: i64 = 0, // .gaddr byte offset / .gsym extern index
    idx: u32 = ir.NO_VAL, // runtime index value; NO_VAL -> pure displacement
    idx64: bool = false, // index value is already 64-bit (no movsxd needed)
    scale: u32 = 1,
    disp: i32 = 0,
};

const Asm = struct {
    buf: []u8,
    alloc: std.mem.Allocator = std.heap.page_allocator,
    len: usize = 0,
    ok: bool = true,
    // Per-function address-folding tables, grown to the largest function seen.
    cur_nvals: u32 = 0,
    fold: []?AddrFold = &.{},
    skip: []bool = &.{},
    uses: []u32 = &.{},
    defs: []u32 = &.{},
    user: []u32 = &.{},
    // P2c: per-instruction inline bits (bit0 = left operand, bit1 = right).
    inl: []u8 = &.{},
    blk: []u32 = &.{},
    // P3-lite: value slot of a `.alloca` whose scalar lives in a callee-saved
    // register (0 = not promoted, else 1..n pool index).
    loc: []u8 = &.{},
    /// Value id -> 1+register index when `%v = load A` (A a promoted local) can
    /// be named straight from A's register instead of round-tripping the slot.
    vloc: []u8 = &.{},
    /// Stage-1 mem2reg: 1..3 = scratch register index (r11d/r8d/r9d) that holds
    /// this value for the whole of its (single) basic block.
    bhome: []u8 = &.{},
    /// Jump-table lowering (see `prepJumpTable`): per block, 0 = ordinary,
    /// 1 = head of a dense switch chain (emit the table dispatch), 2 = a
    /// member of one (drop entirely; it is unreachable now).
    jt_kind: []u8 = &.{},
    /// For a head block: which table to load (index into `jt_tables`).
    jt_of: []i32 = &.{},
    /// For a head block: the instruction that starts the replaced tail (the
    /// `iconst`/`eq` pair); everything before it still runs.
    jt_stop: []u32 = &.{},
    jt_tables: []JtTable = &.{},
    jt_n: u32 = 0,
    nloc: u8 = 0,
    /// Frame size of the function being emitted, so a C local can be named
    /// `[rbp - N]` without going through its `.alloca` (see `directLocal`).
    frame: u32 = 0,
    /// P3b: this function keeps `lea rdi, [rip + .Lglobals]` live for the whole
    /// body (pool slot 6 is reserved for it), so a global access is
    /// `[rdi + rcx*4 + K]` instead of `lea` + `[rax + rcx*4]`.
    gbase: bool = false,
    /// Per-function flag: block is the target of a back edge (loop header).
    lhdr: []bool = &.{},
    save_base: u32 = 0,
    // P3-lite: value of a binop that is immediately stored into a promoted
    // local (0 = no, else pool index + 1). The op writes that register, so no
    // `mov <reg>, eax` copy is needed.
    dl: []u8 = &.{},
    /// Function currently being emitted, needed by `movIdx` to tell whether an
    /// index comes straight from a promoted local's register.
    cur_f: ?*const ir.Function = null,
    /// Monotonic instruction counter, bumped by every `emit`.  Used to prove
    /// that "nothing was emitted since the last folded access", which is what
    /// makes the base/index register reuse below safe.
    seq: u64 = 0,
    /// Register pair that a folded indexed global access left behind:
    /// `[base + rcx*4 + d]`.  The next instruction may address the same array
    /// with the same index (b_sort's `a[j]` / `a[j+1]` pair), in which case the
    /// `movsxd rcx, ...` and `lea base, ...` are both redundant.
    acc_seq: u64 = 0,
    acc_sym: i64 = -1,
    acc_src: []const u8 = "",
    acc_base: []const u8 = "",
    fn emit(self: *Asm, comptime fmt: []const u8, args: anytype) void {
        if (!self.ok) return;
        self.seq += 1;
        while (true) {
            const w = std.fmt.bufPrint(self.buf[self.len..], fmt, args) catch {
                const nc = self.buf.len * 2 + 4096;
                const ns = self.alloc.alloc(u8, nc) catch {
                    self.ok = false;
                    return;
                };
                @memcpy(ns[0..self.len], self.buf[0..self.len]);
                self.buf = ns;
                continue;
            };
            self.len += w.len;
            return;
        }
    }

    /// Load a scaled index into rcx. `movsxd rcx, dword ptr [slot]` is one
    /// instruction instead of load+extend, and peep can forward the slot into
    /// an existing register instead of a reload.
    ///
    /// `idxSrcOf` is the non-emitting twin: it names the register this index
    /// would be built from, or "" when it has to come out of a frame slot.
    fn idxSrcOf(self: *Asm, fd: AddrFold) []const u8 {
        if (fd.idx == ir.NO_VAL) return "";
        if (!fd.idx64 and fd.idx < self.vloc.len and fd.idx < self.cur_nvals and self.vloc[fd.idx] != 0) {
            return loc_pool32[self.vloc[fd.idx] - 1];
        }
        if (!fd.idx64) {
            if (self.cur_f) |f| {
                if (promotedLoadReg(self, f, fd.idx)) |r| return loc_pool32[r];
            }
        }
        return "";
    }

    fn movIdx(self: *Asm, fd: AddrFold) void {
        const s = self.idxSrcOf(fd);
        if (s.len != 0) {
            self.emit("  movsxd rcx, {s}\n", .{s});
            return;
        }
        if (fd.idx64) {
            self.emit("  mov rcx, qword ptr [rbp - {d}]\n", .{off(fd.idx)});
        } else {
            self.emit("  movsxd rcx, dword ptr [rbp - {d}]\n", .{off(fd.idx)});
        }
    }
};

const win_args = [_][]const u8{ "ecx", "edx", "r8d", "r9d" };
const win_args64 = [_][]const u8{ "rcx", "rdx", "r8", "r9" };
const xmm_args = [_][]const u8{ "xmm0", "xmm1", "xmm2", "xmm3" };

fn roundUp16(n: u32) u32 {
    return (n + 15) & ~@as(u32, 15);
}

fn symName(e: *Asm, name: []const u8) void {
    if (std.mem.eql(u8, name, "main")) e.emit("main", .{}) else e.emit("fn_{s}", .{name});
}

fn off(v: u32) u32 {
    return 8 * (v + 1);
}

/// Kill switch for the P1 address fold (`--no-gep-fold`), mirroring
/// `peep.disabled` so every pass stays individually testable.
pub var no_gep_fold: bool = false;

/// Kill switch for the P2c single-use load inline (`--no-load-inline`).
pub var no_load_inline: bool = false;

/// Kill switch for promoting scalar locals into callee-saved registers
/// (`--no-locals`).
pub var no_locals: bool = false;

/// Kill switch for naming a promoted local's value straight from its register
/// (`--vloc`).  Default OFF since §8.21: once the `i+1` index folds into the
/// displacement, the remaining slot round-trip sits under the address generation
/// rather than on its critical path, and vloc only reshuffles code layout
/// (b_sort 60.3 -> 70.4 ms with it on).
pub var no_vloc: bool = true;

/// Kill switch for folding an `i + const` index into the displacement
/// (`--no-idx-disp`): `a[i+1]` becomes `[base + i*4 + 4]`.
pub var no_idx_disp: bool = false;

/// Kill switch for addressing an indexed-free global straight off `rip`
/// (`[rip + .Lglobals + d]`) instead of `lea base, ...` + `[base + d]`
/// (`--no-rip-mem`).  Default ON: it removes one instruction per un-indexed
/// global access, which matters most for a volatile bound read in a loop.
pub var no_rip_mem: bool = false;

/// Kill switch for reusing the base/index registers of the access just emitted
/// when the next instruction addresses the same array with the same index
/// (`--no-acc-reuse`).  Default ON.
pub var no_acc_reuse: bool = false;

/// Kill switch for naming a promoted local's register directly as the right
/// operand of an ALU op (--no-promoted-b).  Default ON.
pub var no_promoted_b: bool = false;

/// Kill switch for naming the right operand of an ALU op straight out of the
/// register that already holds it, outside the inlined-operand path
/// (`add r14d, r11d` instead of `mov ecx, r11d` + `add r14d, ecx`).
/// `--no-breg-b`: keep the copy through ecx.  Default ON (results.md 8.41).
pub var no_breg_b: bool = false;
/// `--no-layout`: emit blocks in IR order (pre-P4 behaviour).
pub var no_layout: bool = false;
/// --no-rotate: keep the 8.29 loop rotation off (results.md 8.29).
pub var no_rotate: bool = false;
/// `--no-gaddr-fold`: stop folding a bare .gaddr/.gsym into the memory
/// operand of its single load/store (results.md 8.30).
pub var no_gaddr_fold: bool = false;

/// Callee-saved registers a promoted scalar local can live in.  r10/r11 are
/// the backend's own scratch, rcx/rdx/r8/r9 are arguments.
const loc_pool64 = [_][]const u8{ "r12", "r13", "r14", "r15", "rbx", "rsi", "rdi" };
const loc_pool32 = [_][]const u8{ "r12d", "r13d", "r14d", "r15d", "ebx", "esi", "edi" };

/// P3b: pool slot reserved for the `.Lglobals` base pointer (7th = rdi).
const gbase_slot: u8 = 6;

/// Kill switch for keeping the globals base in a register (`--no-gbase`).
/// Off by default: measured neutral on the benchmarks (results.md 8.18) and it
/// costs a prologue/epilogue pair per function, so it is opt-in (`--gbase`).
pub var no_gbase: bool = true;

/// Kill switch for padding loop headers to a boundary (`--no-align`).
/// Off by default: 16-byte padding *cost* b_loop 1.9x on this machine (the
/// 29-byte body then straddles a 64-byte line), 32/64-byte padding was neutral.
/// Kept as an experiment knob (`--align=N`).
pub var no_align: bool = false;
/// Instructions in the layout span a loop may have and still get its header
/// padded (see `padTargets`).
pub const small_loop_insns: u32 = 20;
/// log2 of the loop-header alignment: 4 = 16 B, 6 = 64 B (`--align=N`).
pub var align_loops: u5 = 5;
/// Call the reduced printf core (`zsc_printf_simple`/`zsc_sprintf_simple`)
/// instead of `printf`/`sprintf`.  Set by main once it has seen every format
/// literal in the program; the full parser then never enters the image
/// (printf("%d\n", 42): 10 240 -> 6 144 bytes).  `--no-fmtsimple` forces off.
pub var fmt_simple: bool = false;
/// Debug knob (`--pad-fn=N`): N nop bytes at the top of every function, so the
/// caller can shift all of its code by 0..31 bytes and measure how much of an
/// effect is real and how much is where the linker landed the hot loop.
pub var pad_fn: u32 = 0;
/// `--align64`: pad every loop header (back-edge target in the final layout) to
/// a 64-byte boundary instead of `align_loops`.  Measured on this Zen 4 box: a
/// 5-instruction/18-byte frontend-bound loop runs 1.95x slower once
/// `header%64 >= 64-size` (results.md 8.34), so a header sitting in the last 18
/// bytes of a line doubles the runtime.  Aligning to 64 keeps small loops inside
/// one fetch line; unlike `--align=16` it cannot split a loop across lines.
pub var align64: bool = false;
/// `--no-bhome`: turn off stage-1 mem2reg (see `prepBHome`).
pub var no_bhome: bool = false;
/// Debug: print the block-home register assignment of every function.
pub var dbg_bhome: bool = false;
/// `--jumptable`: lower dense `switch` compare chains into a relative jump
/// table (results.md 8.38).  Off by default until it is measured.
pub var jumptable: bool = false;
/// Fold a `switch` compare chain into one `%val` load plus `cmp`/`je` pairs
/// (the chain stays a chain: no indirect jump).
pub var chaincmp: bool = true;
/// `--no-shift-imm`: keep staging a literal shift count through `ecx`
/// instead of emitting `shl r32, imm8` (results.md 8.43).
pub var no_shift_imm: bool = false;
pub var jt_trace: bool = false;
/// `--no-bhome-reuse`: keep stage-1 mem2reg but never let a dying left operand
/// hand its register to the result (A/B knob for the in-place chaining).
pub var no_bhome_reuse: bool = false;

/// `[base + rcx*scale + disp]`; the displacement matters once `a[i+1]` is folded
/// onto `a[i]` instead of costing an `add` + `movsxd` pair.
fn idxMem(buf: []u8, base: []const u8, fd: AddrFold) []const u8 {
    const d: i64 = fd.disp;
    if (d > 0) {
        return std.fmt.bufPrint(buf, "[{s} + rcx*{d} + {d}]", .{ base, fd.scale, d }) catch "[rax]";
    } else if (d < 0) {
        return std.fmt.bufPrint(buf, "[{s} + rcx*{d} - {d}]", .{ base, fd.scale, -d }) catch "[rax]";
    }
    return std.fmt.bufPrint(buf, "[{s} + rcx*{d}]", .{ base, fd.scale }) catch "[rax]";
}

/// P3b: memory operand for a `.gaddr`-based folded access while `.Lglobals` is
/// parked in rdi. Returns null when the generic `lea` path must be used.
fn gbaseMem(e: *Asm, buf: []u8, fd: AddrFold) ?[]const u8 {
    if (!e.gbase or fd.kind != .gaddr) return null;
    const d: i64 = fd.sym + fd.disp;
    if (fd.idx != ir.NO_VAL) {
        return if (d > 0)
            (std.fmt.bufPrint(buf, "[rdi + rcx*{d} + {d}]", .{ fd.scale, d }) catch null)
        else if (d < 0)
            (std.fmt.bufPrint(buf, "[rdi + rcx*{d} - {d}]", .{ fd.scale, -d }) catch null)
        else
            (std.fmt.bufPrint(buf, "[rdi + rcx*{d}]", .{fd.scale}) catch null);
    }
    if (d > 0) return std.fmt.bufPrint(buf, "[rdi + {d}]", .{d}) catch null;
    if (d < 0) return std.fmt.bufPrint(buf, "[rdi - {d}]", .{-d}) catch null;
    return "[rdi]";
}

/// Direct RIP-relative operand for a folded global address with no index:
/// `[rip + .Lglobals + d]` (or `[rip + ext + d]` for an external symbol).  The
/// register form needs `lea base, ...` first, which for a loop-carried global
/// access is paid on every iteration; this form is a single instruction and
/// also lets peep fold the load straight into an ALU operand.  Only valid while
/// `.Lglobals` is *not* parked in rdi (gbase mode already has a base register).
fn directMem(e: *Asm, prog: *const ir.Program, buf: []u8, fd: AddrFold) ?[]const u8 {
    if (e.gbase or fd.idx != ir.NO_VAL or no_rip_mem) return null;
    switch (fd.kind) {
        .gaddr => {
            const d: i64 = fd.sym + fd.disp;
            if (d > 0) return std.fmt.bufPrint(buf, "[rip + .Lglobals + {d}]", .{d}) catch null;
            if (d < 0) return std.fmt.bufPrint(buf, "[rip + .Lglobals - {d}]", .{-d}) catch null;
            return "[rip + .Lglobals]";
        },
        .gsym => {
            const name = prog.exts[@intCast(fd.sym)];
            if (fd.disp > 0) return std.fmt.bufPrint(buf, "[rip + {s} + {d}]", .{ name, fd.disp }) catch null;
            if (fd.disp < 0) return std.fmt.bufPrint(buf, "[rip + {s} - {d}]", .{ name, -fd.disp }) catch null;
            return std.fmt.bufPrint(buf, "[rip + {s}]", .{name}) catch null;
        },
        .val => return null,
    }
}

fn emitBaseReg(e: *Asm, prog: *const ir.Program, reg: []const u8, fd: AddrFold) void {
    switch (fd.kind) {
        .val => e.emit("  mov {s}, qword ptr [rbp - {d}]\n", .{ reg, off(fd.base) }),
        .gaddr => {
            if (e.gbase) {
                if (fd.sym == 0) {
                    e.emit("  mov {s}, rdi\n", .{reg});
                } else {
                    e.emit("  lea {s}, [rdi + {d}]\n", .{ reg, fd.sym });
                }
            } else {
                e.emit("  lea {s}, [rip + .Lglobals + {d}]\n", .{ reg, fd.sym });
            }
        },
        .gsym => {
            e.emit("  lea {s}, [rip + ", .{reg});
            e.emit("{s}", .{prog.exts[@intCast(fd.sym)]});
            e.emit("]\n", .{});
        },
    }
}

/// Build the per-function address-folding tables (P1).
/// A `.gep` qualifies when its value has exactly one use and that use reads it
/// as a load/store address; its base may itself fold a `.gaddr`/`.gsym`, and a
/// constant index turns into a displacement.
fn prepFold(e: *Asm, f: *const ir.Function) void {
    const n = f.nvals;
    e.cur_nvals = 0;
    if (n == 0 or f.ninst == 0) return;
    if (e.fold.len < n) {
        const fold = e.alloc.alloc(?AddrFold, n) catch return;
        const skip = e.alloc.alloc(bool, n) catch return;
        const uses = e.alloc.alloc(u32, n) catch return;
        const defs = e.alloc.alloc(u32, n) catch return;
        const user = e.alloc.alloc(u32, n) catch return;
        e.fold = fold;
        e.skip = skip;
        e.uses = uses;
        e.defs = defs;
        e.user = user;
    }
    if (e.inl.len < f.ninst) {
        e.inl = e.alloc.alloc(u8, f.ninst) catch return;
    }
    if (e.loc.len < n) {
        e.loc = e.alloc.alloc(u8, n) catch return;
    }
    if (e.vloc.len < n) {
        e.vloc = e.alloc.alloc(u8, n) catch return;
    }
    if (e.bhome.len < n) {
        e.bhome = e.alloc.alloc(u8, n) catch return;
    }
    @memset(e.bhome[0..n], 0);
    @memset(e.vloc[0..n], 0);
    if (e.dl.len < n) {
        e.dl = e.alloc.alloc(u8, n) catch return;
    }
    @memset(e.dl[0..n], 0);
    @memset(e.uses[0..n], 0);
    @memset(e.user[0..n], ir.NO_INST);
    @memset(e.defs[0..n], ir.NO_INST);
    @memset(e.fold[0..n], null);
    @memset(e.skip[0..n], false);
    @memset(e.inl[0..f.ninst], 0);
    e.cur_nvals = n;

    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = &f.insts[i];
        if (ins.dst != ir.NO_VAL and ins.dst < n) e.defs[ins.dst] = i;
        if (ins.a != ir.NO_VAL and ins.a < n) {
            e.uses[ins.a] += 1;
            e.user[ins.a] = i;
        }
        if (ins.b != ir.NO_VAL and ins.b < n) {
            e.uses[ins.b] += 1;
            e.user[ins.b] = i;
        }
        var k: u32 = 0;
        while (k < ins.nargs) : (k += 1) {
            const v = ins.args[k];
            if (v != ir.NO_VAL and v < n) {
                e.uses[v] += 1;
                e.user[v] = i;
            }
        }
    }

    if (!no_gep_fold) {
        prepGepFold(e, f);
        if (!no_gaddr_fold) prepGaddrFold(e, f);
    }
}

/// A scalar global (`volatile int N`, `int g;`) is addressed by a bare `.gaddr`
/// with no `.gep` in between, so `prepGepFold` never sees it and every access
/// pays `lea rax, [rip + .Lglobals + 8]` + `mov rdx, rax` before the load — two
/// extra uops and 10 bytes *inside* the loop.  Fold such an address into the
/// consumer's memory operand (`mov r10d, [rip + .Lglobals + 8]`).
///
/// Same eligibility rule as the `.gep` fold: single use, and that use reads it
/// as the address of a load/store.
fn prepGaddrFold(e: *Asm, f: *const ir.Function) void {
    const n = f.nvals;
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const c = &f.insts[i];
        if (c.op != .load and c.op != .store) continue;
        if (c.a == ir.NO_VAL or c.a >= n) continue;
        if (e.uses[c.a] != 1 or e.skip[c.a]) continue;
        if (e.defs[c.a] == ir.NO_INST) continue;
        const bd = &f.insts[e.defs[c.a]];
        if (bd.op != .gaddr and bd.op != .gsym) continue;
        e.fold[c.a] = .{ .kind = if (bd.op == .gaddr) .gaddr else .gsym, .sym = bd.imm };
        e.skip[c.a] = true;
    }
}

/// P1 body: mark `.gep` chains that fold into their single load/store consumer.
fn prepGepFold(e: *Asm, f: *const ir.Function) void {
    const n = f.nvals;
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const g = &f.insts[i];
        if (g.op != .gep) continue;
        if (g.dst == ir.NO_VAL or g.dst >= n) continue;
        if (g.a == ir.NO_VAL or g.a >= n) continue;
        if (e.uses[g.dst] != 1) continue;
        const u = e.user[g.dst];
        if (u == ir.NO_INST) continue;
        const cons = &f.insts[u];
        if (cons.a != g.dst) continue;
        if (cons.op != .load and cons.op != .store) continue;

        var fd = AddrFold{ .base = g.a };
        if (e.defs[g.a] != ir.NO_INST and e.uses[g.a] == 1) {
            const bd = &f.insts[e.defs[g.a]];
            if (bd.op == .gaddr or bd.op == .gsym) {
                fd.kind = if (bd.op == .gaddr) .gaddr else .gsym;
                fd.sym = bd.imm;
                e.skip[g.a] = true;
            }
        }

        var ok = false;
        // Constant index: fold to a plain displacement (`a[3]`, `s->field`).
        if (g.b != ir.NO_VAL and g.b < n and e.defs[g.b] != ir.NO_INST) {
            const id = &f.insts[e.defs[g.b]];
            if (id.op == .iconst) {
                if (std.math.mul(i64, id.imm, g.imm)) |disp| {
                    if (disp >= -2147483648 and disp <= 2147483647) {
                        fd.disp = @intCast(disp);
                        if (e.uses[g.b] == 1) e.skip[g.b] = true;
                        ok = true;
                    }
                } else |_| {}
            }
        }
        // Index is `%b = i + const`: fold the constant into the displacement and
        // use `i` as the runtime index (`a[j+1]` -> `[base + j*4 + 4]`), which
        // deletes the add and keeps both `a[j]` / `a[j+1]` on one index register.
        if (!ok and !no_idx_disp and g.b != ir.NO_VAL and g.b < n and e.defs[g.b] != ir.NO_INST and
            (g.imm == 1 or g.imm == 2 or g.imm == 4 or g.imm == 8))
        {
            const id = &f.insts[e.defs[g.b]];
            if ((id.op == .add or id.op == .sub) and id.src_ty == .i32 and
                id.a != ir.NO_VAL and id.a < n and e.uses[g.b] == 1)
            {
                if (constI32(e, f, id.b)) |c| {
                    const k: i64 = if (id.op == .add) c else -@as(i64, c);
                    const disp = std.math.mul(i64, k, g.imm) catch null;
                    // `movIdx` reads `i` back from its frame slot, so `i`'s
                    // defining instruction must still be emitted (not folded
                    // away) and must not be inlined into its only user —
                    // an inlined value never lands in a slot and the index
                    // would silently read the stale one.
                    if (disp) |d| {
                        if (d >= -2147483648 and d <= 2147483647 and !e.skip[id.a]) {
                            // `movIdx` reads `i`'s slot unless it can name `i`
                            // from a promoted local's register, so keep the
                            // producer emitted and out of the inline path (an
                            // inlined value never lands in a slot, which would
                            // leave the index reading a stale one).
                            if (e.uses[id.a] == 1) e.uses[id.a] = 2;
                            fd.idx = id.a;
                            fd.scale = @intCast(g.imm);
                            fd.disp = @intCast(d);
                            if (e.defs[id.a] != ir.NO_INST) {
                                const bd = &f.insts[e.defs[id.a]];
                                fd.idx64 = (bd.ty == .i64 or bd.ty == .ptr);
                            }
                            e.skip[g.b] = true;
                            ok = true;
                        }
                    }
                }
            }
        }
        // Runtime index with a hardware scale: `[base + idx*scale]`.
        if (!ok and g.b != ir.NO_VAL and g.b < n) {
            if (g.imm == 1 or g.imm == 2 or g.imm == 4 or g.imm == 8) {
                fd.idx = g.b;
                fd.scale = @intCast(g.imm);
                if (e.defs[g.b] != ir.NO_INST) {
                    const id = &f.insts[e.defs[g.b]];
                    fd.idx64 = (id.ty == .i64 or id.ty == .ptr);
                }
                ok = true;
            }
        }
        if (!ok) continue;
        e.fold[g.dst] = fd;
        e.skip[g.dst] = true;
    }
}

fn foldFor(e: *Asm, v: u32) ?AddrFold {
    if (v >= e.cur_nvals or v >= e.fold.len) return null;
    return e.fold[v];
}

/// Kill switch for naming a C local straight off rbp (`--no-dead-alloca`).
pub var no_dead_alloca: bool = false;

/// Opt-in use-count ranking of the register pool (`--rank-locals`).  Off by
/// default: it wins on b_swp/b_fn but costs b_sw 5.5% -- b_sw's nine
/// accumulators (`r0..r7`, `acc`) have few uses each yet must survive the loop
/// back edge, while `a`/`b` have 16 uses each and die inside the iteration.
/// Use count alone cannot tell those apart; see `carried` below.
pub var rank_locals: bool = true;

/// Restore the unconditional `mov reg, 0` for promoted locals
/// (`--zero-all-locals`), for A/B of the dead-zeroing removal.
pub var zero_all_locals: bool = false;

/// One switch for everything this round does to the register pool: use-count
/// ranking, the loop-header bonus and the dead-zeroing removal
/// (`--no-local-prio` restores the 8.44 order-only allocation).
pub var local_prio: bool = true;

/// Where a static alloca's storage sits, as a positive `[rbp - N]` offset.
fn localOff(e: *Asm, imm: i64) ?u32 {
    const from_rsp: u32 = 32 + 160 + 8 * @as(u32, @intCast(imm));
    if (e.frame <= from_rsp) return null;
    return e.frame - from_rsp;
}

/// A local that is only ever read and written from the block that allocates it
/// needs no address at all: `[rbp - N]` names the storage directly.  Such an
/// access is what peep would fold the pointer round-trip into anyway, so the
/// `.alloca`'s `lea` + slot, the pointer load and the indirect access all go
/// away (results.md 8.44).
///
/// Anything else -- a `gep`, a call argument, a use from another block (peep's
/// facts are block-local, so the pointer really is needed there) -- keeps the
/// old shape.
fn directLocal(e: *Asm, f: *const ir.Function, v: u32) ?u32 {
    if (no_dead_alloca or v == ir.NO_VAL or v >= e.cur_nvals) return null;
    if (locOf(e, v) != null) return null;
    const di = e.defs[v];
    if (di == ir.NO_INST or di >= f.ninst) return null;
    const d = &f.insts[di];
    if (d.op != .alloca) return null;
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const p = &f.insts[i];
        var hit = p.a == v or p.b == v;
        var k: u32 = 0;
        while (k < p.nargs) : (k += 1) {
            if (p.args[k] == v) hit = true;
        }
        if (!hit) continue;
        if (p.op != .load and p.op != .store) return null;
        if (p.a != v) return null;
        // An elided store is written by its producer through whatever path that
        // producer uses, so the pointer has to stay.  An elided load is fine:
        // `emitLoadBody` addresses the slot the same way `.load` does.
        if (p.op == .store and i < e.inl.len and (e.inl[i] & 8) != 0) return null;
    }
    return localOff(e, d.imm);
}

/// P2c: a single-use value is recomputed at its use site instead of landing in
/// its own frame slot, which deletes the `mov [t],eax` / `mov eax,[t]` pair
/// that every binary operation used to pay for.
///
/// Eligible producers: a plain i32 load, or a small ALU op over such a value
/// and an immediate (`t = i*3`). Left operand: rebuilt in eax (scratch rax +
/// rcx); right operand: rebuilt in r10d with rdx as base, because the left
/// value already occupies eax and the shared index register must survive.
/// A bare constant is never inlined: peep already folds those into the op.
const MAX_INL_DEPTH: u8 = 3;

fn constI32(e: *Asm, f: *const ir.Function, v: u32) ?i32 {
    if (v == ir.NO_VAL or v >= e.cur_nvals) return null;
    const pi = e.defs[v];
    if (pi == ir.NO_INST) return null;
    const p = &f.insts[pi];
    if (p.op != .iconst or p.ty != .i32) return null;
    if (p.imm < -2147483648 or p.imm > 2147483647) return null;
    return @truncate(p.imm);
}

/// Expansion depth of an inlinable value, or null when it is not eligible.
fn inlDepthOf(e: *Asm, f: *const ir.Function, v: u32, guard: u8) ?u8 {
    if (v >= e.cur_nvals or guard > MAX_INL_DEPTH) return null;
    const pi = e.defs[v];
    if (pi == ir.NO_INST) return null;
    const p = &f.insts[pi];
    switch (p.op) {
        .iconst => return null, // peep folds constants into the op itself
        .load => {
            if (p.ty == .i32 and p.src_ty == .i32) return 1;
            return null;
        },
        .add, .sub, .mul, .b_and, .b_or, .b_xor, .shl, .lshr, .ashr => {
            if (p.src_ty != .i32) return null;
            if (constI32(e, f, p.b) == null) return null;
            const d = inlDepthOf(e, f, p.a, guard + 1) orelse return null;
            return d + 1;
        },
        .neg, .bnot, .not => {
            if (p.src_ty != .i32) return null;
            const d = inlDepthOf(e, f, p.a, guard + 1) orelse return null;
            return d + 1;
        },
        else => return null,
    }
}

/// Every node of the chain must sit in block `blk`: a load moved out of its
/// own block could observe different memory.
fn chainInBlock(e: *Asm, f: *const ir.Function, v: u32, blk: u32, guard: u8) bool {
    if (v >= e.cur_nvals or guard > MAX_INL_DEPTH) return false;
    const pi = e.defs[v];
    if (pi == ir.NO_INST) return false;
    if (e.blk[pi] != blk) return false;
    const p = &f.insts[pi];
    switch (p.op) {
        .add, .sub, .mul, .b_and, .b_or, .b_xor, .shl, .lshr, .ashr, .neg, .bnot, .not => {
            if (p.a == ir.NO_VAL) return true;
            return chainInBlock(e, f, p.a, blk, guard + 1);
        },
        else => return true,
    }
}

/// A chain whose leaves are all promoted locals (or constants) needs no
/// scratch register and no memory traffic to rebuild, so it can be
/// re-materialised at several use sites instead of being spilled once.
fn chainPureRegs(e: *Asm, f: *const ir.Function, v: u32, guard: u8) bool {
    if (v >= e.cur_nvals or guard > MAX_INL_DEPTH) return false;
    const pi = e.defs[v];
    if (pi == ir.NO_INST) return false;
    const p = &f.insts[pi];
    switch (p.op) {
        .load => return p.ty == .i32 and p.src_ty == .i32 and locOf(e, p.a) != null,
        .add, .sub, .mul, .b_and, .b_or, .b_xor => {
            if (p.src_ty != .i32 or constI32(e, f, p.b) == null) return false;
            return chainPureRegs(e, f, p.a, guard + 1);
        },
        .neg, .bnot, .not => {
            if (p.src_ty != .i32) return false;
            return chainPureRegs(e, f, p.a, guard + 1);
        },
        else => return false,
    }
}

/// Drop the `%i = load A` that only exists to feed folded `gep` indices.
///
/// Once `a[i]` / `a[i+1]` fold into `[base + rcx*scale + disp]`, the index is
/// read straight from A's register (`promotedLoadReg` -> `movIdx`), so the load
/// itself has no reader left: its `mov eax, r13d` and slot store are pure dead
/// weight (peep already drops the store, leaving a lone `mov`).
///
/// Only loads whose *every* user is such a folded index are dropped, and only
/// when the index is promoted (otherwise `movIdx` falls back to the slot).
fn dropFoldedIdxLoads(e: *Asm, f: *const ir.Function) void {
    if (no_locals) return;
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const g = &f.insts[i];
        if (g.op != .gep or g.b == ir.NO_VAL or g.b >= e.cur_nvals) continue;
        if (!e.skip[g.dst]) continue;
        const fd = foldFor(e, g.dst) orelse continue;
        if (fd.idx != g.b) continue;
        if (promotedLoadReg(e, f, g.b) == null) continue;
        // `g.b` is consumed here only as a folded index; drop its producer when
        // this is the only use.
        if (e.uses[g.b] != 1 or e.skip[g.b]) continue;
        const pi = e.defs[g.b];
        if (pi == ir.NO_INST) continue;
        if (f.insts[pi].op != .load) continue;
        e.skip[g.b] = true;
    }
}

fn prepInline(e: *Asm, f: *const ir.Function) void {
    const n = f.nvals;
    if (no_load_inline or n == 0 or f.ninst == 0 or e.cur_nvals != n) return;
    if (e.inl.len < f.ninst) return;
    if (e.blk.len < f.ninst) {
        e.blk = e.alloc.alloc(u32, f.ninst) catch return;
    }
    var bi: u32 = 0;
    while (bi < f.nblocks) : (bi += 1) {
        var ii = f.blocks[bi].first;
        while (ii != ir.NO_INST) {
            e.blk[ii] = bi;
            ii = f.insts[ii].next;
        }
    }
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const u = &f.insts[i];
        if (!isBinOp(u.op)) continue;
        if (u.src_ty != .i32) continue;
        switch (u.op) {
            // cl/rdx are pinned by the shift and division sequences.
            .shl, .lshr, .ashr, .sdiv, .srem, .udiv, .urem => continue,
            else => {},
        }
        if (u.a != ir.NO_VAL) prepInlineSide(e, f, i, u.a, 1);
        if (u.b != ir.NO_VAL) prepInlineSide(e, f, i, u.b, 2);
    }
    // A binop whose only reader is a store into a promoted local can write
    // that register directly (`add r13d, r10d` instead of `add eax,r10d` +
    // `mov r13d,eax`). The store instruction then emits nothing.
    i = 0;
    while (i < f.ninst) : (i += 1) {
        const u = &f.insts[i];
        if (!isBinOp(u.op) or isCmpOp(u.op)) continue;
        if (u.src_ty != .i32 or u.dst == ir.NO_VAL or u.dst >= e.cur_nvals) continue;
        switch (u.op) {
            .shl, .lshr, .ashr, .sdiv, .srem, .udiv, .urem => continue,
            else => {},
        }
        if (e.uses[u.dst] != 1) continue;
        const ui2 = e.user[u.dst];
        if (ui2 == ir.NO_INST or ui2 >= f.ninst) continue;
        if (u.next != ui2) continue; // the store must come right after
        const st = &f.insts[ui2];
        if (st.op != .store or st.a == ir.NO_VAL or st.b != u.dst or st.ty != .i32) continue;
        const r = locOf(e, st.a) orelse continue;
        e.dl[u.dst] = r + 1;
        e.inl[ui2] |= 8;
    }
    // An i32 argument that is a single-use pure-register chain is built
    // straight into its ABI register (`lea ecx, [r12 - 1]`): one instruction
    // instead of "compute into eax, spill, reload into ecx".
    i = 0;
    while (i < f.ninst) : (i += 1) {
        const u = &f.insts[i];
        if (u.nargs == 0 or i >= e.inl.len) continue;
        switch (u.op) {
            // The printf family encodes per-argument kinds in `imm`, so only
            // real calls are handled here.
            .call, .call_ind => {},
            else => continue,
        }
        if (u.param_types.len < u.nargs) continue;
        var k: u32 = 0;
        while (k < u.nargs and k < 4) : (k += 1) {
            if (u.param_types[k] != .i32) continue;
            const v = u.args[k];
            if (v == ir.NO_VAL or v >= e.cur_nvals) continue;
            if (e.uses[v] != 1) continue;
            const pi = e.defs[v];
            if (pi == ir.NO_INST or pi >= f.ninst) continue;
            if (f.insts[pi].ty != .i32) continue;
            if (!chainPureRegs(e, f, v, 0)) continue;
            if (!chainInBlock(e, f, v, e.blk[i], 0)) continue;
            var k2 = pi;
            var guard: u32 = 0;
            var blocked = false;
            while (k2 != i) {
                if (k2 == ir.NO_INST or k2 >= f.ninst or guard > 8192) {
                    blocked = true;
                    break;
                }
                guard += 1;
                switch (f.insts[k2].op) {
                    .store, .memcpy, .call, .call_ind, .printf, .puts, .putchar, .libcall => blocked = true,
                    else => {},
                }
                if (blocked) break;
                k2 = f.insts[k2].next;
            }
            if (blocked) continue;
            e.inl[i] |= (@as(u8, 1) << @intCast(4 + k));
            markChain(e, f, v, 0);
        }
    }
    // A value that is itself inlined into something else never reaches
    // emitInst, so the marks on *its* instruction are dropped. Its operands
    // keep their skip bit: the parent rebuilds the whole chain (a skipped
    // arith node can only have a constant rhs, so its inlined operands are
    // exactly the ones the parent's rebuild walks through).
    var round: u32 = 0;
    while (round < 8) : (round += 1) {
        var changed = false;
        var j: u32 = 0;
        while (j < f.ninst) : (j += 1) {
            if (e.inl[j] == 0) continue;
            const c = &f.insts[j];
            if (c.dst == ir.NO_VAL or c.dst >= e.cur_nvals or !e.skip[c.dst]) continue;
            e.inl[j] = 0;
            changed = true;
        }
        if (!changed) break;
    }
}

/// Lowest instruction index in the rebuild chain (all nodes share a block).
fn chainFirst(e: *Asm, f: *const ir.Function, v: u32, acc: *u32, guard: u8) void {
    if (v >= e.cur_nvals or guard > MAX_INL_DEPTH) return;
    const pi = e.defs[v];
    if (pi == ir.NO_INST or pi >= f.ninst) return;
    if (pi < acc.*) acc.* = pi;
    const p = &f.insts[pi];
    switch (p.op) {
        .add, .sub, .mul, .b_and, .b_or, .b_xor, .shl, .lshr, .ashr, .neg, .bnot, .not => {
            if (p.a != ir.NO_VAL) chainFirst(e, f, p.a, acc, guard + 1);
        },
        else => {},
    }
}

fn prepInlineSide(e: *Asm, f: *const ir.Function, ui: u32, v: u32, side: u8) void {
    if (v >= e.cur_nvals) return;
    if (e.uses[v] != 1 or e.user[v] != ui) return;
    if (inlDepthOf(e, f, v, 0) == null) return;
    const pi = e.defs[v];
    // Move the whole chain to the use site: same block, and nothing that can
    // write memory in between (a load would otherwise see a newer value).
    if (!chainInBlock(e, f, v, e.blk[ui], 0)) return;
    // The scan has to start at the *earliest* node of the chain, not at its
    // top: `%s2 = add(%m, C)` / `store seed, %s2` / `%r = lshr(%s2, 8)` has a
    // store between the leaf (`%m = mul(load seed, M)`) and the use, and
    // rebuilding the chain there re-reads `seed` from the now-updated register,
    // i.e. it advances the state twice.
    var first = pi;
    chainFirst(e, f, v, &first, 0);
    var k = first;
    var guard: u32 = 0;
    while (k != ui) {
        if (k == ir.NO_INST or guard > 8192 or k >= f.ninst) return;
        guard += 1;
        switch (f.insts[k].op) {
            .store, .memcpy, .call, .call_ind, .printf, .puts, .putchar, .libcall => return,
            else => {},
        }
        k = f.insts[k].next;
    }
    e.inl[ui] |= side;
    markChain(e, f, v, 0);
}

/// Skip the emission of every chain node that has no other reader: once the
/// parent is rebuilt at its use site, that materialisation is dead (the store
/// would be dropped by peep's DSE anyway, but a load would linger).
fn markChain(e: *Asm, f: *const ir.Function, v: u32, guard: u8) void {
    if (v >= e.cur_nvals or guard > MAX_INL_DEPTH) return;
    const pi = e.defs[v];
    if (pi == ir.NO_INST) return;
    if (e.uses[v] == 1) e.skip[v] = true;
    const p = &f.insts[pi];
    switch (p.op) {
        .add, .sub, .mul, .b_and, .b_or, .b_xor, .shl, .lshr, .ashr, .neg, .bnot, .not => {
            if (p.a != ir.NO_VAL) markChain(e, f, p.a, guard + 1);
        },
        else => {},
    }
}

fn unmarkChainPlaceholder() void {}

/// Emit the body of an inlined load into `dst32`, using `base` as the address
/// scratch register (the index always goes to rcx, mirroring the `.load` path).
/// True when `fd` can address memory through the base/index registers that the
/// immediately preceding folded access left behind (nothing emitted in between,
/// same symbol, same index value).
fn accReuse(e: *Asm, fd: AddrFold) bool {
    if (no_acc_reuse or fd.kind != .gaddr or fd.idx == ir.NO_VAL) return false;
    if (e.acc_base.len == 0 or e.acc_seq != e.seq or e.acc_sym != fd.sym) return false;
    // Same runtime index: both accesses build rcx from the same register (and
    // nothing has been emitted since, so that register is unchanged).
    const src = e.idxSrcOf(fd);
    return src.len != 0 and std.mem.eql(u8, src, e.acc_src);
}

/// Remember the registers a folded indexed access ended up using, so the next
/// instruction can skip its own `movsxd rcx, ...` + `lea base, ...`.
fn accNote(e: *Asm, fd: AddrFold, base: []const u8) void {
    if (fd.kind != .gaddr or fd.idx == ir.NO_VAL) {
        e.acc_base = "";
        return;
    }
    const src = e.idxSrcOf(fd);
    if (src.len == 0) {
        e.acc_base = "";
        return;
    }
    e.acc_seq = e.seq;
    e.acc_sym = fd.sym;
    e.acc_src = src;
    e.acc_base = base;
}

/// Same as `accNote`, for sites that record the access *before* emitting it:
/// the load/store is always the very next `emit`, so the sequence number to
/// match is `seq + 1`.
fn accNoteNext(e: *Asm, fd: AddrFold, base: []const u8) void {
    if (fd.kind != .gaddr or fd.idx == ir.NO_VAL) {
        e.acc_base = "";
        return;
    }
    const src = e.idxSrcOf(fd);
    if (src.len == 0) {
        e.acc_base = "";
        return;
    }
    e.acc_seq = e.seq + 1;
    e.acc_sym = fd.sym;
    e.acc_src = src;
    e.acc_base = base;
}

fn emitLoadBody(e: *Asm, prog: *const ir.Program, ins: *const ir.Inst, base: []const u8, dst32: []const u8) void {
    if (locOf(e, ins.a)) |r| {
        if (!std.mem.eql(u8, dst32, loc_pool32[r])) {
            e.emit("  mov {s}, {s}\n", .{ dst32, loc_pool32[r] });
        }
        return;
    }
    var membuf: [48]u8 = undefined;
    var mem: []const u8 = "[rax]";
    var note: ?AddrFold = null;
    var note_base: []const u8 = base;
    if (e.cur_f) |f| {
        if (directLocal(e, f, ins.a)) |o| {
            mem = std.fmt.bufPrint(&membuf, "[rbp - {d}]", .{o}) catch "[rax]";
            e.emit("  mov {s}, dword ptr {s}\n", .{ dst32, mem });
            return;
        }
    }
    if (foldFor(e, ins.a)) |fd| {
        if (gbaseMem(e, &membuf, fd)) |m| {
            if (fd.idx != ir.NO_VAL) e.movIdx(fd);
            mem = m;
        } else if (directMem(e, prog, &membuf, fd)) |m| {
            mem = m;
        } else if (accReuse(e, fd)) {
            mem = idxMem(&membuf, e.acc_base, fd);
            note = fd;
            note_base = e.acc_base;
        } else {
            if (fd.idx != ir.NO_VAL) e.movIdx(fd);
            emitBaseReg(e, prog, base, fd);
            if (fd.idx != ir.NO_VAL) {
                mem = idxMem(&membuf, base, fd);
            } else if (fd.disp != 0) {
                mem = std.fmt.bufPrint(&membuf, "[{s} + {d}]", .{ base, fd.disp }) catch "[rax]";
            } else {
                mem = std.fmt.bufPrint(&membuf, "[{s}]", .{base}) catch "[rax]";
            }
            note = fd;
        }
    } else {
        e.emit("  mov {s}, qword ptr [rbp - {d}]\n", .{ base, off(ins.a) });
        mem = std.fmt.bufPrint(&membuf, "[{s}]", .{base}) catch "[rax]";
    }
    e.emit("  mov {s}, dword ptr {s}\n", .{ dst32, mem });
    if (note) |fd| accNote(e, fd, note_base);
}

/// Rebuild the value `v` in `dst32`. Mirrors `inlDepthOf`, so a value accepted
/// there always emits here; the slot read is only a safety net.
fn emitValInto(e: *Asm, prog: *const ir.Program, f: *const ir.Function, v: u32, base: []const u8, dst32: []const u8, depth: u8) void {
    const pi = if (v < e.cur_nvals) e.defs[v] else ir.NO_INST;
    if (pi == ir.NO_INST or depth > MAX_INL_DEPTH) {
        e.emit("  mov {s}, dword ptr [rbp - {d}]\n", .{ dst32, off(v) });
        return;
    }
    const p = &f.insts[pi];
    switch (p.op) {
        .iconst => {
            const imm: i32 = @truncate(p.imm);
            e.emit("  mov {s}, {d}\n", .{ dst32, imm });
        },
        .load => emitLoadBody(e, prog, p, base, dst32),
        .add, .sub, .mul, .b_and, .b_or, .b_xor, .shl, .lshr, .ashr => {
            const imm = constI32(e, f, p.b) orelse {
                e.emit("  mov {s}, dword ptr [rbp - {d}]\n", .{ dst32, off(v) });
                return;
            };
            // `imul dst, reg, imm` reads a promoted local's register directly.
            if (p.op == .mul) {
                if (promotedLoadReg(e, f, p.a)) |pr| {
                    e.emit("  imul {s}, {s}, {d}\n", .{ dst32, loc_pool32[pr], imm });
                    return;
                }
            }
            // `lea dst, [reg + imm]` beats "mov dst,reg; add dst,imm".
            if (p.op == .add or p.op == .sub) {
                if (promotedLoadReg(e, f, p.a)) |pr| {
                    const d64: i64 = if (p.op == .sub) -@as(i64, imm) else @as(i64, imm);
                    if (d64 >= -2147483648 and d64 <= 2147483647) {
                        e.emit("  lea {s}, [{s} + {d}]\n", .{ dst32, loc_pool64[pr], @as(i32, @intCast(d64)) });
                        return;
                    }
                }
            }
            emitValInto(e, prog, f, p.a, base, dst32, depth + 1);
            switch (p.op) {
                .add => e.emit("  add {s}, {d}\n", .{ dst32, imm }),
                .sub => e.emit("  sub {s}, {d}\n", .{ dst32, imm }),
                .mul => e.emit("  imul {s}, {s}, {d}\n", .{ dst32, dst32, imm }),
                .b_and => e.emit("  and {s}, {d}\n", .{ dst32, imm }),
                .b_or => e.emit("  or {s}, {d}\n", .{ dst32, imm }),
                .b_xor => e.emit("  xor {s}, {d}\n", .{ dst32, imm }),
                .shl => e.emit("  shl {s}, {d}\n", .{ dst32, @as(u32, @bitCast(imm)) & 31 }),
                .lshr => e.emit("  shr {s}, {d}\n", .{ dst32, @as(u32, @bitCast(imm)) & 31 }),
                .ashr => e.emit("  sar {s}, {d}\n", .{ dst32, @as(u32, @bitCast(imm)) & 31 }),
                else => {},
            }
        },
        .neg, .bnot, .not => {
            emitValInto(e, prog, f, p.a, base, dst32, depth + 1);
            switch (p.op) {
                .neg => e.emit("  neg {s}\n", .{dst32}),
                .bnot => e.emit("  not {s}\n", .{dst32}),
                .not => e.emit("  xor {s}, 1\n", .{dst32}),
                else => {},
            }
        },
        else => e.emit("  mov {s}, dword ptr [rbp - {d}]\n", .{ dst32, off(v) }),
    }
}

/// P3-lite: a scalar local whose address is never taken becomes a value in a
/// callee-saved register instead of a frame slot. That kills the
/// `mov eax,[s] … mov [s],eax` round trip that every read-modify-write of a
/// local pays, including the loop-carried ones (`i++`, `s += …`).
///
/// Only `.load`/`.store` that address the alloca *directly* qualify, and only
/// for i32. Arrays, structs and anything whose address reaches a call, a store
/// or a `.gep` stay in memory.
/// Stage-1 mem2reg ("block home"): a value whose definition and every use sit
/// in one basic block keeps its result in a scratch register (`r11d`/`r8d`/
/// `r9d`) instead of a frame slot.  Today such a value costs
/// `mov [rbp-N], eax` at the definition and one slot load per reader; with a
/// block home the defining op writes the scratch directly and readers either
/// name it (`add eax, r11d`) or copy it once.
///
/// Eligibility is deliberately narrow, because plenty of sites read a value's
/// slot directly instead of going through `vload`:
///   * i32 definitions only, from a binop or a `.load`;
///   * every use is a binop operand or the *value* of an i32 store;
///   * no call (or other barrier) between the definition and the last use —
///     calls clobber the scratch registers;
///   * `e.dl` must not already hold the destination (a promoted local's
///     register wins: it lives across the whole function, not one block).
const bhome_pool32 = [_][]const u8{ "r11d", "r8d", "r9d" };

/// Register currently holding `v` as its block home, or null.
fn homeReg(e: *const Asm, v: u32) ?[]const u8 {
    if (v >= e.bhome.len or v >= e.cur_nvals) return null;
    const h = e.bhome[v];
    if (h == 0) return null;
    return bhome_pool32[h - 1];
}

fn bhomeUseOk(ins: *const ir.Inst, v: u32) bool {
    if (isBinOp(ins.op)) return ins.src_ty != .i64 and (ins.a == v or ins.b == v);
    if (ins.op == .store) return ins.ty == .i32 and ins.b == v;
    return false;
}

fn bhomeBarrier(op: ir.Op) bool {
    return switch (op) {
        .call, .call_ind, .printf, .puts, .putchar, .libcall, .memcpy => true,
        else => false,
    };
}

fn prepBHome(e: *Asm, f: *const ir.Function) void {
    if (no_bhome) return;
    const n = e.cur_nvals;
    if (n == 0 or f.ninst == 0) return;
    if (e.bhome.len < n) return;
    @memset(e.bhome[0..n], 0);
    if (e.blk.len < f.ninst) {
        e.blk = e.alloc.alloc(u32, f.ninst) catch return;
    }
    // Instructions are numbered by their position *inside the block chain*, not
    // by index: block reordering (rotation, layout) can make a use sit at a
    // lower index than its definition, and the register assignment below is a
    // linear scan over the chain.
    const pos = e.alloc.alloc(u32, f.ninst) catch return;
    defer e.alloc.free(pos);

    var b: u32 = 0;
    while (b < f.nblocks) : (b += 1) {
        var q = f.blocks[b].first;
        var p: u32 = 0;
        while (q != ir.NO_INST) : ({
            q = f.insts[q].next;
            p += 1;
        }) {
            e.blk[q] = b;
            pos[q] = p;
        }
    }

    const last = e.alloc.alloc(u32, n) catch return;
    defer e.alloc.free(last);
    const defi = e.alloc.alloc(u32, n) catch return;
    defer e.alloc.free(defi);
    const cand = e.alloc.alloc(bool, n) catch return;
    defer e.alloc.free(cand);
    @memset(last, 0);
    @memset(defi, ir.NO_INST);
    @memset(cand, false);

    // Definitions first, uses second: a use must never be able to re-arm a
    // value that another (earlier-numbered) use already rejected.  Instruction
    // indices do not have to follow control flow (block rotation, and synthetic
    // blocks from the inliner, can put a use at a lower index than its def).
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = &f.insts[i];
        if (ins.dst != ir.NO_VAL and ins.dst < n) {
            defi[ins.dst] = i;
            cand[ins.dst] = ins.ty == .i32 and ins.src_ty != .i64 and switch (ins.op) {
                .add, .sub, .mul, .b_and, .b_or, .b_xor, .shl, .lshr, .ashr, .neg, .bnot, .not, .load => true,
                else => false,
            };
        }
    }
    i = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = &f.insts[i];
        if (ins.a != ir.NO_VAL and ins.a < n) {
            if (!bhomeUseOk(ins, ins.a)) cand[ins.a] = false;
            if (pos[i] > last[ins.a]) last[ins.a] = pos[i];
        }
        if (ins.b != ir.NO_VAL and ins.b < n) {
            if (!bhomeUseOk(ins, ins.b)) cand[ins.b] = false;
            if (pos[i] > last[ins.b]) last[ins.b] = pos[i];
        }
        var k: u32 = 0;
        while (k < ins.nargs) : (k += 1) {
            const v = ins.args[k];
            if (v != ir.NO_VAL and v < n) {
                cand[v] = false;
                if (pos[i] > last[v]) last[v] = pos[i];
            }
        }
    }

    // Reject values whose uses leave their definition block, and values that
    // span a call (which clobbers the scratch registers).
    i = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = &f.insts[i];
        inline for (.{ ins.a, ins.b }) |v| {
            if (v != ir.NO_VAL and v < n and cand[v]) {
                const d = defi[v];
                if (d == ir.NO_INST or e.blk[i] != e.blk[d]) cand[v] = false;
            }
        }
    }
    i = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = &f.insts[i];
        if (ins.dst == ir.NO_VAL or ins.dst >= n) continue;
        const v = ins.dst;
        if (!cand[v]) continue;
        if (e.dl.len >= n and e.dl[v] != 0) {
            cand[v] = false;
            continue;
        }
        // A skipped definition is never emitted (the chain reads a promoted
        // local's register instead), so a block home would name a register
        // nobody ever filled.
        if (e.skip.len >= n and e.skip[v]) {
            cand[v] = false;
            continue;
        }
        // `%v = load A` with A a promoted local is already named from A's
        // register by `promotedLoadReg`; a second home would only shadow it.
        if (ins.op == .load and locOf(e, ins.a) != null) {
            cand[v] = false;
            continue;
        }
        if (last[v] <= pos[i]) {
            cand[v] = false;
            continue;
        }
        var q = f.insts[i].next;
        var steps: u32 = 0;
        while (q != ir.NO_INST and pos[q] < last[v] and steps < 4096) : (steps += 1) {
            if (bhomeBarrier(f.insts[q].op)) {
                cand[v] = false;
                break;
            }
            q = f.insts[q].next;
        }
    }

    // Hand out registers in block order, freeing one after its value's last use.
    b = 0;
    while (b < f.nblocks) : (b += 1) {
        var free_at = [_]u32{ 0, 0, 0 };
        var q = f.blocks[b].first;
        while (q != ir.NO_INST) : (q = f.insts[q].next) {
            const ins = &f.insts[q];
            if (ins.dst == ir.NO_VAL or ins.dst >= n or !cand[ins.dst]) continue;
            // Chain reuse: `%dst = %a op X` where `%a` dies here can keep `%a`'s
            // register, so the op works in place instead of `mov r8d, r11d`
            // first.  Only when the left operand is not itself being inlined
            // (then the chain is rebuilt from scratch and owns the target).
            if (!no_bhome_reuse and q < e.inl.len and (e.inl[q] & 1) == 0 and ins.a != ir.NO_VAL and ins.a < n and
                cand[ins.a] and last[ins.a] <= pos[q] and e.bhome[ins.a] != 0)
            {
                const h = e.bhome[ins.a] - 1;
                e.bhome[ins.dst] = h + 1;
                free_at[h] = last[ins.dst] + 1;
                continue;
            }
            var r: usize = 0;
            while (r < bhome_pool32.len and free_at[r] > pos[q]) : (r += 1) {}
            if (r == bhome_pool32.len) continue;
            e.bhome[ins.dst] = @intCast(r + 1);
            free_at[r] = last[ins.dst] + 1;
        }
    }
    if (dbg_bhome) {
        var buf: [192]u8 = undefined;
        i = 0;
        while (i < n) : (i += 1) {
            if (e.bhome[i] == 0) continue;
            const di = defi[i];
            const op: []const u8 = if (di != ir.NO_INST) @tagName(f.insts[di].op) else "?";
            var ubuf: [64]u8 = undefined;
            var ul: usize = 0;
            var j: u32 = 0;
            while (j < f.ninst) : (j += 1) {
                const u = &f.insts[j];
                var how: u8 = 0;
                if (u.a == i) how = 'a' else if (u.b == i) how = 'b';
                var k: u32 = 0;
                while (how == 0 and k < u.nargs) : (k += 1) {
                    if (u.args[k] == i) how = 'g';
                }
                if (how == 0) continue;
                const t = @tagName(u.op);
                var kb: usize = 0;
                while (kb < t.len and ul + t.len + 3 < ubuf.len) : (kb += 1) {
                    ubuf[ul] = t[kb];
                    ul += 1;
                }
                ubuf[ul] = how;
                ul += 1;
                ubuf[ul] = ' ';
                ul += 1;
            }
            const m = std.fmt.bufPrint(&buf, "bhome {s}: %{d} ({s}) -> {s}  uses[{s}]\n", .{ f.name, i, op, bhome_pool32[e.bhome[i] - 1], ubuf[0..ul] }) catch continue;
            std.debug.print("{s}", .{m});
        }
    }
}

/// The local an operand is a `load` of, when that is all it is.
fn loadSrcOf(e: *Asm, f: *const ir.Function, v: u32) ?u32 {
    if (v == ir.NO_VAL or v >= e.cur_nvals) return null;
    const d = e.defs[v];
    if (d == ir.NO_INST) return null;
    const di = &f.insts[d];
    if (di.op != .load) return null;
    if (di.a == ir.NO_VAL or di.a >= e.cur_nvals) return null;
    return di.a;
}

/// True when the same straight-line run stores to `v` before anything reads it,
/// so zero-initialising a promoted local is dead on every path.
fn storedBeforeRead(f: *const ir.Function, a: *const ir.Inst) bool {
    var q = a.next;
    while (q != ir.NO_INST) : (q = f.insts[q].next) {
        const ins = &f.insts[q];
        switch (ins.op) {
            .br, .brcond, .ret, .call => return false,
            .store => {
                if (ins.a == a.dst and ins.b != a.dst) return true;
            },
            else => {},
        }
        if (ins.a == a.dst or ins.b == a.dst) return false;
        var k: u8 = 0;
        while (k < ins.nargs) : (k += 1) {
            if (ins.args[k] == a.dst) return false;
        }
    }
    return false;
}

fn prepLocals(e: *Asm, f: *const ir.Function) void {
    e.nloc = 0;
    if (e.cur_nvals == 0 or e.loc.len < e.cur_nvals) return;
    @memset(e.loc[0..e.cur_nvals], 0);
    if (no_locals) return;

    // 1. candidate marks
    var i: u32 = 0;
    while (i < f.ninst) : (i += 1) {
        const a = &f.insts[i];
        if (a.op != .alloca) continue;
        if (a.dst == ir.NO_VAL or a.dst >= e.cur_nvals) continue;
        e.loc[a.dst] = 255;
    }
    // 2. reject every candidate that is used for anything but a direct
    //    i32 load/store. The address escaping anywhere kills the promotion.
    i = 0;
    while (i < f.ninst) : (i += 1) {
        const ins = &f.insts[i];
        var uses_addr = false;
        if (ins.a != ir.NO_VAL and ins.a < e.cur_nvals and e.loc[ins.a] == 255) uses_addr = true;
        if (ins.b != ir.NO_VAL and ins.b < e.cur_nvals and e.loc[ins.b] == 255) uses_addr = true;
        var k: u32 = 0;
        while (k < ins.nargs) : (k += 1) {
            const v = ins.args[k];
            if (v != ir.NO_VAL and v < e.cur_nvals and e.loc[v] == 255) uses_addr = true;
        }
        if (!uses_addr) continue;
        const ok = switch (ins.op) {
            .load => ins.a != ir.NO_VAL and ins.ty == .i32 and (ins.src_ty == .i32 or ins.src_ty == .void),
            .store => ins.a != ir.NO_VAL and ins.ty == .i32,
            else => false,
        };
        if (ok) continue;
        if (ins.a != ir.NO_VAL and ins.a < e.cur_nvals and e.loc[ins.a] == 255) e.loc[ins.a] = 0;
        if (ins.b != ir.NO_VAL and ins.b < e.cur_nvals and e.loc[ins.b] == 255) e.loc[ins.b] = 0;
        k = 0;
        while (k < ins.nargs) : (k += 1) {
            const v = ins.args[k];
            if (v != ir.NO_VAL and v < e.cur_nvals and e.loc[v] == 255) e.loc[v] = 0;
        }
    }
    // 3. Rank the candidates by how often they are touched, then hand out the
    //    pool.  The pool is seven callee-saved registers and a function easily
    //    has more locals than that, so *which* ones get a register is the whole
    //    decision.  Instruction order (the old rule) gave the first registers to
    //    whatever `.alloca` came first -- `for (i = 0; ...)` init-loop variables
    //    that die immediately -- and left the hot loop's live values in slots.
    //    b_swp is the textbook case: `i`/`seed` (init only) took r12/r13 while
    //    `a`, `b` (16 case bodies x 500M iterations) fell back to memory.
    const cand = e.alloc.alloc(u32, e.cur_nvals) catch return;
    defer e.alloc.free(cand);
    const cnt = e.alloc.alloc(u32, e.cur_nvals) catch return;
    defer e.alloc.free(cnt);
    var nc: usize = 0;
    i = 0;
    while (i < f.ninst) : (i += 1) {
        const a = &f.insts[i];
        if (a.op != .alloca) continue;
        if (a.dst == ir.NO_VAL or a.dst >= e.cur_nvals) continue;
        if (e.loc[a.dst] != 255) continue;
        cand[nc] = a.dst;
        cnt[nc] = 0;
        nc += 1;
    }
    i = 0;
    while (rank_locals and local_prio and i < f.ninst) : (i += 1) {
        const ins = &f.insts[i];
        var ki: usize = 0;
        while (ki < nc) : (ki += 1) {
            const v = cand[ki];
            if (ins.a == v) cnt[ki] +%= 1;
            if (ins.b == v) cnt[ki] +%= 1;
            var j: u8 = 0;
            while (j < ins.nargs) : (j += 1) {
                if (ins.args[j] == v) cnt[ki] +%= 1;
            }
        }
    }
    // Loop-carried locals jump the queue.  A value live at the head of a loop is
    // re-read on the next iteration, so spilling it costs a store->load round
    // trip in the back edge of *every* pass; its static use count is small --
    // b_sw's `r0..r7`/`acc` have four uses each -- while a value that merely
    // gets touched a lot inside the body (`a`, `b`: sixteen uses in the case
    // bodies) dies within the iteration and is cheap to rematerialise.  Ranking
    // by use count alone gets both wrong (b_sw loses 5% that way), so compute
    // per-block liveness and give the loop headers' live-in set a bonus.
    if (local_prio and nc > 0 and nc <= 64 and f.nblocks <= 64) {
        const nb: usize = f.nblocks;
        const live_in = e.alloc.alloc(u64, nb) catch return;
        defer e.alloc.free(live_in);
        const gen = e.alloc.alloc(u64, nb) catch return;
        defer e.alloc.free(gen);
        const kill = e.alloc.alloc(u64, nb) catch return;
        defer e.alloc.free(kill);
        @memset(live_in, 0);
        @memset(gen, 0);
        @memset(kill, 0);
        var bb: u32 = 0;
        while (bb < nb) : (bb += 1) {
            var q = f.blocks[bb].first;
            while (q != ir.NO_INST) : (q = f.insts[q].next) {
                const si = &f.insts[q];
                const is_use = si.op == .load;
                const is_def = si.op == .store or si.op == .alloca;
                if (!is_use and !is_def) continue;
                var ki: usize = 0;
                while (ki < nc) : (ki += 1) {
                    if (si.a == cand[ki]) {
                        const bit = @as(u64, 1) << @intCast(ki);
                        if (is_use) gen[bb] |= bit;
                        if (is_def) kill[bb] |= bit;
                    }
                }
            }
        }
        // Backward liveness to a fixpoint: live_in = gen | (live_out & ~kill).
        var changed = true;
        while (changed) {
            changed = false;
            var cx: usize = nb;
            while (cx > 0) {
                cx -= 1;
                var out: u64 = 0;
                const t = f.blocks[cx].last;
                if (t != ir.NO_INST) {
                    const ti = &f.insts[t];
                    switch (ti.op) {
                        .br => out |= live_in[ti.target],
                        .brcond => {
                            out |= live_in[ti.target];
                            out |= live_in[ti.target2];
                        },
                        else => {},
                    }
                }
                const nv = gen[cx] | (out & ~kill[cx]);
                if (nv != live_in[cx]) {
                    live_in[cx] = nv;
                    changed = true;
                }
            }
        }
        // Reachability closure, so a back edge (P -> H with H reaching P) can be
        // told apart from a plain forward branch.
        const reach = e.alloc.alloc(u64, nb) catch return;
        defer e.alloc.free(reach);
        @memset(reach, 0);
        var p: u32 = 0;
        while (p < nb) : (p += 1) {
            const t = f.blocks[p].last;
            if (t == ir.NO_INST) continue;
            const ti = &f.insts[t];
            switch (ti.op) {
                .br => reach[p] |= @as(u64, 1) << @intCast(ti.target),
                .brcond => {
                    reach[p] |= @as(u64, 1) << @intCast(ti.target);
                    reach[p] |= @as(u64, 1) << @intCast(ti.target2);
                },
                else => {},
            }
        }
        var mid: usize = 0;
        while (mid < nb) : (mid += 1) {
            var row: usize = 0;
            while (row < nb) : (row += 1) {
                if (reach[row] & (@as(u64, 1) << @intCast(mid)) != 0) reach[row] |= reach[mid];
            }
        }
        var carried: u64 = 0;
        var tested: u64 = 0;
        p = 0;
        while (p < nb) : (p += 1) {
            const t = f.blocks[p].last;
            if (t == ir.NO_INST) continue;
            const ti = &f.insts[t];
            var heads: [2]u32 = .{ ir.NO_BLOCK, ir.NO_BLOCK };
            switch (ti.op) {
                .br => heads[0] = ti.target,
                .brcond => {
                    heads[0] = ti.target;
                    heads[1] = ti.target2;
                },
                else => {},
            }
            for (heads) |h| {
                if (h == ir.NO_BLOCK or h >= nb) continue;
                if (reach[h] & (@as(u64, 1) << @intCast(p)) == 0) continue; // not a back edge
                carried |= live_in[h];
            }
            // A local the loop's own exit test reads (`steps < 500000000`) is the
            // head of the dependency chain that decides whether another iteration
            // happens at all; keep it in front of the accumulators.
            if (ti.op != .brcond or ti.a == ir.NO_VAL or ti.a >= e.cur_nvals) continue;
            const cd = e.defs[ti.a];
            if (cd == ir.NO_INST) continue;
            const ci = &f.insts[cd];
            var a: u32 = ir.NO_VAL;
            if (loadSrcOf(e, f, ci.a)) |v| a = v;
            if (loadSrcOf(e, f, ci.b)) |v| a = v;
            if (a == ir.NO_VAL) continue;
            var ki: usize = 0;
            while (ki < nc) : (ki += 1) {
                if (cand[ki] == a) tested |= @as(u64, 1) << @intCast(ki);
            }
        }
        var ki: usize = 0;
        while (ki < nc) : (ki += 1) {
            const bit = @as(u64, 1) << @intCast(ki);
            if (carried & bit != 0) cnt[ki] +%= 2000;
            if (tested & bit != 0) cnt[ki] +%= 4000;
        }
    }
    const pool: u8 = @as(u8, @intCast(loc_pool64.len)) - @as(u8, if (e.gbase) 1 else 0);
    var slot: u8 = 0;
    while (slot < pool) : (slot += 1) {
        var best: ?usize = null;
        var kk: usize = 0;
        while (kk < nc) : (kk += 1) {
            if (e.loc[cand[kk]] != 255) continue; // already holding a register
            if (best == null or cnt[kk] > cnt[best.?]) best = kk;
        }
        const b = best orelse break;
        e.nloc += 1;
        e.loc[cand[b]] = e.nloc;
    }
    var kc: usize = 0;
    while (kc < nc) : (kc += 1) {
        if (e.loc[cand[kc]] == 255) e.loc[cand[kc]] = 0;
    }

    // 4. Register-resident load results.  `%v = load A` costs `mov eax,r13d` +
    //    a slot store today, and every reader pays a slot load.  When A is a
    //    promoted local and v has exactly one use, in the same block, of a form
    //    that can name an operand register, and no store to A sits between the
    //    load and that use, v *is* A's register: drop the load and let the
    //    reader name the register (b_sort's inner loop: -2 insns per iteration).
    @memset(e.vloc[0..e.cur_nvals], 0);
    if (no_vloc) return;
    if (e.cur_nvals == 0 or f.ninst == 0) return;
    if (e.nloc == 0) return;
    const nvals: usize = e.cur_nvals;
    const ucnt = e.alloc.alloc(u32, nvals) catch return;
    defer e.alloc.free(ucnt);
    const uinst = e.alloc.alloc(u32, nvals) catch return;
    defer e.alloc.free(uinst);
    const blk = e.alloc.alloc(u32, f.ninst) catch return;
    defer e.alloc.free(blk);
    @memset(ucnt, 0);
    @memset(uinst, ir.NO_INST);
    @memset(blk, ir.NO_BLOCK);
    {
        var b: u32 = 0;
        while (b < f.nblocks) : (b += 1) {
            var q = f.blocks[b].first;
            while (q != ir.NO_INST) : (q = f.insts[q].next) blk[q] = b;
        }
    }
    {
        var q: u32 = 0;
        while (q < f.ninst) : (q += 1) {
            const ins = &f.insts[q];
            if (ins.a != ir.NO_VAL and ins.a < nvals) {
                ucnt[ins.a] += 1;
                uinst[ins.a] = q;
            }
            if (ins.b != ir.NO_VAL and ins.b < nvals) {
                ucnt[ins.b] += 1;
                uinst[ins.b] = q;
            }
            var k: u8 = 0;
            while (k < ins.nargs) : (k += 1) {
                const v = ins.args[k];
                if (v != ir.NO_VAL and v < nvals) {
                    ucnt[v] += 1;
                    uinst[v] = q;
                }
            }
        }
    }
    {
        var q: u32 = 0;
        while (q < f.ninst) : (q += 1) {
            const ins = &f.insts[q];
            if (ins.op != .load or ins.ty != .i32) continue;
            const v = ins.dst;
            if (v == ir.NO_VAL or v >= nvals) continue;
            const r = locOf(e, ins.a) orelse continue;
            if (ucnt[v] != 1) continue;
            const u = uinst[v];
            if (u == ir.NO_INST) continue;
            if (blk[u] != blk[q]) continue;
            const qu = &f.insts[u];
            const nameable = (isBinOp(qu.op) and (qu.a == v or qu.b == v)) or
                (qu.op == .gep and qu.b == v) or
                (qu.op == .store and qu.b == v) or
                (qu.op == .brcond and qu.a == v) or
                (qu.op == .ret and qu.a == v);
            if (!nameable) continue;
            var crossed = false;
            var p = ins.next;
            while (p != ir.NO_INST and p != u) : (p = f.insts[p].next) {
                if (f.insts[p].op == .store and f.insts[p].a == ins.a) {
                    crossed = true;
                    break;
                }
            }
            if (crossed) continue;
            e.vloc[v] = r + 1;
        }
    }
}

/// Frame slot that parks callee-saved register `k` (0-based) for this function.
/// It lives in the 512-byte pad between the value slots and the `rsp`-based
/// alloca area, so the frame size does not have to change.
fn saveOff(e: *Asm, k: u8) u32 {
    return e.save_base + 8 * (@as(u32, k) + 1);
}

fn locOf(e: *Asm, v: u32) ?u8 {
    if (v == ir.NO_VAL or v >= e.loc.len or v >= e.cur_nvals) return null;
    const r = e.loc[v];
    if (r == 0 or r == 255) return null;
    return r - 1;
}



/// When `v` is an i32 load of a promoted local, the register already holds it,
/// so an operand can name the register instead of reloading.
fn promotedLoadReg(e: *Asm, f: *const ir.Function, v: u32) ?u8 {
    if (v == ir.NO_VAL or v >= e.cur_nvals) return null;
    const pi = e.defs[v];
    if (pi == ir.NO_INST or pi >= f.ninst) return null;
    const p = &f.insts[pi];
    if (p.op != .load or p.ty != .i32) return null;
    return locOf(e, p.a);
}

/// The 32-bit register that already holds `v`, if any: a block-home scratch,
/// a value the register allocator parked in the pool (`vloc`), or the cell of
/// a promoted local whose load it is.
fn aluRegOf(e: *Asm, f: *const ir.Function, v: u32) ?[]const u8 {
    if (v == ir.NO_VAL or v >= e.cur_nvals) return null;
    if (v < e.bhome.len and e.bhome[v] != 0) return bhome_pool32[e.bhome[v] - 1];
    if (v < e.vloc.len and e.vloc[v] != 0) return loc_pool32[e.vloc[v] - 1];
    if (promotedLoadReg(e, f, v)) |pr| return loc_pool32[pr];
    return null;
}

/// Ops whose right operand must sit in cl/ecx (shifts) or that divide by it.
fn needsCl(op: ir.Op) bool {
    return switch (op) {
        .shl, .lshr, .ashr, .sdiv, .srem, .udiv, .urem => true,
        else => false,
    };
}

const JtTable = struct {
    /// True for a compacted compare chain: same target list, no table bytes.
    chain: bool = false,
    lo: i32,
    hi: i32,
    default_blk: u32,
    targets: []u32,
};

/// One block of a lowered `switch` chain: `%e = eq %v, k; brcond %e, case, next`.
const JtShape = struct {
    val: u32,
    k: i32,
    case_blk: u32,
    next: u32,
    ok: bool,
};

/// `strict` = the block must hold nothing but `iconst`/`eq`/`brcond` (the shape
/// `lowerSwitch` makes for every case after the first).  The head block is not
/// strict: it also carries whatever computed the switch value right before, so
/// the dispatcher can only replace the tail of it.
fn jtShape(e: *Asm, f: *const ir.Function, b: u32, strict: bool) JtShape {
    const bad = JtShape{ .val = ir.NO_VAL, .k = 0, .case_blk = ir.NO_BLOCK, .next = ir.NO_BLOCK, .ok = false };
    if (b >= f.nblocks) return bad;
    var n: u32 = 0;
    var it = f.blocks[b].first;
    while (it != ir.NO_INST) : (it = f.insts[it].next) n += 1;
    if (strict and n != 3) return bad;
    if (n < 3) return bad;
    const term = f.blocks[b].last;
    if (term == ir.NO_INST) return bad;
    const ti = &f.insts[term];
    if (ti.op != .brcond or ti.a == ir.NO_VAL or ti.target2 == ir.NO_BLOCK) return bad;
    const c = ti.a;
    if (c >= e.defs.len or e.defs[c] == ir.NO_INST) return bad;
    const ei = &f.insts[e.defs[c]];
    if (ei.op != .eq or ei.src_ty != .i32) return bad;
    if (e.blk[e.defs[c]] != b) return bad;
    // No other branch may sit inside the block, or dropping the tail would
    // silently drop a way out.
    var q = f.blocks[b].first;
    var steps: u32 = 0;
    while (q != ir.NO_INST) : (steps += 1) {
        if (steps > 4096) return bad;
        const o = f.insts[q].op;
        if (q != term and (o == .br or o == .brcond or o == .ret)) return bad;
        q = f.insts[q].next;
    }
    const kv = constI32(e, f, ei.b) orelse return bad;
    if (ei.a == ir.NO_VAL) return bad;
    return .{ .val = ei.a, .k = kv, .case_blk = ti.target, .next = ti.target2, .ok = true };
}

/// First instruction of the chain tail that the dispatcher replaces: the
/// `eq`, or the `iconst` feeding it when that constant lives in the same block.
fn jtStop(e: *Asm, f: *const ir.Function, b: u32) u32 {
    const s = jtShape(e, f, b, false);
    if (!s.ok) return ir.NO_INST;
    const ei = e.defs[s.val]; // placeholder, not used
    _ = ei;
    const term = f.blocks[b].last;
    const ti = &f.insts[term];
    const eqi = e.defs[ti.a];
    if (eqi == ir.NO_INST) return ir.NO_INST;
    const ei2 = &f.insts[eqi];
    if (ei2.b != ir.NO_VAL and e.defs[ei2.b] != ir.NO_INST and e.blk[e.defs[ei2.b]] == b) return e.defs[ei2.b];
    return eqi;
}

/// Turn a dense `switch` compare chain back into an indirect jump.
///
/// `lowerSwitch` emits, per case, a whole block holding `iconst` + `eq` +
/// `brcond`; a 8-way switch therefore costs 8 blocks and (in the loop body) a
/// compare chain that re-reads the same slot.  Recovering the table here means
/// no IR change and no risk to the front end: the shape is recognised from the
/// final IR, the chain blocks are dropped, and the head block gets
///
///     cmp eax, hi / ja default / sub eax, lo / lea rdx,[rip+tbl] /
///     movsxd rcx,[rdx+rax*4] / add rcx,rdx / jmp rcx
///
/// The table itself is `.tbl_rel` entries (`target - table`), so it lives in
/// `.text` and needs no base relocation when the PE is rebased.
fn prepJumpTable(e: *Asm, f: *const ir.Function) void {
    const nb = f.nblocks;
    if (nb == 0) return;
    e.jt_kind = e.alloc.alloc(u8, nb) catch return;
    e.jt_of = e.alloc.alloc(i32, nb) catch return;
    e.jt_stop = e.alloc.alloc(u32, nb) catch return;
    e.jt_tables = e.alloc.alloc(JtTable, 16) catch return;
    @memset(e.jt_kind[0..nb], 0);
    @memset(e.jt_of[0..nb], -1);
    @memset(e.jt_stop[0..nb], ir.NO_INST);
    e.jt_n = 0;

    const table_mode = jumptable;
    const min_n: u32 = if (table_mode) 4 else 2;
    var b: u32 = 0;
    while (b < nb) : (b += 1) {
        if (e.jt_kind[b] != 0) continue;
        const s0 = jtShape(e, f, b, false);
        if (jt_trace) {
            var cnt: u32 = 0;
            var buf: [512]u8 = undefined;
            var w: usize = 0;
            var q0 = f.blocks[b].first;
            while (q0 != ir.NO_INST) : (q0 = f.insts[q0].next) {
                cnt += 1;
                const nm = @tagName(f.insts[q0].op);
                const take = @min(nm.len, 500 - w);
                if (take > 0) {
                    @memcpy(buf[w..][0..take], nm[0..take]);
                    w += take;
                }
                buf[w] = ' ';
                w += 1;
            }
            std.debug.print("JT blk {d}: n={d} ok={} k={d} next={d} [{s}]\n", .{ b, cnt, s0.ok, s0.k, s0.next, buf[0..w] });
        }
        if (!s0.ok) continue;
        var tgts: [512]u32 = undefined;
        var n: u32 = 0;
        var cur = b;
        var k = s0.k;
        var def = s0.next;
        while (n < tgts.len) {
            const s = if (n == 0) s0 else jtShape(e, f, cur, true);
            if (!s.ok or s.val != s0.val or s.k != k) break;
            tgts[n] = s.case_blk;
            n += 1;
            def = s.next;
            if (s.next >= nb or e.jt_kind[s.next] != 0) break;
            cur = s.next;
            k += 1;
        }
        // Below four ways a table is cheaper than the plain chain; the
        // compacted chain itself pays off from two ways on.
        if (n < min_n) continue;
        if (e.jt_n >= e.jt_tables.len) continue;
        // The dispatch reads `%val` at the head, so it must not be defined in
        // the part of the head block the dispatcher replaces, nor anywhere in
        // the chain blocks it deletes outright.
        const vd = e.defs[s0.val];
        if (vd != ir.NO_INST and e.blk[vd] != ir.NO_BLOCK) {
            var inside = false;
            if (e.blk[vd] == b) {
                const stop0 = jtStop(e, f, b);
                var q = f.blocks[b].first;
                inside = true;
                while (q != ir.NO_INST and q != stop0) : (q = f.insts[q].next) {
                    if (q == vd) {
                        inside = false;
                        break;
                    }
                }
            } else {
                var j: u32 = 1;
                var c2 = s0.next;
                while (j < n) : (j += 1) {
                    if (e.blk[vd] == c2) {
                        inside = true;
                        break;
                    }
                    const s = jtShape(e, f, c2, true);
                    if (!s.ok) break;
                    c2 = s.next;
                }
            }
            if (inside) continue;
        }
        if (jt_trace) std.debug.print("JT head {d}: n={d} lo={d} def={d}\n", .{ b, n, s0.k, def });
        const tgt = e.alloc.alloc(u32, n) catch continue;
        @memcpy(tgt, tgts[0..n]);
        // Eight ways and up a relative table beats any chain; below that the
        // compacted chain is smaller, so the choice is made per switch rather
        // than by a global flag.  (`--jumptable` lowers the bar to four.)
        const wide = table_mode or n >= 8;
        e.jt_tables[e.jt_n] = .{
            .chain = !wide,
            .lo = s0.k,
            .hi = s0.k + @as(i32, @intCast(n)) - 1,
            .default_blk = def,
            .targets = tgt,
        };
        e.jt_of[b] = @intCast(e.jt_n);
        e.jt_kind[b] = if (wide) 1 else 3;
        e.jt_stop[b] = jtStop(e, f, b);
        var j: u32 = 1;
        var c2 = s0.next;
        while (j < n) : (j += 1) {
            e.jt_kind[c2] = 2;
            const s = jtShape(e, f, c2, true);
            if (!s.ok) break;
            c2 = s.next;
        }
        e.jt_n += 1;
    }
}

/// Same chain, one `%val` load instead of one per link: every link used to
/// start with `mov eax, [slot]`, a third of the chain's uops and all on the
/// same slot.  Branches stay conditional, so prediction is unchanged.
fn emitChainDispatch(a: *Asm, f: *const ir.Function, fi: u32, b: u32) void {
    const ti: u32 = @intCast(a.jt_of[b]);
    const t = a.jt_tables[ti];
    const s = jtShape(a, f, b, false);
    vload(a, "eax", s.val);
    var i: u32 = 0;
    while (i < t.targets.len) : (i += 1) {
        a.emit("  cmp eax, {d}\n  je .L{d}_{d}\n", .{ t.lo + @as(i32, @intCast(i)), fi, t.targets[i] });
    }
    a.emit("  jmp .L{d}_{d}\n", .{ fi, t.default_blk });
}

fn emitJtDispatch(a: *Asm, f: *const ir.Function, fi: u32, b: u32) void {
    const ti: u32 = @intCast(a.jt_of[b]);
    const t = a.jt_tables[ti];
    const s = jtShape(a, f, b, false);
    vload(a, "eax", s.val);
    if (t.lo != 0) a.emit("  cmp eax, {d}\n  jb .L{d}_{d}\n", .{ t.lo, fi, t.default_blk });
    a.emit("  cmp eax, {d}\n  ja .L{d}_{d}\n", .{ t.hi, fi, t.default_blk });
    if (t.lo != 0) a.emit("  sub eax, {d}\n", .{t.lo});
    a.emit("  lea rdx, [rip + .Ljt{d}_{d}]\n", .{ fi, ti });
    a.emit("  movsxd rcx, dword ptr [rdx + rax*4]\n  add rcx, rdx\n  jmp rcx\n", .{});
}
pub fn emitProgram(prog: *const ir.Program, buf: []u8) EmitResult {
    var a = Asm{ .buf = buf, .alloc = prog.alloc };
    a.emit(".intel_syntax noprefix\n", .{});
    if (prog.global_size > 0) {
        a.emit(".data\n.align 8\n.Lglobals:\n", .{});
        var gi: u32 = 0;
        while (gi < prog.global_size) {
            var rel: ?ir.Reloc = null;
            var ri: u32 = 0;
            while (ri < prog.nrelocs) : (ri += 1) {
                if (prog.relocs[ri].off == gi) rel = prog.relocs[ri];
            }
            if (rel) |r| {
                if (r.kind == .func) {
                    a.emit("  .quad ", .{});
                    symName(&a, prog.funcs[@intCast(r.to)].name);
                    a.emit("\n", .{});
                } else if (r.to >= 0) {
                    a.emit("  .quad .Lglobals + {d}\n", .{r.to});
                } else {
                    a.emit("  .quad .Lglobals - {d}\n", .{-r.to});
                }
                gi += 8;
                continue;
            }
            var next: u32 = prog.global_size;
            ri = 0;
            while (ri < prog.nrelocs) : (ri += 1) {
                const ro = prog.relocs[ri].off;
                if (ro > gi and ro < next) next = ro;
            }
            if (gi + 4 <= next) {
                const w: u32 = @as(u32, prog.global_bytes[gi]) |
                    (@as(u32, prog.global_bytes[gi + 1]) << 8) |
                    (@as(u32, prog.global_bytes[gi + 2]) << 16) |
                    (@as(u32, prog.global_bytes[gi + 3]) << 24);
                a.emit("  .long {d}\n", .{w});
                gi += 4;
            } else {
                a.emit("  .byte {d}\n", .{prog.global_bytes[gi]});
                gi += 1;
            }
        }
    }
    a.emit(".text\n", .{});

    var fi: u32 = 0;
    while (fi < prog.nfuncs) : (fi += 1) {
        const f = &prog.funcs[fi];
        if (!f.defined) continue;
        // The prep passes emit nothing, so they run before the frame size is
        // known: the pad depends on which locals ended up in registers.
        a.save_base = 8 * f.nvals + 8 * f.nmem;
        a.gbase = false;
        if (!no_gbase) {
            var gi: u32 = 0;
            while (gi < f.ninst) : (gi += 1) {
                if (f.insts[gi].op == .gaddr) {
                    a.gbase = true;
                    break;
                }
            }
        }
        a.cur_f = f;
        prepFold(&a, f);
        prepLocals(&a, f);
        dropFoldedIdxLoads(&a, f);
        prepInline(&a, f);
        prepBHome(&a, f);
        if (jumptable or chaincmp) {
            prepJumpTable(&a, f);
        } else {
            a.jt_kind = &.{};
            a.jt_of = &.{};
            a.jt_stop = &.{};
            a.jt_tables = &.{};
            a.jt_n = 0;
        }
        // Outgoing stack arguments live at the bottom of the frame
        // (`[rsp + 32 + 8*(k - nregs)]`, 32 bytes of shadow space), so the pad
        // must cover them plus the callee-saved pool (7 * 8). A function with a
        // real alloca keeps the old flat 512: static allocas are anchored at
        // `[rsp + 32 + 160 + 8*size]`, and that anchor is what the pad really
        // has to guarantee. Sizing the pad properly is worth real time on
        // call-heavy code: fib(34) went 48.1 -> 40.9 ms.
        var max_args: u32 = 0;
        var mi: u32 = 0;
        while (mi < f.ninst) : (mi += 1) {
            const n = f.insts[mi].nargs;
            if (n > max_args) max_args = n;
        }
        const stack_args: u32 = if (max_args > 2) 8 * (max_args - 2) else 0;
        var needs_alloca = false;
        mi = 0;
        while (mi < f.ninst) : (mi += 1) {
            const u = &f.insts[mi];
            if (u.op != .alloca) continue;
            if (u.dst == ir.NO_VAL or locOf(&a, u.dst) == null) needs_alloca = true;
        }
        const pad: u32 = if (needs_alloca) 512 else 40 + stack_args + 56 + 16;
        const frame_size: u32 = roundUp16(8 * f.nvals + 8 * f.nmem + pad);
        a.frame = frame_size;
        // A static function stays object-local: two objects may each define
        // their own `helper` without colliding at link time.
        if (!f.local) {
            a.emit("\n.globl ", .{});
            symName(&a, f.name);
            a.emit("\n", .{});
        } else {
            a.emit("\n", .{});
        }
        symName(&a, f.name);
        a.emit(":\n  push rbp\n  mov rbp, rsp\n", .{});
        if (frame_size <= 4096) {
            a.emit("  sub rsp, {d}\n", .{frame_size});
        var pi: u32 = 0;
        while (pi < pad_fn) : (pi += 1) a.emit("  nop\n", .{});
        } else {
            a.emit("  mov r11, {d}\n.Lstkloop_{d}:\n  cmp r11, 4096\n  jb .Lstkdone_{d}\n  sub rsp, 4096\n  mov byte ptr [rsp], 0\n  sub r11, 4096\n  jmp .Lstkloop_{d}\n.Lstkdone_{d}:\n  sub rsp, r11\n  mov byte ptr [rsp], 0\n", .{ frame_size, fi, fi, fi, fi });
        }
        if (f.variadic) {
            a.emit("  mov qword ptr [rbp + 16], rcx\n  mov qword ptr [rbp + 24], rdx\n  mov qword ptr [rbp + 32], r8\n  mov qword ptr [rbp + 40], r9\n", .{});
        }
        if (a.nloc > 0) {
            var k: u8 = 0;
            while (k < a.nloc) : (k += 1) {
                a.emit("  mov qword ptr [rbp - {d}], {s}\n", .{ saveOff(&a, k), loc_pool64[k] });
            }
        }
        if (a.gbase) {
            // Park the caller's rdi first: rdi becomes our globals base, and a
            // callee restoring it must not hand its own base back to us.
            a.emit("  mov qword ptr [rbp - {d}], rdi\n", .{saveOff(&a, gbase_slot)});
            a.emit("  lea rdi, [rip + .Lglobals]\n", .{});
        }
        var bi: u32 = 0;
        // P4-lite: mark loop headers (targets of back edges) so they can be
        // padded to a 16-byte boundary. The 29-byte b_loop body loses 1.6x when
        // it straddles a bad boundary (results.md 8.18).
        a.lhdr = a.alloc.alloc(bool, if (f.nblocks == 0) 1 else f.nblocks) catch &.{};
        if (a.lhdr.len >= f.nblocks and f.nblocks > 0) {
            @memset(a.lhdr[0..f.nblocks], false);
            while (bi < f.nblocks) : (bi += 1) {
                var ii = f.blocks[bi].first;
                while (ii != ir.NO_INST) {
                    const ins = &f.insts[ii];
                    if (ins.op == .br or ins.op == .brcond) {
                        if (ins.target < bi and ins.target < f.nblocks) a.lhdr[ins.target] = true;
                        if (ins.op == .brcond and ins.target2 < bi and ins.target2 < f.nblocks) a.lhdr[ins.target2] = true;
                    }
                    ii = ins.next;
                }
            }
        }
        bi = 0;
        // P4: emit blocks along a trace instead of in IR order.  peep's
        // layoutPass already turns `jcc L1 / jmp L2 / L1:` into `j!cc L2` and
        // drops `jmp` to the next label, but that only helps when the hot
        // successor happens to be next.  IR order puts the loop exit right
        // after the body (`if (a[j] > a[j+1])`), so every iteration paid a
        // `jmp` back to the latch on top of the back edge.  Ordering the trace
        // so the hot successor follows removes that jump.
        const order = if (no_layout) irOrder(&a, f) else blockOrder(&a, f, a.lhdr);
        // Padding goes in front of the block an iteration *enters*, i.e. the
        // target of a back edge in the final layout.  `lhdr` marks the back-edge
        // target in IR order, which after rotation is the latch's test, sitting
        // *inside* the loop: padding there put ~14 NOPs on the fall-through and
        // cost b_loop 2x (results.md 8.32).
        const pad_at: []const bool = if (no_align) &.{} else padTargets(&a, f, order);
        var oi: usize = 0;
        while (oi < order.len) : (oi += 1) {
            const bx = order[oi];
            if (bx >= f.nblocks) continue;
            if (bx < pad_at.len and pad_at[bx]) {
                if (align64) {
                    a.emit("  .p2align 6\n", .{});
                } else {
                    a.emit("  .p2align {d}\n", .{align_loops});
                }
            }
            if (bx < a.jt_kind.len and a.jt_kind[bx] == 2) continue;
            a.emit(".L{d}_{d}:\n", .{ fi, bx });
            const jt_head: u8 = if (bx < a.jt_kind.len and (a.jt_kind[bx] == 1 or a.jt_kind[bx] == 3)) a.jt_kind[bx] else 0;
            const jt_end: u32 = if (jt_head != 0 and bx < a.jt_stop.len) a.jt_stop[bx] else ir.NO_INST;
            var ii = f.blocks[bx].first;
            while (ii != ir.NO_INST and ii != jt_end) {
                const ins = &f.insts[ii];
                emitInst(&a, prog, f, fi, ii, ins);
                ii = ins.next;
            }
            if (jt_head == 1) {
                emitJtDispatch(&a, f, fi, bx);
            } else if (jt_head == 3) {
                emitChainDispatch(&a, f, fi, bx);
            }
        }
        // Tables go last in the function: the preceding block always ends in
        // `ret`/`jmp`, so control never falls into the data.
        if (a.jt_n > 0) {
            var ti: u32 = 0;
            while (ti < a.jt_n) : (ti += 1) {
                const tab = a.jt_tables[ti];
                if (tab.chain) continue;
                a.emit(".Ljt{d}_{d}:\n", .{ fi, ti });
                var q: u32 = 0;
                while (q < tab.targets.len) : (q += 1) {
                    a.emit("  .tbl_rel .Ljt{d}_{d} .L{d}_{d}\n", .{ fi, ti, fi, tab.targets[q] });
                }
            }
        }
    }
    a.emit("\n", .{});
    const raw = a.buf[0..a.len];
    if (peep.disabled) return .{ .text = raw, .ok = a.ok };
    return .{ .text = peep.optimize(prog.alloc, raw), .ok = a.ok };
}

/// Block emission order ("trace"): from each block, continue with the successor
/// that is most likely to run next, so the other successor can be reached by a
/// single conditional branch and the `jmp` after it disappears in peep.
///
/// Heuristic, no profile data:
///   * a loop header falls through into its body (the `then` successor), since
///     the exit runs once and the body runs per iteration;
///   * any other block falls through into its `else` successor, which is the
///     continuation after `if (...) { ... }`;
///   * when neither successor is free, start a new trace at the lowest
///     unplaced block.
fn blockOrder(a: *Asm, f: *const ir.Function, lhdr: []const bool) []const u32 {
    const n = f.nblocks;
    if (n == 0) return &.{};
    const order = a.alloc.alloc(u32, n) catch return &.{};
    const placed = a.alloc.alloc(bool, n) catch return &.{};
    defer a.alloc.free(placed);
    @memset(placed, false);
    @memset(order, 0);

    var cnt: usize = 0;
    var cur: u32 = 0;
    order[0] = 0;
    placed[0] = true;
    cnt = 1;
    while (cnt < n) {
        var t1: u32 = ir.NO_BLOCK;
        var t2: u32 = ir.NO_BLOCK;
        const term = f.blocks[cur].last;
        if (term != ir.NO_INST) switch (f.insts[term].op) {
            .br => t1 = f.insts[term].target,
            .brcond => {
                t1 = f.insts[term].target;
                t2 = f.insts[term].target2;
            },
            else => {},
        };
        const header = cur < lhdr.len and lhdr[cur];
        const first = if (header) t1 else t2;
        const second = if (header) t2 else t1;
        var nxt: u32 = ir.NO_BLOCK;
        if (first != ir.NO_BLOCK and first < n and !placed[first]) {
            nxt = first;
        } else if (second != ir.NO_BLOCK and second < n and !placed[second]) {
            nxt = second;
        } else {
            var b: u32 = 0;
            while (b < n) : (b += 1) {
                if (!placed[b]) {
                    nxt = b;
                    break;
                }
            }
        }
        if (nxt == ir.NO_BLOCK) break;
        order[cnt] = nxt;
        placed[nxt] = true;
        cnt += 1;
        cur = nxt;
    }
    if (cnt < n) return order[0..cnt];
    if (!no_rotate) rotateLoops(f, order[0..n], lhdr);
    return order[0..cnt];
}

/// Loop rotation, done as a pure re-ordering: put the loop header *after* its
/// latch so the body falls through into the test and the test's back edge is
/// the only taken branch per iteration.
///
/// ```
/// .L_hdr: cmp / jge .L_exit        .L_body: ...      <- entered by the preheader's jmp
/// .L_body: ...  / jmp .L_hdr       .L_hdr:  cmp / jl .L_body   <- back edge
/// ```
///
/// Nothing is duplicated and no instruction changes: the preheader still ends
/// with `jmp .L_hdr`, the latch's `jmp .L_hdr` becomes a fall-through that peep
/// deletes, and the header's `jnz body / jmp exit` becomes `j!cc exit`.  The
/// loop also shrinks by the size of the removed `jmp`, which is what makes it
/// insensitive to where the linker lands it (results.md 8.28).
///
/// Only the easy shape is rotated: header ends in `brcond`, and exactly one
/// block reaches it through an unconditional `br` (its latch).  Anything else
/// (conditional back edges, `do` loops, multiple entries) is left alone.
fn rotateLoops(f: *const ir.Function, order: []u32, lhdr: []const bool) void {
    const n = f.nblocks;
    if (n < 3) return;
    var pass: usize = 0;
    while (pass <= n) : (pass += 1) {
        var moved = false;
        var h: u32 = 1;
        while (h < n) : (h += 1) {
            if (h >= lhdr.len or !lhdr[h]) continue;
            const ht = f.blocks[h].last;
            if (ht == ir.NO_INST or f.insts[ht].op != .brcond) continue;
            var ih: usize = n;
            for (order, 0..) |blk, k| {
                if (blk == h) ih = k;
            }
            if (ih == n or ih == 0) continue;
            // The latch is the unique block that jumps back to the header, i.e.
            // an unconditional `br h` from a block laid out *after* it.  Edges
            // from blocks laid out before it are loop entries (the preheader),
            // and they stay correct because they emit an explicit `jmp`.
            var il: usize = n;
            var nback: usize = 0;
            for (order, 0..) |blk, k| {
                const term = f.blocks[blk].last;
                if (term == ir.NO_INST) continue;
                const ins = f.insts[term];
                if (ins.op != .br or ins.target != h or blk == h or k < ih) continue;
                il = k;
                nback += 1;
            }
            if (nback != 1) continue;
            if (il + 1 == ih) continue; // already rotated: header follows its latch
            if (ih > il) {
                var k = ih;
                while (k > il + 1) : (k -= 1) order[k] = order[k - 1];
                order[il + 1] = h;
            } else {
                var k = ih;
                while (k < il) : (k += 1) order[k] = order[k + 1];
                order[il] = h;
            }
            moved = true;
            break;
        }
        if (!moved) return;
    }
}

/// Which blocks start a loop iteration in the *final* layout: the target of a
/// branch that comes from a block laid out later (a back edge).  Independent of
/// whether `rotateLoops` moved the header, so the `.p2align` always lands on the
/// per-iteration entry and never in the middle of the loop body.
fn padTargets(a: *Asm, f: *const ir.Function, order: []const u32) []const bool {
    const n = f.nblocks;
    if (n == 0) return &.{};
    const out = a.alloc.alloc(bool, n) catch return &.{};
    @memset(out, false);
    const pos = a.alloc.alloc(u32, n) catch return out;
    defer a.alloc.free(pos);
    @memset(pos, std.math.maxInt(u32));
    for (order, 0..) |blk, k| {
        if (blk < n) pos[blk] = @intCast(k);
    }
    // Only pad headers of *small* loops.  A loop that fits in one 64-byte fetch
    // line runs ~2x slower when the header starts in its last ~18 bytes (results
    // 8.34: b_loop below is 5 insns/18 B, and the byte shift that landed it at
    // ..x7f cost it 100%), so pull those to a 32-byte boundary.  A big loop
    // cannot be helped this way -- it spans several fetch lines anyway -- and
    // padding it just moves the problem around (b_sort: --align64 doubles it), so
    // leave it where the layout put it.
    for (order, 0..) |blk, k| {
        if (blk >= n) continue;
        const term = f.blocks[blk].last;
        if (term == ir.NO_INST) continue;
        const ins = f.insts[term];
        switch (ins.op) {
            .br => if (ins.target < n and pos[ins.target] < k) {
                if (loopSpan(f, order, pos, ins.target, k) <= small_loop_insns) out[ins.target] = true;
            },
            .brcond => {
                if (ins.target < n and pos[ins.target] < k and
                    loopSpan(f, order, pos, ins.target, k) <= small_loop_insns) out[ins.target] = true;
                if (ins.target2 < n and pos[ins.target2] < k and
                    loopSpan(f, order, pos, ins.target2, k) <= small_loop_insns) out[ins.target2] = true;
            },
            else => {},
        }
    }
    return out;
}

/// Instructions in the layout span [header..tail].  The span is an upper bound
/// on the loop body (a block laid out inside the span need not belong to the
/// loop), which is what we want: only pad when even the bound is small.
fn loopSpan(f: *const ir.Function, order: []const u32, pos: []const u32, header: u32, tail: usize) u32 {
    const hi = tail; // layout position of the back-edge source
    if (hi < pos[header]) return std.math.maxInt(u32);
    var n: u32 = 0;
    var k: usize = pos[header];
    while (k <= hi) : (k += 1) {
        const blk = order[k];
        if (blk >= f.nblocks) continue;
        var q = f.blocks[blk].first;
        while (q != ir.NO_INST) : (q = f.insts[q].next) {
            n += 1;
            if (n > small_loop_insns) return n;
        }
    }
    return n;
}

fn irOrder(a: *Asm, f: *const ir.Function) []const u32 {
    const n = f.nblocks;
    if (n == 0) return &.{};
    const order = a.alloc.alloc(u32, n) catch return &.{};
    var i: u32 = 0;
    while (i < n) : (i += 1) order[i] = i;
    return order;
}

fn vload(e: *Asm, reg: []const u8, v: u32) void {
    if (v < e.bhome.len and v < e.cur_nvals) {
        const br = e.bhome[v];
        if (br != 0) {
            const h = bhome_pool32[br - 1];
            if (!std.mem.eql(u8, reg, h)) e.emit("  mov {s}, {s}\n", .{ reg, h });
            return;
        }
    }
    if (v < e.vloc.len and v < e.cur_nvals) {
        const r = e.vloc[v];
        if (r != 0) {
            e.emit("  mov {s}, {s}\n", .{ reg, loc_pool32[r - 1] });
            return;
        }
    }
    e.emit("  mov {s}, dword ptr [rbp - {d}]\n", .{ reg, off(v) });
}
fn vstore(e: *Asm, v: u32, reg: []const u8) void {
    if (v < e.bhome.len and v < e.cur_nvals) {
        const br = e.bhome[v];
        if (br != 0) {
            const h = bhome_pool32[br - 1];
            if (!std.mem.eql(u8, reg, h)) e.emit("  mov {s}, {s}\n", .{ h, reg });
            return;
        }
    }
    e.emit("  mov dword ptr [rbp - {d}], {s}\n", .{ off(v), reg });
}
fn vstore64(e: *Asm, v: u32, reg: []const u8) void {
    e.emit("  mov qword ptr [rbp - {d}], {s}\n", .{ off(v), reg });
}

fn isBinOp(op: ir.Op) bool {
    return switch (op) {
        .add, .sub, .mul, .sdiv, .srem, .udiv, .urem, .b_and, .b_or, .b_xor, .shl, .lshr, .ashr, .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => true,
        else => false,
    };
}

fn isCmpOp(op: ir.Op) bool {
    return switch (op) {
        .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => true,
        else => false,
    };
}

fn ccOf(op: ir.Op) []const u8 {
    return switch (op) {
        .eq => "sete",
        .ne => "setne",
        .slt => "setl",
        .sle => "setle",
        .sgt => "setg",
        .sge => "setge",
        .ult => "setb",
        .ule => "setbe",
        .ugt => "seta",
        .uge => "setae",
        else => unreachable,
    };
}

fn emitBin(e: *Asm, prog: *const ir.Program, f: *const ir.Function, ii: u32, ins: *const ir.Inst) void {
    const w64 = ins.src_ty == .i64;
    const fl: u8 = if (ii < e.inl.len) e.inl[ii] else 0;
    const inl_a = (fl & 1) != 0 and ins.a != ir.NO_VAL and !w64;
    const inl_b = (fl & 2) != 0 and ins.b != ir.NO_VAL and !w64;
    const cmp_only = isCmpOp(ins.op);
    // Writing straight into a promoted local's register (`dloc`), or into this
    // value's block-home scratch register (stage-1 mem2reg).
    const dloc: ?u8 = if (!w64 and ins.dst != ir.NO_VAL and ins.dst < e.dl.len and e.dl[ins.dst] != 0) e.dl[ins.dst] - 1 else null;
    const bhome: ?u8 = if (!w64 and ins.dst != ir.NO_VAL and ins.dst < e.bhome.len and
        ins.dst < e.cur_nvals and e.bhome[ins.dst] != 0)
        e.bhome[ins.dst] - 1
    else
        null;
    const rA: []const u8 = if (w64) "rax" else if (bhome) |r| bhome_pool32[r] else if (dloc) |r| loc_pool32[r] else "eax";
    var rB: []const u8 = if (w64) "rcx" else if (inl_b) "r10d" else "ecx";
    // `shl r32, imm8` when the count is a literal: no `cl` staging at all.
    const shift_imm: ?i32 = if (!w64 and !no_shift_imm and (ins.op == .shl or ins.op == .lshr or ins.op == .ashr))
        constI32(e, f, ins.b)
    else
        null;
    // NOTE: reading the right operand straight out of its slot
    // (`add eax, dword ptr [rbp - N]`) was tried and measured: it cost
    // b_loop 180 → 313 ms and b_sort 151 → 189 ms, because it defeats peep's
    // immediate fold (`mov [t], 3` + use → `add eax, 3`) and turns every
    // constant add into a store-forwarding load. Keep the explicit register
    // load and let peep fold it.
    if (w64) {
        e.emit("  mov rax, qword ptr [rbp - {d}]\n", .{off(ins.a)});
        e.emit("  mov rcx, qword ptr [rbp - {d}]\n", .{off(ins.b)});
    } else {
        // Right side first when both are inlined: its address math needs rdx
        // and the index, not eax, so the left value survives.
        if (inl_b) {
            // A plain load of an unpromoted local has to land in a register;
            // r10d is the scratch the op uses.  But when the value is already
            // a promoted local's register (`i` next to `j`), name it directly:
            // `add eax, r12d` instead of `mov r10d, r12d` + `add eax, r10d`.
            var named = false;
            if (!no_promoted_b) {
                if (ins.b < e.bhome.len and ins.b < e.cur_nvals and e.bhome[ins.b] != 0) {
                    rB = bhome_pool32[e.bhome[ins.b] - 1];
                    named = true;
                } else if (promotedLoadReg(e, f, ins.b)) |pr| {
                    rB = loc_pool32[pr];
                    named = true;
                }
            }
            if (!named) emitValInto(e, prog, f, ins.b, "rdx", "r10d", 0);
        }
        if (inl_a) {
            // A comparison can name a promoted local's register directly: it
            // does not write it, so no copy into rax is needed.
            if (cmp_only) {
                if (promotedLoadReg(e, f, ins.a)) |pr| {
                    // The right operand is the instruction right above and it
                    // already left its result in eax (`300 - i` in a loop head):
                    // compare against eax directly instead of `mov ecx, eax`.
                    // Only producers that really materialise into eax qualify —
                    // a `%c = iconst` is folded into an immediate by peep and
                    // never touches eax.  The producer must also sit in the same
                    // block: LICM can move it into the preheader, and then the
                    // index adjacency above still holds while a whole loop body
                    // (which clobbers eax) runs in between.
                    var prev_in_eax = false;
                    if (!inl_b and ins.b != ir.NO_VAL and ii > 0 and
                        e.defs[ins.b] == ii - 1 and !e.skip[ins.b] and
                        e.blk[ins.b] == e.blk[ii] and
                        ins.b < e.dl.len and e.dl[ins.b] == 0)
                    {
                        const pv = &f.insts[ii - 1];
                        prev_in_eax = pv.src_ty != .i64 and
                            (isBinOp(pv.op) or pv.op == .load);
                    }
                    if (!inl_b and !prev_in_eax) vload(e, "ecx", ins.b);
                    const rb: []const u8 = if (prev_in_eax) "eax" else rB;
                    e.emit("  cmp {s}, {s}\n", .{ loc_pool32[pr], rb });
                    e.emit("  {s} al\n  movzx eax, al\n", .{ccOf(ins.op)});
                    vstore(e, ins.dst, "eax");
                    return;
                }
            }
            // Rebuild the left operand straight into the destination when the
            // destination is a promoted local's register: rax stays free as
            // address scratch, so no copy is needed afterwards.  Same for a
            // block-home destination — the chain must land in the register that
            // later instructions will actually read (`rA`), not in eax.
            const tgt: []const u8 = if (dloc) |r| loc_pool32[r] else if (bhome) |r| bhome_pool32[r] else "eax";
            emitValInto(e, prog, f, ins.a, "rax", tgt, 0);
        } else if (locOf(e, ins.a)) |r| {
            if (!std.mem.eql(u8, rA, loc_pool32[r])) e.emit("  mov {s}, {s}\n", .{ rA, loc_pool32[r] });
        } else if (constI32(e, f, ins.a)) |c| {
            // A literal used as the *left* operand of a binop (`300 - i`) has no
            // immediate form, and loading it back from its slot costs a store and
            // a store-forwarding load. Materialize it straight into rA instead;
            // peep's DSE then drops the now-dead slot store.
            e.emit("  mov {s}, {d}\n", .{ rA, c });
        } else {
            vload(e, rA, ins.a);
        }
        if (!inl_b) {
            // The right operand often already lives in a register (`fact` and
            // `i` both block-homed): name it instead of copying it through
            // ecx.  Shifts/divides need cl, and a register equal to the
            // destination would silently build `x + x`, so those keep the copy.
            var named = false;
            if (!no_breg_b and !needsCl(ins.op) and constI32(e, f, ins.b) == null) {
                if (aluRegOf(e, f, ins.b)) |rb| {
                    if (!std.mem.eql(u8, rb, rA)) {
                        rB = rb;
                        named = true;
                    }
                }
            }
            if (!named) {
                // A literal shift count used to go through its own slot
                // (`mov [slot], 8` + `mov ecx, [slot]`); `shl r32, imm8`
                // carries the count directly.
                if (shift_imm == null) vload(e, "ecx", ins.b);
            }
        }
    }
    switch (ins.op) {
        .add => e.emit("  add {s}, {s}\n", .{ rA, rB }),
        .sub => e.emit("  sub {s}, {s}\n", .{ rA, rB }),
        .mul => e.emit("  imul {s}, {s}\n", .{ rA, rB }),
        .b_and => e.emit("  and {s}, {s}\n", .{ rA, rB }),
        .b_or => e.emit("  or {s}, {s}\n", .{ rA, rB }),
        .b_xor => e.emit("  xor {s}, {s}\n", .{ rA, rB }),
        .shl => if (shift_imm) |c| e.emit("  shl {s}, {d}\n", .{ rA, @as(u5, @intCast(@as(u32, @bitCast(c)) & 31)) }) else e.emit("  shl {s}, cl\n", .{rA}),
        .lshr => if (shift_imm) |c| e.emit("  shr {s}, {d}\n", .{ rA, @as(u5, @intCast(@as(u32, @bitCast(c)) & 31)) }) else e.emit("  shr {s}, cl\n", .{rA}),
        .ashr => if (shift_imm) |c| e.emit("  sar {s}, {d}\n", .{ rA, @as(u5, @intCast(@as(u32, @bitCast(c)) & 31)) }) else e.emit("  sar {s}, cl\n", .{rA}),
        .sdiv, .srem => {
            if (w64) {
                e.emit("  cqo\n  idiv rcx\n", .{});
                if (ins.op == .srem) e.emit("  mov rax, rdx\n", .{});
            } else {
                e.emit("  cdq\n  idiv ecx\n", .{});
                if (ins.op == .srem) e.emit("  mov eax, edx\n", .{});
            }
        },
        .udiv, .urem => {
            if (w64) {
                e.emit("  xor edx, edx\n  div rcx\n", .{});
                if (ins.op == .urem) e.emit("  mov rax, rdx\n", .{});
            } else {
                e.emit("  xor edx, edx\n  div ecx\n", .{});
                if (ins.op == .urem) e.emit("  mov eax, edx\n", .{});
            }
        },
        .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => {
            e.emit("  cmp {s}, {s}\n", .{ rA, rB });
            const cc: []const u8 = switch (ins.op) {
                .eq => "sete",
                .ne => "setne",
                .slt => "setl",
                .sle => "setle",
                .sgt => "setg",
                .sge => "setge",
                .ult => "setb",
                .ule => "setbe",
                .ugt => "seta",
                .uge => "setae",
                else => unreachable,
            };
            e.emit("  {s} al\n  movzx eax, al\n", .{cc});
        },
        else => unreachable,
    }
    if (isCmpOp(ins.op)) {
        vstore(e, ins.dst, "eax");
    } else if (w64) {
        vstore64(e, ins.dst, "rax");
    } else if (dloc == null) {
        // With dloc the result already lives in the promoted local's register
        // and the store instruction emits nothing.  With a block home `rA` *is*
        // the scratch register, so `vstore` emits nothing either.
        vstore(e, ins.dst, rA);
    }
}

fn emitExt(e: *Asm, ins: *const ir.Inst) void {
    const dst64 = ins.ty == .i64 or ins.ty == .ptr;
    const bits: u8 = if (ins.imm < 1) 1 else if (ins.imm > 64) 64 else @intCast(ins.imm);
    const uns = (ins.flags & 1) != 0;
    const offa = off(ins.a);
    if (dst64) {
        switch (bits) {
            1 => {
                e.emit("  mov eax, dword ptr [rbp - {d}]\n  and eax, 1\n", .{offa});
            },
            8 => e.emit("  {s} rax, byte ptr [rbp - {d}]\n", .{ if (uns) "movzx" else "movsx", offa }),
            16 => e.emit("  {s} rax, word ptr [rbp - {d}]\n", .{ if (uns) "movzx" else "movsx", offa }),
            32 => {
                if (uns) {
                    e.emit("  mov eax, dword ptr [rbp - {d}]\n", .{offa});
                } else {
                    e.emit("  movsxd rax, dword ptr [rbp - {d}]\n", .{offa});
                }
            },
            else => e.emit("  mov rax, qword ptr [rbp - {d}]\n", .{offa}),
        }
        vstore64(e, ins.dst, "rax");
    } else {
        switch (bits) {
            1 => e.emit("  mov eax, dword ptr [rbp - {d}]\n  and eax, 1\n", .{offa}),
            8 => e.emit("  {s} eax, byte ptr [rbp - {d}]\n", .{ if (uns) "movzx" else "movsx", offa }),
            16 => e.emit("  {s} eax, word ptr [rbp - {d}]\n", .{ if (uns) "movzx" else "movsx", offa }),
            else => e.emit("  mov eax, dword ptr [rbp - {d}]\n", .{offa}),
        }
        vstore(e, ins.dst, "eax");
    }
}

fn emitFloatArith(e: *Asm, ins: *const ir.Inst) void {
    const is32 = ins.ty == .f32;
    const ld: []const u8 = if (is32) "movss" else "movsd";
    const sz: []const u8 = if (is32) "dword" else "qword";
    const op: []const u8 = switch (ins.op) {
        .fadd => if (is32) "addss" else "addsd",
        .fsub => if (is32) "subss" else "subsd",
        .fmul => if (is32) "mulss" else "mulsd",
        .fdiv => if (is32) "divss" else "divsd",
        else => unreachable,
    };
    e.emit("  {s} xmm0, {s} ptr [rbp - {d}]\n", .{ ld, sz, off(ins.a) });
    e.emit("  {s} xmm1, {s} ptr [rbp - {d}]\n", .{ ld, sz, off(ins.b) });
    e.emit("  {s} xmm0, xmm1\n", .{op});
    e.emit("  {s} {s} ptr [rbp - {d}], xmm0\n", .{ ld, sz, off(ins.dst) });
}

fn emitFloatCmp(e: *Asm, ins: *const ir.Inst) void {
    const is32 = ins.src_ty == .f32;
    const ld: []const u8 = if (is32) "movss" else "movsd";
    const sz: []const u8 = if (is32) "dword" else "qword";
    const uc: []const u8 = if (is32) "ucomiss" else "ucomisd";
    e.emit("  {s} xmm0, {s} ptr [rbp - {d}]\n", .{ ld, sz, off(ins.a) });
    e.emit("  {s} xmm1, {s} ptr [rbp - {d}]\n", .{ ld, sz, off(ins.b) });
    switch (ins.op) {
        .feq => e.emit("  {s} xmm0, xmm1\n  sete al\n  setnp cl\n  and al, cl\n  movzx eax, al\n", .{uc}),
        .fne => e.emit("  {s} xmm0, xmm1\n  setne al\n  setp cl\n  or al, cl\n  movzx eax, al\n", .{uc}),
        .flt => e.emit("  {s} xmm1, xmm0\n  seta al\n  movzx eax, al\n", .{uc}),
        .fle => e.emit("  {s} xmm1, xmm0\n  setae al\n  movzx eax, al\n", .{uc}),
        .fgt => e.emit("  {s} xmm0, xmm1\n  seta al\n  movzx eax, al\n", .{uc}),
        .fge => e.emit("  {s} xmm0, xmm1\n  setae al\n  movzx eax, al\n", .{uc}),
        else => unreachable,
    }
    vstore(e, ins.dst, "eax");
}

fn emitFloatConv(e: *Asm, ins: *const ir.Inst) void {
    switch (ins.op) {
        .sitofp, .uitofp => {
            const is32 = ins.ty == .f32;
            const cvt: []const u8 = if (is32) "cvtsi2ss" else "cvtsi2sd";
            const addop: []const u8 = if (is32) "addss" else "addsd";
            const st: []const u8 = if (is32) "movss" else "movsd";
            const sz: []const u8 = if (is32) "dword" else "qword";
            if (ins.src_ty == .i64) {
                if (ins.op == .sitofp) {
                    e.emit("  mov rax, qword ptr [rbp - {d}]\n  {s} xmm0, rax\n", .{ off(ins.a), cvt });
                } else {
                    e.emit("  mov rax, qword ptr [rbp - {d}]\n  test rax, rax\n  jns 1f\n  mov rcx, rax\n  and ecx, 1\n  shr rax, 1\n  or rax, rcx\n  {s} xmm0, rax\n  {s} xmm0, xmm0\n  jmp 2f\n1:\n  {s} xmm0, rax\n2:\n", .{ off(ins.a), cvt, addop, cvt });
                }
            } else {
                if (ins.op == .sitofp) {
                    e.emit("  {s} xmm0, dword ptr [rbp - {d}]\n", .{ cvt, off(ins.a) });
                } else {
                    e.emit("  mov eax, dword ptr [rbp - {d}]\n  {s} xmm0, rax\n", .{ off(ins.a), cvt });
                }
            }
            e.emit("  {s} {s} ptr [rbp - {d}], xmm0\n", .{ st, sz, off(ins.dst) });
        },
        .fptosi, .fptoui => {
            const src32 = ins.src_ty == .f32;
            if (src32) {
                e.emit("  movss xmm0, dword ptr [rbp - {d}]\n  cvtss2sd xmm0, xmm0\n", .{off(ins.a)});
            } else {
                e.emit("  movsd xmm0, qword ptr [rbp - {d}]\n", .{off(ins.a)});
            }
            if (ins.ty == .i32) {
                if (ins.op == .fptosi) {
                    e.emit("  cvttsd2si eax, xmm0\n", .{});
                } else {
                    e.emit("  cvttsd2si rax, xmm0\n", .{});
                }
                vstore(e, ins.dst, "eax");
            } else {
                if (ins.op == .fptosi) {
                    e.emit("  cvttsd2si rax, xmm0\n", .{});
                } else {
                    e.emit("  movabs rcx, 0x43e0000000000000\n  movq xmm1, rcx\n  ucomisd xmm0, xmm1\n  jb 1f\n  subsd xmm0, xmm1\n  cvttsd2si rax, xmm0\n  movabs rcx, 0x8000000000000000\n  xor rax, rcx\n  jmp 2f\n1:\n  cvttsd2si rax, xmm0\n2:\n", .{});
                }
                vstore64(e, ins.dst, "rax");
            }
        },
        .fpext => e.emit("  movss xmm0, dword ptr [rbp - {d}]\n  cvtss2sd xmm0, xmm0\n  movsd qword ptr [rbp - {d}], xmm0\n", .{ off(ins.a), off(ins.dst) }),
        .fptrunc => e.emit("  movsd xmm0, qword ptr [rbp - {d}]\n  cvtsd2ss xmm0, xmm0\n  movss dword ptr [rbp - {d}], xmm0\n", .{ off(ins.a), off(ins.dst) }),
        else => unreachable,
    }
}

fn emitCallArgRegs(e: *Asm, prog: *const ir.Program, f: *const ir.Function, ii: u32, ins: *const ir.Inst, ptypes: []const ir.Type, variadic: bool) void {
    const remat: u8 = if (ii < e.inl.len) e.inl[ii] >> 4 else 0;
    var k: u8 = 0;
    while (k < ins.nargs) : (k += 1) {
        const o = off(ins.args[k]);
        const pt = ptypes[k];
        if (k < win_args.len) {
            if (pt == .f32) {
                e.emit("  movss {s}, dword ptr [rbp - {d}]\n", .{ xmm_args[k], o });
                if (variadic) e.emit("  mov {s}, dword ptr [rbp - {d}]\n", .{ win_args[k], o });
            } else if (pt == .f64) {
                if (variadic) {
                    // Win64 varargs float must also occupy the positional GPR slot.
                    e.emit("  mov rax, qword ptr [rbp - {d}]\n  mov {s}, rax\n  movsd {s}, qword ptr [rbp - {d}]\n", .{ o, win_args64[k], xmm_args[k], o });
                } else {
                    e.emit("  movsd {s}, qword ptr [rbp - {d}]\n", .{ xmm_args[k], o });
                }
            } else if (pt == .ptr or pt == .i64) {
                e.emit("  mov {s}, qword ptr [rbp - {d}]\n", .{ win_args64[k], o });
            } else {
                if (k < 4 and (remat & (@as(u8, 1) << @intCast(k))) != 0) {
                    emitValInto(e, prog, f, ins.args[k], "rax", win_args[k], 0);
                } else {
                    e.emit("  mov {s}, dword ptr [rbp - {d}]\n", .{ win_args[k], o });
                }
            }
        } else {
            // 5th+ argument goes on the stack above the 32-byte shadow space.
            if (variadic and (pt == .i32 or pt == .i16 or pt == .i8 or pt == .i1)) {
                e.emit("  mov eax, dword ptr [rbp - {d}]\n  mov qword ptr [rsp + {d}], rax\n", .{ o, 32 + 8 * (@as(u32, k) - 4) });
            } else {
                e.emit("  mov rax, qword ptr [rbp - {d}]\n  mov qword ptr [rsp + {d}], rax\n", .{ o, 32 + 8 * (@as(u32, k) - 4) });
            }
        }
    }
}

fn emitCallResult(e: *Asm, ins: *const ir.Inst) void {
    if (ins.dst != ir.NO_VAL) {
        if (ins.ty == .f32) {
            e.emit("  movss dword ptr [rbp - {d}], xmm0\n", .{off(ins.dst)});
        } else if (ins.ty == .f64) {
            e.emit("  movsd qword ptr [rbp - {d}], xmm0\n", .{off(ins.dst)});
        } else if (ins.ty == .i64 or ins.ty == .ptr) {
            vstore64(e, ins.dst, "rax");
        } else {
            vstore(e, ins.dst, "eax");
        }
    }
}

fn emitInst(e: *Asm, prog: *const ir.Program, f: *const ir.Function, fi: u32, ii: u32, ins: *const ir.Inst) void {
    // Value materialised by a folded address chain: the consumer emits it.
    if (ins.dst != ir.NO_VAL and ins.dst < e.cur_nvals and e.skip.len > ins.dst and e.skip[ins.dst]) return;
    if (isBinOp(ins.op)) {
        emitBin(e, prog, f, ii, ins);
        return;
    }
    switch (ins.op) {
        .arg => {
            const i: usize = @intCast(ins.imm);
            if (i >= 4) {
                // 5th+ argument: above saved rbp (8), return addr (8) and 32-byte home space -> rbp+48.
                e.emit("  mov rax, qword ptr [rbp + {d}]\n  mov qword ptr [rbp - {d}], rax\n", .{ 48 + 8 * (i - 4), off(ins.dst) });
            } else if (ins.ty == .f32) {
                e.emit("  movss dword ptr [rbp - {d}], {s}\n", .{ off(ins.dst), xmm_args[i] });
            } else if (ins.ty == .f64) {
                e.emit("  movsd qword ptr [rbp - {d}], {s}\n", .{ off(ins.dst), xmm_args[i] });
            } else if (ins.ty == .ptr or ins.ty == .i64) {
                e.emit("  mov qword ptr [rbp - {d}], {s}\n", .{ off(ins.dst), win_args64[i] });
            } else {
                e.emit("  mov dword ptr [rbp - {d}], {s}\n", .{ off(ins.dst), win_args[i] });
            }
        },
        .iconst => {
            if (ins.ty == .i64 or ins.ty == .ptr) {
                const u: u64 = @bitCast(ins.imm);
                e.emit("  movabs rax, 0x{x}\n  mov qword ptr [rbp - {d}], rax\n", .{ u, off(ins.dst) });
            } else {
                const imm: i32 = @truncate(ins.imm);
                e.emit("  mov dword ptr [rbp - {d}], {d}\n", .{ off(ins.dst), imm });
            }
        },
        .fconst => {
            if (ins.ty == .f32) {
                const u: u32 = @truncate(@as(u64, @bitCast(ins.imm)));
                e.emit("  mov dword ptr [rbp - {d}], 0x{x}\n", .{ off(ins.dst), u });
            } else {
                const u: u64 = @bitCast(ins.imm);
                e.emit("  movabs rax, 0x{x}\n  mov qword ptr [rbp - {d}], rax\n", .{ u, off(ins.dst) });
            }
        },
        .fadd, .fsub, .fmul, .fdiv => emitFloatArith(e, ins),
        .fneg => {
            if (ins.src_ty == .f32) {
                e.emit("  mov eax, dword ptr [rbp - {d}]\n  xor eax, 0x80000000\n  mov dword ptr [rbp - {d}], eax\n", .{ off(ins.a), off(ins.dst) });
            } else {
                e.emit("  mov rax, qword ptr [rbp - {d}]\n  movabs rcx, 0x8000000000000000\n  xor rax, rcx\n  mov qword ptr [rbp - {d}], rax\n", .{ off(ins.a), off(ins.dst) });
            }
        },
        .fabs => {
            e.emit("  mov rax, qword ptr [rbp - {d}]\n  movabs rcx, 0x7fffffffffffffff\n  and rax, rcx\n  mov qword ptr [rbp - {d}], rax\n", .{ off(ins.a), off(ins.dst) });
        },
        .fsqrt => {
            e.emit("  movsd xmm0, qword ptr [rbp - {d}]\n  sqrtsd xmm0, xmm0\n  movsd qword ptr [rbp - {d}], xmm0\n", .{ off(ins.a), off(ins.dst) });
        },
        .ffloor => {
            e.emit("  movsd xmm0, qword ptr [rbp - {d}]\n  roundsd xmm0, xmm0, 1\n  movsd qword ptr [rbp - {d}], xmm0\n", .{ off(ins.a), off(ins.dst) });
        },
        .fceil => {
            e.emit("  movsd xmm0, qword ptr [rbp - {d}]\n  roundsd xmm0, xmm0, 2\n  movsd qword ptr [rbp - {d}], xmm0\n", .{ off(ins.a), off(ins.dst) });
        },
        .feq, .fne, .flt, .fle, .fgt, .fge => emitFloatCmp(e, ins),
        .sitofp, .uitofp, .fptosi, .fptoui, .fpext, .fptrunc => emitFloatConv(e, ins),
        .ext => emitExt(e, ins),
        .neg => {
            if (ins.src_ty == .i64) {
                e.emit("  mov rax, qword ptr [rbp - {d}]\n  neg rax\n", .{off(ins.a)});
                vstore64(e, ins.dst, "rax");
            } else {
                vload(e, "eax", ins.a);
                e.emit("  neg eax\n", .{});
                vstore(e, ins.dst, "eax");
            }
        },
        .bnot => {
            if (ins.src_ty == .i64) {
                e.emit("  mov rax, qword ptr [rbp - {d}]\n  not rax\n", .{off(ins.a)});
                vstore64(e, ins.dst, "rax");
            } else {
                vload(e, "eax", ins.a);
                e.emit("  not eax\n", .{});
                vstore(e, ins.dst, "eax");
            }
        },
        .not => {
            vload(e, "eax", ins.a);
            e.emit("  xor eax, 1\n", .{});
            vstore(e, ins.dst, "eax");
        },
        .zext => {
            vload(e, "eax", ins.a);
            vstore(e, ins.dst, "eax");
        },
        .gaddr => {
            if (e.gbase) {
                if (ins.imm == 0) {
                    e.emit("  mov rax, rdi\n", .{});
                } else {
                    e.emit("  lea rax, [rdi + {d}]\n", .{ins.imm});
                }
            } else {
                e.emit("  lea rax, [rip + .Lglobals + {d}]\n", .{ins.imm});
            }
            vstore64(e, ins.dst, "rax");
        },
        .gsym => {
            // Address of a symbol another object defines: plain RIP-relative
            // reference, the assembler turns it into a REL32 fixup by name.
            e.emit("  lea rax, [rip + ", .{});
            e.emit("{s}", .{prog.exts[@intCast(ins.imm)]});
            e.emit("]\n", .{});
            vstore64(e, ins.dst, "rax");
        },
        .faddr => {
            e.emit("  lea rax, [rip + ", .{});
            symName(e, prog.funcs[@intCast(ins.imm)].name);
            e.emit("]\n", .{});
            vstore64(e, ins.dst, "rax");
        },
        .pzero => {
            e.emit("  xor eax, eax\n", .{});
            vstore64(e, ins.dst, "rax");
        },
        .psub => {
            e.emit("  mov rax, qword ptr [rbp - {d}]\n  sub rax, qword ptr [rbp - {d}]\n  mov rcx, {d}\n  cqo\n  idiv rcx\n", .{ off(ins.a), off(ins.b), ins.imm });
            vstore64(e, ins.dst, "rax");
        },
        .memcpy => {
            const n: u64 = @intCast(ins.imm);
            if (n > 0) {
                e.emit("  push rdi\n  push rsi\n  mov rdi, qword ptr [rbp - {d}]\n  mov rsi, qword ptr [rbp - {d}]\n  mov ecx, {d}\n  cld\n  rep movsb\n  pop rsi\n  pop rdi\n", .{ off(ins.a), off(ins.b), n });
            }
        },
        .gep => {
            e.emit("  movsxd rcx, dword ptr [rbp - {d}]\n", .{off(ins.b)});
            e.emit("  mov rax, qword ptr [rbp - {d}]\n", .{off(ins.a)});
            if (ins.imm == 4) {
                e.emit("  shl rcx, 2\n", .{});
            } else if (ins.imm != 1) {
                e.emit("  imul rcx, rcx, {d}\n", .{ins.imm});
            }
            e.emit("  add rax, rcx\n", .{});
            vstore64(e, ins.dst, "rax");
        },
        .peq, .pne, .plt, .ple, .pgt, .pge => {
            e.emit("  mov rax, qword ptr [rbp - {d}]\n", .{off(ins.a)});
            e.emit("  cmp rax, qword ptr [rbp - {d}]\n", .{off(ins.b)});
            const cc: []const u8 = switch (ins.op) {
                .peq => "sete",
                .pne => "setne",
                .plt => "setl",
                .ple => "setle",
                .pgt => "setg",
                .pge => "setge",
                else => unreachable,
            };
            e.emit("  {s} al\n  movzx eax, al\n", .{cc});
            vstore(e, ins.dst, "eax");
        },
        .alloca => {
            if (locOf(e, ins.dst)) |r| {
                // Promoted scalar: no address is ever taken, so no slot either.
                // The zeroing only matters when some path can read the local
                // before its first store; a store right below in the same
                // straight line makes it dead (b_swp's `a`/`b`, once per
                // iteration).
                if (!local_prio or !storedBeforeRead(f, ins) or zero_all_locals) e.emit("  mov {s}, 0\n", .{loc_pool32[r]});
                return;
            }
            // Storage that is only ever named `[rbp - N]` needs no pointer.
            if (directLocal(e, f, ins.dst) != null) return;
            const mem_off: u32 = 32 + 160 + 8 * @as(u32, @intCast(ins.imm));
            e.emit("  lea rax, [rsp + {d}]\n", .{mem_off});
            vstore64(e, ins.dst, "rax");
        },
        .load => {
            // A value with a block home is written straight into its scratch
            // register instead of `mov eax, ...` + `mov [slot], eax`.
            const hreg: []const u8 = if (ins.dst != ir.NO_VAL and ins.dst < e.bhome.len and
                ins.dst < e.cur_nvals and e.bhome[ins.dst] != 0)
                bhome_pool32[e.bhome[ins.dst] - 1]
            else
                "eax";
            if (locOf(e, ins.a)) |r| {
                // The slot is still written (some emit paths read it directly),
                // but every reader that can name a register does, so the value
                // usually never comes back from memory.
                e.emit("  mov {s}, {s}\n", .{ hreg, loc_pool32[r] });
                vstore(e, ins.dst, hreg);
                return;
            }
            const mem_ty = if (ins.src_ty != .void) ins.src_ty else ins.ty;
            const dst = ins.ty;
            const uns = (ins.flags & 1) != 0;
            var membuf: [48]u8 = undefined;
            var mem: []const u8 = "[rax]";
            var used_base: []const u8 = "rax";
            var used_regs = false;
            if (directLocal(e, f, ins.a)) |o| {
                mem = std.fmt.bufPrint(&membuf, "[rbp - {d}]", .{o}) catch "[rax]";
            } else if (foldFor(e, ins.a)) |fd| {
                if (gbaseMem(e, &membuf, fd)) |m| {
                    // P3b: the globals base is already in rdi, so a global
                    // access is one instruction even when it is indexed.
                    if (fd.idx != ir.NO_VAL) e.movIdx(fd);
                    mem = m;
                } else if (directMem(e, prog, &membuf, fd)) |m| {
                    // No index: address the global straight off rip, no lea.
                    mem = m;
                } else if (accReuse(e, fd)) {
                    // Same array, same index as the access just emitted.
                    mem = idxMem(&membuf, e.acc_base, fd);
                    used_base = e.acc_base;
                    used_regs = true;
                } else {
                    // Index first, base last: the index slot was written by the
                    // instruction right above, so peep forwards it into a register
                    // instead of reloading (the base load would clobber rax).
                    if (fd.idx != ir.NO_VAL) e.movIdx(fd);
                    emitBaseReg(e, prog, "rax", fd);
                    if (fd.idx != ir.NO_VAL) {
                        mem = idxMem(&membuf, "rax", fd);
                    } else if (fd.disp != 0) {
                        mem = std.fmt.bufPrint(&membuf, "[rax + {d}]", .{fd.disp}) catch "[rax]";
                    }
                    used_regs = true;
                }
                if (used_regs) accNoteNext(e, fd, used_base);
            } else {
                e.emit("  mov rax, qword ptr [rbp - {d}]\n", .{off(ins.a)});
            }
            if (dst == .ptr) {
                e.emit("  mov rax, qword ptr {s}\n", .{mem});
                vstore64(e, ins.dst, "rax");
                return;
            }
            if (dst == .f32) {
                e.emit("  mov eax, dword ptr {s}\n", .{mem});
                vstore(e, ins.dst, "eax");
                return;
            }
            if (dst == .f64) {
                e.emit("  mov rax, qword ptr {s}\n", .{mem});
                vstore64(e, ins.dst, "rax");
                return;
            }
            if (dst == .i64) {
                switch (mem_ty) {
                    .i1, .i8 => e.emit("  {s} rax, byte ptr {s}\n", .{ if (uns) "movzx" else "movsx", mem }),
                    .i16 => e.emit("  {s} rax, word ptr {s}\n", .{ if (uns) "movzx" else "movsx", mem }),
                    .i32 => {
                        if (uns) e.emit("  mov eax, dword ptr {s}\n", .{mem}) else e.emit("  movsxd rax, dword ptr {s}\n", .{mem});
                    },
                    else => e.emit("  mov rax, qword ptr {s}\n", .{mem}),
                }
                vstore64(e, ins.dst, "rax");
                return;
            }
            if (dst == .i1) {
                e.emit("  movzx eax, byte ptr {s}\n", .{mem});
                vstore(e, ins.dst, "eax");
                return;
            }
            switch (mem_ty) {
                .i1, .i8 => e.emit("  {s} {s}, byte ptr {s}\n", .{ if (uns) "movzx" else "movsx", hreg, mem }),
                .i16 => e.emit("  {s} {s}, word ptr {s}\n", .{ if (uns) "movzx" else "movsx", hreg, mem }),
                else => e.emit("  mov {s}, dword ptr {s}\n", .{ hreg, mem }),
            }
            vstore(e, ins.dst, hreg);
        },
        .store => {
            // Already written by the producing instruction (see `dl`).
            if (ii < e.inl.len and (e.inl[ii] & 8) != 0) return;
            if (locOf(e, ins.a)) |r| {
                const home = loc_pool32[r];
                // Name the source instead of staging it through the value slot
                // and eax: `t = 0` was `mov [slot],0` + `mov eax,[slot]` +
                // `mov r12d,eax` -- three instructions for one literal, once per
                // loop-body declaration in b_sw/b_swp.
                if (constI32(e, f, ins.b)) |c| {
                    e.emit("  mov {s}, {d}\n", .{ home, c });
                    return;
                }
                if (aluRegOf(e, f, ins.b)) |rb| {
                    if (!std.mem.eql(u8, home, rb)) e.emit("  mov {s}, {s}\n", .{ home, rb });
                    return;
                }
                vload(e, "eax", ins.b);
                e.emit("  mov {s}, eax\n", .{home});
                return;
            }
            var membuf: [48]u8 = undefined;
            var mem: []const u8 = "[rcx]";
            if (directLocal(e, f, ins.a)) |o| {
                mem = std.fmt.bufPrint(&membuf, "[rbp - {d}]", .{o}) catch "[rcx]";
            } else if (foldFor(e, ins.a)) |fd| {
                var used_base: []const u8 = "rdx";
                var used_regs = false;
                if (gbaseMem(e, &membuf, fd)) |m| {
                    if (fd.idx != ir.NO_VAL) e.movIdx(fd);
                    mem = m;
                } else if (directMem(e, prog, &membuf, fd)) |m| {
                    mem = m;
                } else if (accReuse(e, fd)) {
                    mem = idxMem(&membuf, e.acc_base, fd);
                    used_base = e.acc_base;
                    used_regs = true;
                } else {
                    if (fd.idx != ir.NO_VAL) e.movIdx(fd);
                    emitBaseReg(e, prog, "rdx", fd);
                    if (fd.idx != ir.NO_VAL) {
                        mem = idxMem(&membuf, "rdx", fd);
                    } else if (fd.disp != 0) {
                        mem = std.fmt.bufPrint(&membuf, "[rdx + {d}]", .{fd.disp}) catch "[rcx]";
                    } else {
                        mem = "[rdx]";
                    }
                    used_regs = true;
                }
                if (used_regs) accNoteNext(e, fd, used_base);
            } else {
                e.emit("  mov rcx, qword ptr [rbp - {d}]\n", .{off(ins.a)});
            }
            switch (ins.ty) {
                .i1, .i8 => {
                    vload(e, "eax", ins.b);
                    e.emit("  mov byte ptr {s}, al\n", .{mem});
                },
                .i16 => {
                    vload(e, "eax", ins.b);
                    e.emit("  mov word ptr {s}, ax\n", .{mem});
                },
                .i32 => {
                    // Store straight out of a block-home register: asking
                    // `vload` for eax would add a copy that the old slot path
                    // never paid (`mov eax, r11d` + `mov [m], eax`).
                    if (homeReg(e, ins.b)) |hr| {
                        e.emit("  mov dword ptr {s}, {s}\n", .{ mem, hr });
                    } else {
                        vload(e, "eax", ins.b);
                        e.emit("  mov dword ptr {s}, eax\n", .{mem});
                    }
                },
                .i64, .ptr, .f64 => {
                    e.emit("  mov rax, qword ptr [rbp - {d}]\n", .{off(ins.b)});
                    e.emit("  mov qword ptr {s}, rax\n", .{mem});
                },
                .f32 => {
                    vload(e, "eax", ins.b);
                    e.emit("  mov dword ptr {s}, eax\n", .{mem});
                },
                .void => {},
            }
        },
        .br => e.emit("  jmp .L{d}_{d}\n", .{ fi, ins.target }),
        .brcond => {
            vload(e, "eax", ins.a);
            e.emit("  test eax, eax\n", .{});
            e.emit("  jnz .L{d}_{d}\n", .{ fi, ins.target });
            e.emit("  jmp .L{d}_{d}\n", .{ fi, ins.target2 });
        },
        .ret => {
            if (ins.a != ir.NO_VAL) {
                if (ins.ty == .f32) {
                    e.emit("  movss xmm0, dword ptr [rbp - {d}]\n", .{off(ins.a)});
                } else if (ins.ty == .f64) {
                    e.emit("  movsd xmm0, qword ptr [rbp - {d}]\n", .{off(ins.a)});
                } else if (ins.ty == .i64 or ins.ty == .ptr) {
                    e.emit("  mov rax, qword ptr [rbp - {d}]\n", .{off(ins.a)});
                } else {
                    vload(e, "eax", ins.a);
                }
            } else {
                e.emit("  xor eax, eax\n", .{});
            }
            if (e.nloc > 0) {
                var k: u8 = 0;
                while (k < e.nloc) : (k += 1) {
                    e.emit("  mov {s}, qword ptr [rbp - {d}]\n", .{ loc_pool64[k], saveOff(e, k) });
                }
            }
            if (e.gbase) e.emit("  mov rdi, qword ptr [rbp - {d}]\n", .{saveOff(e, gbase_slot)});
            e.emit("  leave\n  ret\n", .{});
        },
        .call => {
            const callee: u32 = @intCast(ins.imm);
            emitCallArgRegs(e, prog, f, ii, ins, ins.param_types[0..ins.nargs], (ins.flags & 1) != 0 or prog.funcs[callee].variadic);
            e.emit("  call ", .{});
            symName(e, prog.funcs[callee].name);
            e.emit("\n", .{});
            emitCallResult(e, ins);
        },
        .call_ind => {
            e.emit("  mov r10, qword ptr [rbp - {d}]\n", .{off(ins.a)});
            emitCallArgRegs(e, prog, f, ii, ins, ins.param_types[0..ins.nargs], (ins.flags & 1) != 0);
            e.emit("  call r10\n", .{});
            emitCallResult(e, ins);
        },
        .printf => {
            const remat: u8 = if (ii < e.inl.len) e.inl[ii] >> 4 else 0;
            e.emit("  mov rcx, qword ptr [rbp - {d}]\n", .{off(ins.a)});
            const r64 = [_][]const u8{ "rdx", "r8", "r9" };
            const r32 = [_][]const u8{ "edx", "r8d", "r9d" };
            const xr = [_][]const u8{ "xmm1", "xmm2", "xmm3" };
            var k: u8 = 0;
            while (k < ins.nargs and k < 24) : (k += 1) {
                const o = off(ins.args[k]);
                const kind: u8 = @intCast((ins.imm >> @intCast(2 * k)) & 3);
                if (k < 3) {
                    if (kind == 2) {
                        // Win64 varargs: double goes in the GPR slot (and the positional XMM reg)
                        e.emit("  mov rax, qword ptr [rbp - {d}]\n  mov {s}, rax\n  movq {s}, rax\n", .{ o, r64[k], xr[k] });
                    } else if (kind == 1) {
                        e.emit("  mov {s}, qword ptr [rbp - {d}]\n", .{ r64[k], o });
                    } else {
                        if ((remat & (@as(u8, 1) << @intCast(k))) != 0) {
                            emitValInto(e, prog, f, ins.args[k], "rax", r32[k], 0);
                        } else {
                            e.emit("  mov {s}, dword ptr [rbp - {d}]\n", .{ r32[k], o });
                        }
                    }
                } else {
                    const soff: u32 = 32 + 8 * (@as(u32, k) - 3);
                    if (kind == 0) {
                        e.emit("  mov eax, dword ptr [rbp - {d}]\n  mov dword ptr [rsp + {d}], eax\n", .{ o, soff });
                    } else {
                        e.emit("  mov rax, qword ptr [rbp - {d}]\n  mov qword ptr [rsp + {d}], rax\n", .{ o, soff });
                    }
                }
            }
            if (fmt_simple) e.emit("  xor eax, eax\n  call zsc_printf_simple\n", .{}) else e.emit("  xor eax, eax\n  call printf\n", .{});
            if (ins.dst != ir.NO_VAL) vstore(e, ins.dst, "eax");
        },
        .puts => {
            e.emit("  mov rcx, qword ptr [rbp - {d}]\n  call puts\n", .{off(ins.a)});
            if (ins.dst != ir.NO_VAL) vstore(e, ins.dst, "eax");
        },
        .putchar => {
            vload(e, "ecx", ins.a);
            e.emit("  call putchar\n", .{});
            if (ins.dst != ir.NO_VAL) vstore(e, ins.dst, "eax");
        },
        .libcall => {
            if (ins.imm < 0 or ins.imm > @intFromEnum(ir.LibFn.sscanf)) unreachable;
            const lf: ir.LibFn = @enumFromInt(ins.imm);
            var k: u8 = 0;
            while (k < ins.nargs and k < 6) : (k += 1) {
                const o = off(ins.args[k]);
                const pt = ins.param_types[k];
                if (k < 4) {
                    if (pt == .f64) {
                        e.emit("  movsd {s}, qword ptr [rbp - {d}]\n", .{ xmm_args[k], o });
                    } else if (pt == .i32 or pt == .i8 or pt == .i16) {
                        e.emit("  mov {s}, dword ptr [rbp - {d}]\n", .{ win_args[k], o });
                    } else {
                        e.emit("  mov {s}, qword ptr [rbp - {d}]\n", .{ win_args64[k], o });
                    }
                } else {
                    // 5th/6th args on stack (all integer/pointer in supported libcalls).
                    const soff: u32 = 32 + 8 * (@as(u32, k) - 4);
                    e.emit("  mov rax, qword ptr [rbp - {d}]\n  mov qword ptr [rsp + {d}], rax\n", .{ o, soff });
                }
            }
            e.emit("  call {s}\n", .{ir.libFnName(lf)});
            if (ins.dst != ir.NO_VAL and ins.ty != .void) {
                if (ins.ty == .f64) {
                    e.emit("  movsd qword ptr [rbp - {d}], xmm0\n", .{off(ins.dst)});
                } else if (ins.ty == .i32 or ins.ty == .i16 or ins.ty == .i8 or ins.ty == .i1) {
                    vstore(e, ins.dst, "eax");
                } else {
                    vstore64(e, ins.dst, "rax");
                }
            }
        },
        .sprintf => {
            // Win64: rcx=dest, rdx=fmt, r8=val0, r9=val1, val2+ on stack; float slots xmm2/xmm3.
            e.emit("  mov rcx, qword ptr [rbp - {d}]\n  mov rdx, qword ptr [rbp - {d}]\n", .{ off(ins.a), off(ins.b) });
            const r64 = [_][]const u8{ "r8", "r9" };
            const r32 = [_][]const u8{ "r8d", "r9d" };
            const xr = [_][]const u8{ "xmm2", "xmm3" };
            var k: u8 = 0;
            while (k < ins.nargs and k < 24) : (k += 1) {
                const o = off(ins.args[k]);
                const kind: u8 = @intCast((ins.imm >> @intCast(2 * k)) & 3);
                if (k < 2) {
                    if (kind == 2) {
                        e.emit("  mov rax, qword ptr [rbp - {d}]\n  mov {s}, rax\n  movq {s}, rax\n", .{ o, r64[k], xr[k] });
                    } else if (kind == 1) {
                        e.emit("  mov {s}, qword ptr [rbp - {d}]\n", .{ r64[k], o });
                    } else {
                        e.emit("  mov {s}, dword ptr [rbp - {d}]\n", .{ r32[k], o });
                    }
                } else {
                    const soff: u32 = 32 + 8 * (@as(u32, k) - 2);
                    if (kind == 0) {
                        e.emit("  mov eax, dword ptr [rbp - {d}]\n  mov dword ptr [rsp + {d}], eax\n", .{ o, soff });
                    } else {
                        e.emit("  mov rax, qword ptr [rbp - {d}]\n  mov qword ptr [rsp + {d}], rax\n", .{ o, soff });
                    }
                }
            }
            if (fmt_simple) e.emit("  xor eax, eax\n  call zsc_sprintf_simple\n", .{}) else e.emit("  xor eax, eax\n  call sprintf\n", .{});
            if (ins.dst != ir.NO_VAL) vstore(e, ins.dst, "eax");
        },
        .va_start => {
            // Home slots for rcx/rdx/r8/r9 are at rbp+16..rbp+40 (contiguous 8-byte slots);
            // stack args above slot 3 also follow at rbp+48+... So first variadic arg is rbp+16+8*n_named.
            const off_bytes: u32 = 16 + 8 * @as(u32, @intCast(ins.imm));
            e.emit("  lea rax, [rbp + {d}]\n  mov rcx, qword ptr [rbp - {d}]\n  mov qword ptr [rcx], rax\n", .{ off_bytes, off(ins.a) });
        },
        .va_arg => {
            // Every variadic slot is 8 bytes wide, but a 32-bit argument only
            // fills the low half of its register. Widen explicitly: signed ints
            // are sign-extended, unsigned ints zero-extended, so a later
            // `(long long)` conversion does not read stale upper bits.
            e.emit("  mov rcx, qword ptr [rbp - {d}]\n  mov rax, qword ptr [rcx]\n  mov rdx, qword ptr [rax]\n", .{off(ins.a)});
            // Widen into rdx, never rax: rax still holds the va_list cursor and
            // is advanced at the end of the sequence.
            if (ins.ty == .i32 or ins.ty == .i16 or ins.ty == .i8 or ins.ty == .i1) {
                if (ins.imm & 1 != 0) {
                    e.emit("  mov edx, edx\n", .{});
                } else {
                    e.emit("  movsxd rdx, edx\n", .{});
                }
                e.emit("  mov qword ptr [rbp - {d}], rdx\n", .{off(ins.dst)});
            } else {
                e.emit("  mov qword ptr [rbp - {d}], rdx\n", .{off(ins.dst)});
            }
            e.emit("  add rax, 8\n  mov qword ptr [rcx], rax\n", .{});
        },
        .unreach => e.emit("  ud2\n", .{}),
        else => unreachable,
    }
}

