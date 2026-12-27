//! Peephole pass over the emitted GAS-Intel text.
//!
//! `x64.zig` gives every SSA value its own frame slot and every use reloads it,
//! and it reaches every C local through a pointer that is itself a value, so the
//! naive stream is full of
//!
//!     mov dword ptr [rbp - 40], eax      ; def
//!     ...                                ; other work, eax untouched
//!     mov eax, dword ptr [rbp - 40]      ; use  -> reloads what eax already has
//!
//!     lea rax, [rsp + 192]               ; address of local `i`
//!     mov qword ptr [rbp - 8], rax       ; ... parked in a value slot
//!     mov rax, qword ptr [rbp - 8]       ; and fetched again for every access
//!     mov eax, dword ptr [rax]
//!
//! Inside one basic block the slot of a value is written exactly once (SSA) and
//! the register still holds it, so the reload can be dropped (or turned into a
//! register move when it targets a different register).  Keeping the value in
//! the register also removes a store-forwarding round trip from the critical
//! path of tight loops.
//!
//! Three rules, all block-local:
//!   1. drop     `mov r, [slot]` when `r` already holds that slot's value
//!   2. move     `mov r, [slot]` -> `mov r2, r` when another register holds it
//!   3. fold     frame addresses: a pointer that is known to be `rbp + k` is
//!               addressed directly, and an immediate parked in a slot is
//!               folded into the instruction that consumes it
//!
//! The pass is deliberately conservative: any instruction it does not fully
//! understand, any label, and any branch clears the whole cache.

const std = @import("std");

/// Set from the CLI (`--no-peep`) or a build-time experiment to A/B the pass.
pub var disabled: bool = false;
/// Debug switches: turn individual rules off to bisect a miscompile.  `fold`
pub var no_drop: bool = false;
pub var no_move: bool = false;
pub var no_fold: bool = false;
/// Turn dead-store elimination off (A/B and bisecting).
pub var no_dse: bool = false;
/// Drop the `lea` that published a dropped alloca store.  Off by default: it is
/// three instructions per loop-body local (b_sw −1.8%, b_swp −0.5%) but it also
/// shifts every following byte, and on the branch-dense b_fn that placement
/// change costs 2.3% (results.md 8.44).  Opt in with `--peep-dse-lea`.
pub var dse_lea_on: bool = false;
/// Keep the `lea` that produced a dropped alloca store (`--peep-no-dse-lea`).
pub var no_dse_lea: bool = true;
/// Dead/redundant `mov` elimination.  Off by default: it is worth 2.6% on
/// b_fib, but deleting those instructions moves the tiny benchmark loops by a
/// few bytes and re-rolls the placement lottery (b_loop +98%, b_loopv +30% at
/// the landing that follows it).  Opt in with `--peep-dead-mov`.
pub var dead_mov_on: bool = false;
/// Turn the setcc/branch fold off.
pub var no_branch: bool = false;
/// Print per-function slot facts to stderr (`--peep-trace`).
pub var trace: bool = false;
/// Fold only the first N functions of the file (-1: all). For bisecting.
pub var fold_max: i64 = -1;

const MAX_SLOT = 8192;
/// "no frame address known" marker for the register table.
const NO_FA: i64 = 1 << 62;

const REG_NAMES = [_][]const u8{
    "rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
    "r8",  "r9",  "r10", "r11", "r12", "r13", "r14", "r15",
};

const Kind = enum(u8) { none, reg, imm, faddr };

const Buf = struct {
    data: []u8,
    alloc: std.mem.Allocator,
    len: usize = 0,

    fn init(alloc: std.mem.Allocator, cap: usize) Buf {
        const d = alloc.alloc(u8, cap) catch alloc.alloc(u8, 16) catch unreachable;
        return .{ .data = d, .alloc = alloc };
    }

    fn put(self: *Buf, s: []const u8) void {
        while (self.len + s.len > self.data.len) {
            const nc = if (self.data.len == 0) 4096 else self.data.len * 2;
            const nd = self.alloc.alloc(u8, nc) catch return;
            @memcpy(nd[0..self.len], self.data[0..self.len]);
            self.data = nd;
        }
        @memcpy(self.data[self.len .. self.len + s.len], s);
        self.len += s.len;
    }

    fn putChar(self: *Buf, c: u8) void {
        var one = [1]u8{c};
        self.put(one[0..1]);
    }

    fn putInt(self: *Buf, v: i64) void {
        var buf: [24]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch return;
        self.put(s);
    }

    fn slice(self: *const Buf) []const u8 {
        return self.data[0..self.len];
    }
};

/// Physical register id for a GP register token, plus its width in bits.
/// Returns null for anything that is not a plain GP register (xmm, rip, ...).
const RegInfo = struct { id: u8, bits: u8 };

fn regInfo(tok: []const u8) ?RegInfo {
    if (tok.len == 0) return null;
    // 64-bit names
    for (REG_NAMES, 0..) |n, i| {
        if (std.mem.eql(u8, tok, n)) return .{ .id = @intCast(i), .bits = 64 };
    }
    // r8d, r9d, r10d, ... r15d
    if (tok.len >= 3 and tok[0] == 'r' and tok[tok.len - 1] == 'd') {
        const num = std.fmt.parseInt(u8, tok[1 .. tok.len - 1], 10) catch return null;
        if (num >= 8 and num <= 15) return .{ .id = @intCast(num), .bits = 32 };
        return null;
    }
    // 32-bit classic names: eax, ecx, ...
    if (tok.len == 3 and tok[0] == 'e') {
        const low = [_][]const u8{ "ax", "cx", "dx", "bx", "sp", "bp", "si", "di" };
        for (low, 0..) |n, i| {
            if (std.mem.eql(u8, tok[1..], n)) return .{ .id = @intCast(i), .bits = 32 };
        }
        return null;
    }
    // 8/16-bit partial registers still alias the full register: report the id
    // with the narrow width so callers invalidate instead of caching.
    const narrow = [_][]const u8{ "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil" };
    for (narrow, 0..) |n, i| {
        if (std.mem.eql(u8, tok, n)) return .{ .id = @intCast(i), .bits = 8 };
    }
    const wide = [_][]const u8{ "ax", "cx", "dx", "bx", "sp", "bp", "si", "di" };
    for (wide, 0..) |n, i| {
        if (std.mem.eql(u8, tok, n)) return .{ .id = @intCast(i), .bits = 16 };
    }
    return null;
}

fn regName(id: u8, bits: u8) []const u8 {    if (bits == 64) return REG_NAMES[id];
    return switch (id) {
        0 => "eax",
        1 => "ecx",
        2 => "edx",
        3 => "ebx",
        4 => "esp",
        5 => "ebp",
        6 => "esi",
        7 => "edi",
        else => switch (id) {
            8 => "r8d",
            9 => "r9d",
            10 => "r10d",
            11 => "r11d",
            12 => "r12d",
            13 => "r13d",
            14 => "r14d",
            15 => "r15d",
            else => "eax",
        },
    };
}

fn regName8(id: u8) []const u8 {
    const low = [_][]const u8{ "al", "cl", "dl", "bl", "spl", "bpl", "sil", "dil" };
    if (id < 8) return low[id];
    return switch (id) {
        8 => "r8b",
        9 => "r9b",
        10 => "r10b",
        11 => "r11b",
        12 => "r12b",
        13 => "r13b",
        14 => "r14b",
        15 => "r15b",
        else => "",
    };
}

/// `[rbp - 40]` -> 40. Only the exact spelling this backend emits is accepted.
fn frameSlot(s: []const u8) ?u32 {
    const prefix = "[rbp - ";
    if (!std.mem.startsWith(u8, s, prefix)) return null;
    const rest = s[prefix.len..];
    const rb = std.mem.indexOfScalar(u8, rest, ']') orelse return null;
    const n = std.fmt.parseInt(u32, rest[0..rb], 10) catch return null;
    return n;
}

/// RBP-relative offset of a memory operand: `[rbp - 40]` -> -40, and
/// `[rsp + 192]` -> -(frame_size - 192) once the prologue's `sub rsp, N` is known.
/// That second form is how `.alloca` names a local, and during one function rsp
/// does not move, so the two spellings denote the same address.
fn memOffset(tok: []const u8, frame_size: i64) ?i64 {
    var s = tok;
    const sizes = [_][]const u8{ "byte ptr ", "word ptr ", "dword ptr ", "qword ptr " };
    for (sizes) |p| {
        if (std.mem.startsWith(u8, s, p)) {
            s = s[p.len..];
            break;
        }
    }
    if (s.len < 3 or s[0] != '[' or s[s.len - 1] != ']') return null;
    const inner = s[1 .. s.len - 1];
    if (std.mem.startsWith(u8, inner, "rbp - ")) {
        const n = std.fmt.parseInt(i64, inner[6..], 10) catch return null;
        return -n;
    }
    if (std.mem.startsWith(u8, inner, "rsp + ")) {
        const k = std.fmt.parseInt(i64, inner[6..], 10) catch return null;
        if (frame_size <= 0 or k > frame_size) return null;
        return -(frame_size - k);
    }
    return null;
}

/// `[rcx]` -> rcx. A memory operand whose base is a single register.
fn baseReg(tok: []const u8) ?u8 {
    if (tok.len < 3 or tok[0] != '[' or tok[tok.len - 1] != ']') return null;
    const ri = regInfo(tok[1 .. tok.len - 1]) orelse return null;
    return ri.id;
}

fn stripSize(tok: []const u8) []const u8 {
    const sizes = [_][]const u8{ "byte ptr ", "word ptr ", "dword ptr ", "qword ptr " };
    for (sizes) |p| {
        if (std.mem.startsWith(u8, tok, p)) return tok[p.len..];
    }
    return tok;
}

/// Base register of a memory operand, ignoring the size keyword.
fn memBase(tok: []const u8) ?u8 {
    return baseReg(stripSize(tok));
}

/// Does this operand text name register `id` in any of its widths?
fn mentionsReg(s: []const u8, id: u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        if (!std.ascii.isAlphanumeric(s[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < s.len and std.ascii.isAlphanumeric(s[i])) : (i += 1) {}
        const tok = s[start..i];
        if (std.mem.eql(u8, tok, REG_NAMES[id])) return true;
        if (std.mem.eql(u8, tok, regName(id, 32))) return true;
        if (std.mem.eql(u8, tok, regName(id, 16))) return true;
        if (std.mem.eql(u8, tok, regName8(id))) return true;
    }
    return false;
}

/// True when the first operand of `ops` is the register itself (`rax`), i.e.
/// the instruction writes it. A memory operand (`dword ptr [rax + 4]`) or a
/// later position (`movsx r11d, byte ptr [rax]`) reads the address only.
fn firstOperandIsReg(ops: []const u8, id: u8) bool {
    const c = std.mem.indexOfScalar(u8, ops, ',') orelse ops.len;
    const d0 = std.mem.trim(u8, ops[0..c], " ");
    const ri = regInfo(d0) orelse return false;
    return ri.id == id;
}

const Cache = struct {
    kind: [MAX_SLOT]Kind = @splat(.none),
    reg: [MAX_SLOT]u8 = @splat(0),
    bits: [MAX_SLOT]u8 = @splat(0),
    imm: [MAX_SLOT]i64 = @splat(0),
    /// For `.faddr`: the rbp-relative offset of the frame address in that slot.
    fa: [MAX_SLOT]i64 = @splat(NO_FA),
    touched: [MAX_SLOT]u32 = @splat(0),
    ntouched: usize = 0,
    /// Frame address currently materialised in each register (NO_FA: none).
    regfa: [16]i64 = @splat(NO_FA),
    /// Set when the frame address in `regfa` has not been emitted as a `lea` yet:
    /// the instruction that finally needs it gets a direct frame operand instead,
    /// which is how the `lea` disappears from the loop body.
    pend: [16]bool = @splat(false),
    /// `sub rsp, N` of the function being scanned (-1 when unknown).
    frame_size: i64 = -1,
    /// Slots the current function stores more than once (see `single_store`).
    multi: ?*const SlotSet = null,

    fn matOne(self: *Cache, out: *Buf, id: u8) void {
        if (!self.pend[id]) return;
        self.pend[id] = false;
        out.put("  lea ");
        out.put(REG_NAMES[id]);
        out.put(", [rbp - ");
        out.putInt(-self.regfa[id]);
        out.put("]\n");
    }

    fn matAll(self: *Cache, out: *Buf) void {
        var i: u8 = 0;
        while (i < 16) : (i += 1) self.matOne(out, i);
    }

    /// At the end of a block the pending `lea`s are dead: every block reloads the
    /// pointers it needs from their slots.
    fn dropPending(self: *Cache) void {
        self.pend = @splat(false);
        self.regfa = @splat(NO_FA);
    }

    /// Start of a block: register facts die, but a slot holding the address of a
    /// local keeps it for the whole function (that address is a constant, and the
    /// slot is written exactly once).
    fn reset(self: *Cache) void {
        var i: usize = 0;
        var w: usize = 0;
        while (i < self.ntouched) : (i += 1) {
            const s = self.touched[i];
            if (self.kind[s] == .faddr and self.single_store(s)) {
                self.touched[w] = s;
                w += 1;
            } else {
                self.kind[s] = .none;
            }
        }
        self.ntouched = w;
        self.dropPending();
    }

    /// A frame address may cross a label only for a slot the function stores
    /// once: then every path that reaches the label has seen that one store
    /// (`.alloca` runs in the entry block). A slot rewritten later -- `p = s`,
    /// then `p = p + 1` in a loop -- must not carry the entry value into the
    /// body, or the reload folds back to `&s` and the loop never advances.
    fn single_store(self: *Cache, slot: u32) bool {
        const m = self.multi orelse return true;
        if (slot >= MAX_SLOT) return false;
        return !setHas(m, slot);
    }

    /// Start of a function: nothing at all survives.
    fn clearAll(self: *Cache) void {
        var i: usize = 0;
        while (i < self.ntouched) : (i += 1) self.kind[self.touched[i]] = .none;
        self.ntouched = 0;
        self.dropPending();
        self.frame_size = -1;
    }

    /// A write to `id` invalidates both what slots knew about it and any frame
    /// address it was carrying.
    fn clobber(self: *Cache, id: u8) void {
        self.regfa[id] = NO_FA;
        self.pend[id] = false;
        var i: usize = 0;
        while (i < self.ntouched) : (i += 1) {
            const s = self.touched[i];
            if (self.kind[s] == .reg and self.reg[s] == id) self.kind[s] = .none;
        }
    }

    fn note(self: *Cache, slot: u32, k: Kind) void {
        if (slot >= MAX_SLOT) return;
        if (self.kind[slot] == .none) {
            if (self.ntouched >= MAX_SLOT) return;
            self.touched[self.ntouched] = slot;
            self.ntouched += 1;
        }
        self.kind[slot] = k;
    }

    /// A write of unknown width or a partial (byte/word) store destroys whatever
    /// we believed about the slot.
    fn forget(self: *Cache, slot: u32) void {
        if (slot >= MAX_SLOT) return;
        self.kind[slot] = .none;
    }
};

/// Instructions that read a fixed register without naming it in an operand.
fn implicitRegUse(mn: []const u8) bool {
    const fixed = [_][]const u8{
        "div",  "idiv", "cqo",  "cdq",  "cbw",  "cwde", "leave", "push",
        "pop",  "rep",  "movsb", "stosb", "lodsb", "lodsw", "stosd", "movsq",
    };
    for (fixed) |m| {
        if (std.mem.eql(u8, mn, m)) return true;
    }
    return false;
}

fn isBranchOrCall(mn: []const u8) bool {    if (std.mem.eql(u8, mn, "call")) return true;
    if (std.mem.eql(u8, mn, "ret")) return true;
    if (std.mem.eql(u8, mn, "jmp")) return true;
    if (mn.len >= 2 and mn[0] == 'j') return true;
    return false;
}

/// Mnemonics that read their operands and write nothing, except when the write
/// is visible through the first operand (handled by the caller).
fn writesNoReg(mn: []const u8) bool {
    // `pop` and `leave` are deliberately absent: both write rbp (and pop the
    // register named by its operand), so the cache has to be invalidated.
    const ro = [_][]const u8{ "cmp", "test", "nop", "push", "ud2", "int3" };
    for (ro) |m| {
        if (std.mem.eql(u8, mn, m)) return true;
    }
    return false;
}

/// Splits "add eax, ecx" into ("add", "eax, ecx").
fn splitMnemonic(line: []const u8) struct { mn: []const u8, ops: []const u8 } {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') : (i += 1) {}
    const start = i;
    while (i < line.len and line[i] != ' ' and line[i] != '\t') : (i += 1) {}
    const mn = line[start..i];
    var j = i;
    while (j < line.len and (line[j] == ' ' or line[j] == '\t')) : (j += 1) {}
    return .{ .mn = mn, .ops = line[j..] };
}

fn firstOperand(ops: []const u8) []const u8 {
    const e = std.mem.indexOfScalar(u8, ops, ',') orelse ops.len;
    return std.mem.trim(u8, ops[0..e], " ");
}

fn sizeKeywordText(is_byte: bool, is_word: bool, is_dword: bool) []const u8 {
    if (is_byte) return "byte";
    if (is_word) return "word";
    if (is_dword) return "dword";
    return "qword";
}

/// `mov dword ptr [rbp - 80], 3` followed by `add eax, ecx` (or imul/cmp/...) can
/// lose both the slot and the register: the immediate goes straight into the
/// consumer. Returns the position after the consumed line, or null.
fn tryFoldImm(
    cache: *Cache,
    out: *Buf,
    text: []const u8,
    pos: usize,
    dst: RegInfo,
    imm: i64,
) ?usize {
    if (imm < -2147483648 or imm > 2147483647) return null;
    if (pos >= text.len) return null;
    const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
    const line = text[pos..nl];
    const parts = splitMnemonic(line);
    const foldable = [_][]const u8{ "add", "sub", "and", "or", "xor", "cmp", "imul" };
    var ok = false;
    for (foldable) |m| {
        if (std.mem.eql(u8, parts.mn, m)) ok = true;
    }
    if (!ok) return null;
    const comma = std.mem.indexOfScalar(u8, parts.ops, ',') orelse return null;
    const op0 = std.mem.trim(u8, parts.ops[0..comma], " ");
    const op1 = std.mem.trim(u8, parts.ops[comma + 1 ..], " ");
    const d0 = regInfo(op0) orelse return null; // destination must be a register
    if (d0.bits != dst.bits) return null;
    if (!std.mem.eql(u8, op1, regName(dst.id, dst.bits))) return null;

    out.put("  ");
    out.put(parts.mn);
    out.put(" ");
    out.put(op0);
    if (std.mem.eql(u8, parts.mn, "imul")) {
        // the two-operand form has no immediate operand, three-operand does
        out.put(", ");
        out.put(op0);
    }
    out.put(", ");
    out.putInt(imm);
    out.putChar('\n');
    if (!std.mem.eql(u8, parts.mn, "cmp")) cache.clobber(d0.id);
    return if (nl < text.len) nl + 1 else text.len;
}

/// Per-function facts gathered in a pre-pass: which frame slots are ever read,
/// and which slots are C locals (their addresses come from `.alloca`).
const SlotSet = [MAX_SLOT / 64]u64;

fn setMark(s: *SlotSet, slot: u32) void {
    if (slot >= MAX_SLOT) return;
    s[slot / 64] |= @as(u64, 1) << @intCast(slot % 64);
}

fn setHas(s: *const SlotSet, slot: u32) bool {
    if (slot >= MAX_SLOT) return true; // not tracked: assume live
    return (s[slot / 64] & (@as(u64, 1) << @intCast(slot % 64))) != 0;
}

const FnSlots = struct {
    read: SlotSet = @splat(0),
    local: SlotSet = @splat(0),
    /// Slots this function stores to more than once. A frame-address fact may
    /// only survive across a label when the slot is written exactly once (the
    /// `.alloca` in the entry block); a slot rewritten later -- `p = s` then
    /// `p = p + 1` in a loop -- would otherwise keep the *entry* value alive at
    /// every label of the body, including the back edge.
    multi: SlotSet = @splat(0),
};

/// Pass 1 over the text: for each function, note every slot that is read and
/// every slot that belongs to a local (`lea rax, [rsp + k]` names its address).
/// A store to a value slot that no instruction ever reads can be dropped: the
/// backend gives each SSA value its own slot, so such a store is unobservable.
fn scanFrames(alloc: std.mem.Allocator, text: []const u8) !std.ArrayListUnmanaged(FnSlots) {
    var list: std.ArrayListUnmanaged(FnSlots) = .empty;
    var cur: ?*FnSlots = null;
    var frame: i64 = -1;
    var written: SlotSet = @splat(0);
    var pos: usize = 0;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[pos..nl];
        pos = if (nl < text.len) nl + 1 else text.len;
        if (line.len > 0 and line[line.len - 1] == ':') {
            if (std.mem.startsWith(u8, line, "fn_") or std.mem.eql(u8, line, "main:")) {
                try list.append(alloc, .{});
                cur = &list.items[list.items.len - 1];
                frame = -1;
                @memset(&written, 0);
            }
            continue;
        }
        const f = cur orelse continue;
        const parts = splitMnemonic(line);
        if (parts.mn.len == 0) continue;
        // prologue
        if (std.mem.eql(u8, parts.mn, "sub") and std.mem.startsWith(u8, parts.ops, "rsp, ")) {
            frame = std.fmt.parseInt(i64, parts.ops[5..], 10) catch -1;
            continue;
        }
        // `.alloca` forms the address of a local: that slot is memory, not a value
        if (std.mem.eql(u8, parts.mn, "lea")) {
            if (frame > 0) {
                if (std.mem.indexOfScalar(u8, parts.ops, ',')) |c| {
                    const src = std.mem.trim(u8, parts.ops[c + 1 ..], " ");
                    if (memOffset(src, frame)) |o| setMark(&f.local, @intCast(-o));
                }
            }
            continue;
        }
        // A `mov` whose destination is a sized memory operand writes that slot;
        // every other mention of the slot reads it.
        var dst_is_slot = false;
        if (std.mem.eql(u8, parts.mn, "mov")) {
            if (std.mem.indexOfScalar(u8, parts.ops, ',')) |c| {
                const d = std.mem.trim(u8, parts.ops[0..c], " ");
                if (stripSize(d).len != d.len) {
                    if (frameSlot(stripSize(d))) |s| {
                        dst_is_slot = true;
                        _ = s;
                    }
                }
            }
        }
        var i: usize = 0;
        while (i < parts.ops.len) {
            const at = std.mem.indexOfPos(u8, parts.ops, i, "[rbp - ") orelse break;
            const after = parts.ops[at + 7 ..];
            const rb = std.mem.indexOfScalar(u8, after, ']') orelse break;
            const n = std.fmt.parseInt(u32, after[0..rb], 10) catch {
                i = at + 7;
                continue;
            };
            // is this the destination operand of the mov?
            const is_dst = dst_is_slot and at < (std.mem.indexOfScalar(u8, parts.ops, ',') orelse parts.ops.len);
            if (is_dst) {
                if (n < MAX_SLOT) {
                    if (setHas(&written, n)) setMark(&f.multi, n);
                    setMark(&written, n);
                }
            } else setMark(&f.read, n);
            i = at + 7 + rb;
        }
    }
    return list;
}

/// Pass 2: drop stores to value slots that the function never reads.  Runs on
/// the folded text, after the reads that folding consumed (an immediate or a
/// frame address that never reaches memory) have already disappeared.
///
/// When the dropped store is the one that published an `.alloca` address, the
/// `lea` in front of it is dropped too.  That is sound even though the `lea` is
/// what marks the slot as a C local for `scanFrames`: an address that escapes
/// (`memcpy(&x)`, a call argument) is *read* from its slot, so such a store is
/// never dropped in the first place, and the marker survives.
/// The register an `.alloca` address lands in: `lea rax, [rsp + 248]`.  Nothing
/// but the address of a local is ever spelled this way.
fn allocaAddrReg(line: []const u8) ?u8 {
    const parts = splitMnemonic(line);
    if (!std.mem.eql(u8, parts.mn, "lea")) return null;
    const c = std.mem.indexOfScalar(u8, parts.ops, ',') orelse return null;
    const dst = std.mem.trim(u8, parts.ops[0..c], " ");
    const src = std.mem.trim(u8, parts.ops[c + 1 ..], " ");
    if (!std.mem.startsWith(u8, src, "[rsp + ")) return null;
    const ri = regInfo(dst) orelse return null;
    return ri.id;
}

fn dsePass(alloc: std.mem.Allocator, text: []const u8) []const u8 {
    var frames = scanFrames(alloc, text) catch return text;
    var out = Buf.init(alloc, text.len + 64);
    var cur: ?*FnSlots = null;
    var fi: usize = 0;
    var pos: usize = 0;
    // One line of lookbehind: dropping the store of an `.alloca` address also
    // orphans the `lea` that produced it, so hold each line back until the
    // next one has been classified.
    var pending: ?[]const u8 = null;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[pos..nl];
        const has_nl = nl < text.len;
        pos = if (has_nl) nl + 1 else text.len;
        if (line.len > 0 and line[line.len - 1] == ':') {
            if (std.mem.startsWith(u8, line, "fn_") or std.mem.eql(u8, line, "main:")) {
                cur = if (fi < frames.items.len) &frames.items[fi] else null;
                fi += 1;
            }
            if (pending) |p| {
                out.put(p);
                out.putChar('\n');
            }
            pending = line;
            continue;
        }
        const parts = splitMnemonic(line);
        if (std.mem.eql(u8, parts.mn, "mov")) {
            if (std.mem.indexOfScalar(u8, parts.ops, ',')) |c| {
                const d = std.mem.trim(u8, parts.ops[0..c], " ");
                // a sized memory destination is a store
                if (stripSize(d).len != d.len) {
                    if (frameSlot(stripSize(d))) |s| {
                        if (cur) |f| {
                            if (!setHas(&f.read, s) and !setHas(&f.local, s)) {
                                if (trace) std.debug.print("peep: dead store [{s}] {s}\n", .{ line, line });
                                // `lea rax, [rsp + N]` + `mov [slot], rax`: with
                                // the store gone the address in rax is dead too,
                                // as long as the next instruction does not read
                                // it before writing it.
                                const src = std.mem.trim(u8, parts.ops[c + 1 ..], " ");
                                var drop_prev = false;
                                if (dse_lea_on and !no_dse_lea and pending != null) {
                                    const p = pending.?;
                                    if (allocaAddrReg(p)) |id| {
                                        if (regInfo(src)) |si| {
                                            if (si.id == id) {
                                                const nxt = nextLine(text, pos);
                                                drop_prev = !touchesReg(nxt, id);
                                            }
                                        }
                                    }
                                }
                                if (!drop_prev) {
                                    if (pending) |p| {
                                        out.put(p);
                                        out.putChar('\n');
                                    }
                                }
                                pending = null;
                                continue;
                            }
                        }
                    }
                }
            }
        }
        if (pending) |p| {
            out.put(p);
            out.putChar('\n');
        }
        pending = line;
    }
    if (pending) |p| {
        out.put(p);
        out.putChar('\n');
    }
    return out.slice();
}

/// The next non-empty line after `pos`, without consuming it.
fn nextLine(text: []const u8, pos: usize) []const u8 {
    var p = pos;
    while (p < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, p, '\n') orelse text.len;
        const line = text[p..nl];
        if (line.len != 0) return line;
        p = if (nl < text.len) nl + 1 else text.len;
    }
    return "";
}

/// `cmp a, b` / `setl al` / `movzx eax, al` / `test eax, eax` / `jnz L` is just
/// a signed compare feeding a branch: emit `cmp` + `jl L` instead.  Registers do
/// not carry values across blocks in this backend (every use loads its slot), so
/// the flag value in eax is dead by construction.
fn jccFor(setcc: []const u8) ?[]const u8 {
    const map = [_][2][]const u8{
        .{ "setl", "jl" },   .{ "setle", "jle" }, .{ "setg", "jg" },    .{ "setge", "jge" },
        .{ "setb", "jb" },   .{ "setbe", "jbe" }, .{ "seta", "ja" },    .{ "setae", "jae" },
        .{ "sete", "je" },   .{ "setne", "jne" }, .{ "sets", "js" },    .{ "setns", "jns" },
    };
    for (map) |m| {
        if (std.mem.eql(u8, setcc, m[0])) return m[1];
    }
    return null;
}

fn branchPass(alloc: std.mem.Allocator, text: []const u8) []const u8 {
    // Split into lines once: the pattern spans five of them.
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(alloc);
    var pos: usize = 0;
    while (pos <= text.len) {
        if (pos == text.len) {
            if (text.len > 0 and text[text.len - 1] == '\n') break;
            lines.append(alloc, text[pos..]) catch return text;
            break;
        }
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        lines.append(alloc, text[pos..nl]) catch return text;
        pos = if (nl < text.len) nl + 1 else text.len;
        if (nl == text.len) break;
    }

    var out = Buf.init(alloc, text.len + 64);
    var i: usize = 0;
    var removed: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const ln = lines.items[i];
        const p = splitMnemonic(ln);
        if (std.mem.eql(u8, p.mn, "cmp") and i + 4 < lines.items.len) {
            const p1 = splitMnemonic(lines.items[i + 1]);
            const p2 = splitMnemonic(lines.items[i + 2]);
            const p3 = splitMnemonic(lines.items[i + 3]);
            const p4 = splitMnemonic(lines.items[i + 4]);
            const jcc = jccFor(p1.mn);
            const ok = jcc != null and
                std.mem.eql(u8, std.mem.trim(u8, p1.ops, " "), "al") and
                std.mem.eql(u8, p2.mn, "movzx") and
                std.mem.eql(u8, std.mem.trim(u8, p2.ops, " "), "eax, al") and
                std.mem.eql(u8, p3.mn, "test") and
                (std.mem.eql(u8, std.mem.trim(u8, p3.ops, " "), "eax, eax") or
                    std.mem.eql(u8, std.mem.trim(u8, p3.ops, " "), "al, al")) and
                std.mem.eql(u8, p4.mn, "jnz");
            if (ok) {
                out.put(ln);
                out.putChar('\n');
                out.put("  ");
                out.put(jcc.?);
                out.putChar(' ');
                out.put(std.mem.trim(u8, p4.ops, " "));
                out.putChar('\n');
                i += 4;
                removed += 3;
                continue;
            }
        }
        out.put(ln);
        out.putChar('\n');
    }
    if (trace) std.debug.print("peep: branch fold removed {d} lines\n", .{removed});
    return out.slice();
}

fn inverseJcc(jcc: []const u8) ?[]const u8 {
    const map = [_][2][]const u8{
        .{ "jl", "jge" },  .{ "jle", "jg" },  .{ "jb", "jae" }, .{ "jbe", "ja" },
        .{ "je", "jne" },  .{ "jz", "jnz" },  .{ "js", "jns" }, .{ "jp", "jnp" },
    };
    for (map) |m| {
        if (std.mem.eql(u8, jcc, m[0])) return m[1];
        if (std.mem.eql(u8, jcc, m[1])) return m[0];
    }
    return null;
}

fn isJcc(mn: []const u8) bool {
    return mn.len >= 2 and mn[0] == 'j' and !std.mem.eql(u8, mn, "jmp");
}

/// ```
///   jl .L2        ; the taken branch is the next block anyway
///   jmp .L3
/// .L2:
/// ```
/// becomes `jge .L3` + `.L2:`, and a `jmp` whose target is the very next label
/// disappears.  Both are pure layout wins: one branch and one taken jump less.
fn layoutPass(alloc: std.mem.Allocator, text: []const u8) []const u8 {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(alloc);
    var pos: usize = 0;
    while (true) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        lines.append(alloc, text[pos..nl]) catch return text;
        if (nl >= text.len) break;
        pos = nl + 1;
    }

    var out = Buf.init(alloc, text.len + 64);
    var saved: usize = 0;
    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const ln = lines.items[i];
        const p = splitMnemonic(ln);
        // jcc L1 / jmp L2 / L1:   ->   j!cc L2 / L1:
        if (isJcc(p.mn) and i + 2 < lines.items.len) {
            const p1 = splitMnemonic(lines.items[i + 1]);
            const target = std.mem.trim(u8, p.ops, " ");
            const next_label = std.mem.trim(u8, lines.items[i + 2], " ");
            if (std.mem.eql(u8, p1.mn, "jmp")) {
                var lbl = next_label;
                if (lbl.len > 0 and lbl[lbl.len - 1] == ':') lbl = lbl[0 .. lbl.len - 1];
                if (std.mem.eql(u8, lbl, target)) {
                    if (inverseJcc(p.mn)) |inv| {
                        out.put("  ");
                        out.put(inv);
                        out.putChar(' ');
                        out.put(std.mem.trim(u8, p1.ops, " "));
                        out.putChar('\n');
                        i += 1;
                        saved += 1;
                        continue;
                    }
                }
            }
        }
        // jmp L / L:  ->  L:
        if (std.mem.eql(u8, p.mn, "jmp") and i + 1 < lines.items.len) {
            const target = std.mem.trim(u8, p.ops, " ");
            var lbl = std.mem.trim(u8, lines.items[i + 1], " ");
            if (lbl.len > 0 and lbl[lbl.len - 1] == ':') lbl = lbl[0 .. lbl.len - 1];
            if (std.mem.eql(u8, lbl, target)) {
                saved += 1;
                continue;
            }
        }
        out.put(ln);
        out.putChar('\n');
    }
    if (trace) std.debug.print("peep: layout removed {d} lines\n", .{saved});
    return out.slice();
}

pub fn optimize(alloc: std.mem.Allocator, text: []const u8) []const u8 {
    var t = foldPass(alloc, text);
    if (!no_dse) t = dsePass(alloc, t);
    if (dead_mov_on) t = deadMovPass(alloc, t);
    if (!no_branch) t = branchPass(alloc, t);
    if (!no_branch) t = layoutPass(alloc, t);
    return t;
}

/// Two register-level redundancies the slot-oriented emitter leaves behind:
///
///   mov r12d, 0            ; `locals` zero-initialises every alloca, and the
///   mov eax, ecx           ; real store then writes the same register again
///   mov r12d, eax          <- the first mov is dead
///
///   mov eax, ecx
///   mov r12d, eax          ; neither operand of the copy is touched ...
///   mov eax, ecx           <- ... so this is a re-materialisation of eax
///
/// Rule 1 keeps a `mov reg, imm` pending and drops it if a later instruction
/// writes the same register before anything reads it.  Rule 2 remembers
/// `mov A, B` facts and drops a repeat while both are still live.  Everything
/// is block-local: a label, a branch or a call flushes and forgets.
fn deadMovPass(alloc: std.mem.Allocator, text: []const u8) []const u8 {
    var lines: std.ArrayListUnmanaged([]const u8) = .empty;
    defer lines.deinit(alloc);
    var pos: usize = 0;
    while (true) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        lines.append(alloc, text[pos..nl]) catch return text;
        if (nl >= text.len) break;
        pos = nl + 1;
    }

    const Pending = struct { line: []const u8, dest: u8 };
    var out = Buf.init(alloc, text.len + 64);
    var facts: [16]?[]const u8 = @splat(null);
    var pend: ?Pending = null;
    var saved: usize = 0;

    var i: usize = 0;
    while (i < lines.items.len) : (i += 1) {
        const ln = lines.items[i];
        const t = std.mem.trim(u8, ln, " ");
        if (t.len == 0) {
            out.put(ln);
            out.putChar('\n');
            continue;
        }
        if (t[t.len - 1] == ':' or t[0] == '.') {
            if (pend) |pd| {
                out.put(pd.line);
                out.putChar('\n');
                pend = null;
            }
            @memset(&facts, null);
            out.put(ln);
            out.putChar('\n');
            continue;
        }

        const parts = splitMnemonic(t);
        if (isBranchOrCall(parts.mn) or isDumping(parts.mn)) {
            if (pend) |pd| {
                out.put(pd.line);
                out.putChar('\n');
                pend = null;
            }
            @memset(&facts, null);
            out.put(ln);
            out.putChar('\n');
            continue;
        }

        const comma = std.mem.indexOfScalar(u8, parts.ops, ',');
        const op0 = if (comma) |c| std.mem.trim(u8, parts.ops[0..c], " ") else std.mem.trim(u8, parts.ops, " ");
        const op1 = if (comma) |c| std.mem.trim(u8, parts.ops[c + 1 ..], " ") else "";
        const di = regInfo(op0);

        if (pend) |pd| {
            if (di != null and di.?.id == pd.dest and comma != null) {
                if (trace) std.debug.print("peep: dead mov [{s}]\n", .{pd.line});
                saved += 1;
                pend = null;
            } else if (touchesReg(ln, pd.dest)) {
                out.put(pd.line);
                out.putChar('\n');
                pend = null;
            }
        }

        if (std.mem.eql(u8, parts.mn, "mov") and comma != null) {
            if (di) |dd| {
                if (regInfo(op1)) |ss| {
                    if (ss.id == dd.id) {
                        saved += 1;
                        continue;
                    }
                    if (facts[dd.id]) |f| {
                        if (std.mem.eql(u8, f, op1)) {
                            if (trace) std.debug.print("peep: redundant mov [{s}]\n", .{ln});
                            saved += 1;
                            continue;
                        }
                    }
                    killFacts(&facts, op0);
                    facts[dd.id] = op1;
                    out.put(ln);
                    out.putChar('\n');
                    continue;
                }
                killFacts(&facts, op0);
                facts[dd.id] = null;
                if (isImm(op1)) {
                    pend = .{ .line = ln, .dest = dd.id };
                    continue;
                }
                out.put(ln);
                out.putChar('\n');
                continue;
            }
            out.put(ln);
            out.putChar('\n');
            continue;
        }

        if (di != null) killFacts(&facts, op0);
        out.put(ln);
        out.putChar('\n');
    }
    if (pend) |pd| {
        out.put(pd.line);
        out.putChar('\n');
    }
    if (trace) std.debug.print("peep: deadMov removed {d} lines\n", .{saved});
    return out.slice();
}

/// Instructions that write registers not named in the operand list.
fn isDumping(mn: []const u8) bool {
    const set = [_][]const u8{ "mul", "div", "idiv", "cdq", "cqo", "cwd", "cdqe", "cwde", "rep" };
    for (set) |m| {
        if (std.mem.eql(u8, mn, m)) return true;
    }
    return false;
}

fn killFacts(facts: *[16]?[]const u8, written: []const u8) void {
    const wi = regInfo(written);
    var k: usize = 0;
    while (k < 16) : (k += 1) {
        if (facts[k]) |f| {
            if (std.mem.eql(u8, f, written)) {
                facts[k] = null;
            } else if (wi != null) {
                if (regInfo(f)) |fi| {
                    if (fi.id == wi.?.id) facts[k] = null;
                }
            }
        }
    }
    if (wi) |w| facts[w.id] = null;
}

fn isImm(tok: []const u8) bool {
    if (tok.len == 0) return false;
    const body = if (tok[0] == '-') tok[1..] else tok;
    if (body.len == 0) return false;
    for (body) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// Textual "does this line touch register `id`" test, both widths plus the
/// 8-bit name so a partial write is never missed.
fn touchesReg(line: []const u8, id: u8) bool {
    if (std.mem.indexOf(u8, line, regName(id, 64)) != null) return true;
    if (std.mem.indexOf(u8, line, regName(id, 32)) != null) return true;
    if (std.mem.indexOf(u8, line, regName8(id)) != null) return true;
    return false;
}
fn foldPass(alloc: std.mem.Allocator, text: []const u8) []const u8 {
    var out = Buf.init(alloc, text.len + text.len / 8 + 64);
    var cache: Cache = .{};
    var fold = !no_fold;
    var fn_index: i64 = 0;
    var frames = scanFrames(alloc, text) catch std.ArrayListUnmanaged(FnSlots).empty;
    var cur_frames: ?*FnSlots = null;

    var pos: usize = 0;
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n') orelse text.len;
        const line = text[pos..nl];
        const has_nl = nl < text.len;
        pos = if (has_nl) nl + 1 else text.len;

        // Labels start a new block: nothing is known about incoming registers.
        if (line.len > 0 and line[line.len - 1] == ':') {
            const is_func = std.mem.startsWith(u8, line, "fn_") or std.mem.eql(u8, line, "main:");
            if (is_func) {
                cache.clearAll();
                fn_index += 1;
                fold = !no_fold and (fold_max < 0 or fn_index <= fold_max);
                cur_frames = if (fn_index <= frames.items.len) &frames.items[@intCast(fn_index - 1)] else null;
                cache.multi = if (cur_frames) |cf| &cf.multi else null;
            } else cache.reset();
            out.put(line);
            if (has_nl) out.putChar('\n');
            continue;
        }

        const parts = splitMnemonic(line);
        const mn = parts.mn;
        if (mn.len == 0) {
            out.put(line);
            if (has_nl) out.putChar('\n');
            continue;
        }

        // Prologue: remember the frame size so `[rsp + k]` can become `[rbp - m]`.
        if (std.mem.eql(u8, mn, "sub") and std.mem.startsWith(u8, parts.ops, "rsp, ")) {
            cache.frame_size = std.fmt.parseInt(i64, parts.ops[5..], 10) catch -1;
        }

        // A frame address that is still waiting for its `lea`: materialise it only
        // if this instruction needs the register for something a frame operand
        // cannot express, otherwise the fold below uses the address directly.
        if (fold) {
            var id: u8 = 0;
            while (id < 16) : (id += 1) {
                if (!cache.pend[id]) continue;
                if (isBranchOrCall(mn)) {
                    if (std.mem.eql(u8, mn, "call")) {
                        // argument registers are read implicitly: make sure the
                        // address is really in the register before the call
                        cache.matAll(&out);
                    } else {
                        // end of the block: every block reloads its own pointers
                        cache.pend[id] = false;
                        cache.regfa[id] = NO_FA;
                    }
                    continue;
                }
                if (implicitRegUse(mn)) {
                    cache.matAll(&out);
                    continue;
                }
                if (!mentionsReg(parts.ops, id)) continue;
                if (std.mem.eql(u8, mn, "mov")) {
                    if (std.mem.indexOfScalar(u8, parts.ops, ',')) |c| {
                        const d0 = std.mem.trim(u8, parts.ops[0..c], " ");
                        const s0 = std.mem.trim(u8, parts.ops[c + 1 ..], " ");
                        // A memory access through it is exactly what folds -- and
                        // that holds for `mov rax, [rax]` too, where the address is
                        // read before the register is overwritten.
                        const db = memBase(d0);
                        const sb = memBase(s0);
                        if (sb != null and sb.? == id and db == null) continue;
                        if (db != null and db.? == id) continue;
                        // overwriting the register kills the address, no work needed
                        if (regInfo(d0)) |ri| {
                            if (ri.id == id) {
                                // ...unless this same instruction reads the register
                                // as an address with an offset or an index
                                // (`mov eax, dword ptr [rax + 4]`), which a frame
                                // operand cannot express: materialise it first.
                                if (mentionsReg(s0, id)) {
                                    cache.matOne(&out, id);
                                    continue;
                                }
                                cache.pend[id] = false;
                                cache.regfa[id] = NO_FA;
                                continue;
                            }
                        }
                    }
                }
                cache.matOne(&out, id);
                // The register now really holds the address, but this instruction
                // is neither a `mov` nor an address-only use of it: if it writes
                // the register (`add rax, rcx`, `shl rax, cl`) the address is
                // gone and the fact must not survive to a later store, which
                // would otherwise record a bogus `.faddr` for that slot.
                if (firstOperandIsReg(parts.ops, id)) cache.regfa[id] = NO_FA;
            }
        }

        if (std.mem.eql(u8, mn, "mov")) {
            const ops = parts.ops;
            const comma = std.mem.indexOfScalar(u8, ops, ',');
            if (comma) |c| {
                const dst = std.mem.trim(u8, ops[0..c], " ");
                const src = std.mem.trim(u8, ops[c + 1 ..], " ");
                const is_dword = std.mem.startsWith(u8, dst, "dword ptr ");
                const is_qword = std.mem.startsWith(u8, dst, "qword ptr ");
                const is_byte = std.mem.startsWith(u8, dst, "byte ptr ");
                const is_word = std.mem.startsWith(u8, dst, "word ptr ");
                if (is_dword or is_qword or is_byte or is_word) {
                    // "byte ptr " and "word ptr " are 9 chars, the wide ones 10.
                    const operand = if (is_byte or is_word) dst[9..] else dst[10..];
                    const slot = frameSlot(operand);
                    // Store through a pointer that is known to be a frame address:
                    // keep the address out of a register entirely.
                    if (slot == null and fold) {
                        if (baseReg(std.mem.trim(u8, operand, " "))) |bi| {
                            if (cache.regfa[bi] != NO_FA) {
                                out.put("  mov ");
                                out.put(sizeKeywordText(is_byte, is_word, is_dword));
                                out.put(" ptr [rbp - ");
                                out.putInt(-cache.regfa[bi]);
                                out.put("], ");
                                out.put(src);
                                out.putChar('\n');
                                // The address never had to reach the register, but
                                // it still logically holds it: keep the fact so a
                                // later use folds the same way (or materialises).
                                continue;
                            }
                        }
                    }
                    // Dead stores are removed by `dsePass` after folding, when the
                    // reads that folding already consumed no longer count.
                    // A byte/word store only overwrites part of the slot, so the
                    // previous value must not be forwarded any more, and nothing
                    // usable can be cached about it either.
                    if (slot != null and (is_byte or is_word)) {
                        cache.forget(slot.?);
                        out.put(line);
                        if (has_nl) out.putChar('\n');
                        continue;
                    }
                    if (slot) |s| {
                        if (regInfo(src)) |ri| {
                            if (ri.bits == 32 or ri.bits == 64) {
                                // A pointer to a local: remember where it points,
                                // so every later dereference through it is direct.
                                if (ri.bits == 64 and cache.regfa[ri.id] != NO_FA and fold) {
                                    cache.note(s, .faddr);
                                    cache.fa[s] = cache.regfa[ri.id];
                                    out.put(line);
                                    if (has_nl) out.putChar('\n');
                                    continue;
                                }
                                // Storing does not change the register, so other
                                // slots that hold the same register stay valid.
                                cache.note(s, .reg);
                                cache.reg[s] = ri.id;
                                cache.bits[s] = ri.bits;
                                out.put(line);
                                if (has_nl) out.putChar('\n');
                                continue;
                            }
                        } else if (std.fmt.parseInt(i64, src, 10) catch null) |v| {
                            cache.note(s, .imm);
                            cache.imm[s] = v;
                            out.put(line);
                            if (has_nl) out.putChar('\n');
                            continue;
                        }
                    }
                } else if (regInfo(dst)) |di| {
                    // load: mov reg, dword|qword ptr [rbp - N]
                    const l32 = std.mem.startsWith(u8, src, "dword ptr ");
                    const l64 = std.mem.startsWith(u8, src, "qword ptr ");
                    if ((l32 or l64) and (di.bits == 32 or di.bits == 64)) {
                        const operand = std.mem.trim(u8, src[10..], " ");
                        // (a) through a register that holds a known frame address
                        if (fold) {
                            if (baseReg(operand)) |bi| {
                                if (cache.regfa[bi] != NO_FA) {
                                    const o = cache.regfa[bi];
                                    cache.clobber(di.id);
                                    out.put("  mov ");
                                    out.put(regName(di.id, di.bits));
                                    out.put(", ");
                                    out.put(if (l32) "dword" else "qword");
                                    out.put(" ptr [rbp - ");
                                    out.putInt(-o);
                                    out.put("]\n");
                                    // The address still logically lives in the base
                                    // register: a second use (e.g. `mov [rcx], rax`
                                    // after `mov rax, [rcx]`) must keep folding, so
                                    // nothing is dropped here. Only a write to that
                                    // register (clobber) ends the fact.
                                    continue;
                                }
                            }
                        }
                        // (b) from an SSA slot: the value may still be in a register
                        if (frameSlot(operand)) |s| {
                            if (cache.kind[s] == .reg and cache.reg[s] == di.id and cache.bits[s] == di.bits and !no_drop) {
                                // the register already holds this value: drop
                                continue;
                            }
                            if (cache.kind[s] == .faddr and di.bits == 64 and fold) {
                                const o = cache.fa[s];
                                cache.clobber(di.id);
                                cache.regfa[di.id] = o;
                                cache.pend[di.id] = true; // emitted lazily, if at all
                                continue;
                            }
                            if (cache.kind[s] == .imm and fold) {
                                if (tryFoldImm(&cache, &out, text, pos, di, cache.imm[s])) |np| {
                                    pos = np;
                                    continue;
                                }
                            }
                            if (cache.kind[s] == .reg and cache.bits[s] == di.bits and !no_move) {
                                cache.clobber(di.id);
                                out.put("  mov ");
                                out.put(regName(di.id, di.bits));
                                out.put(", ");
                                out.put(regName(cache.reg[s], cache.bits[s]));
                                out.putChar('\n');
                                continue;
                            }
                        }
                    }
                    // any other write to dst invalidates what we tracked for it
                    cache.clobber(di.id);
                    out.put(line);
                    if (has_nl) out.putChar('\n');
                    continue;
                }
            }
            // mov into memory through a pointer, movq, movd, ...: assume it may
            // clobber nothing we track, but do not cache anything either.
            if (comma) |c| {
                if (regInfo(std.mem.trim(u8, parts.ops[0..c], " "))) |di| cache.clobber(di.id);
            }
            out.put(line);
            if (has_nl) out.putChar('\n');
            continue;
        }

        if (std.mem.eql(u8, mn, "lea")) {
            const dst = firstOperand(parts.ops);
            const c = std.mem.indexOfScalar(u8, parts.ops, ',');
            var folded = false;
            if (c) |ci| {
                if (regInfo(dst)) |di| {
                    const src = std.mem.trim(u8, parts.ops[ci + 1 ..], " ");
                    if (fold and di.bits == 64) {
                        if (memOffset(src, cache.frame_size)) |o| {
                            cache.clobber(di.id);
                            cache.regfa[di.id] = o;
                            folded = true;
                        }
                    }
                    if (!folded) cache.clobber(di.id);
                }
            }
            out.put(line);
            if (has_nl) out.putChar('\n');
            continue;
        }

        // `movsxd r64, dword ptr [slot]`: the index was just stored from a
        // register, so sign-extend from that register instead of reloading.
        if (std.mem.eql(u8, mn, "movsxd")) {
            if (std.mem.indexOfScalar(u8, parts.ops, ',')) |c| {
                const d0 = std.mem.trim(u8, parts.ops[0..c], " ");
                const s0 = std.mem.trim(u8, parts.ops[c + 1 ..], " ");
                if (regInfo(d0)) |di| {
                    if (di.bits == 64 and std.mem.startsWith(u8, s0, "dword ptr ")) {
                        const operand = std.mem.trim(u8, s0[10..], " ");
                        if (frameSlot(operand)) |s| {
                            if (fold and cache.kind[s] == .reg) {
                                const sr = cache.reg[s];
                                if (sr == di.id and cache.bits[s] == 64) {
                                    // already sign-extended: the instruction is a no-op
                                    continue;
                                }
                                if (sr != di.id) {
                                    cache.clobber(di.id);
                                    out.put("  movsxd ");
                                    out.put(regName(di.id, 64));
                                    out.put(", ");
                                    out.put(regName(sr, 32));
                                    out.putChar('\n');
                                    continue;
                                }
                            }
                        }
                    }
                    cache.clobber(di.id);
                }
            }
            out.put(line);
            if (has_nl) out.putChar('\n');
            continue;
        }

        if (writesNoReg(mn)) {
            out.put(line);
            if (has_nl) out.putChar('\n');
            continue;
        }

        if (std.mem.eql(u8, mn, "div") or std.mem.eql(u8, mn, "idiv")) {
            cache.reset(); // rax:rdx are both rewritten
        } else if (std.mem.eql(u8, mn, "leave")) {
            cache.reset(); // rewrites rbp and pops into it
        } else if (std.mem.eql(u8, mn, "cdq") or std.mem.eql(u8, mn, "cqo")) {
            cache.clobber(2); // writes rdx from rax's sign
        } else if (isBranchOrCall(mn)) {
            cache.reset();
        } else {
            const op0 = firstOperand(parts.ops);
            if (regInfo(op0)) |ri| cache.clobber(ri.id);
            // xmm/other destinations: be safe and forget everything.
            if (regInfo(op0) == null and op0.len > 0 and op0[0] != '[') cache.reset();
        }
        out.put(line);
        if (has_nl) out.putChar('\n');
    }
    return out.slice();
}
