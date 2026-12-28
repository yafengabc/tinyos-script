//! Prototype RV32IMC backend for TinyOS (ESP32-C3).
//!
//! Size first: every IR value gets a 4-byte slot in the frame, addressed as a
//! positive offset from `sp`, so nearly every fill/spill becomes `c.lwsp` /
//! `c.swsp` (2 bytes).  No frame pointer: `sp` never moves inside the body, so
//! the outgoing stack-argument area lives at the bottom of the same frame.
//!
//! Calling convention: RISC-V ilp32 (a0-a7 in registers, the rest at `0(sp)`
//! of the callee's frame), return value in a0.
//!
//! Frame layout (offsets from sp):
//!   [0, out_max)                 outgoing stack args of the widest call
//!   out_max                      saved ra
//!   out_max+4 ..                 callee-saved registers the allocator used
//!   [vals_off, +4*nslots)        value slots (only values that reach memory)
//!   [mem_off, +8*nmem)           `.alloca` storage
//!
//! `ra` and the callee-saved registers sit at the *bottom* of the frame for a
//! reason: those offsets stay under 252, so each save/restore is a 2-byte
//! `c.swsp`/`c.lwsp` no matter how big the rest of the frame is (rvm's `main`
//! needs 130 KiB, where every larger offset costs a `lui`+`addi`+`add`).
//!
//! Local branches and jumps are always 4-byte B/JAL forms, so the layout is
//! final as soon as an instruction is emitted; fixups are patched at the end of
//! the function (compressed branches are a later size pass, they would need a
//! second layout).

const std = @import("std");
const ir = @import("../../ir/ir.zig");
const enc = @import("enc.zig");
const slots = @import("slots.zig");
const regalloc = @import("regalloc.zig");
const elf32 = @import("../../obj/elf32.zig");

const Inst = enc.Inst;
const Reg = enc.Reg;

/// Scratch registers.  a0/a1 are also the first two argument registers, which
/// keeps `call` sequences free of extra copies.
const R0 = enc.t1; // 6  left operand / address
const R1 = enc.t2; // 7  right operand
const ACC = enc.a0; // 10 result
const TMP = enc.t0; // 5  addresses, wide constants
const TMP2 = enc.t3; // 28 second address scratch

const NO_LABEL: i32 = -1;

pub const Reloc = struct {
    sec: u16,
    off: u32,
    kind: elf32.R,
    /// Symbol name (resolved to a symtab index when the object is written).
    sym: []const u8,
    addend: i32 = 0,
};

pub const BuildError = error{ OutOfMemory, Unsupported };

const Builder = struct {
    alloc: std.mem.Allocator,
    prog: *const ir.Program,
    code: std.ArrayListUnmanaged(u8) = .empty,
    data: std.ArrayListUnmanaged(u8) = .empty,
    rodata: std.ArrayListUnmanaged(u8) = .empty,
    relocs: std.ArrayListUnmanaged(Reloc) = .empty,
    /// Text symbols (functions) and their offsets, in definition order.
    funcs: std.ArrayListUnmanaged(SymDef) = .empty,
    /// Data symbols exported from `.Lglobals`.
    gsyms: std.ArrayListUnmanaged(SymDef) = .empty,
    /// Global blob split into runs. Nonzero bytes go to `.data`; runs of zeros
    /// go to `.bss`, which costs no file image. Each run becomes a local
    /// symbol, so every address is still "symbol + small offset".
    segs: std.ArrayListUnmanaged(Seg) = .empty,
    bss_size: u32 = 0,
    /// External / cross-object symbols referenced by relocations.
    exts: std.ArrayListUnmanaged([]const u8) = .empty,
    err: ?[]const u8 = null,

    const SymDef = struct { name: []const u8, off: u32, size: u32 = 0, local: bool = false };

    const Seg = struct {
        /// First global-byte offset covered by this run.
        start: u32,
        len: u32,
        /// Offset of the run inside its own section.
        off: u32,
        bss: bool,
        /// Whole run is immutable, so it can go to `.rodata` instead of `.data`.
        ro: bool = false,
        /// Alignment every object in the run needs; run starts are padded to it.
        al: u16 = 4,
        name: []const u8,
    };

    /// Which run holds a global byte, and where inside that run's section.
    fn locate(self: *const Builder, off: u32) ?struct { seg: *const Seg, add: u32 } {
        for (self.segs.items) |*s| {
            if (off >= s.start and off < s.start + s.len) return .{ .seg = s, .add = off - s.start };
        }
        return null;
    }

    fn fail(self: *Builder, comptime fmt: []const u8, args: anytype) BuildError {
        const msg = std.fmt.allocPrint(self.alloc, fmt, args) catch "out of memory";
        self.err = msg;
        std.debug.print("zsc: rv32: {s}\n", .{msg});
        return error.Unsupported;
    }
};

/// One function being emitted.
const Fn = struct {
    b: *Builder,
    f: *const ir.Function,
    nvals: u32,
    vals_off: u32,
    mem_off: u32,
    frame: u32,
    /// Offset of the `ra` save slot (callee-saved registers follow it).
    save_base: u32,
    start: u32,
    /// Block label offsets, `-1` while undefined.
    labels: []i32,
    /// Branch fixups: code offset + target block + condition.
    fixes: std.ArrayListUnmanaged(Fix) = .empty,
    /// value id -> instruction index of its definition (iconst folding).
    vdef: []u32,
    /// Block currently being emitted, so `brcond` can fall through.
    cur_blk: u32 = 0,
    /// Per-branch-site form: 0 = short `b<cond>` (B-type, ±4 KiB),
    /// 1 = long `b<inverted> .+8; jal x0` (J-type, ±1 MiB). The emitter runs
    /// several times per function and `resolve` flips sites that turned out
    /// to reach too far, so the layout converges like an assembler's
    /// branch relaxation.
    modes: []u8,
    site: u32 = 0,
    changed: bool = false,
    /// Store/load forwarding state (see retire): slots that a register
    /// still holds, newest last.
    recent: [4]Recent = [_]Recent{ .{}, .{}, .{}, .{} },
    nrecent: u8 = 0,
    /// Value currently living in ACC, whose slot may not have been written yet.
    ///
    /// Nearly every op ends with "result in a0, then store it", and nearly every
    /// consumer starts by loading it back. Deferring that store lets the pair
    /// collapse: `load` serves from a0, and the store only happens if ACC is
    /// overwritten *while the value is still needed*. `rem` counts the reads
    /// still ahead, so a value on its last read is dropped instead of stored.
    /// The counts come from a measuring pass over the same emitter (`count`),
    /// which is exact by construction.
    acc_val: u32 = ir.NO_VAL,
    /// An alloca/`&frame[i]` address is `sp + off`, i.e. *recomputable*: it never
    /// needs a slot, and it only needs the `addi` if somebody asks for the
    /// register.  Most consumers are `load`/`store` through it, which already
    /// take the `off(sp)` path, so materialising it eagerly just left a dead
    /// `addi a0, sp, N` in front of nearly every frame access.
    acc_fr: ?i32 = null,
    fr_val: u32 = ir.NO_VAL,
    rem: []u32 = &.{},
    /// Slot index of each value (a permutation of `0..nvals`), filled from the
    /// access counts so the hottest values sit in the low frame offsets that
    /// `c.lwsp`/`c.swsp` can reach.  Empty means the identity permutation.
    slot: []const u32 = &.{},
    /// Slots the frame actually reserves. Values that never reach memory share
    /// the dummy slot just past the last real one, so the frame does not have to
    /// grow a slot per IR value.
    nslot: u32 = 0,
    /// Counting pass only: marks the values that end up in memory, so the final
    /// layout can skip the rest.
    touched: ?[]bool = null,
    count: ?[]u32 = null,
    /// Home register of each value (`regalloc.NONE` = it lives in a slot).
    home: []const u8 = &.{},
    /// Addresses folded into a memory operand by `foldMap`; `null` means the
    /// value has to be built like any other.
    fold: []const ?Fold = &.{},
    /// Callee-saved registers the allocation handed out; the prologue saves
    /// them just below `ra` and the epilogue restores them.
    sused: u16 = 0,
    /// The function contains a call, so it has to keep `ra` alive.
    has_call: bool = false,

    const Fix = struct {
        off: u32,
        blk: u32,
        /// `.beq`/`.bne` on a value; `cond_eq` = branch when value == 0.
        kind: Kind,
        cond: enc.Cond = .beq,
        rs1: Reg = 0,
        rs2: Reg = 0,
        /// `true` when the emitted form is the unconditional `jal x0` form.
        jump: bool = false,
        /// Index into `modes` of the branch site this fixup belongs to.
        site: u32 = 0,
    };

    const Kind = enum { two_reg, zero_test };

    fn pos(self: *const Fn) u32 {
        return @intCast(self.b.code.items.len);
    }

    fn put(self: *Fn, i: Inst) void {
        if (i.len == 0) return;
        self.before(i);
        self.putRaw(i);
        self.retire(i);
    }

    /// A deferred value has to reach its slot before ACC is overwritten, and
    /// before control leaves the straight-line run.
    fn before(self: *Fn, i: Inst) void {
        if (self.acc_fr != null) {
            // The frame address is pure arithmetic on sp: dropping it emits
            // nothing, so any write to ACC (or a control transfer) just forgets
            // which value it stood for.
            if (i.len == 4) {
                const op = i.bits & 0x7f;
                if (op == 0x63 or op == 0x6f or op == 0x67) {
                    self.forgetFrame();
                    return;
                }
                if (op == 0x23) return;
                if (@as(Reg, @truncate((i.bits >> 7) & 0x1f)) == ACC) self.forgetFrame();
                return;
            }
            if (i.len == 2) {
                if (cWrites(i, ACC) or cControl(i)) self.forgetFrame();
            }
            return;
        }
        if (self.acc_val == ir.NO_VAL) return;
        if (i.len == 4) {
            const op = i.bits & 0x7f;
            if (op == 0x63 or op == 0x6f or op == 0x67) {
                self.flushAcc();
                return;
            }
            if (op == 0x23) return; // store: no rd
            if (@as(Reg, @truncate((i.bits >> 7) & 0x1f)) == ACC) self.flushAcc();
            return;
        }
        if (i.len == 2) {
            if (cWrites(i, ACC)) {
                self.flushAcc();
            } else if (cControl(i)) {
                self.flushAcc();
            }
        }
    }

    /// A value whose slot is single-assignment, so a `sw r, slot` is still the
    /// newest contents of that slot until `r` changes or control moves. Keep
    /// the last few so the `sw; lw` pair the naive emitter produces collapses
    /// to nothing (or to an `mv`).
    ///
    /// Frames are private to the function and slots never escape, so a store
    /// through another pointer cannot touch them; only a call or a control
    /// transfer ends the straight-line run, and `put` sees every instruction.
    const Recent = struct {
        /// The value this register holds. Slots are shared between values, so
        /// matching by offset alone would let one value serve another.
        v: u32 = ir.NO_VAL,
        reg: Reg = 0,
    };


    fn clearRecent(self: *Fn) void {
        self.nrecent = 0;
    }

    /// Write the deferred value out, unless its last reader has already been
    /// served (then the slot is never read again and the store is dead).
    /// Record that `v` needs a real memory slot.
    fn markTouched(self: *Fn, v: u32) void {
        const tc = self.touched orelse return;
        if (v < tc.len) tc[v] = true;
    }

    fn flushAcc(self: *Fn) void {
        if (self.acc_fr != null) {
            self.forgetFrame();
            return;
        }
        const v = self.acc_val;
        if (v == ir.NO_VAL) return;
        self.acc_val = ir.NO_VAL;
        if (self.count == null and dse and v < self.rem.len and self.rem[v] == 0) return;
        if (self.homeOf(v)) |h| {
            // The value lives in a register: this is a move, not a spill, and
            // the frame never grows a slot for it.
            self.put(enc.mv(h, ACC));
            return;
        }
        self.markTouched(v);
        const off = self.vOff(v);
        self.putRaw(enc.swTo(ACC, enc.sp, off));
        self.remember(v, ACC);
    }

    fn putRaw(self: *Fn, i: Inst) void {
        const buf = self.b.alloc;
        var k: u8 = 0;
        while (k < i.len) : (k += 1) {
            self.b.code.append(buf, @truncate(i.bits >> @intCast(8 * k))) catch unreachable;
        }
    }

    fn forgetReg(self: *Fn, r: Reg) void {
        var k: u8 = 0;
        var m: u8 = 0;
        while (k < self.nrecent) : (k += 1) {
            const e = self.recent[k];
            if (e.v != ir.NO_VAL and e.reg == r) continue;
            self.recent[m] = e;
            m += 1;
        }
        self.nrecent = m;
    }

    fn remember(self: *Fn, v: u32, r: Reg) void {
        self.forgetReg(r);
        if (self.nrecent == self.recent.len) {
            var k: u8 = 1;
            while (k < self.recent.len) : (k += 1) self.recent[k - 1] = self.recent[k];
            self.nrecent -= 1;
        }
        self.recent[self.nrecent] = .{ .v = v, .reg = r };
        self.nrecent += 1;
    }

    /// Register written by `i`, if it writes one. Stores and branches have no
    /// `rd`; compressed forms are conservatively treated as clobbering the
    /// whole cache (they are rare here, and a wrong side lets a value live).
    fn retire(self: *Fn, i: Inst) void {
        if (self.nrecent == 0) return;
        if (i.len == 2) {
            self.clearRecent();
            return;
        }
        if (i.len != 4) return;
        const op = i.bits & 0x7f;
        if (op == 0x23) return; // store: no rd, no control change
        if (op == 0x63) { // branch: the fall-through may start a block
            self.clearRecent();
            return;
        }
        if (op == 0x6f or op == 0x67) { // jal, jalr: control leaves the run
            self.clearRecent();
            return;
        }
        self.forgetReg(@truncate((i.bits >> 7) & 0x1f));
    }

    fn putPair(self: *Fn, p: enc.Pair) void {
        self.put(p.a);
        self.put(p.b);
    }

    fn vOff(self: *const Fn, v: u32) i32 {
        const s = if (self.slot.len != 0) self.slot[v] else v;
        return @intCast(self.vals_off + 4 * s);
    }

    /// Register holding `v` for its whole live range, if the allocator gave it
    /// one. `null` means the value lives in a slot (the old model).
    fn homeOf(self: *const Fn, v: u32) ?Reg {
        if (v >= self.home.len) return null;
        const h = self.home[v];
        if (h == regalloc.NONE) return null;
        return @intCast(h);
    }

    /// Register a definition of `v` should be computed into: its home, else ACC.
    fn defReg(self: *const Fn, v: u32) Reg {
        return self.homeOf(v) orelse ACC;
    }

    /// The memory operand `v` folded into, if the address analysis kept it out
    /// of the value graph.
    fn foldOf(self: *const Fn, v: u32) ?Fold {
        if (v >= self.fold.len) return null;
        return self.fold[v];
    }

    /// Register that already holds `v` for a *read*, without emitting anything:
    /// ACC when the value still sits there (the deferred-store path), its home
    /// otherwise, `null` when the caller has to fetch it with `load`.
    fn regOf(self: *Fn, v: u32) ?Reg {
        if (v == self.acc_val) return ACC;
        return self.homeOf(v);
    }

    /// Register `v` is readable from, materialising it when necessary. The
    /// whole point of the allocator is that this usually emits nothing: the
    /// consumer takes the home register as its `rs1`/`rs2` directly.
    fn readReg(self: *Fn, v: u32, prefer: Reg) Reg {
        if (v == self.acc_val) {
            // Counted exactly like `load` counts the same read: the deferred
            // store is only dropped when *every* read was served here.
            if (self.count) |u| {
                if (v < u.len) u[v] += 1;
            }
            if (self.count == null and v < self.rem.len and self.rem[v] > 0) self.rem[v] -= 1;
            return ACC;
        }
        if (self.homeOf(v)) |h| {
            if (self.count) |u| {
                if (v < u.len) u[v] += 1;
            }
            return h;
        }
        self.load(prefer, v);
        return prefer;
    }

    /// Load value `v` into `r`.
    ///
    /// Constants are never given a slot: a literal can be rebuilt wherever it
    /// is needed (`li` is at most as long as the `lw` that would read it), so
    /// the definition emits nothing at all and a value folded into a consumer
    /// (`addi`, immediate store) costs nothing either.
    fn load(self: *Fn, r: Reg, v: u32) void {
        if (self.count) |u| {
            if (v < u.len) u[v] += 1;
        }
        if (self.acc_fr) |off| {
            if (v == self.fr_val) {
                // First reader that actually wants the register: pay the
                // `addi` now, and let ACC keep the result if that was the ask.
                self.addSp(r, off);
                if (r == ACC) {
                    self.acc_fr = null;
                    self.acc_val = v;
                }
                return;
            }
        }
        if (v == self.acc_val) {
            // Already in ACC: nothing to fetch, and this read brings the value
            // one step closer to being dead (so its store may never happen).
            if (r != ACC) self.put(enc.mv(r, ACC));
            if (self.count == null and v < self.rem.len and self.rem[v] > 0) self.rem[v] -= 1;
            return;
        }

        if (constOf(self, v)) |c| {
            self.li(r, c);
            return;
        }
        if (isNullPtr(self, v)) {
            self.li(r, 0);
            return;
        }
        // A frame address is never stored anywhere: rebuild it rather than
        // reading a slot it does not have.
        if (frameOff(self, v)) |fr| {
            // Only worth rebuilding when `off(sp)` fits an immediate: a far
            // offset would cost `li`+`add` every time, so those keep their slot.
            if (fitsDisp(fr)) {
                self.addSp(r, fr);
                if (r == ACC) {
                    self.acc_fr = null;
                    self.acc_val = v;
                }
                return;
            }
        }
        const off = self.vOff(v);
        var k: u8 = 0;
        while (k < self.nrecent) : (k += 1) {
            const e = self.recent[k];
            if (e.v != v) continue;
            if (e.reg != r) self.put(enc.mv(r, e.reg));
            return;
        }
        // A value with a home never reached a slot in the first place: its
        // register is the only copy, so hand out a move (or nothing at all when
        // the consumer can take the home register itself).
        if (self.homeOf(v)) |h| {
            if (r != h) self.put(enc.mv(r, h));
            return;
        }
        self.markTouched(v);
        self.put(enc.lwTo(r, enc.sp, off));
    }

    /// Register that actually holds `v` once `load(r, v)` has run: ACC wins when
    /// the value is already there, because that load costs nothing.
    fn held(self: *const Fn, r: Reg, v: u32) Reg {
        if (r == ACC) return ACC;
        if (v == self.acc_val) return ACC;
        return r;
    }

    fn store(self: *Fn, v: u32, r: Reg) void {
        if (self.homeOf(v)) |h| {
            if (r == ACC) {
                // Same deferral as the slot path: ACC serves the next reader for
                // free, and the home is written when ACC is reused.
                self.flushAcc();
                self.acc_val = v;
                return;
            }
            if (r != h) self.put(enc.mv(h, r));
            return;
        }
        if (r == ACC) {
            // Keep it in ACC; the slot write happens only if ACC is reused
            // while the value is still live (`flushAcc`).
            self.flushAcc();
            self.acc_val = v;
            return;
        }
        const off = self.vOff(v);
        self.markTouched(v);
        self.put(enc.swTo(r, enc.sp, off));
        self.remember(v, r);
    }

    /// Materialise a 32-bit constant in `r`.
    fn li(self: *Fn, r: Reg, v: i32) void {
        self.putPair(enc.liWide(r, v));
    }

    /// Note that `v` means `sp + off`, without emitting anything yet.
    fn setFrame(self: *Fn, v: u32, off: i32) void {
        self.flushAcc();
        self.acc_val = ir.NO_VAL;
        self.acc_fr = off;
        self.fr_val = v;
    }

    fn forgetFrame(self: *Fn) void {
        self.acc_fr = null;
        self.fr_val = ir.NO_VAL;
    }

    /// `r = sp + off`, for offsets a 12-bit immediate cannot hold.
    fn addSp(self: *Fn, r: Reg, off: i32) void {        if (off >= -2048 and off <= 2047) {
            self.put(enc.addi(r, enc.sp, off));
        } else {
            self.li(TMP, off);
            self.put(enc.add(r, enc.sp, TMP));
        }
    }

    /// `lw r, off(sp)` that works for any offset.
    fn lwSp(self: *Fn, r: Reg, off: i32) void {
        if (off >= -2048 and off <= 2047) {
            self.put(enc.lwTo(r, enc.sp, off));
        } else {
            self.addSp(TMP, off);
            self.put(enc.lwTo(r, TMP, 0));
        }
    }

    /// Write the successor phi's input for this edge right before the block
    /// jumps. mem2reg splits every critical edge a phi needs, so a successor
    /// with phis is reached from here by exactly one edge and the write cannot
    /// leak into another destination.
    fn edgeCopies(self: *Fn, blk: u32) void {
        const f = self.f;
        const last = f.blocks[blk].last;
        if (last == ir.NO_INST) return;
        const t = f.insts[last];
        var succs: [2]u32 = .{ ir.NO_BLOCK, ir.NO_BLOCK };
        var n: usize = 0;
        switch (t.op) {
            .br => {
                succs[0] = t.target;
                n = 1;
            },
            .brcond => {
                succs[0] = t.target;
                succs[1] = t.target2;
                n = 2;
            },
            else => return,
        }
        var wrote = false;
        for (succs[0..n]) |sc| {
            if (sc == ir.NO_BLOCK or sc >= f.nblocks) continue;
            var it = f.blocks[sc].first;
            while (it != ir.NO_INST and f.insts[it].op == .phi) {
                const p = f.insts[it];
                const idx = predIndex(f, blk, sc);
                if (idx < p.nargs and p.args[idx] != ir.NO_VAL) {
                    const r = self.readReg(p.args[idx], enc.t3);
                    self.store(p.dst, r);
                    wrote = true;
                }
                it = f.insts[it].next;
            }
        }
        if (wrote) self.flushAcc();
    }

    fn swSp(self: *Fn, r: Reg, off: i32) void {
        if (off >= -2048 and off <= 2047) {
            self.put(enc.swTo(r, enc.sp, off));
        } else {
            self.addSp(TMP, off);
            self.put(enc.swTo(r, TMP, 0));
        }
    }

    /// Label of a block, created on first reference.
    fn blkLabel(self: *Fn, blk: u32) i32 {
        if (blk >= self.labels.len) return NO_LABEL;
        if (self.labels[blk] == NO_LABEL) {
            // Another block starts here; a register that survived the
            // fall-through into it belongs to this block only.
            self.clearRecent();
            self.flushAcc();
            // The label must point *past* the flush: the store belongs to the
            // outgoing edge, not to this block. (When the previous block ended
            // with a `j`/`brcond`, the flush already happened there and this
            // adds nothing; only a fall-through reaches here with ACC live.)
            self.labels[blk] = @intCast(self.pos());
        }
        return self.labels[blk];
    }

    /// Form of the next branch site (0 = short, 1 = long); consumes one site.
    fn nextMode(self: *Fn) u8 {
        const i = self.site;
        self.site += 1;
        if (i >= self.modes.len) return 0;
        return self.modes[i];
    }

    fn fixup(self: *Fn, off: u32, blk: u32, kind: Kind, cond: enc.Cond, rs1: Reg, rs2: Reg, site: u32) void {
        self.fixes.append(self.b.alloc, .{ .off = off, .blk = blk, .kind = kind, .cond = cond, .rs1 = rs1, .rs2 = rs2, .site = site }) catch unreachable;
    }

    /// Patch every branch of this function now that all blocks have offsets.
    /// A short-form conditional branch whose target is out of B-range is
    /// switched to the long form and the function is re-emitted.
    fn resolve(self: *Fn) BuildError!void {
        for (self.fixes.items) |fx| {
            if (fx.blk >= self.labels.len or self.labels[fx.blk] == NO_LABEL) {
                return self.b.fail("branch to an undefined block {d}", .{fx.blk});
            }
            const disp: i32 = @as(i32, self.labels[fx.blk]) - @as(i32, @intCast(fx.off));
            const p = self.b.code.items[fx.off..][0..4];
            const word = std.mem.readInt(u32, p, .little);
            if (fx.jump) {
                if (disp < -(1 << 20) or disp >= (1 << 20))
                    return self.b.fail("jump displacement out of range ({d} bytes)", .{disp});
                std.mem.writeInt(u32, p, patchJ(word, disp), .little);
                continue;
            }
            if (disp < -4096 or disp >= 4096) {
                if (fx.site < self.modes.len and self.modes[fx.site] == 0) {
                    self.modes[fx.site] = 1;
                    self.changed = true;
                    continue;
                }
                return self.b.fail("branch displacement out of range ({d} bytes)", .{disp});
            }
            std.mem.writeInt(u32, p, patchB(word, disp), .little);
        }
    }
};

fn patchB(word: u32, disp0: i32) u32 {
    const disp: u32 = @bitCast(disp0);
    var w = word & ~(@as(u32, 0xFE000F80));
    w |= ((disp >> 12) & 1) << 31;
    w |= ((disp >> 5) & 0x3F) << 25;
    w |= ((disp >> 1) & 0xF) << 8;
    w |= ((disp >> 11) & 1) << 7;
    return w;
}

fn patchJ(word: u32, disp0: i32) u32 {
    const disp: u32 = @bitCast(disp0);
    var w = word & ~(@as(u32, 0xFFFFF000));
    w |= ((disp >> 20) & 1) << 31;
    w |= ((disp >> 1) & 0x3FF) << 21;
    w |= ((disp >> 11) & 1) << 20;
    w |= ((disp >> 12) & 0xFF) << 12;
    return w;
}

// ------------------------------------------------------------------ module

/// Cut the flat global blob into runs so that zero-filled storage lands in
/// `.bss` instead of the file image: a `static RIR ir[256]` otherwise costs
/// 256 file bytes per entry of pure zeros. A run is kept in `.data` when any
/// of its bytes is nonzero or when a pointer relocation has to be written
/// there. Runs also never break 4-byte alignment, so objects keep the offsets
/// the front end computed.
fn splitGlobals(b: *Builder) BuildError!void {
    const alloc = b.alloc;
    const bytes = b.prog.global_bytes[0..b.prog.global_size];
    const trace = @import("../../ir/lower.zig").trace_strings;
    if (trace) {
        std.debug.print("globals: {d} bytes:", .{bytes.len});
        for (bytes, 0..) |ch, k| {
            if (k % 16 == 0) std.debug.print("\n  {d:4}:", .{k});
            std.debug.print(" {x:0>2}", .{ch});
        }
        std.debug.print("\n", .{});
    }

    var patch = alloc.alloc(bool, bytes.len) catch return error.OutOfMemory;
    defer alloc.free(patch);
    @memset(patch, false);
    for (b.prog.relocs[0..b.prog.nrelocs]) |r| {
        var i: u32 = 0;
        while (i < 4 and r.off + i < bytes.len) : (i += 1) patch[r.off + i] = true;
    }

    if (trace) {
        for (b.prog.gobjs[0..b.prog.ngobjs]) |o| {
            std.debug.print("obj off {d} size {d}\n", .{ o.off, o.size });
        }
    }
    var i: u32 = 0;
    var data_off: u32 = 0;
    var ro_off: u32 = 0;
    var bss_off: u32 = 0;
    while (i < bytes.len) {
        const start = i;
        var j = i;
        while (j < bytes.len) {
            const z = bytes[j] == 0 and !patch[j];
            if (z != (bytes[start] == 0 and !patch[start])) break;
            j += 1;
        }
        // Never end a run inside a global object: the object's interior is
        // reached as `object_symbol + k`, so it has to stay contiguous in the
        // address space even when it holds zeros.
        while (true) {
            var end = j;
            for (b.prog.gobjs[0..b.prog.ngobjs]) |o| {
                if (j > o.off and j < o.off + o.size) {
                    end = o.off + o.size;
                    break;
                }
            }
            if (end == j) break;
            j = if (end > bytes.len) @intCast(bytes.len) else end;
        }
        // The kind is whatever survived: a run that grew past an object's
        // zeros into real data has to be emitted as `.data`.
        var all_zero = true;
        for (bytes[start..j], start..) |ch, k| {
            if (ch != 0 or patch[k]) {
                all_zero = false;
                break;
            }
        }
        // A run is immutable only when every object it overlaps is: the whole
        // slice is copied verbatim to one section, so one mutable byte forces
        // it to `.data`.  When the objects disagree, cut the run at the first
        // object that differs (object boundaries are always safe cut points,
        // the leftover becomes the next run) instead of dragging both into
        // `.data`.
        var ro = false;
        var any_obj = false;
        var first_ro = false;
        var conflict: u32 = 0;
        var run_align: u16 = 1;
        for (b.prog.gobjs[0..b.prog.ngobjs]) |o| {
            if (o.off < j and start < o.off + o.size) {
                if (!any_obj) {
                    any_obj = true;
                    first_ro = o.ro;
                } else if (o.ro != first_ro and o.off > start and o.off < j) {
                    if (conflict == 0 or o.off < conflict) conflict = o.off;
                }
                if (o.al > run_align) run_align = o.al;
            }
        }
        if (conflict != 0) {
            j = conflict;
            all_zero = true;
            run_align = 1;
            for (b.prog.gobjs[0..b.prog.ngobjs]) |o| {
                if (o.off < j and start < o.off + o.size and o.al > run_align) run_align = o.al;
            }
            for (bytes[start..j], start..) |ch, k| {
                if (ch != 0 or patch[k]) {
                    all_zero = false;
                    break;
                }
            }
        }
        ro = any_obj and first_ro;
        if (run_align > 16) run_align = 16;
        if (all_zero) {
            const name = std.fmt.allocPrint(alloc, ".Lgb{d}", .{b.segs.items.len}) catch return error.OutOfMemory;
            b.segs.append(alloc, .{ .start = start, .len = j - start, .off = bss_off, .bss = true, .name = name }) catch return error.OutOfMemory;
            bss_off += j - start;
        } else if (ro) {
            // Pad to the strictest alignment any object in the run needs; the
            // runs are copies of the blob, so a misaligned start would move
            // every object inside them.
            ro_off = (ro_off + run_align - 1) / run_align * run_align;
            const name = std.fmt.allocPrint(alloc, ".Lgr{d}", .{b.segs.items.len}) catch return error.OutOfMemory;
            b.segs.append(alloc, .{ .start = start, .len = j - start, .off = ro_off, .bss = false, .ro = true, .al = run_align, .name = name }) catch return error.OutOfMemory;
            ro_off += j - start;
        } else {
            data_off = (data_off + run_align - 1) / run_align * run_align;
            const name = std.fmt.allocPrint(alloc, ".Lgd{d}", .{b.segs.items.len}) catch return error.OutOfMemory;
            b.segs.append(alloc, .{ .start = start, .len = j - start, .off = data_off, .bss = false, .al = run_align, .name = name }) catch return error.OutOfMemory;
            data_off += j - start;
        }
        i = j;
    }
    if (trace) {
        for (b.segs.items) |s| {
            std.debug.print("run {s} start {d} len {d} off {d} bss {}\n", .{ s.name, s.start, s.len, s.off, s.bss });
        }
    }
}

pub fn build(alloc: std.mem.Allocator, name: []const u8, prog: *const ir.Program) BuildError![]u8 {
    dse = true;
    var b = Builder{ .alloc = alloc, .prog = prog };

    try splitGlobals(&b);
    for (b.segs.items) |g| {
        if (g.bss) {
            b.bss_size += g.len;
            continue;
        }
        const dst = if (g.ro) &b.rodata else &b.data;
        while (dst.items.len < g.off) dst.append(alloc, 0) catch return error.OutOfMemory;
        dst.appendSlice(alloc, prog.global_bytes[g.start .. g.start + g.len]) catch return error.OutOfMemory;
    }
    for (prog.gnames[0..prog.ngnames]) |g| {
        b.gsyms.append(alloc, .{ .name = g.name, .off = g.off }) catch return error.OutOfMemory;
    }
    // Pointer-valued initialisers: one abs32 relocation per pointer slot (the
    // front end lays a pointer out in `tg.ptrBytes()` bytes, 4 on rv32).
    for (prog.relocs[0..prog.nrelocs]) |r| {
        const slot = b.locate(r.off) orelse return b.fail("relocation slot outside the global blob", .{});
        if (slot.seg.bss) return b.fail("relocation slot in .bss", .{});
        const sym: []const u8, const addend: i32 = switch (r.kind) {
            .data => blk: {
                const tgt = b.locate(@intCast(r.to)) orelse return b.fail("relocation target outside the global blob", .{});
                break :blk .{ tgt.seg.name, @as(i32, @intCast(tgt.add)) };
            },
            .func => .{ prog.funcs[@intCast(r.to)].name, 0 },
        };
        b.relocs.append(alloc, .{ .sec = if (slot.seg.ro) elf32.SEC_RODATA else elf32.SEC_DATA, .off = slot.seg.off + slot.add, .kind = .abs32, .sym = sym, .addend = addend }) catch return error.OutOfMemory;
    }

    for (prog.funcs[0..prog.nfuncs]) |*f| {
        if (!f.defined) continue;
        // Align each function on 4 bytes: jal targets must be 2-aligned at
        // least, and the encoder already emits 16-bit instructions.
        while (b.code.items.len % 4 != 0) b.code.append(alloc, 0) catch return error.OutOfMemory;
        const start: u32 = @intCast(b.code.items.len);
        b.funcs.append(alloc, .{ .name = f.name, .off = start, .local = f.local }) catch return error.OutOfMemory;
        const fi = b.funcs.items.len - 1;
        // Branch relaxation: emit, and whenever a short conditional branch
        // turns out to reach further than ±4 KiB, widen that site and emit the
        // function again. Form decisions are memoised, so this converges.
        const modes = alloc.alloc(u8, f.ninst + 8) catch return error.OutOfMemory;
        @memset(modes, 0);
        // Read counts: run the emitter once into a throwaway buffer and count
        // every `load`, so a deferred store knows whether anything reads the
        // value afterwards.
        const nv = if (f.nvals == 0) 1 else f.nvals;
        const counts = alloc.alloc(u32, nv) catch return error.OutOfMemory;
        @memset(counts, 0);
        const rem = alloc.alloc(u32, nv) catch return error.OutOfMemory;
        const touched = alloc.alloc(bool, nv) catch return error.OutOfMemory;
        const grow = alloc.alloc(bool, nv) catch return error.OutOfMemory;
        const slot = alloc.alloc(u32, nv) catch return error.OutOfMemory;
        // Which values live in a register for their whole range. Computed once
        // per function, before any emission: the counting passes and the final
        // pass must agree on it, or the branch-form memoisation drifts.
        const fold = foldMap(alloc, f) catch return error.OutOfMemory;
        const ra_plan = if (regalloc_on) regalloc.build(alloc, f) catch return error.OutOfMemory else regalloc.Plan{ .home = &.{} };
        // First pass: an identity layout, only to learn which values reach
        // memory at all. The rest never occupy a slot.
        @memset(touched, false);
        try countPass(&b, f, start, counts, &.{}, 0, touched, ra_plan.home, ra_plan.sused, fold);
        // Colour the touched values into as few slots as possible, then verify
        // the layout: a value may only start reaching memory because of the new
        // offsets, and it needs a real slot of its own. The set only grows, so
        // this converges — same trick as the branch relaxation below.
        var plan = slots.build(alloc, f, touched) catch return error.OutOfMemory;
        var nslot: u32 = plan.ncolors + 1; // + one dummy slot for "no slot"
        applyPlan(slot, plan);
        var pass: u32 = 0;
        while (pass < 3) : (pass += 1) {
            @memset(counts, 0);
            @memset(grow, false);
            try countPass(&b, f, start, counts, slot, nslot, grow, ra_plan.home, ra_plan.sused, fold);
            var grew = false;
            for (grow, 0..) |g, i| {
                if (g and !touched[i]) {
                    touched[i] = true;
                    grew = true;
                }
            }
            if (!grew) break;
            plan = slots.build(alloc, f, touched) catch return error.OutOfMemory;
            nslot = plan.ncolors + 1;
            applyPlan(slot, plan);
        }
        // Order the colours by how often they are accessed: `c.lwsp`/`c.swsp`
        // reach only the first 252 bytes of the frame, so the hottest slots go
        // to the lowest offsets.
        if (plan.ncolors > 0) {
            const heat = alloc.alloc(u32, plan.ncolors) catch return error.OutOfMemory;
            @memset(heat, 0);
            for (counts, 0..) |c, v| {
                const cid = plan.color[v];
                if (cid < plan.ncolors) heat[cid] += c;
            }
            const ord = alloc.alloc(u32, plan.ncolors) catch return error.OutOfMemory;
            for (ord, 0..) |*o, i| o.* = @intCast(i);
            var k: u32 = 1;
            while (k < plan.ncolors) : (k += 1) {
                const c = ord[k];
                const h = heat[c];
                var j = k;
                while (j > 0 and heat[ord[j - 1]] < h) : (j -= 1) ord[j] = ord[j - 1];
                ord[j] = c;
            }
            const rank = alloc.alloc(u32, plan.ncolors) catch return error.OutOfMemory;
            for (ord, 0..) |c, r| rank[c] = @intCast(r);
            for (slot, 0..) |*s, v| {
                const cid = plan.color[v];
                s.* = if (cid < plan.ncolors) rank[cid] else plan.ncolors;
            }
        }

        var round: u32 = 0;
        while (true) {
            @memcpy(rem, counts);
            b.code.shrinkRetainingCapacity(start);
            const changed = try emitFunc(&b, f, modes, rem, false, slot, nslot, null, ra_plan.home, ra_plan.sused, fold);
            round += 1;
            if (!changed or round >= 8) break;
        }
        b.funcs.items[fi].size = @intCast(b.code.items.len - start);
    }

    return writeElf(alloc, name, &b);
}

/// One measuring pass: emit into a throwaway buffer, keep only the read counts
/// (and, when `touched` is given, which values reached memory). The code buffer
/// and the relocation list are rolled back to `start`.
fn countPass(b: *Builder, f: *const ir.Function, start: u32, counts: []u32, slot: []const u32, nslot: u32, touched: []bool, home: []const u8, sused: u16, fold: []const ?Fold) BuildError!void {
    const scratch = b.alloc.alloc(u8, f.ninst + 8) catch return error.OutOfMemory;
    @memset(scratch, 0);
    const relocs = b.relocs.items.len;
    _ = try emitFunc(b, f, scratch, counts, true, slot, nslot, touched, home, sused, fold);
    b.code.shrinkRetainingCapacity(start);
    b.relocs.shrinkRetainingCapacity(relocs);
}

/// Turn a colouring into slot numbers: values without a colour all land on the
/// dummy slot just past the last real one.
fn applyPlan(slot: []u32, plan: slots.Plan) void {
    for (slot, 0..) |*s, v| {
        const c = if (v < plan.color.len) plan.color[v] else plan.ncolors;
        s.* = if (c < plan.ncolors) c else plan.ncolors;
    }
}

fn emitFunc(b: *Builder, f: *const ir.Function, modes: []u8, rem: []u32, counting: bool, slot: []const u32, nslot: u32, touched: ?[]bool, home: []const u8, sused: u16, fold: []const ?Fold) BuildError!bool {
    var nvals = f.nvals;
    if (nvals == 0) nvals = 1;

    // Stack arguments of the widest call in this function, and whether it calls
    // anything at all: a function that never calls does not have to keep `ra`
    // (four bytes and a pair of instructions per function).
    var max_stack: u32 = 0;
    var has_call = false;
    for (f.insts[0..f.ninst]) |ins| {
        const nargs: u32 = switch (ins.op) {
            .call, .call_ind, .printf, .sprintf, .libcall => ins.nargs,
            else => 0,
        };
        switch (ins.op) {
            .call, .call_ind, .printf, .sprintf, .libcall, .puts, .putchar, .memcpy => has_call = true,
            else => {},
        }
        if (nargs > 8) max_stack = @max(max_stack, 4 * (nargs - 8));
    }
    const out_max: u32 = (max_stack + 15) / 16 * 16;
    // `ra` and the callee-saved registers live directly above the outgoing
    // argument area, not below `ra` at the top of the frame: those offsets stay
    // inside 0..252, so each save/restore is a 2-byte `c.swsp`/`c.lwsp` even
    // when the function's own slots need 130 KiB of frame (rvm's `main`).
    const nsaved: u32 = @popCount(sused);
    const save_base: u32 = out_max;
    const ra_bytes: u32 = if (has_call) 4 else 0;
    const save_bytes: u32 = ra_bytes + 4 * nsaved;
    const vals_off: u32 = save_base + save_bytes;
    const nslots: u32 = if (nslot != 0) nslot else nvals;
    const mem_off: u32 = (vals_off + 4 * nslots + 7) / 8 * 8;
    const frame: u32 = (mem_off + 8 * f.nmem + 15) / 16 * 16;

    const labels = b.alloc.alloc(i32, f.nblocks) catch return error.OutOfMemory;
    @memset(labels, NO_LABEL);
    const vdef = b.alloc.alloc(u32, nvals) catch return error.OutOfMemory;
    @memset(vdef, ir.NO_INST);
    for (f.insts[0..f.ninst], 0..) |ins, ii| {
        if (ins.dst != ir.NO_VAL and ins.dst < nvals) vdef[ins.dst] = @intCast(ii);
    }

    var fn_ = Fn{ .b = b, .f = f, .nvals = nvals, .vals_off = vals_off, .mem_off = mem_off, .frame = frame, .save_base = save_base, .start = @intCast(b.code.items.len), .labels = labels, .vdef = vdef, .modes = modes, .rem = rem, .slot = slot, .nslot = nslots, .touched = touched, .count = if (counting) rem else null, .home = home, .sused = sused, .fold = fold, .has_call = has_call };
    defer fn_.fixes.deinit(b.alloc);

    // prologue
    if (frame > 2047) {
        fn_.li(TMP, -@as(i32, @intCast(frame)));
        fn_.put(enc.add(enc.sp, enc.sp, TMP));
    } else if (frame != 0) {
        fn_.put(enc.addi(enc.sp, enc.sp, -@as(i32, @intCast(frame))));
    }
    if (has_call) fn_.swSp(enc.ra, @intCast(save_base));
    {
        var j: u32 = 0;
        var i: u4 = 0;
        while (i < regalloc.saved_pool.len) : (i += 1) {
            if (sused & (@as(u16, 1) << i) == 0) continue;
            fn_.swSp(@intCast(regalloc.saved_pool[i]), @intCast(save_base + 4 + 4 * j));
            j += 1;
        }
    }

    // Body: blocks in index order.  Lowering creates them in source order, so
    // this matches the x86 backend's layout.
    var bi: u32 = 0;
    while (bi < f.nblocks) : (bi += 1) {
        fn_.cur_blk = bi;
        _ = fn_.blkLabel(bi);
        var ii = f.blocks[bi].first;
        while (ii != ir.NO_INST) {
            const ins = f.insts[ii];
            if (ins.op == .br or ins.op == .brcond) fn_.edgeCopies(bi);
            try emitInst(&fn_, ins);
            ii = ins.next;
        }
    }

    // A function that falls off the end returns whatever a0 holds; give it an
    // epilogue so the bytes are well defined.
    if (!endsWithRet(f)) epilogue(&fn_);

    try fn_.resolve();
    return fn_.changed;
}

/// Position of `pred` in `succ`'s predecessor list, ascending block index:
/// the order `dom.build` and the `phi` inputs use.
fn predIndex(f: *const ir.Function, pred: u32, succ: u32) u8 {
    var idx: u8 = 0;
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
        if (b == pred) return idx;
        idx += 1;
    }
    return idx;
}

fn endsWithRet(f: *const ir.Function) bool {
    if (f.nblocks == 0) return false;
    const last = f.blocks[f.nblocks - 1].last;
    if (last == ir.NO_INST) return false;
    const op = f.insts[last].op;
    return op == .ret or op == .unreach;
}

fn epilogue(fn_: *Fn) void {
    // The frame is about to go away, so a value still sitting in ACC has no
    // slot left to be written to (and nothing can read it after a return).
    fn_.acc_val = ir.NO_VAL;
    fn_.forgetFrame();
    // Restore the callee-saved registers the allocator used, last first, then
    // `ra` (still at `frame-4`).
    {
        const nsaved: u32 = @popCount(fn_.sused);
        var j: u32 = nsaved;
        // Reverse of the prologue's assignment: the last `s` register saved
        // sits at the lowest offset, so walk the pool downwards and let `j`
        // step down with it.
        var i: u4 = regalloc.saved_pool.len;
        while (i > 0) {
            i -= 1;
            if (fn_.sused & (@as(u16, 1) << i) == 0) continue;
            j -= 1;
            fn_.lwSp(@intCast(regalloc.saved_pool[i]), @intCast(fn_.save_base + 4 + 4 * j));
        }
    }
    if (fn_.has_call) fn_.lwSp(enc.ra, @intCast(fn_.save_base));
    if (fn_.frame != 0) fn_.put(enc.addi(enc.sp, enc.sp, @intCast(fn_.frame)));
    fn_.put(enc.ret());
}

/// Drop a deferred store when nothing reads the value afterwards. Set false to
/// keep every store (useful when bisecting a miscompile here).
var dse: bool = true;

/// Global register allocation (`regalloc.zig`). `--no-regalloc` turns it off to
/// A/B a layout against the slot-only model.
pub var regalloc_on: bool = true;

/// Does a compressed (2-byte) instruction write register `r`?
fn cWrites(i: Inst, r: Reg) bool {
    const bits = i.bits;
    const f3: u4 = @truncate((bits >> 13) & 7);
    const rd: Reg = @truncate((bits >> 7) & 0x1f);
    const rdp: Reg = @truncate(((bits >> 2) & 7) + 8);
    switch (bits & 3) {
        0 => switch (f3) {
            0, 2 => return rdp == r, // c.addi4spn, c.lw
            else => return false, // c.sw and reserved
        },
        1 => switch (f3) {
            0, 2, 3 => return rd == r, // c.addi, c.li, c.lui
            4 => return (@as(Reg, @truncate((bits >> 7) & 7)) + 8) == r, // c.misc-alu
            1 => return false, // c.addi16sp / c.jal (writes sp or ra)
            else => return false, // c.j, c.beqz, c.bnez
        },
        2 => switch (f3) {
            0, 2 => return rd == r, // c.slli, c.lwsp
            4 => {
                if (((bits >> 12) & 1) == 0) return rd == r; // c.mv
                return false; // c.jr / c.jalr
            },
            else => return false, // c.swsp, fp loads/stores
        },
        else => return false,
    }
}

/// Is a compressed instruction a control transfer (jump, branch or return)?
fn cControl(i: Inst) bool {
    const bits = i.bits;
    const f3: u4 = @truncate((bits >> 13) & 7);
    return switch (bits & 3) {
        1 => f3 == 1 or f3 >= 5, // c.jal, c.j, c.beqz, c.bnez
        2 => f3 == 4 and ((bits >> 12) & 1) == 1, // c.jr / c.jalr
        else => false,
    };
}

/// A value's constant, when it is an `iconst` (for immediate folding).
fn constOf(fn_: *Fn, v: u32) ?i32 {
    if (v == ir.NO_VAL or v >= fn_.vdef.len) return null;
    const ii = fn_.vdef[v];
    if (ii == ir.NO_INST) return null;
    const ins = fn_.f.insts[ii];
    if (ins.op != .iconst) return null;
    if (ins.ty == .i64 or ins.ty == .f32 or ins.ty == .f64) return null;
    return @truncate(ins.imm);
}

/// Frame offset of an alloca value: the address is just "sp + k", so nothing
/// has to be materialised for it.
fn allocaOff(fn_: *Fn, v: u32) ?i32 {
    if (v == ir.NO_VAL or v >= fn_.vdef.len) return null;
    const ii = fn_.vdef[v];
    if (ii == ir.NO_INST) return null;
    const ins = fn_.f.insts[ii];
    if (ins.op != .alloca) return null;
    return @intCast(fn_.mem_off + 8 * @as(u32, @intCast(ins.imm)));
}

fn fitsDisp(off: i32) bool {
    return off >= -2048 and off <= 2047;
}
/// Frame offset of a value that is only an address into our own frame:
/// `alloca`, or a `gep` with a constant index on top of one. Those accesses
/// can name `sp + k` and skip the address value entirely.
fn frameOff(fn_: *Fn, v: u32) ?i32 {
    return frameOffDepth(fn_, v, 0);
}

fn frameOffDepth(fn_: *Fn, v: u32, depth: u8) ?i32 {
    if (depth > 6 or v == ir.NO_VAL or v >= fn_.vdef.len) return null;
    const ii = fn_.vdef[v];
    if (ii == ir.NO_INST) return null;
    const ins = fn_.f.insts[ii];
    switch (ins.op) {
        .alloca => return @intCast(fn_.mem_off + 8 * @as(u32, @intCast(ins.imm))),
        .gep => {
            const c = constOf(fn_, ins.b) orelse return null;
            const base = frameOffDepth(fn_, ins.a, depth + 1) orelse return null;
            const d = @as(i64, c) * @as(i64, @truncate(ins.imm));
            const total = @as(i64, base) + d;
            if (total < -2048 or total > 2047) return null;
            return @intCast(total);
        },
        else => return null,
    }
}
fn isNullPtr(fn_: *Fn, v: u32) bool {
    if (v == ir.NO_VAL or v >= fn_.vdef.len) return false;
    const ii = fn_.vdef[v];
    if (ii == ir.NO_INST) return false;
    return fn_.f.insts[ii].op == .pzero;
}

/// A `gep base, const, size` whose only reader is a load or a store: the address
/// never has to be built, its byte displacement goes into the memory operand.
/// This is the shape `p->field` and `&a[k]` (constant `k`) take after lowering,
/// and building them as values left an `addi` plus a second load in front of
/// every such access.
const Fold = struct { base: u32, off: i32 };

fn defInstAt(f: *const ir.Function, vdef: []const u32, v: u32) ?ir.Inst {
    if (v == ir.NO_VAL or v >= vdef.len) return null;
    const ii = vdef[v];
    if (ii == ir.NO_INST or ii >= f.ninst) return null;
    return f.insts[ii];
}

/// `iconst` value, as the backend folds it (one instruction, no i64/fp).
fn constAt(f: *const ir.Function, vdef: []const u32, v: u32) ?i32 {
    const ins = defInstAt(f, vdef, v) orelse return null;
    if (ins.op != .iconst) return null;
    if (ins.ty == .i64 or ins.ty == .f32 or ins.ty == .f64) return null;
    return @truncate(ins.imm);
}

/// Is `v` an address into our own frame (`alloca`, or a constant `gep` on top of
/// one)? Those are already folded into `off(sp)` by the emitter; leaving them to
/// that path keeps the frame-pointer arithmetic out of this analysis.
fn isFrameAddr(f: *const ir.Function, vdef: []const u32, v: u32, depth: u32) bool {
    if (depth > 4) return false;
    const ins = defInstAt(f, vdef, v) orelse return false;
    return switch (ins.op) {
        .alloca => true,
        .gep => isFrameAddr(f, vdef, ins.a, depth + 1),
        else => false,
    };
}

fn foldMap(alloc: std.mem.Allocator, f: *const ir.Function) ![]?Fold {
    const nv = if (f.nvals == 0) 1 else f.nvals;
    const out = try alloc.alloc(?Fold, nv);
    @memset(out, null);
    const vdef = try alloc.alloc(u32, nv);
    defer alloc.free(vdef);
    @memset(vdef, ir.NO_INST);
    for (f.insts[0..f.ninst], 0..) |ins, ii| {
        if (ins.dst != ir.NO_VAL and ins.dst < nv) vdef[ins.dst] = @intCast(ii);
    }
    const uses = try alloc.alloc(u32, nv);
    defer alloc.free(uses);
    @memset(uses, 0);
    // `addr_only[v]`: every reader of `v` takes it as the address of a load or a
    // store. Anything else (an operand, a phi input, a stored value) disqualifies
    // it, because then the address has to exist as a value after all.
    const addr_only = try alloc.alloc(bool, nv);
    defer alloc.free(addr_only);
    @memset(addr_only, true);

    for (f.insts[0..f.ninst]) |ins| {
        const addr_use = ins.op == .load or ins.op == .store;
        if (ins.a != ir.NO_VAL and ins.a < nv) {
            uses[ins.a] += 1;
            if (!addr_use) addr_only[ins.a] = false;
        }
        if (ins.b != ir.NO_VAL and ins.b < nv) {
            uses[ins.b] += 1;
            addr_only[ins.b] = false;
        }
        var k: u32 = 0;
        while (k < ins.nargs) : (k += 1) {
            const v = ins.args[k];
            if (v == ir.NO_VAL or v >= nv) continue;
            uses[v] += 1;
            addr_only[v] = false;
        }
    }

    for (f.insts[0..f.ninst]) |ins| {
        if (ins.op != .gep) continue;
        const d = ins.dst;
        if (d == ir.NO_VAL or d >= nv) continue;
        if (uses[d] != 1 or !addr_only[d]) continue;
        const c = constAt(f, vdef, ins.b) orelse continue;
        if (isFrameAddr(f, vdef, ins.a, 0)) continue;
        const off = @as(i64, c) * @as(i64, @truncate(ins.imm));
        if (off < -2048 or off > 2047) continue;
        out[d] = .{ .base = ins.a, .off = @intCast(off) };
    }
    return out;
}

/// Word accesses go through the compressed forms when the displacement allows
/// it (`c.lwsp`/`c.swsp` for `sp`, `c.lw`/`c.sw` for x8-x15).  Byte and half
/// accesses have no compressed encoding in RV32C, so they stay 32-bit.
fn ldTo(dst: Reg, base: Reg, off: i32, kind: enc.Load) Inst {
    if (kind == .lw) return enc.lwTo(dst, base, off);
    return enc.load(dst, base, off, kind);
}

fn stTo(rs2: Reg, base: Reg, off: i32, kind: enc.Store) Inst {
    if (kind == .sw) return enc.swTo(rs2, base, off);
    return enc.store(rs2, base, off, kind);
}

/// The R-type form of a binary op: `rd = x <op> y`.
fn binopEnc(op: ir.Op, rd: Reg, x: Reg, y: Reg) Inst {
    return switch (op) {
        .add => enc.add(rd, x, y),
        .sub => enc.sub(rd, x, y),
        .mul => enc.mul(rd, x, y),
        .b_and => enc.bitAnd(rd, x, y),
        .b_or => enc.bitOr(rd, x, y),
        .b_xor => enc.xor(rd, x, y),
        .shl => enc.sll(rd, x, y),
        .ashr => enc.sra(rd, x, y),
        .lshr => enc.srl(rd, x, y),
        .sdiv => enc.div(rd, x, y),
        .srem => enc.rem(rd, x, y),
        .udiv => enc.divu(rd, x, y),
        .urem => enc.remu(rd, x, y),
        else => unreachable,
    };
}

fn widthOf(t: ir.Type) u8 {
    return switch (t) {
        .i1, .i8 => 1,
        .i16 => 2,
        .i32, .ptr => 4,
        else => 0,
    };
}

fn emitInst(fn_: *Fn, ins: ir.Inst) BuildError!void {
    const b = fn_.b;
    // Everything in the 32-bit backend addresses one XLEN-sized slot per value;
    // 64-bit values need a pair of slots and dedicated lowering, so reject them
    // loudly instead of computing on a truncated half.
    if (ins.ty == .i64 or ins.src_ty == .i64) {
        return b.fail("{s} of type i64 is not supported yet (in function {s})", .{ @tagName(ins.op), fn_.f.name });
    }
    switch (ins.op) {
        .phi => {
            // Nothing to emit: the value already sits in its home or slot,
            // written by the predecessor edges (`edgeCopies`).
        },
        .iconst => {
            if (ins.ty == .i64) return b.fail("iconst i64 is not supported yet", .{});
            // No slot, no instruction: load rebuilds it where it is used.
        },
        .fconst, .fadd, .fsub, .fmul, .fdiv, .fneg, .fabs, .fsqrt, .ffloor, .fceil, .feq, .fne, .flt, .fle, .fgt, .fge, .sitofp, .uitofp, .fptosi, .fptoui, .fpext, .fptrunc => return b.fail("floating point is not supported yet", .{}),

        .arg => {
            const i: u32 = @intCast(ins.imm);
            if (i < 8) {
                fn_.store(ins.dst, @intCast(10 + i));
            } else {
                // Incoming stack argument, right above our frame.
                fn_.lwSp(ACC, @intCast(fn_.frame + 4 * (i - 8)));
                fn_.store(ins.dst, ACC);
            }
        },
        .alloca => {
            // The address is `sp + off`, which every consumer can fold into an
            // `off(sp)` operand, so nothing is emitted until a reader asks for
            // the register itself. Far offsets would cost `li`+`add` on every
            // rebuild, so they keep the old behaviour (one materialisation, one
            // slot).
            const off: i32 = @intCast(fn_.mem_off + 8 * @as(u32, @intCast(ins.imm)));
            if (fitsDisp(off)) {
                fn_.setFrame(ins.dst, off);
            } else {
                fn_.addSp(ACC, off);
                fn_.store(ins.dst, ACC);
            }
        },
        .gaddr => {
            const loc = b.locate(@intCast(ins.imm)) orelse return b.fail("global address outside the blob", .{});
            try hiLo(fn_, loc.seg.name, @intCast(loc.add));
            fn_.store(ins.dst, ACC);
        },
        .gsym => {
            try hiLo(fn_, b.prog.exts[@intCast(ins.imm)], 0);
            fn_.store(ins.dst, ACC);
        },
        .faddr => {
            try hiLo(fn_, b.prog.funcs[@intCast(ins.imm)].name, 0);
            fn_.store(ins.dst, ACC);
        },
        .pzero => {
            // Null: same as a constant, rebuilt at each use.
        },
        .psub => {
            if (ins.imm == 0) return b.fail("psub with element size 0", .{});
            fn_.load(ACC, ins.a);
            fn_.load(R1, ins.b);
            fn_.put(enc.sub(ACC, ACC, R1));
            if (ins.imm != 1) {
                fn_.li(R1, @intCast(ins.imm));
                fn_.put(enc.div(ACC, ACC, R1));
            }
            fn_.store(ins.dst, ACC);
        },
        .gep => {
            // The address only feeds one load/store: `foldMap` moved its
            // displacement into that operand, so nothing has to exist here.
            if (fn_.foldOf(ins.dst) != null) return;
            // `&frame[k]` with a constant index is just another frame address.
            if (frameOff(fn_, ins.a)) |base| {
                if (constOf(fn_, ins.b)) |c| {
                    const total = @as(i64, base) + @as(i64, c) * @as(i64, @truncate(ins.imm));
                    if (total >= -2048 and total <= 2047) {
                        fn_.setFrame(ins.dst, @intCast(total));
                        return;
                    }
                }
            }
            fn_.load(ACC, ins.a);
            if (constOf(fn_, ins.b)) |c| {
                const off = c * @as(i32, @truncate(ins.imm));
                if (off >= -2048 and off <= 2047) {
                    fn_.put(enc.addi(ACC, ACC, off));
                } else {
                    fn_.li(R1, off);
                    fn_.put(enc.add(ACC, ACC, R1));
                }
            } else {
                fn_.load(R1, ins.b);
                if (ins.imm != 1) {
                    fn_.li(TMP, @intCast(ins.imm));
                    fn_.put(enc.mul(R1, R1, TMP));
                }
                fn_.put(enc.add(ACC, ACC, R1));
            }
            fn_.store(ins.dst, ACC);
        },
        .load => {
            const mem_ty = if (ins.src_ty != .void) ins.src_ty else ins.ty;
            const uns = (ins.flags & 1) != 0;
            const kind: enc.Load = switch (mem_ty) {
                .i1, .i8 => if (uns or mem_ty == .i1) .lbu else .lb,
                .i16 => if (uns) .lhu else .lh,
                .i32, .ptr => .lw,
                else => return b.fail("load of type {s} is not supported yet", .{@tagName(mem_ty)}),
            };
            const rd = fn_.defReg(ins.dst);
            if (frameOff(fn_, ins.a)) |off| {
                if (fitsDisp(off)) {
                    fn_.put(ldTo(rd, enc.sp, off, kind));
                    fn_.store(ins.dst, rd);
                    return;
                }
            }
            if (fn_.foldOf(ins.a)) |fo| {
                const base = fn_.readReg(fo.base, R0);
                fn_.put(ldTo(rd, base, fo.off, kind));
                fn_.store(ins.dst, rd);
                return;
            }
            const base = fn_.readReg(ins.a, R0);
            fn_.put(ldTo(rd, base, 0, kind));
            fn_.store(ins.dst, rd);
        },
        .store => {
            const w = widthOf(ins.ty);
            if (frameOff(fn_, ins.a)) |off| {
                if (fitsDisp(off)) {
                    if (constOf(fn_, ins.b)) |c| {
                        if (w == 4 and c == 0) {
                            fn_.put(enc.swTo(enc.zero, enc.sp, off));
                            return;
                        }
                        fn_.li(TMP, c);
                        fn_.put(stTo(TMP, enc.sp, off, swKind(w)));
                    } else {
                        const val = fn_.readReg(ins.b, R1);
                        fn_.put(stTo(val, enc.sp, off, swKind(w)));
                    }
                    return;
                }
            }
            const fo = fn_.foldOf(ins.a);
            const base = if (fo) |x| fn_.readReg(x.base, R0) else fn_.readReg(ins.a, R0);
            const off: i32 = if (fo) |x| x.off else 0;
            if (constOf(fn_, ins.b)) |c| {
                if (w == 4 and c == 0) {
                    fn_.put(enc.swTo(enc.zero, base, off));
                    return;
                }
                fn_.li(TMP, c);
                fn_.put(stTo(TMP, base, off, swKind(w)));
            } else {
                const val = fn_.readReg(ins.b, R1);
                fn_.put(stTo(val, base, off, swKind(w)));
            }
        },
        .memcpy => {
            const n: u32 = @intCast(ins.imm);
            if (n == 0) return;
            // Byte-wise inline copy for tiny objects, otherwise the libc call.
            if (n <= 4) {
                fn_.load(R0, ins.b);
                fn_.load(R1, ins.a);
                var k: u32 = 0;
                while (k < n) : (k += 1) {
                    fn_.put(enc.load(ACC, R0, @intCast(k), .lbu));
                    fn_.put(enc.store(ACC, R1, @intCast(k), .sb));
                }
                return;
            }
            fn_.load(enc.a0, ins.a);
            fn_.load(enc.a1, ins.b);
            fn_.li(enc.a2, @intCast(n));
            try emitCallSym(fn_, "memcpy", ir.NO_VAL);
        },

        .add, .sub, .mul, .b_and, .b_or, .b_xor, .shl, .ashr, .lshr, .sdiv, .srem, .udiv, .urem => {
            // Destination and operands come from the allocator: `rd` is the
            // value's home (or ACC), and a read usually needs no code at all
            // because the consumer takes the home register as `rs1`/`rs2`.
            const rd = fn_.defReg(ins.dst);
            const l = constOf(fn_, ins.a);
            const rv = constOf(fn_, ins.b);
            // Immediate forms: addi / andi / ori / xori / slli / srli / srai.
            if (rv) |r| {
            if (r >= -2048 and r <= 2047) switch (ins.op) {
                .add => {
                    const ra = fn_.readReg(ins.a, ACC);
                    fn_.put(enc.addi(rd, ra, r));
                    fn_.store(ins.dst, rd);
                    return;
                },
                .b_and => {
                    const ra = fn_.readReg(ins.a, ACC);
                    fn_.put(enc.andi(rd, ra, r));
                    fn_.store(ins.dst, rd);
                    return;
                },
                .b_or => {
                    const ra = fn_.readReg(ins.a, ACC);
                    fn_.put(enc.ori(rd, ra, r));
                    fn_.store(ins.dst, rd);
                    return;
                },
                .b_xor => {
                    const ra = fn_.readReg(ins.a, ACC);
                    fn_.put(enc.xori(rd, ra, r));
                    fn_.store(ins.dst, rd);
                    return;
                },
                else => {},
            };
            if (r >= 0 and r < 32) switch (ins.op) {
                .shl => {
                    const ra = fn_.readReg(ins.a, ACC);
                    fn_.put(enc.slli(rd, ra, @intCast(r)));
                    fn_.store(ins.dst, rd);
                    return;
                },
                .lshr => {
                    const ra = fn_.readReg(ins.a, ACC);
                    fn_.put(enc.srli(rd, ra, @intCast(r)));
                    fn_.store(ins.dst, rd);
                    return;
                },
                .ashr => {
                    const ra = fn_.readReg(ins.a, ACC);
                    fn_.put(enc.srai(rd, ra, @intCast(r)));
                    fn_.store(ins.dst, rd);
                    return;
                },
                else => {},
            };
            }
            if (l) |lv| {
            if (lv == 0 and (ins.op == .add or ins.op == .b_or or ins.op == .b_xor)) {
                // x + 0 / x | 0 / x ^ 0.
                const rb = fn_.readReg(ins.b, rd);
                if (rb != rd) fn_.put(enc.mv(rd, rb));
                fn_.store(ins.dst, rd);
                return;
            }
            }
            const b_reg = fn_.regOf(ins.b);
            // Never fetch into ACC while it still holds the other operand.
            const ra = fn_.readReg(ins.a, if (b_reg != null and b_reg.? == ACC) R1 else ACC);
            const rb = fn_.readReg(ins.b, if (ra == ACC) R1 else ACC);
            fn_.put(binopEnc(ins.op, rd, ra, rb));
            fn_.store(ins.dst, rd);
        },
        .neg => {
            const rd = fn_.defReg(ins.dst);
            const ra = fn_.readReg(ins.a, ACC);
            fn_.put(enc.sub(rd, enc.zero, ra));
            fn_.store(ins.dst, rd);
        },
        .bnot => {
            const rd = fn_.defReg(ins.dst);
            const ra = fn_.readReg(ins.a, ACC);
            fn_.put(enc.xori(rd, ra, -1));
            fn_.store(ins.dst, rd);
        },
        .not => {
            const rd = fn_.defReg(ins.dst);
            const ra = fn_.readReg(ins.a, ACC);
            fn_.put(enc.xori(rd, ra, 1));
            fn_.store(ins.dst, rd);
        },
        .zext => {
            const rd = fn_.defReg(ins.dst);
            const ra = fn_.readReg(ins.a, ACC);
            fn_.put(enc.andi(rd, ra, 1));
            fn_.store(ins.dst, rd);
        },
        .ext => {
            const bits: u32 = @intCast(ins.imm);
            const uns = (ins.flags & 1) != 0;
            const rd = fn_.defReg(ins.dst);
            const ra = fn_.readReg(ins.a, rd);
            switch (bits) {
                1 => fn_.put(enc.andi(rd, ra, 1)),
                8, 16 => {
                    const sh: u5 = @intCast(32 - bits);
                    if (uns) {
                        fn_.put(enc.slli(rd, ra, sh));
                        fn_.put(enc.srli(rd, rd, sh));
                    } else {
                        fn_.put(enc.slli(rd, ra, sh));
                        fn_.put(enc.srai(rd, rd, sh));
                    }
                },
                32, 64 => {},
                else => return b.fail("ext to {d} bits is not supported", .{bits}),
            }
            fn_.store(ins.dst, rd);
        },
        .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge,
        .peq, .pne, .plt, .ple, .pgt, .pge => {
            const rd = fn_.defReg(ins.dst);
            const b_reg = fn_.regOf(ins.b);
            const ra = fn_.readReg(ins.a, if (b_reg != null and b_reg.? == ACC) R1 else ACC);
            const rb = fn_.readReg(ins.b, if (ra == ACC) R1 else ACC);
            const op = ins.op;
            const signed = signedCmp(op);
            if (op == .eq or op == .ne or op == .peq or op == .pne) {
                fn_.put(enc.xor(rd, ra, rb));
                if (op == .eq or op == .peq) {
                    fn_.put(enc.sltiu(rd, rd, 1));
                } else {
                    fn_.put(enc.sltu(rd, enc.zero, rd));
                }
            } else {
                // a < b -> slt(a,b); a > b -> slt(b,a); a <= b -> !slt(b,a);
                // a >= b -> !slt(a,b).
                const shape = cmpShape(op);
                if (shape.swap) {
                    if (signed) fn_.put(enc.slt(rd, rb, ra)) else fn_.put(enc.sltu(rd, rb, ra));
                } else {
                    if (signed) fn_.put(enc.slt(rd, ra, rb)) else fn_.put(enc.sltu(rd, ra, rb));
                }
                if (shape.invert) fn_.put(enc.xori(rd, rd, 1));
            }
            fn_.store(ins.dst, rd);
        },
        .br => {
            // Falling into the next block costs nothing: do not emit the jump.
            // The next block's label flushes ACC for us (`blkLabel`), so the
            // state at the boundary is exactly the same.
            const fall = ins.target == fn_.cur_blk + 1 and ins.target < fn_.f.nblocks;
            if (!fall) {
                fn_.flushAcc();
                const off: u32 = fn_.pos();
                const s: u32 = fn_.site;
                _ = fn_.nextMode();
                fn_.put(enc.jal(enc.zero, 0));
                fn_.fixup(off, ins.target, .two_reg, .beq, 0, 0, s);
                fn_.fixes.items[fn_.fixes.items.len - 1].jump = true;
            }
        },
        .brcond => {
            // Branch straight off the value's home register when it has one:
            // no `lw`/`mv` and no ACC copy at all (`bnez s2, ...`).
            const rc = fn_.readReg(ins.a, ACC);
            // Blocks are emitted in index order, so the fall-through block is
            // `cur_blk + 1`: branch on whichever target is not that one.
            const next_blk = fn_.cur_blk + 1;
            // `jumpTo` = the block that needs an unconditional jump. In the
            // short form the conditional branch skips straight to it; in the
            // long form it branches over a `jal` instead.
            const jump_blk: u32 = if (ins.target == next_blk) ins.target2 else ins.target;
            const cond: enc.Cond = if (ins.target == next_blk) .beq else .bne;
            const s: u32 = fn_.site;
            if (fn_.nextMode() == 0) {
                fn_.flushAcc();
                const off: u32 = fn_.pos();
                fn_.put(enc.branch(cond, rc, enc.zero, 0));
                fn_.fixup(off, jump_blk, .zero_test, cond, rc, 0, s);
            } else {
                // `b<inverted> .+8` then `jal x0, target`: the conditional part
                // is fully resolved here, only the jal needs patching.
                const inv: enc.Cond = switch (cond) {
                    .beq => .bne,
                    .bne => .beq,
                    else => unreachable,
                };
                fn_.put(enc.branch(inv, rc, enc.zero, 8));
                const o2: u32 = fn_.pos();
                fn_.put(enc.jal(enc.zero, 0));
                fn_.fixup(o2, jump_blk, .two_reg, .beq, 0, 0, s);
                fn_.fixes.items[fn_.fixes.items.len - 1].jump = true;
            }
            if (ins.target != next_blk and ins.target2 != next_blk) {
                fn_.flushAcc();
                const o3: u32 = fn_.pos();
                const s3: u32 = fn_.site;
                _ = fn_.nextMode();
                fn_.put(enc.jal(enc.zero, 0));
                fn_.fixup(o3, ins.target2, .two_reg, .beq, 0, 0, s3);
                fn_.fixes.items[fn_.fixes.items.len - 1].jump = true;
            }
        },
        .ret => {
            if (ins.a != ir.NO_VAL and ins.ty != .void) {
                fn_.load(ACC, ins.a);
            }
            epilogue(fn_);
        },
        .unreach => fn_.put(enc.ebreak),

        .call => {
            const callee = b.prog.funcs[@intCast(ins.imm)];
            const nargs: u32 = ins.nargs;
            var i: u32 = 0;
            while (i < nargs) : (i += 1) {
                const v = ins.args[i];
                if (i < 8) {
                    fn_.load(@intCast(10 + i), v);
                } else {
                    fn_.load(ACC, v);
                    fn_.swSp(ACC, @intCast(4 * (i - 8)));
                }
            }
            try emitCallSym(fn_, callee.name, ins.dst);
        },
        .call_ind => {
            const nargs: u32 = ins.nargs;
            var i: u32 = 0;
            while (i < nargs) : (i += 1) {
                const v = ins.args[i];
                if (i < 8) {
                    fn_.load(@intCast(10 + i), v);
                } else {
                    fn_.load(ACC, v);
                    fn_.swSp(ACC, @intCast(4 * (i - 8)));
                }
            }
            fn_.load(TMP2, ins.a);
            fn_.put(enc.jalr(enc.ra, TMP2, 0));
            if (ins.dst != ir.NO_VAL) fn_.store(ins.dst, ACC);
        },
        .printf => {
            if (ins.imm != 0) return b.fail("printf with 64-bit arguments is not supported yet", .{});
            const nargs: u32 = 1 + @as(u32, ins.nargs);
            fn_.load(enc.a0, ins.a);
            var i: u32 = 0;
            while (i < ins.nargs) : (i += 1) {
                const v = ins.args[i];
                const slot = i + 1;
                if (slot < 8) {
                    fn_.load(@intCast(10 + slot), v);
                } else {
                    fn_.load(ACC, v);
                    fn_.swSp(ACC, @intCast(4 * (slot - 8)));
                }
            }
            _ = nargs;
            try emitCallSym(fn_, "printf", ins.dst);
        },
        .sprintf => {
            if (ins.imm != 0) return b.fail("sprintf with 64-bit arguments is not supported yet", .{});
            fn_.load(enc.a0, ins.a);
            fn_.load(enc.a1, ins.b);
            var i: u32 = 0;
            while (i < ins.nargs) : (i += 1) {
                const v = ins.args[i];
                const slot = i + 2;
                if (slot < 8) {
                    fn_.load(@intCast(10 + slot), v);
                } else {
                    fn_.load(ACC, v);
                    fn_.swSp(ACC, @intCast(4 * (slot - 8)));
                }
            }
            try emitCallSym(fn_, "sprintf", ins.dst);
        },
        .puts, .putchar => {
            fn_.load(enc.a0, ins.a);
            // TinyOS: `puts` returns void, `putchar` returns int.
            try emitCallSym(fn_, if (ins.op == .puts) "puts" else "putchar", ins.dst);
        },
        .libcall => {
            const f = @as(ir.LibFn, @enumFromInt(ins.imm));
            var i: u32 = 0;
            while (i < ins.nargs) : (i += 1) {
                const v = ins.args[i];
                if (i < 8) {
                    fn_.load(@intCast(10 + i), v);
                } else {
                    fn_.load(ACC, v);
                    fn_.swSp(ACC, @intCast(4 * (i - 8)));
                }
            }
            try emitCallSym(fn_, ir.libFnName(f), ins.dst);
        },
        .va_start, .va_arg => return b.fail("varargs helpers are not supported yet", .{}),
    }
}

fn swKind(w: u8) enc.Store {
    return switch (w) {
        1 => .sb,
        2 => .sh,
        else => .sw,
    };
}

fn signedCmp(op: ir.Op) bool {
    return switch (op) {
        .slt, .sle, .sgt, .sge, .plt, .ple, .pgt, .pge => true,
        else => false,
    };
}

fn isLess(op: ir.Op) bool {
    return switch (op) {
        .slt, .ult, .plt => true,
        else => false,
    };
}

fn isGreater(op: ir.Op) bool {
    return switch (op) {
        .sgt, .ugt, .pgt => true,
        else => false,
    };
}

fn isOrEqual(op: ir.Op) bool {
    return switch (op) {
        .sle, .sge, .ule, .uge, .ple, .pge => true,
        else => false,
    };
}

/// How an ordered comparison maps onto `slt`: operands swapped, result
/// inverted (RISC-V has no `sle`/`sge` instruction).
fn cmpShape(op: ir.Op) struct { swap: bool, invert: bool } {
    return switch (op) {
        .slt, .ult, .plt => .{ .swap = false, .invert = false },
        .sgt, .ugt, .pgt => .{ .swap = true, .invert = false },
        .sle, .ule, .ple => .{ .swap = true, .invert = true },
        .sge, .uge, .pge => .{ .swap = false, .invert = true },
        else => .{ .swap = false, .invert = false },
    };
}

/// `a0 = sym + addend`, as a `lui`/`addi` pair with two relocations.  Both
/// words are 4 bytes on purpose: a placeholder must be the same size as the
/// final instruction, so the compressed `li` shortcut cannot be used here.
fn hiLo(fn_: *Fn, sym: []const u8, addend: i32) BuildError!void {
    const b = fn_.b;
    fn_.put(enc.lui(ACC, 0));
    b.relocs.append(b.alloc, .{ .sec = elf32.SEC_TEXT, .off = fn_.pos() - 4, .kind = .hi20, .sym = sym, .addend = addend }) catch return error.OutOfMemory;
    fn_.put(enc.addi(ACC, ACC, 0));
    b.relocs.append(b.alloc, .{ .sec = elf32.SEC_TEXT, .off = fn_.pos() - 4, .kind = .lo12_i, .sym = sym, .addend = addend }) catch return error.OutOfMemory;
}

fn emitCallSym(fn_: *Fn, sym: []const u8, dst: u32) BuildError!void {
    const b = fn_.b;
    fn_.flushAcc();
    const off: u32 = fn_.pos();
    fn_.put(enc.jal(enc.ra, 0));
    b.relocs.append(b.alloc, .{ .sec = elf32.SEC_TEXT, .off = off, .kind = .jal, .sym = sym }) catch return error.OutOfMemory;
    if (dst != ir.NO_VAL) fn_.store(dst, ACC);
}

// -------------------------------------------------------------------- ELF

fn segShndx(s: Builder.Seg) u16 {
    if (s.bss) return elf32.SEC_BSS;
    if (s.ro) return elf32.SEC_RODATA;
    return elf32.SEC_DATA;
}

fn writeElf(alloc: std.mem.Allocator, name: []const u8, b: *Builder) BuildError![]u8 {
    var syms = std.ArrayListUnmanaged(elf32.Sym).empty;
    defer syms.deinit(alloc);
    var names = std.ArrayListUnmanaged([]const u8).empty;
    defer names.deinit(alloc);

    // Locals first (the ELF writer emits local symbols before global ones and
    // relocation indices assume exactly that order).
    for (b.segs.items) |s| {
        try syms.append(alloc, .{ .name = s.name, .value = s.off, .size = s.len, .typ = .object, .bind = .local, .shndx = segShndx(s) });
        try names.append(alloc, s.name);
    }
    for (b.funcs.items) |f| {
        if (!f.local) continue;
        try syms.append(alloc, .{ .name = f.name, .value = f.off, .size = f.size, .typ = .func, .bind = .local, .shndx = elf32.SEC_TEXT });
        try names.append(alloc, f.name);
    }
    for (b.gsyms.items) |g| {
        const loc = b.locate(g.off) orelse return b.fail("global symbol outside the blob", .{});
        try syms.append(alloc, .{ .name = g.name, .value = loc.seg.off + loc.add, .size = 0, .typ = .object, .bind = .global, .shndx = segShndx(loc.seg.*) });
        try names.append(alloc, g.name);
    }
    for (b.funcs.items) |f| {
        if (f.local) continue;
        try syms.append(alloc, .{ .name = f.name, .value = f.off, .size = f.size, .typ = .func, .bind = .global, .shndx = elf32.SEC_TEXT });
        try names.append(alloc, f.name);
    }

    // Undefined symbols referenced by relocations.
    for (b.relocs.items) |r| {
        var found = false;
        for (names.items) |n| {
            if (std.mem.eql(u8, n, r.sym)) {
                found = true;
                break;
            }
        }
        if (found) continue;
        try syms.append(alloc, .{ .name = r.sym, .value = 0, .typ = .notype, .bind = .global, .shndx = 0 });
        try names.append(alloc, r.sym);
    }

    var relocs = std.ArrayListUnmanaged(elf32.Reloc).empty;
    defer relocs.deinit(alloc);
    for (b.relocs.items) |r| {
        var idx: u32 = 0;
        var hit = false;
        for (names.items, 0..) |n, i| {
            if (std.mem.eql(u8, n, r.sym)) {
                idx = @intCast(i);
                hit = true;
                break;
            }
        }
        if (!hit) return error.Unsupported;
        try relocs.append(alloc, .{ .sec = r.sec, .off = r.off, .kind = r.kind, .sym = idx, .addend = r.addend });
    }

    return elf32.write(alloc, name, .{
        .text = b.code.items,
        .rodata = b.rodata.items,
        .data = b.data.items,
        .bss_size = b.bss_size,
        .syms = syms.items,
        .relocs = relocs.items,
    });
}

pub fn errText(b: *const Builder) []const u8 {
    return b.err orelse "";
}



