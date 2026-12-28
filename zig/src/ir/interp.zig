//! Direct SSA interpreter with byte-addressed flat memory.
//! Values are i64 slots; integer values are canonical per IR type:
//!   i32 -> sign-extended low 32 bits, i1 -> 0/1, i64/ptr -> raw 64 bits.

const std = @import("std");
const ir = @import("ir.zig");
const tg = @import("../target.zig");

const MAX_FRAMES = 8192;
const MEM_SIZE = 16 << 20; // initial flat memory; grows on demand for stack

pub const RunError = error{ DivByZero, Overflow, StackOverflow, BadIr, Trap, OutOfMemory, ExternalSymbol };

const Frame = struct {
    fn_idx: u32 = 0,
    ip: u32 = ir.NO_INST,
    blk: u32 = ir.NO_BLOCK,
    prev: u32 = ir.NO_BLOCK,
    waiting_dst: u32 = ir.NO_VAL,
    membase: u32 = 0,
    va_base: u32 = 0,
    args: [ir.MAX_ARGS]i64 = @splat(0),
    vals: []i64 = &.{},
};

var g_frames: [MAX_FRAMES]Frame = @splat(.{});
var g_mem: []u8 = &.{};
var g_mem_sp: usize = 0;
var g_heap_sp: usize = MEM_SIZE;
var sink_ptr: i64 = -1;
var g_rand_seed: u32 = 1;
var g_strtok_next: i64 = 0;
var g_exit_req: bool = false;
var g_exit_code: i32 = 0;
var g_atexit_fns: [128]i64 = @splat(0);
var g_atexit_cnt: usize = 0;
const FILE_HANDLE_BASE: i64 = 0x70000000;
const InterpFile = struct {
    open: bool = false,
    pos: u64 = 0,
    append: bool = false,
    f: std.Io.File = undefined,
};
var g_files: [256]InterpFile = @splat(.{});
pub var g_io: ?std.Io = null;

pub fn setIo(io: std.Io) void {
    g_io = io;
}
pub var depth: u32 = 0;
pub var steps: u64 = 0;

fn as32(v: i64) i32 {
    return @truncate(v);
}
fn asU32(v: i64) u32 {
    return @truncate(@as(u64, @bitCast(v)));
}
fn c32(v: i64) i64 {
    return @as(i64, @as(i32, @truncate(v)));
}
fn c64From32(v: i64, unsigned: bool) i64 {
    return if (unsigned) @as(i64, @as(u32, @truncate(@as(u64, @bitCast(v))))) else c32(v);
}

fn bitsOf(t: ir.Type) u8 {
    return switch (t) {
        .i1 => 1,
        .i8 => 8,
        .i16 => 16,
        .i32 => 32,
        .i64, .f64 => 64,
        .ptr => tg.ptr_bits,
        .f32 => 32,
        .void => 0,
    };
}
fn sizeOf(t: ir.Type) usize {
    return bitsOf(t) / 8 + @as(usize, if (t == .i1) 1 else 0);
}
fn sextFrom(raw: u64, bits: u8) i64 {
    if (bits >= 64) return @bitCast(raw);
    const sh: u6 = @intCast(64 - bits);
    return @as(i64, @bitCast(raw << sh)) >> sh;
}
fn zextFrom(raw: u64, bits: u8) i64 {
    if (bits >= 64) return @bitCast(raw);
    const mask: u64 = (@as(u64, 1) << @intCast(bits)) - 1;
    return @bitCast(raw & mask);
}

fn canonical(ty: ir.Type, v: i64) i64 {
    return switch (ty) {
        .i1 => v & 1,
        .i32 => c32(v),
        .i64, .ptr => v,
        .i8, .i16 => v,
        .f32 => v & 0xffffffff,
        .f64 => v,
        .void => 0,
    };
}

fn f32Of(v: i64) f32 {
    return @bitCast(@as(u32, @truncate(@as(u64, @bitCast(v)))));
}
fn f64Of(v: i64) f64 {
    return @bitCast(v);
}
fn bitsF32(x: f32) i64 {
    return @as(i64, @as(u32, @bitCast(x)));
}
fn bitsF64(x: f64) i64 {
    return @bitCast(x);
}

fn cvttI64(x: f64) i64 {
    if (!(x >= -9223372036854775808.0 and x < 9223372036854775808.0)) return std.math.minInt(i64);
    return @intFromFloat(x);
}
fn cvttU64(x: f64) i64 {
    const two63: f64 = 9223372036854775808.0;
    if (std.math.isNan(x) or x < two63) return cvttI64(x);
    const y = x - two63;
    return cvttI64(y) ^ std.math.minInt(i64);
}
fn cvttI32(x: f64) i32 {
    if (!(x >= -2147483648.0 and x < 2147483648.0)) return std.math.minInt(i32);
    return @intFromFloat(x);
}

fn ensureMem(need: usize) RunError!void {
    if (g_mem.len >= need) return;
    if (need > (1 << 30)) return error.StackOverflow; // 1 GiB safety ceiling for one interp run
    const a = std.heap.page_allocator;
    var nc: usize = if (g_mem.len == 0) MEM_SIZE else g_mem.len * 2;
    while (nc < need) nc *= 2;
    const ns = try a.alloc(u8, nc);
    if (g_mem.len > 0) {
        @memcpy(ns[0..g_mem.len], g_mem);
        a.free(g_mem);
    } else {
        @memset(ns, 0);
    }
    g_mem = ns;
}

fn ensureFrameVals(nf: *Frame, need: usize) RunError!void {
    if (nf.vals.len >= need) return;
    const a = std.heap.page_allocator;
    const nc = @max(need + 1024, nf.vals.len * 2 + 1024);
    const ns = try a.alloc(i64, nc);
    if (nf.vals.len > 0) {
        @memcpy(ns[0..nf.vals.len], nf.vals);
        a.free(nf.vals);
    }
    nf.vals = ns;
}

fn loadMem(addr_i: i64, mem_ty: ir.Type, dst_ty: ir.Type, unsigned: bool) RunError!i64 {
    if (addr_i < 0) return error.Trap;
    const addr: usize = @intCast(addr_i);
    const n = sizeOf(mem_ty);
    if (n == 0) return 0;
    if (addr > g_mem.len or n > g_mem.len - addr) return error.Trap;
    var raw: u64 = 0;
    var i: usize = 0;
    while (i < n) : (i += 1) raw |= @as(u64, g_mem[addr + i]) << @intCast(8 * i);
    if (mem_ty == .f32) return @as(i64, @as(u32, @truncate(raw)));
    if (mem_ty == .f64) return @bitCast(raw);
    if (dst_ty == .ptr or dst_ty == .i64) {
        return if (unsigned) zextFrom(raw, bitsOf(mem_ty)) else sextFrom(raw, bitsOf(mem_ty));
    }
    if (dst_ty == .i1) return @intCast(raw & 1);
    // i32 result
    const v = if (unsigned) zextFrom(raw, bitsOf(mem_ty)) else sextFrom(raw, bitsOf(mem_ty));
    return c32(v);
}

fn writeMem(addr_i: i64, ty: ir.Type, val: i64) RunError!void {
    if (addr_i < 0) return error.Trap;
    const addr: usize = @intCast(addr_i);
    const n = sizeOf(ty);
    if (n == 0) return;
    if (addr > g_mem.len or n > g_mem.len - addr) return error.Trap;
    const u: u64 = @bitCast(val);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const sh: u6 = @intCast(8 * i);
        g_mem[addr + i] = @truncate(u >> sh);
    }
}

fn allocFrameMem(f: *const ir.Function) RunError!u32 {
    const bytes: usize = @as(usize, f.nmem) * 8;
    const base: usize = (g_mem_sp + 7) & ~@as(usize, 7);
    try ensureMem(base + bytes);
    if (base > g_mem.len or bytes > g_mem.len - base) return error.StackOverflow;
    if (bytes > 0) @memset(g_mem[base .. base + bytes], 0);
    g_mem_sp = base + bytes;
    return @intCast(base);
}


fn ld8(p: i64) RunError!u8 {
    return @intCast(try loadMem(p, .i8, .i32, true));
}
fn st8(p: i64, b: u8) RunError!void {
    try writeMem(p, .i8, b);
}
fn strLenC(p: i64) RunError!usize {
    var n: usize = 0;
    while (n < g_mem.len) : (n += 1) {
        if (try ld8(p + @as(i64, @intCast(n))) == 0) return n;
    }
    return error.Trap;
}
fn heapAlloc(size: u64) RunError!i64 {
    if (size > g_mem.len / 4) return 0;
    const total_u: u64 = (size + 31) & ~@as(u64, 15); // 16-byte header + aligned body
    const total: usize = @intCast(total_u);
    if (g_heap_sp < total + g_mem_sp + 4096) return 0;
    g_heap_sp = (g_heap_sp - total) & ~@as(usize, 15);
    try writeMem(@intCast(g_heap_sp), .i64, @intCast(size));
    return @intCast(g_heap_sp + 16);
}


fn byteInSet(ch: u8, setp: i64) RunError!bool {
    var i: i64 = 0;
    while (true) : (i += 1) {
        const c = try ld8(setp + i);
        if (c == 0) return false;
        if (c == ch) return true;
    }
}

fn isWsByte(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\n' or ch == '\r' or ch == 11 or ch == 12;
}

fn digitVal(ch: u8) i32 {
    if (ch >= '0' and ch <= '9') return @as(i32, ch - '0');
    if (ch >= 'a' and ch <= 'z') return @as(i32, ch - 'a') + 10;
    if (ch >= 'A' and ch <= 'Z') return @as(i32, ch - 'A') + 10;
    return -1;
}

fn runStrto(vals: []const i64) RunError!i64 {
    const orig = vals[0];
    var p = orig;
    while (isWsByte(try ld8(p))) : (p += 1) {}
    var neg = false;
    if ((try ld8(p)) == '-') {
        neg = true;
        p += 1;
    } else if ((try ld8(p)) == '+') {
        p += 1;
    }
    var base: i32 = @truncate(vals[2]);
    if (base == 0) {
        if ((try ld8(p)) == '0') {
            const c1 = try ld8(p + 1);
            if ((c1 == 'x' or c1 == 'X') and digitVal(try ld8(p + 2)) >= 0 and digitVal(try ld8(p + 2)) < 16) base = 16 else base = 8;
        } else {
            base = 10;
        }
    }
    if (base == 16 and (try ld8(p)) == '0') {
        const c1 = try ld8(p + 1);
        if (c1 == 'x' or c1 == 'X') {
            const c2 = digitVal(try ld8(p + 2));
            if (c2 >= 0 and c2 < 16) p += 2;
        }
    }
    const digits_start = p;
    var v: u64 = 0;
    while (true) : (p += 1) {
        const d = digitVal(try ld8(p));
        if (d < 0 or d >= base) break;
        v = v * @as(u64, @intCast(base)) + @as(u64, @intCast(d));
        if (v > 0x7fffffff) v = 0xffffffff;
    }
    if (vals[1] != 0) try writeMem(vals[1], .ptr, if (p != digits_start) p else orig);
    const raw: u32 = if (neg) @truncate(0 -% v) else @truncate(v);
    return c32(@as(i32, @bitCast(raw)));
}


fn interpCallSync(prog: *const ir.Program, fn_raw: i64, args: []const i64) RunError!i64 {
    const callee: u32 = @intCast(if (fn_raw >= ir.FPTR_TAG) fn_raw - ir.FPTR_TAG else fn_raw);
    if (callee >= prog.nfuncs) return error.BadIr;
    const saved_depth = depth;
    if (saved_depth == 0 or saved_depth >= MAX_FRAMES) return error.StackOverflow;
    const cf = &prog.funcs[callee];
    if (cf.nblocks == 0) return error.BadIr;
    const caller = &g_frames[saved_depth - 1];
    const tmp_slot: u32 = cf.nvals + 8;
    try ensureFrameVals(caller, tmp_slot + 64);
    const saved_wdst = caller.waiting_dst;
    caller.waiting_dst = tmp_slot;
    caller.vals[tmp_slot] = 0;

    const nf = &g_frames[saved_depth];
    nf.waiting_dst = ir.NO_VAL;
    nf.fn_idx = callee;
    try ensureFrameVals(nf, cf.nvals + 16);
    nf.membase = try allocFrameMem(cf);
    nf.va_base = 0;
    nf.args = @splat(0);
    for (args, 0..) |a, k| {
        if (k < ir.MAX_ARGS) nf.args[k] = a;
    }
    nf.ip = cf.blocks[0].first;
    nf.blk = 0;
    nf.prev = ir.NO_BLOCK;
    depth = saved_depth + 1;
    const entry_exit = g_exit_req;
    while (depth > saved_depth and g_exit_req == entry_exit) {
        _ = try interpStep(prog);
    }
    const res = caller.vals[tmp_slot];
    caller.waiting_dst = saved_wdst;
    return res;
}

fn runAtexitCallbacks(prog: *const ir.Program) void {
    while (g_atexit_cnt > 0) {
        g_atexit_cnt -= 1;
        _ = interpCallSync(prog, g_atexit_fns[g_atexit_cnt], &.{}) catch return;
    }
}

fn swapMemBytes(a: i64, b: i64, size: u32) RunError!void {
    var i: u32 = 0;
    while (i < size) : (i += 1) {
        const t = try ld8(a + i);
        try st8(a + i, try ld8(b + i));
        try st8(b + i, t);
    }
}

fn siftDown(prog: *const ir.Program, base: i64, start: u64, end_n: u64, size: u32, cmp_raw: i64) RunError!void {
    var root = start;
    while (root * 2 + 1 < end_n) {
        var child = root * 2 + 1;
        if (child + 1 < end_n) {
            const c1 = try interpCallSync(prog, cmp_raw, &.{ base + @as(i64, @intCast(child * size)), base + @as(i64, @intCast((child + 1) * size)) });
            if (c1 < 0) child += 1;
        }
        const cmp_rc = try interpCallSync(prog, cmp_raw, &.{ base + @as(i64, @intCast(root * size)), base + @as(i64, @intCast(child * size)) });
        if (cmp_rc < 0) {
            try swapMemBytes(base + @as(i64, @intCast(root * size)), base + @as(i64, @intCast(child * size)), size);
            root = child;
        } else {
            break;
        }
    }
}

fn runQsort(prog: *const ir.Program, base: i64, n: u64, size: u32, cmp_raw: i64) RunError!void {
    if (size == 0 or n < 2) return;
    var start: u64 = n / 2;
    while (start > 0) {
        start -= 1;
        try siftDown(prog, base, start, n, size, cmp_raw);
    }
    var end_n = n;
    while (end_n > 1) {
        end_n -= 1;
        try swapMemBytes(base, base + @as(i64, @intCast(end_n * size)), size);
        try siftDown(prog, base, 0, end_n, size, cmp_raw);
    }
}

fn fileSlotFromPtr(p: i64) ?usize {
    if (p < FILE_HANDLE_BASE) return null;
    const off = p - FILE_HANDLE_BASE;
    if (@mod(off, 8) != 0) return null;
    const idx: usize = @intCast(@divTrunc(off, 8));
    if (idx >= g_files.len or !g_files[idx].open) return null;
    return idx;
}

fn readCStringAlloc(p: i64, buf: []u8) RunError![]const u8 {
    var i: usize = 0;
    while (i < buf.len - 1) : (i += 1) {
        const ch = try ld8(p + @as(i64, @intCast(i)));
        buf[i] = ch;
        if (ch == 0) return buf[0..i];
    }
    buf[buf.len - 1] = 0;
    return buf[0 .. buf.len - 1];
}

fn runFileOpen(pvals: []const i64) RunError!i64 {
    const io = g_io orelse return 0;
    var pbuf: [1024]u8 = undefined;
    var mbuf: [32]u8 = undefined;
    const path = try readCStringAlloc(pvals[0], &pbuf);
    const mode = try readCStringAlloc(pvals[1], &mbuf);
    if (mode.len == 0) return 0;
    const plus = std.mem.indexOfScalar(u8, mode, '+') != null;
    var f: std.Io.File = undefined;
    var pos: u64 = 0;
    const append = mode[0] == 'a';
    if (mode[0] == 'r') {
        f = std.Io.Dir.cwd().openFile(io, path, .{ .mode = if (plus) .read_write else .read_only }) catch return 0;
    } else if (mode[0] == 'w') {
        f = std.Io.Dir.cwd().createFile(io, path, .{ .read = plus, .truncate = true }) catch return 0;
    } else if (mode[0] == 'a') {
        f = std.Io.Dir.cwd().createFile(io, path, .{ .read = plus, .truncate = false }) catch return 0;
        pos = f.length(io) catch 0;
    } else return 0;
    var idx: usize = 1;
    while (idx < g_files.len and g_files[idx].open) : (idx += 1) {}
    if (idx >= g_files.len) {
        f.close(io);
        return 0;
    }
    g_files[idx] = .{ .open = true, .pos = pos, .append = append, .f = f };
    return FILE_HANDLE_BASE + @as(i64, @intCast(idx)) * 8;
}

fn runSscanf(vals: []const i64) RunError!i64 {
    var sbuf: [2048]u8 = undefined;
    var fbuf: [256]u8 = undefined;
    const s = try readCStringAlloc(vals[0], &sbuf);
    const fmt = try readCStringAlloc(vals[1], &fbuf);
    var si: usize = 0;
    var fi: usize = 0;
    var out_idx: usize = 2;
    var matched: i64 = 0;
    while (fi < fmt.len) {
        const fc = fmt[fi];
        if (isWsByte(fc)) {
            fi += 1;
            while (si < s.len and isWsByte(s[si])) si += 1;
            continue;
        }
        if (fc != '%') {
            if (si >= s.len or s[si] != fc) return matched;
            si += 1;
            fi += 1;
            continue;
        }
        fi += 1;
        if (fi >= fmt.len) break;
        var is_long = false;
        if (fmt[fi] == 'l') {
            is_long = true;
            fi += 1;
        }
        if (fi >= fmt.len) break;
        const spec = fmt[fi];
        fi += 1;
        if (spec == '%') {
            if (si < s.len and s[si] == '%') { si += 1; continue; }
            return matched;
        }
        if (out_idx >= vals.len) break;
        const out_p = vals[out_idx];
        out_idx += 1;
        if (spec != 'c') {
            while (si < s.len and isWsByte(s[si])) si += 1;
        }
        if (si >= s.len) return matched;
        switch (spec) {
            'd', 'i', 'u', 'x', 'X' => {
                var neg = false;
                if (si < s.len and (s[si] == '-' or s[si] == '+')) {
                    neg = s[si] == '-';
                    si += 1;
                }
                const ds = si;
                var v: i64 = 0;
                while (si < s.len) {
                    const d = digitVal(s[si]);
                    const base: i32 = if (spec == 'x' or spec == 'X') 16 else 10;
                    if (d < 0 or d >= base) break;
                    v = v * base + d;
                    si += 1;
                }
                if (si == ds) return matched;
                if (neg) v = -v;
                if (out_p != 0) {
                    if (is_long) try writeMem(out_p, .i64, v) else try writeMem(out_p, .i32, v);
                }
                matched += 1;
            },
            's' => {
                const start = si;
                while (si < s.len and !isWsByte(s[si])) si += 1;
                var k: usize = start;
                while (k < si) : (k += 1) try st8(out_p + @as(i64, @intCast(k - start)), s[k]);
                try st8(out_p + @as(i64, @intCast(si - start)), 0);
                matched += 1;
            },
            'c' => {
                try st8(out_p, s[si]);
                si += 1;
                matched += 1;
            },
            else => return matched,
        }
    }
    return matched;
}

fn runLibcall(prog: *const ir.Program, lf: ir.LibFn, vals: []const i64) RunError!i64 {
    switch (lf) {
        .strlen => {
            return @intCast(try strLenC(vals[0]));
        },
        .strcmp => {
            var i: i64 = 0;
            while (true) : (i += 1) {
                const a = try ld8(vals[0] + i);
                const b = try ld8(vals[1] + i);
                if (a != b) return c32(@as(i64, a) - @as(i64, b));
                if (a == 0) return 0;
            }
        },
        .strncmp => {
            const n = vals[2];
            var i: i64 = 0;
            while (i < n) : (i += 1) {
                const a = try ld8(vals[0] + i);
                const b = try ld8(vals[1] + i);
                if (a != b) return c32(@as(i64, a) - @as(i64, b));
                if (a == 0) return 0;
            }
            return 0;
        },
        .strcpy => {
            var i: i64 = 0;
            while (true) : (i += 1) {
                const c = try ld8(vals[1] + i);
                try st8(vals[0] + i, c);
                if (c == 0) break;
            }
            return vals[0];
        },
        .strncpy => {
            const n = vals[2];
            var i: i64 = 0;
            var ended = false;
            while (i < n) : (i += 1) {
                const c: u8 = if (ended) 0 else try ld8(vals[1] + i);
                if (c == 0) ended = true;
                try st8(vals[0] + i, c);
            }
            return vals[0];
        },
        .strcat => {
            const dl = try strLenC(vals[0]);
            const dli: i64 = @intCast(dl);
            var i: i64 = 0;
            while (true) : (i += 1) {
                const c = try ld8(vals[1] + i);
                try st8(vals[0] + dli + i, c);
                if (c == 0) break;
            }
            return vals[0];
        },
        .strchr => {
            const ch: u8 = @truncate(@as(u64, @bitCast(vals[1])));
            var i: i64 = 0;
            while (true) : (i += 1) {
                const c = try ld8(vals[0] + i);
                if (c == ch) return vals[0] + i;
                if (c == 0) return 0;
            }
        },
        .memcpy => {
            const n = vals[2];
            var i: i64 = 0;
            while (i < n) : (i += 1) try st8(vals[0] + i, try ld8(vals[1] + i));
            return vals[0];
        },
        .memmove => {
            const n = vals[2];
            if (vals[0] <= vals[1]) {
                var i: i64 = 0;
                while (i < n) : (i += 1) try st8(vals[0] + i, try ld8(vals[1] + i));
            } else {
                var i: i64 = n;
                while (i > 0) {
                    i -= 1;
                    try st8(vals[0] + i, try ld8(vals[1] + i));
                }
            }
            return vals[0];
        },
        .memset => {
            const ch: u8 = @truncate(@as(u64, @bitCast(vals[1])));
            const n = vals[2];
            var i: i64 = 0;
            while (i < n) : (i += 1) try st8(vals[0] + i, ch);
            return vals[0];
        },
        .memcmp => {
            const n = vals[2];
            var i: i64 = 0;
            while (i < n) : (i += 1) {
                const a = try ld8(vals[0] + i);
                const b = try ld8(vals[1] + i);
                if (a != b) return c32(@as(i64, a) - @as(i64, b));
            }
            return 0;
        },
        .malloc => return heapAlloc(@bitCast(vals[0])),
        .calloc => {
            const u: u64 = @bitCast(vals[0]);
            const v: u64 = @bitCast(vals[1]);
            if (u != 0 and v > g_mem.len) return 0;
            const total = u * v;
            const p = try heapAlloc(total);
            if (p == 0) return 0;
            var i: i64 = 0;
            while (i < @as(i64, @intCast(total))) : (i += 1) try st8(p + i, 0);
            return p;
        },
        .realloc => {
            const p_old = vals[0];
            const new_n = @as(u64, @bitCast(vals[1]));
            if (p_old == 0) return heapAlloc(new_n);
            if (new_n == 0) return 0;
            const old_n_raw = try loadMem(p_old - 16, .i64, .i64, true);
            const old_n: u64 = @intCast(old_n_raw);
            const np = try heapAlloc(new_n);
            if (np == 0) return 0;
            const cnt = @min(old_n, new_n);
            var i: u64 = 0;
            while (i < cnt) : (i += 1) try st8(np + @as(i64, @intCast(i)), try ld8(p_old + @as(i64, @intCast(i))));
            return np;
        },
        .free => return 0,
        .abs => {
            const v: i32 = @truncate(vals[0]);
            return c32(if (v < 0) -v else v);
        },
        .strncat => {
            const dl: i64 = @intCast(try strLenC(vals[0]));
            const n = vals[2];
            var i: i64 = 0;
            while (i < n) : (i += 1) {
                const c = try ld8(vals[1] + i);
                if (c == 0) break;
                try st8(vals[0] + dl + i, c);
            }
            try st8(vals[0] + dl + i, 0);
            return vals[0];
        },
        .strrchr => {
            const ch: u8 = @truncate(@as(u64, @bitCast(vals[1])));
            var i: i64 = 0;
            var found: i64 = 0;
            while (true) : (i += 1) {
                const c = try ld8(vals[0] + i);
                if (c == ch) found = vals[0] + i;
                if (c == 0) break;
            }
            return found;
        },
        .strspn => {
            var i: i64 = 0;
            while (true) : (i += 1) {
                const c = try ld8(vals[0] + i);
                if (c == 0 or !(try byteInSet(c, vals[1]))) break;
            }
            return i;
        },
        .strcspn => {
            var i: i64 = 0;
            while (true) : (i += 1) {
                const c = try ld8(vals[0] + i);
                if (c == 0 or (try byteInSet(c, vals[1]))) break;
            }
            return i;
        },
        .strpbrk => {
            var i: i64 = 0;
            while (true) : (i += 1) {
                const c = try ld8(vals[0] + i);
                if (c == 0) return 0;
                if (try byteInSet(c, vals[1])) return vals[0] + i;
            }
        },
        .strstr => {
            if ((try ld8(vals[1])) == 0) return vals[0];
            var i: i64 = 0;
            while (true) : (i += 1) {
                if ((try ld8(vals[0] + i)) == 0) return 0;
                var j: i64 = 0;
                var ok = true;
                while (true) : (j += 1) {
                    const nc = try ld8(vals[1] + j);
                    if (nc == 0) break;
                    if (nc != (try ld8(vals[0] + i + j))) {
                        ok = false;
                        break;
                    }
                }
                if (ok) return vals[0] + i;
            }
        },
        .memchr => {
            const ch: u8 = @truncate(@as(u64, @bitCast(vals[1])));
            const n = vals[2];
            var i: i64 = 0;
            while (i < n) : (i += 1) {
                if ((try ld8(vals[0] + i)) == ch) return vals[0] + i;
            }
            return 0;
        },
        .strtok => {
            var p: i64 = if (vals[0] != 0) vals[0] else g_strtok_next;
            if (p == 0) return 0;
            while (true) {
                const c = try ld8(p);
                if (c == 0 or !(try byteInSet(c, vals[1]))) break;
                p += 1;
            }
            if ((try ld8(p)) == 0) {
                g_strtok_next = 0;
                return 0;
            }
            const start = p;
            while (true) : (p += 1) {
                const c = try ld8(p);
                if (c == 0) break;
                if (try byteInSet(c, vals[1])) {
                    try st8(p, 0);
                    g_strtok_next = p + 1;
                    return start;
                }
            }
            g_strtok_next = 0;
            return start;
        },
        .strtol => return runStrto(vals),
        .strtoul => return runStrto(vals),
        .rand => {
            g_rand_seed = g_rand_seed *% 214013 +% 2531011;
            return @as(i64, (g_rand_seed >> 16) & 0x7fff);
        },
        .srand => {
            g_rand_seed = @truncate(@as(u64, @bitCast(vals[0])));
            return 0;
        },
        .exit => {
            g_exit_code = @truncate(vals[0]);
            g_exit_req = true;
            return 0;
        },
        .sin => return bitsF64(@sin(f64Of(vals[0]))),
        .cos => return bitsF64(@cos(f64Of(vals[0]))),
        .tan => return bitsF64(@tan(f64Of(vals[0]))),
        .asin => return bitsF64(std.math.asin(f64Of(vals[0]))),
        .acos => return bitsF64(std.math.acos(f64Of(vals[0]))),
        .atan => return bitsF64(std.math.atan(f64Of(vals[0]))),
        .atan2 => return bitsF64(std.math.atan2(f64Of(vals[0]), f64Of(vals[1]))),
        .exp => return bitsF64(@exp(f64Of(vals[0]))),
        .log => return bitsF64(@log(f64Of(vals[0]))),
        .log10 => return bitsF64(std.math.log10(f64Of(vals[0]))),
        .pow => return bitsF64(std.math.pow(f64, f64Of(vals[0]), f64Of(vals[1]))),
        .fmod => return bitsF64(@rem(f64Of(vals[0]), f64Of(vals[1]))),
        .fopen => return runFileOpen(vals),
        .fclose => {
            if (fileSlotFromPtr(vals[0])) |idx| {
                if (g_io) |io| {
                    g_files[idx].f.close(io);
                    g_files[idx].open = false;
                }
                return 0;
            }
            return -1;
        },
        .fgetc => {
            const idx = fileSlotFromPtr(vals[0]) orelse return -1;
            const io = g_io orelse return -1;
            var b: [1]u8 = .{0};
            const n = g_files[idx].f.readPositional(io, &.{&b}, g_files[idx].pos) catch return -1;
            if (n == 0) return -1;
            g_files[idx].pos += 1;
            return b[0];
        },
        .fputc => {
            const idx = fileSlotFromPtr(vals[1]) orelse return -1;
            const io = g_io orelse return -1;
            if (g_files[idx].append) g_files[idx].pos = g_files[idx].f.length(io) catch 0;
            const ch: u8 = @truncate(@as(u64, @bitCast(vals[0])));
            g_files[idx].f.writePositionalAll(io, &.{ch}, g_files[idx].pos) catch return -1;
            g_files[idx].pos += 1;
            return ch;
        },
        .ftell => {
            const idx = fileSlotFromPtr(vals[0]) orelse return -1;
            return @truncate(@as(i64, @intCast(g_files[idx].pos)));
        },
        .fseek => {
            const idx = fileSlotFromPtr(vals[0]) orelse return -1;
            const off: i64 = vals[1];
            const wh = vals[2];
            const io = g_io orelse return -1;
            const target: i64 = switch (wh) {
                0 => off,
                1 => @as(i64, @intCast(g_files[idx].pos)) + off,
                2 => @as(i64, @intCast(g_files[idx].f.length(io) catch return -1)) + off,
                else => return -1,
            };
            if (target < 0) return -1;
            g_files[idx].pos = @intCast(target);
            return 0;
        },
        .remove => {
            const io = g_io orelse return -1;
            var pbuf: [1024]u8 = undefined;
            const path = try readCStringAlloc(vals[0], &pbuf);
            std.Io.Dir.cwd().deleteFile(io, path) catch return -1;
            return 0;
        },
        .qsort => {
            if (vals[1] > 0) try runQsort(prog, vals[0], @intCast(vals[1]), @intCast(vals[2]), vals[3]);
            return 0;
        },
        .bsearch => {
            const n: i64 = vals[2];
            const size: i64 = vals[3];
            if (n <= 0 or size <= 0) return 0;
            var lo: i64 = 0;
            var hi: i64 = n - 1;
            while (lo <= hi) {
                const mid = @divTrunc(lo + hi, 2);
                const ep = vals[1] + mid * size;
                const c = try interpCallSync(prog, vals[4], &.{ vals[0], ep });
                if (c == 0) return ep;
                if (c < 0) hi = mid - 1 else lo = mid + 1;
            }
            return 0;
        },
        .atexit => {
            if (g_atexit_cnt >= g_atexit_fns.len) return -1;
            g_atexit_fns[g_atexit_cnt] = vals[0];
            g_atexit_cnt += 1;
            return 0;
        },
        .sscanf => return runSscanf(vals),
        .atoi => {
            var p = vals[0];
            while (true) : (p += 1) {
                const ch = try ld8(p);
                if (ch != ' ' and ch != '\t' and ch != '\n' and ch != '\r' and ch != 11 and ch != 12) break;
            }
            var neg = false;
            if ((try ld8(p)) == '-') {
                neg = true;
                p += 1;
            } else if ((try ld8(p)) == '+') {
                p += 1;
            }
            var v: i64 = 0;
            while (true) : (p += 1) {
                const ch = try ld8(p);
                if (ch < '0' or ch > '9') break;
                v = v * 10 + (ch - '0');
            }
            return c32(if (neg) -v else v);
        },
    }
}

pub var out_buf: []u8 = &.{};
pub var out_len: usize = 0;

fn ensureOutBuf(need: usize) RunError!void {
    if (out_buf.len >= need) return;
    const a = std.heap.page_allocator;
    var nc: usize = if (out_buf.len == 0) (1 << 20) else out_buf.len * 2;
    while (nc < need) nc *= 2;
    const ns = try a.alloc(u8, nc);
    if (out_buf.len > 0) {
        @memcpy(ns[0..@min(out_len, out_buf.len)], out_buf[0..@min(out_len, out_buf.len)]);
        a.free(out_buf);
    }
    out_buf = ns;
}
fn outByte(b: u8) RunError!void {
    if (sink_ptr >= 0) {
        try writeMem(sink_ptr + @as(i64, @intCast(out_len)), .i8, b);
        out_len += 1;
        return;
    }
    try ensureOutBuf(out_len + 1);
    out_buf[out_len] = b;
    out_len += 1;
}
fn outSlice(t: []const u8) RunError!void {
    if (sink_ptr >= 0) {
        for (t) |b| try outByte(b);
        return;
    }
    try ensureOutBuf(out_len + t.len);
    @memcpy(out_buf[out_len .. out_len + t.len], t);
    out_len += t.len;
}
fn readCStr(addr_i: i64, buf: []u8) RunError![]const u8 {
    if (addr_i < 0) return error.Trap;
    const start: usize = @intCast(addr_i);
    var n: usize = 0;
    while (true) {
        const a = start + n;
        if (a >= g_mem.len) return error.Trap;
        const b = g_mem[a];
        if (b == 0) break;
        if (n >= buf.len) return error.Trap;
        buf[n] = b;
        n += 1;
    }
    return buf[0..n];
}
fn emitFormattedUnsigned(mag: u64, sign: u8, base: u64, upper: bool, zero: bool, left: bool, width: usize) RunError!void {
    var digits: [70]u8 = undefined;
    var nd: usize = 0;
    var m = mag;
    const hexchars = if (upper) "0123456789ABCDEF" else "0123456789abcdef";
    if (m == 0) {
        digits[0] = '0';
        nd = 1;
    }
    while (m > 0) {
        const d: usize = @intCast(m % base);
        m /= base;
        digits[nd] = if (base == 16) hexchars[d] else @as(u8, '0') + @as(u8, @intCast(d));
        nd += 1;
    }
    var dbuf: [70]u8 = undefined;
    var i: usize = 0;
    while (i < nd) : (i += 1) dbuf[i] = digits[nd - 1 - i];
    const total = nd + @as(usize, if (sign != 0) 1 else 0);
    if (!left and !zero) {
        var pad: usize = if (width > total) width - total else 0;
        while (pad > 0) : (pad -= 1) try outByte(' ');
    }
    if (sign != 0) try outByte(sign);
    if (!left and zero) {
        var pad: usize = if (width > total) width - total else 0;
        while (pad > 0) : (pad -= 1) try outByte('0');
    }
    try outSlice(dbuf[0..nd]);
    if (left) {
        var pad: usize = if (width > total) width - total else 0;
        while (pad > 0) : (pad -= 1) try outByte(' ');
    }
}
fn emitFormattedStr(str: []const u8, zero: bool, left: bool, width: usize) RunError!void {
    const pad: usize = if (width > str.len) width - str.len else 0;
    if (!left) {
        var i: usize = 0;
        while (i < pad) : (i += 1) try outByte(if (zero) '0' else ' ');
    }
    try outSlice(str);
    if (left) {
        var i: usize = 0;
        while (i < pad) : (i += 1) try outByte(' ');
    }
}

const MAX_FP_PREC = 300;

/// Exact decimal expansion of a finite non-negative f64: value = int.frac.
const BigDec = struct {
    int_buf: [420]u8 = undefined,
    int_len: usize = 0,
    frac_buf: [1100]u8 = undefined,
    frac_len: usize = 0,
};

const SciResult = struct {
    kept: [MAX_FP_PREC + 2]u8 = undefined,
    len: usize = 0,
    exp10: i32 = 0,
    zero: bool = false,
};

fn bigMulSmall(limbs: []u32, n: *usize, m: u32) void {
    var carry: u64 = 0;
    var i: usize = 0;
    while (i < n.*) : (i += 1) {
        const cur: u64 = @as(u64, limbs[i]) * m + carry;
        limbs[i] = @intCast(cur % 1000000000);
        carry = cur / 1000000000;
    }
    while (carry > 0 and n.* < limbs.len) {
        limbs[n.*] = @intCast(carry % 1000000000);
        carry /= 1000000000;
        n.* += 1;
    }
}

fn bigToDigits(limbs: []const u32, n: usize, out: []u8) usize {
    var w: usize = 0;
    var i = n;
    while (i > 0) {
        i -= 1;
        const v = limbs[i];
        if (i == n - 1) {
            var tmp: [10]u8 = undefined;
            const t = std.fmt.bufPrint(&tmp, "{d}", .{v}) catch unreachable;
            @memcpy(out[w .. w + t.len], t);
            w += t.len;
        } else {
            var div: u32 = 100000000;
            while (div > 0) : (div /= 10) {
                out[w] = @intCast('0' + (v / div) % 10);
                w += 1;
            }
        }
    }
    return w;
}

fn toDecimal(v: f64, db: *BigDec) void {
    const bits: u64 = @bitCast(v);
    const exp_bits: u32 = @intCast((bits >> 52) & 0x7ff);
    const frac: u64 = bits & ((@as(u64, 1) << 52) - 1);
    var mant: u64 = undefined;
    var e2: i32 = undefined;
    if (exp_bits == 0) {
        mant = frac;
        e2 = -1074;
    } else {
        mant = frac | (@as(u64, 1) << 52);
        e2 = @as(i32, @intCast(exp_bits)) - 1075;
    }
    var limbs: [160]u32 = undefined;
    var x = mant;
    var n: usize = 0;
    while (x > 0) {
        limbs[n] = @intCast(x % 1000000000);
        x /= 1000000000;
        n += 1;
    }
    if (n == 0) {
        limbs[0] = 0;
        n = 1;
    }
    var scale: usize = 0;
    if (e2 >= 0) {
        var k: i32 = 0;
        while (k < e2) : (k += 1) bigMulSmall(limbs[0..], &n, 2);
    } else {
        const kk: i32 = -e2;
        var k: i32 = 0;
        while (k < kk) : (k += 1) bigMulSmall(limbs[0..], &n, 5);
        scale = @intCast(kk);
    }
    var digits: [1000]u8 = undefined;
    const dlen = bigToDigits(limbs[0..n], n, &digits);
    if (scale == 0) {
        @memcpy(db.int_buf[0..dlen], digits[0..dlen]);
        db.int_len = dlen;
        db.frac_len = 0;
    } else if (dlen > scale) {
        const il = dlen - scale;
        @memcpy(db.int_buf[0..il], digits[0..il]);
        db.int_len = il;
        @memcpy(db.frac_buf[0..scale], digits[il..dlen]);
        db.frac_len = scale;
    } else {
        db.int_buf[0] = '0';
        db.int_len = 1;
        const lead = scale - dlen;
        var i: usize = 0;
        while (i < lead) : (i += 1) db.frac_buf[i] = '0';
        @memcpy(db.frac_buf[lead .. lead + dlen], digits[0..dlen]);
        db.frac_len = scale;
    }
}

/// Round db to `p` digits after the decimal point (round-half-even) and format.
fn roundFixed(db: *const BigDec, p: usize, out: []u8) RunError![]const u8 {
    var frac: [MAX_FP_PREC + 2]u8 = undefined;
    var round_up = false;
    if (db.frac_len > p) {
        const c = db.frac_buf[p];
        if (c > '5') {
            round_up = true;
        } else if (c == '5') {
            var rest = false;
            var i = p + 1;
            while (i < db.frac_len) : (i += 1) {
                if (db.frac_buf[i] != '0') {
                    rest = true;
                    break;
                }
            }
            if (rest) {
                round_up = true;
            } else {
                const last: u8 = if (p > 0) db.frac_buf[p - 1] else db.int_buf[db.int_len - 1];
                round_up = ((last - '0') & 1) == 1;
            }
        }
        var i: usize = 0;
        while (i < p) : (i += 1) frac[i] = db.frac_buf[i];
    } else {
        var i: usize = 0;
        while (i < db.frac_len) : (i += 1) frac[i] = db.frac_buf[i];
        while (i < p) : (i += 1) frac[i] = '0';
    }
    var intbuf: [440]u8 = undefined;
    @memcpy(intbuf[0..db.int_len], db.int_buf[0..db.int_len]);
    var ilen = db.int_len;
    if (round_up) {
        var k: usize = p;
        var carry = true;
        while (k > 0 and carry) {
            k -= 1;
            if (frac[k] == '9') {
                frac[k] = '0';
            } else {
                frac[k] += 1;
                carry = false;
            }
        }
        if (carry) {
            var j: usize = ilen;
            var c2 = true;
            while (j > 0 and c2) {
                j -= 1;
                if (intbuf[j] == '9') {
                    intbuf[j] = '0';
                } else {
                    intbuf[j] += 1;
                    c2 = false;
                }
            }
            if (c2) {
                var m: usize = ilen;
                while (m > 0) : (m -= 1) intbuf[m] = intbuf[m - 1];
                intbuf[0] = '1';
                ilen += 1;
            }
        }
    }
    if (ilen + 1 + p > out.len) return error.Trap;
    var w: usize = 0;
    @memcpy(out[0..ilen], intbuf[0..ilen]);
    w = ilen;
    if (p > 0) {
        out[w] = '.';
        w += 1;
        @memcpy(out[w .. w + p], frac[0..p]);
        w += p;
    }
    return out[0..w];
}

/// Round the value to `nsig` significant decimal digits (round-half-even).
fn roundSig(db: *const BigDec, nsig: usize, res: *SciResult) void {
    var stream: [1200]u8 = undefined;
    var slen: usize = 0;
    var exp10: i32 = 0;
    var zero = false;
    if (db.int_len == 1 and db.int_buf[0] == '0') {
        var j: usize = 0;
        while (j < db.frac_len and db.frac_buf[j] == '0') : (j += 1) {}
        if (j == db.frac_len) {
            zero = true;
        } else {
            const cnt = db.frac_len - j;
            @memcpy(stream[0..cnt], db.frac_buf[j..db.frac_len]);
            slen = cnt;
            exp10 = -1 - @as(i32, @intCast(j));
        }
    } else {
        @memcpy(stream[0..db.int_len], db.int_buf[0..db.int_len]);
        slen = db.int_len;
        if (db.frac_len > 0) {
            @memcpy(stream[slen .. slen + db.frac_len], db.frac_buf[0..db.frac_len]);
            slen += db.frac_len;
        }
        exp10 = @as(i32, @intCast(db.int_len)) - 1;
    }
    res.zero = zero;
    res.len = nsig;
    if (zero) {
        @memset(res.kept[0..nsig], '0');
        res.exp10 = 0;
        return;
    }
    res.exp10 = exp10;
    var i: usize = 0;
    while (i < nsig) : (i += 1) {
        res.kept[i] = if (i < slen) stream[i] else '0';
    }
    var round_up = false;
    if (slen > nsig) {
        const c = stream[nsig];
        if (c > '5') {
            round_up = true;
        } else if (c == '5') {
            var rest = false;
            var k = nsig + 1;
            while (k < slen) : (k += 1) {
                if (stream[k] != '0') {
                    rest = true;
                    break;
                }
            }
            if (rest) {
                round_up = true;
            } else {
                round_up = ((res.kept[nsig - 1] - '0') & 1) == 1;
            }
        }
    }
    if (round_up) {
        var k: usize = nsig;
        var carry = true;
        while (k > 0 and carry) {
            k -= 1;
            if (res.kept[k] == '9') {
                res.kept[k] = '0';
            } else {
                res.kept[k] += 1;
                carry = false;
            }
        }
        if (carry) {
            var m: usize = nsig;
            while (m > 1) : (m -= 1) res.kept[m - 1] = res.kept[m - 2];
            res.kept[0] = '1';
            res.exp10 += 1;
        }
    }
}

fn fmtSci(out: []u8, res: *const SciResult, prec: usize, upper: bool) RunError![]const u8 {
    const need = 1 + (1 + prec) + 6;
    if (need > out.len) return error.Trap;
    var w: usize = 0;
    out[w] = res.kept[0];
    w += 1;
    if (prec > 0) {
        out[w] = '.';
        w += 1;
        @memcpy(out[w .. w + prec], res.kept[1 .. 1 + prec]);
        w += prec;
    }
    out[w] = if (upper) 'E' else 'e';
    w += 1;
    var e = res.exp10;
    if (e < 0) {
        out[w] = '-';
        e = -e;
    } else {
        out[w] = '+';
    }
    w += 1;
    if (e < 10) {
        out[w] = '0';
        out[w + 1] = @intCast('0' + @as(u8, @intCast(e)));
        w += 2;
    } else {
        var eb: [12]u8 = undefined;
        const es = std.fmt.bufPrint(&eb, "{d}", .{e}) catch return error.Trap;
        if (w + es.len > out.len) return error.Trap;
        @memcpy(out[w .. w + es.len], es);
        w += es.len;
    }
    return out[0..w];
}

fn stripTrailingFixed(text: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, text, '.') == null) return text;
    var n = text.len;
    while (n > 0 and text[n - 1] == '0') n -= 1;
    if (n > 0 and text[n - 1] == '.') n -= 1;
    return text[0..n];
}

/// Format a finite float for printf-style `%f/%e/%g` into `out` (magnitude
/// only: no sign, no padding). Exact decimal expansion with round-half-even.
fn fmtFloatCore(out: []u8, v: f64, spec: u8, prec_opt: ?usize) RunError![]const u8 {
    const lower_spec = if (spec >= 'A' and spec <= 'Z') spec + 32 else spec;
    const upper = spec != lower_spec;
    if (std.math.isNan(v)) return "nan";
    if (std.math.isInf(v)) return "inf";
    const av = @abs(v);
    var db: BigDec = .{};
    toDecimal(av, &db);
    switch (lower_spec) {
        'f' => {
            const p = @min(prec_opt orelse 6, MAX_FP_PREC);
            return roundFixed(&db, p, out);
        },
        'e' => {
            const p = @min(prec_opt orelse 6, MAX_FP_PREC);
            var res: SciResult = .{};
            roundSig(&db, p + 1, &res);
            return fmtSci(out, &res, p, upper);
        },
        'g' => {
            var p = prec_opt orelse 6;
            if (p == 0) p = 1;
            if (p > MAX_FP_PREC) p = MAX_FP_PREC;
            var res: SciResult = .{};
            roundSig(&db, p, &res);
            if (res.zero) {
                if (out.len < 1) return error.Trap;
                out[0] = '0';
                return out[0..1];
            }
            if (res.exp10 < -4 or res.exp10 >= @as(i32, @intCast(p))) {
                var sbuf: [MAX_FP_PREC + 20]u8 = undefined;
                const s = try fmtSci(&sbuf, &res, p - 1, upper);
                const epos = std.mem.indexOfAny(u8, s, "eE") orelse s.len;
                var mlen = epos;
                if (std.mem.indexOfScalar(u8, s[0..mlen], '.') != null) {
                    while (mlen > 0 and s[mlen - 1] == '0') mlen -= 1;
                    if (mlen > 0 and s[mlen - 1] == '.') mlen -= 1;
                }
                const tail_len = s.len - epos;
                if (mlen + tail_len > out.len) return error.Trap;
                @memcpy(out[0..mlen], s[0..mlen]);
                @memcpy(out[mlen .. mlen + tail_len], s[epos..]);
                return out[0 .. mlen + tail_len];
            }
            const dp: i64 = @as(i64, @intCast(p)) - 1 - @as(i64, res.exp10);
            const fprec: usize = if (dp > 0) @intCast(@min(dp, @as(i64, MAX_FP_PREC))) else 0;
            var fbuf: [MAX_FP_PREC + 500]u8 = undefined;
            const s = try roundFixed(&db, fprec, &fbuf);
            const trimmed = stripTrailingFixed(s);
            if (trimmed.len > out.len) return error.Trap;
            @memcpy(out[0..trimmed.len], trimmed);
            return out[0..trimmed.len];
        },
        else => return error.Trap,
    }
}

fn emitFormattedFloat(v: f64, spec: u8, width: usize, prec: ?usize, zero: bool, left: bool, plus: bool, space: bool) RunError!void {
    var core_buf: [820]u8 = undefined;
    const core = try fmtFloatCore(&core_buf, v, spec, prec);
    const neg = std.math.signbit(v);
    var sign_buf: [1]u8 = undefined;
    var sign: []const u8 = "";
    if (neg) {
        sign_buf[0] = '-';
        sign = sign_buf[0..1];
    } else if (plus) {
        sign_buf[0] = '+';
        sign = sign_buf[0..1];
    } else if (space) {
        sign_buf[0] = ' ';
        sign = sign_buf[0..1];
    }
    const total = sign.len + core.len;
    const pad: usize = if (width > total) width - total else 0;
    const zero_pad = zero and !left and !std.math.isNan(v) and !std.math.isInf(v);
    if (!left and !zero_pad) {
        var i: usize = 0;
        while (i < pad) : (i += 1) try outByte(' ');
    }
    try outSlice(sign);
    if (zero_pad) {
        var i: usize = 0;
        while (i < pad) : (i += 1) try outByte('0');
    }
    try outSlice(core);
    if (left) {
        var i: usize = 0;
        while (i < pad) : (i += 1) try outByte(' ');
    }
}

fn interpFormat(fmt: []const u8, vals: []const i64, ins: *const ir.Inst) RunError!i32 {
    const start_len = out_len;
    var argi: u8 = 0;
    var fi: usize = 0;
    while (fi < fmt.len) {
        const ch = fmt[fi];
        if (ch != '%') {
            try outByte(ch);
            fi += 1;
            continue;
        }
        fi += 1;
        if (fi >= fmt.len) return error.Trap;
        if (fmt[fi] == '%') {
            try outByte('%');
            fi += 1;
            continue;
        }
        var zero = false;
        var left = false;
        var plus = false;
        var space = false;
        while (fi < fmt.len) {
            switch (fmt[fi]) {
                '0' => {
        zero = true;
        fi += 1;
                },
                '-' => {
        left = true;
        fi += 1;
                },
                '+' => {
        plus = true;
        fi += 1;
                },
                ' ' => {
        space = true;
        fi += 1;
                },
                else => break,
            }
        }
        var width: usize = 0;
        if (fi < fmt.len and fmt[fi] == '*') {
            fi += 1;
            if (argi >= ins.nargs) return error.Trap;
            var wv: i64 = as32(vals[ins.args[argi]]);
            argi += 1;
            if (wv < 0) {
                left = true;
                wv = -wv;
            }
            width = @intCast(wv);
        } else {
            while (fi < fmt.len and fmt[fi] >= '0' and fmt[fi] <= '9') {
                width = width * 10 + (fmt[fi] - '0');
                fi += 1;
            }
        }
        var prec: ?usize = null;
        if (fi < fmt.len and fmt[fi] == '.') {
            fi += 1;
            if (fi < fmt.len and fmt[fi] == '*') {
                fi += 1;
                if (argi >= ins.nargs) return error.Trap;
                const pv: i64 = as32(vals[ins.args[argi]]);
                argi += 1;
                if (pv >= 0) prec = @intCast(pv);
            } else {
                var p: usize = 0;
                while (fi < fmt.len and fmt[fi] >= '0' and fmt[fi] <= '9') {
        p = p * 10 + (fmt[fi] - '0');
        fi += 1;
                }
                prec = p;
            }
        }
        var len_mod: u8 = 0;
        var is_hh = false;
        if (fi < fmt.len and (fmt[fi] == 'l' or fmt[fi] == 'h')) {
            const lc = fmt[fi];
            fi += 1;
            if (lc == 'h') {
                len_mod = 1;
                is_hh = true; // set true only if doubled below
                if (fi < fmt.len and fmt[fi] == 'h') {
                    fi += 1;
                } else {
                    is_hh = false;
                }
            } else {
                len_mod = 3; // single l: 32-bit long on Win64
                if (fi < fmt.len and fmt[fi] == 'l') {
                    fi += 1;
                    len_mod = 2; // ll: 64-bit
                }
            }
        } else if (fi < fmt.len and (fmt[fi] == 'L' or fmt[fi] == 'z' or fmt[fi] == 'j' or fmt[fi] == 't')) {
            fi += 1;
            len_mod = 2;
        }
        if (fi >= fmt.len) return error.Trap;
        const spec = fmt[fi];
        fi += 1;
        if (argi >= ins.nargs) return error.Trap;
        const rawv = vals[ins.args[argi]];
        const kind: i64 = (ins.imm >> @as(u6, @intCast(2 * argi))) & 3;
        // On this Win64 prototype `long` is 32-bit, so only `ll`
        // (two length letters) reads a 64-bit argument.
        const w64 = len_mod == 2;
        switch (spec) {
            'd', 'i' => {
                var v64: i64 = if (w64) rawv else @as(i64, as32(rawv));
                if (is_hh) v64 = @as(i64, @as(i8, @truncate(v64))) else if (len_mod == 1) v64 = @as(i64, @as(i16, @truncate(v64)));
                const neg = v64 < 0;
                var mag: u64 = undefined;
                if (neg) mag = @as(u64, @bitCast(-(v64 + 1))) + 1 else mag = @intCast(v64);
                const sign_ch: u8 = if (neg) '-' else if (plus) '+' else if (space) ' ' else 0;
                try emitFormattedUnsigned(mag, sign_ch, 10, false, zero, left, width);
            },
            'u' => {
                var mag: u64 = if (w64) @bitCast(rawv) else @as(u64, asU32(rawv));
                if (is_hh) mag &= 0xff else if (len_mod == 1) mag &= 0xffff;
                try emitFormattedUnsigned(mag, 0, 10, false, zero, left, width);
            },
            'o' => {
                var mag: u64 = if (w64) @bitCast(rawv) else @as(u64, asU32(rawv));
                            if (is_hh) mag &= 0xff else if (len_mod == 1) mag &= 0xffff;
                try emitFormattedUnsigned(mag, 0, 8, false, zero, left, width);
            },
            'x', 'X' => {
                var mag: u64 = if (w64) @bitCast(rawv) else @as(u64, asU32(rawv));
                            if (is_hh) mag &= 0xff else if (len_mod == 1) mag &= 0xffff;
                try emitFormattedUnsigned(mag, 0, 16, spec == 'X', zero, left, width);
            },
            'p' => {
                try emitFormattedUnsigned(@bitCast(rawv), 0, 16, false, true, false, 16);
            },
            'c' => {
                try outByte(@truncate(@as(u64, @bitCast(rawv))));
            },
            's' => {
                var sb: [1024]u8 = undefined;
                const str = try readCStr(rawv, &sb);
                try emitFormattedStr(str, zero, left, width);
            },
            'f', 'F', 'e', 'E', 'g', 'G' => {
                const dv: f64 = if (kind == 2) @bitCast(rawv) else @as(f64, @floatFromInt(as32(rawv)));
                try emitFormattedFloat(dv, spec, width, prec, zero, left, plus, space);
            },
            else => return error.Trap,
        }
        argi += 1;
    }
    return @intCast(out_len - start_len);
}

pub fn run(prog: *const ir.Program) RunError!i32 {
    if (prog.entry == ir.NO_BLOCK or prog.entry >= prog.nfuncs or prog.nfuncs == 0) return error.BadIr;
    try ensureMem(@max(@as(usize, MEM_SIZE), @as(usize, prog.global_size) + 65536));
    @memset(g_mem, 0);
    out_len = 0;
    if (prog.global_size > 0) @memcpy(g_mem[0..prog.global_size], prog.global_bytes[0..prog.global_size]);
    g_mem_sp = (prog.global_size + 7) & ~@as(usize, 7);
    g_heap_sp = g_mem.len;
    sink_ptr = -1;
    g_rand_seed = 1;
    g_strtok_next = 0;
    g_exit_req = false;
    g_exit_code = 0;
    g_atexit_cnt = 0;
    if (g_io) |io| {
        for (&g_files) |*gf| {
            if (gf.open) {
                gf.f.close(io);
                gf.open = false;
            }
        }
    }

    const ef = &prog.funcs[prog.entry];
    if (ef.nblocks == 0) return error.BadIr;
    depth = 1;
    g_frames[0].fn_idx = prog.entry;
    g_frames[0].waiting_dst = ir.NO_VAL;
    try ensureFrameVals(&g_frames[0], ef.nvals + 16);
    g_frames[0].membase = try allocFrameMem(ef);
    // Provide conventional argc=1 / argv={prog, NULL} when main takes arguments.
    if (ef.nparams >= 1) {
        const abase = (g_mem_sp + 7) & ~@as(usize, 7);
        try ensureMem(abase + 64);
        const sp: i64 = @intCast(abase);
        try writeMem(sp, .i64, @intCast(abase + 32)); // argv[0]
        try writeMem(sp + 8, .i64, 0); // argv[1] = NULL
        const nm = [4]u8{ 'z', 's', 'c', 0 };
        for (nm, 0..) |b, k| try st8(@intCast(abase + 32 + k), b);
        g_mem_sp = abase + 64;
        g_frames[0].args[0] = 1;
        g_frames[0].args[1] = @intCast(abase);
    }
    g_frames[0].ip = ef.blocks[0].first;
    g_frames[0].blk = 0;
    steps = 0;

    var main_ret: i32 = 0;
    mainloop: while (depth > 0 and !g_exit_req) {
        if (try interpStep(prog)) |rv| {
            main_ret = rv;
            break :mainloop;
        }
    }
    if (g_atexit_cnt > 0) {
        const saved_d = depth;
        if (depth == 0) depth = 1;
        runAtexitCallbacks(prog);
        depth = saved_d;
    }
    if (g_exit_req) return g_exit_code;
    return main_ret;
}
/// Position of `pred` in `succ`'s predecessor list, counted the way
/// `dom.build` fills `Cfg.preds` (ascending block index). `phi` inputs are
/// stored in that order.
fn predIndex(f: *const ir.Function, pred: u32, succ: u32) u8 {
    if (pred == ir.NO_BLOCK or succ == ir.NO_BLOCK or succ >= f.nblocks) return 0;
    var idx: u8 = 0;
    var b: u32 = 0;
    while (b < f.nblocks) : (b += 1) {
        const last = f.blocks[b].last;
        if (last == ir.NO_INST) continue;
        const ins = f.insts[last];
        const is_pred = switch (ins.op) {
            .br => ins.target == succ,
            .brcond => ins.target == succ or ins.target2 == succ,
            else => false,
        };
        if (!is_pred) continue;
        if (b == pred) return idx;
        idx += 1;
    }
    return idx;
}

fn interpStep(prog: *const ir.Program) RunError!?i32 {
    const frame = &g_frames[depth - 1];
    const f = &prog.funcs[frame.fn_idx];
    if (frame.ip == ir.NO_INST) return error.BadIr;
    const ins = &f.insts[frame.ip];
    steps += 1;

    switch (ins.op) {
        .arg => {
            if (ins.imm < 0 or ins.imm >= ir.MAX_ARGS) return error.BadIr;
            frame.vals[ins.dst] = frame.args[@intCast(ins.imm)];
            frame.ip = ins.next;
        },
        .iconst => {
            frame.vals[ins.dst] = if (ins.ty == .i64 or ins.ty == .ptr) ins.imm else c32(ins.imm);
            frame.ip = ins.next;
        },
        .ext => {
            const bits: u8 = if (ins.imm < 1 or ins.imm > 64) 64 else @intCast(ins.imm);
            const raw: u64 = @bitCast(frame.vals[ins.a]);
            const uns = (ins.flags & 1) != 0;
            const v = if (uns) zextFrom(raw, bits) else sextFrom(raw, bits);
            frame.vals[ins.dst] = canonical(ins.ty, v);
            frame.ip = ins.next;
        },
        .add, .sub, .mul, .sdiv, .srem, .udiv, .urem, .b_and, .b_or, .b_xor, .shl, .lshr, .ashr => {
            const w64 = ins.src_ty == .i64;
            if (w64) {
                const av = frame.vals[ins.a];
                const bv = frame.vals[ins.b];
                const au: u64 = @bitCast(av);
                const bu: u64 = @bitCast(bv);
                const r: i64 = switch (ins.op) {
                    .add => av +% bv,
                    .sub => av -% bv,
                    .mul => av *% bv,
                    .b_and => @bitCast(au & bu),
                    .b_or => @bitCast(au | bu),
                    .b_xor => @bitCast(au ^ bu),
                    .shl => @bitCast(au << @intCast(bu & 63)),
                    .lshr => @bitCast(au >> @intCast(bu & 63)),
                    .ashr => av >> @intCast(bu & 63),
                    .sdiv => blk: {
                        if (bv == 0) return error.DivByZero;
                        if (av == std.math.minInt(i64) and bv == -1) return error.Overflow;
                        break :blk @divTrunc(av, bv);
                    },
                    .srem => blk: {
                        if (bv == 0) return error.DivByZero;
                        if (av == std.math.minInt(i64) and bv == -1) return error.Overflow;
                        break :blk @rem(av, bv);
                    },
                    .udiv => blk: {
                        if (bu == 0) return error.DivByZero;
                        break :blk @bitCast(au / bu);
                    },
                    .urem => blk: {
                        if (bu == 0) return error.DivByZero;
                        break :blk @bitCast(au % bu);
                    },
                    else => unreachable,
                };
                frame.vals[ins.dst] = r;
            } else {
                const av = as32(frame.vals[ins.a]);
                const bv = as32(frame.vals[ins.b]);
                const au: u32 = @bitCast(av);
                const bu: u32 = @bitCast(bv);
                const r: i32 = switch (ins.op) {
                    .add => av +% bv,
                    .sub => av -% bv,
                    .mul => av *% bv,
                    .b_and => @bitCast(au & bu),
                    .b_or => @bitCast(au | bu),
                    .b_xor => @bitCast(au ^ bu),
                    .shl => @bitCast(au << @intCast(bu & 31)),
                    .lshr => @bitCast(au >> @intCast(bu & 31)),
                    .ashr => av >> @intCast(bu & 31),
                    .sdiv => blk: {
                        if (bv == 0) return error.DivByZero;
                        if (av == std.math.minInt(i32) and bv == -1) return error.Overflow;
                        break :blk @divTrunc(av, bv);
                    },
                    .srem => blk: {
                        if (bv == 0) return error.DivByZero;
                        if (av == std.math.minInt(i32) and bv == -1) return error.Overflow;
                        break :blk @rem(av, bv);
                    },
                    .udiv => blk: {
                        if (bu == 0) return error.DivByZero;
                        break :blk @bitCast(au / bu);
                    },
                    .urem => blk: {
                        if (bu == 0) return error.DivByZero;
                        break :blk @bitCast(au % bu);
                    },
                    else => unreachable,
                };
                frame.vals[ins.dst] = c32(r);
            }
            frame.ip = ins.next;
        },
        .fconst => {
            frame.vals[ins.dst] = if (ins.ty == .f32) ins.imm & 0xffffffff else ins.imm;
            frame.ip = ins.next;
        },
        .fadd, .fsub, .fmul, .fdiv => {
            if (ins.ty == .f32) {
                const av = f32Of(frame.vals[ins.a]);
                const bv = f32Of(frame.vals[ins.b]);
                const r: f32 = switch (ins.op) {
                    .fadd => av + bv,
                    .fsub => av - bv,
                    .fmul => av * bv,
                    .fdiv => av / bv,
                    else => unreachable,
                };
                frame.vals[ins.dst] = bitsF32(r);
            } else {
                const av = f64Of(frame.vals[ins.a]);
                const bv = f64Of(frame.vals[ins.b]);
                const r: f64 = switch (ins.op) {
                    .fadd => av + bv,
                    .fsub => av - bv,
                    .fmul => av * bv,
                    .fdiv => av / bv,
                    else => unreachable,
                };
                frame.vals[ins.dst] = bitsF64(r);
            }
            frame.ip = ins.next;
        },
        .fneg => {
            if (ins.src_ty == .f32) {
                frame.vals[ins.dst] = bitsF32(-f32Of(frame.vals[ins.a]));
            } else {
                frame.vals[ins.dst] = bitsF64(-f64Of(frame.vals[ins.a]));
            }
            frame.ip = ins.next;
        },
        .fabs, .fsqrt, .ffloor, .fceil => {
            const fv = f64Of(frame.vals[ins.a]);
            const rv: f64 = switch (ins.op) {
                .fabs => @abs(fv),
                .fsqrt => @sqrt(fv),
                .ffloor => @floor(fv),
                .fceil => @ceil(fv),
                else => unreachable,
            };
            frame.vals[ins.dst] = bitsF64(rv);
            frame.ip = ins.next;
        },
        .feq, .fne, .flt, .fle, .fgt, .fge => {
            var b: bool = undefined;
            if (ins.src_ty == .f32) {
                const av = f32Of(frame.vals[ins.a]);
                const bv = f32Of(frame.vals[ins.b]);
                b = switch (ins.op) {
                    .feq => av == bv,
                    .fne => av != bv,
                    .flt => av < bv,
                    .fle => av <= bv,
                    .fgt => av > bv,
                    .fge => av >= bv,
                    else => unreachable,
                };
            } else {
                const av = f64Of(frame.vals[ins.a]);
                const bv = f64Of(frame.vals[ins.b]);
                b = switch (ins.op) {
                    .feq => av == bv,
                    .fne => av != bv,
                    .flt => av < bv,
                    .fle => av <= bv,
                    .fgt => av > bv,
                    .fge => av >= bv,
                    else => unreachable,
                };
            }
            frame.vals[ins.dst] = @intFromBool(b);
            frame.ip = ins.next;
        },
        .sitofp, .uitofp => {
            const is32 = ins.ty == .f32;
            if (ins.src_ty == .i64) {
                const raw: u64 = @bitCast(frame.vals[ins.a]);
                if (ins.op == .sitofp) {
                    const iv: i64 = @bitCast(raw);
                    frame.vals[ins.dst] = if (is32) bitsF32(@floatFromInt(iv)) else bitsF64(@floatFromInt(iv));
                } else {
                    frame.vals[ins.dst] = if (is32) bitsF32(@floatFromInt(raw)) else bitsF64(@floatFromInt(raw));
                }
            } else {
                const raw32: u32 = @truncate(@as(u64, @bitCast(frame.vals[ins.a])));
                if (ins.op == .sitofp) {
                    const iv: i32 = @bitCast(raw32);
                    frame.vals[ins.dst] = if (is32) bitsF32(@floatFromInt(iv)) else bitsF64(@floatFromInt(iv));
                } else {
                    frame.vals[ins.dst] = if (is32) bitsF32(@floatFromInt(raw32)) else bitsF64(@floatFromInt(raw32));
                }
            }
            frame.ip = ins.next;
        },
        .fptosi, .fptoui => {
            const x: f64 = if (ins.src_ty == .f32) @as(f64, f32Of(frame.vals[ins.a])) else f64Of(frame.vals[ins.a]);
            if (ins.ty == .i32) {
                if (ins.op == .fptosi) {
                    frame.vals[ins.dst] = c32(@as(i64, cvttI32(x)));
                } else {
                    frame.vals[ins.dst] = c32(cvttI64(x));
                }
            } else {
                frame.vals[ins.dst] = if (ins.op == .fptosi) cvttI64(x) else cvttU64(x);
            }
            frame.ip = ins.next;
        },
        .fpext => {
            frame.vals[ins.dst] = bitsF64(@as(f64, f32Of(frame.vals[ins.a])));
            frame.ip = ins.next;
        },
        .fptrunc => {
            frame.vals[ins.dst] = bitsF32(@as(f32, @floatCast(f64Of(frame.vals[ins.a]))));
            frame.ip = ins.next;
        },
        .neg => {
            if (ins.src_ty == .i64) {
                frame.vals[ins.dst] = 0 -% frame.vals[ins.a];
            } else {
                frame.vals[ins.dst] = c32(0 -% as32(frame.vals[ins.a]));
            }
            frame.ip = ins.next;
        },
        .bnot => {
            if (ins.src_ty == .i64) {
                frame.vals[ins.dst] = ~frame.vals[ins.a];
            } else {
                frame.vals[ins.dst] = c32(~as32(frame.vals[ins.a]));
            }
            frame.ip = ins.next;
        },
        .not => {
            frame.vals[ins.dst] = (frame.vals[ins.a] & 1) ^ 1;
            frame.ip = ins.next;
        },
        .eq, .ne, .slt, .sle, .sgt, .sge, .ult, .ule, .ugt, .uge => {
            var b: bool = undefined;
            if (ins.src_ty == .i64) {
                const av = frame.vals[ins.a];
                const bv = frame.vals[ins.b];
                const au: u64 = @bitCast(av);
                const bu: u64 = @bitCast(bv);
                b = switch (ins.op) {
                    .eq => av == bv,
                    .ne => av != bv,
                    .slt => av < bv,
                    .sle => av <= bv,
                    .sgt => av > bv,
                    .sge => av >= bv,
                    .ult => au < bu,
                    .ule => au <= bu,
                    .ugt => au > bu,
                    .uge => au >= bu,
                    else => unreachable,
                };
            } else {
                const av = as32(frame.vals[ins.a]);
                const bv = as32(frame.vals[ins.b]);
                const au: u32 = @bitCast(av);
                const bu: u32 = @bitCast(bv);
                b = switch (ins.op) {
                    .eq => av == bv,
                    .ne => av != bv,
                    .slt => av < bv,
                    .sle => av <= bv,
                    .sgt => av > bv,
                    .sge => av >= bv,
                    .ult => au < bu,
                    .ule => au <= bu,
                    .ugt => au > bu,
                    .uge => au >= bu,
                    else => unreachable,
                };
            }
            frame.vals[ins.dst] = @intFromBool(b);
            frame.ip = ins.next;
        },
        .peq, .pne, .plt, .ple, .pgt, .pge => {
            const pa = frame.vals[ins.a];
            const pb = frame.vals[ins.b];
            const condv = switch (ins.op) {
                .peq => pa == pb,
                .pne => pa != pb,
                .plt => pa < pb,
                .ple => pa <= pb,
                .pgt => pa > pb,
                .pge => pa >= pb,
                else => unreachable,
            };
            frame.vals[ins.dst] = @intFromBool(condv);
            frame.ip = ins.next;
        },
        .zext => {
            frame.vals[ins.dst] = frame.vals[ins.a] & 1;
            frame.ip = ins.next;
        },
        .gaddr => {
            frame.vals[ins.dst] = ins.imm;
            frame.ip = ins.next;
        },
        .gsym => {
            // The interpreter only ever sees one fully linked program, so an
            // external symbol means the definition is missing entirely.
            std.debug.print("zsc: runtime error: external symbol '{s}' is not defined\n", .{prog.exts[@intCast(ins.imm)]});
            return error.ExternalSymbol;
        },
        .faddr => {
            frame.vals[ins.dst] = ir.fptrVal(@intCast(ins.imm));
            frame.ip = ins.next;
        },
        .gep => {
            const base = frame.vals[ins.a];
            const idx: i64 = as32(frame.vals[ins.b]);
            frame.vals[ins.dst] = base + idx * ins.imm;
            frame.ip = ins.next;
        },
        .pzero => {
            frame.vals[ins.dst] = 0;
            frame.ip = ins.next;
        },
        .psub => {
            const pa = frame.vals[ins.a];
            const pb = frame.vals[ins.b];
            if (ins.imm <= 0) return error.BadIr;
            frame.vals[ins.dst] = @divTrunc(pa - pb, ins.imm);
            frame.ip = ins.next;
        },
        .memcpy => {
            const dv = frame.vals[ins.a];
            const sv = frame.vals[ins.b];
            const n = ins.imm;
            if (dv < 0 or sv < 0 or n < 0) return error.Trap;
            const dn: usize = @intCast(dv);
            const sn: usize = @intCast(sv);
            const nn: usize = @intCast(n);
            if (dn > g_mem.len or nn > g_mem.len - dn) return error.Trap;
            if (sn > g_mem.len or nn > g_mem.len - sn) return error.Trap;
            if (nn > 0) {
                if (dn > sn) {
                    std.mem.copyBackwards(u8, g_mem[dn .. dn + nn], g_mem[sn .. sn + nn]);
                } else {
                    std.mem.copyForwards(u8, g_mem[dn .. dn + nn], g_mem[sn .. sn + nn]);
                }
            }
            frame.ip = ins.next;
        },
        .phi => {
            const idx = predIndex(f, frame.prev, frame.blk);
            // A dead phi can carry an absent input; it is never read, so a
            // zero is fine and keeps the interpreter from indexing garbage.
            const arg = if (idx < ins.nargs) ins.args[idx] else ir.NO_VAL;
            frame.vals[ins.dst] = if (arg < frame.vals.len) frame.vals[arg] else 0;
            frame.ip = ins.next;
        },
        .alloca => {
            if (ins.imm < 0 or ins.imm > 100000000) return error.BadIr;
            const slot: u32 = @intCast(ins.imm);
            frame.vals[ins.dst] = @intCast(@as(u64, frame.membase) + @as(u64, slot) * 8);
            frame.ip = ins.next;
        },
        .load => {
            const mem_ty = if (ins.src_ty != .void) ins.src_ty else ins.ty;
            frame.vals[ins.dst] = try loadMem(frame.vals[ins.a], mem_ty, ins.ty, (ins.flags & 1) != 0);
            frame.ip = ins.next;
        },
        .store => {
            try writeMem(frame.vals[ins.a], ins.ty, frame.vals[ins.b]);
            frame.ip = ins.next;
        },
        .br => {
            frame.prev = frame.blk;
            frame.blk = ins.target;
            frame.ip = f.blocks[ins.target].first;
        },
        .brcond => {
            const tgt = if ((frame.vals[ins.a] & 1) != 0) ins.target else ins.target2;
            frame.prev = frame.blk;
            frame.blk = tgt;
            frame.ip = f.blocks[tgt].first;
        },
        .ret => {
            const rv64: i64 = if (ins.a != ir.NO_VAL) frame.vals[ins.a] else 0;
            g_mem_sp = frame.membase;
            depth -= 1;
            if (depth == 0) return @as(i32, @truncate(rv64));
            const caller = &g_frames[depth - 1];
            if (caller.waiting_dst != ir.NO_VAL) caller.vals[caller.waiting_dst] = canonical(ins.ty, rv64);
        },
        .call => {
            if (ins.imm < 0 or ins.imm >= prog.nfuncs) return error.BadIr;
            if (ins.nargs > ir.MAX_ARGS) return error.BadIr;
            if (depth >= MAX_FRAMES) return error.StackOverflow;
            const callee: u32 = @intCast(ins.imm);
            const cf = &prog.funcs[callee];
            if (cf.nblocks == 0) return error.BadIr;
            frame.waiting_dst = ins.dst;
            frame.ip = ins.next;
            const nf = &g_frames[depth];
            nf.waiting_dst = ir.NO_VAL;
            nf.fn_idx = callee;
            try ensureFrameVals(nf, cf.nvals + 16);
            nf.membase = try allocFrameMem(cf);
            var k: u8 = 0;
            while (k < ir.MAX_ARGS) : (k += 1) nf.args[k] = 0;
            k = 0;
            while (k < ins.nargs) : (k += 1) nf.args[k] = frame.vals[ins.args[k]];
            if (cf.variadic) {
                const bytes: usize = ir.MAX_ARGS * 8;
                const vbase = (g_mem_sp + 7) & ~@as(usize, 7);
                try ensureMem(vbase + bytes);
                nf.va_base = @intCast(vbase);
                g_mem_sp = vbase + bytes;
                @memset(g_mem[vbase .. vbase + bytes], 0);
                var vi: u32 = 0;
                while (vi < ins.nargs) : (vi += 1) {
                    try writeMem(@as(i64, nf.va_base) + @as(i64, vi) * 8, .i64, frame.vals[ins.args[vi]]);
                }
            }
            nf.ip = cf.blocks[0].first;
    nf.blk = 0;
    nf.prev = ir.NO_BLOCK;
            depth += 1;
        },
        .call_ind => {
            const raw_u: u64 = @bitCast(frame.vals[ins.a]);
            if (raw_u < ir.FPTR_TAG) return error.BadIr;
            const off64 = raw_u - ir.FPTR_TAG;
            if (off64 >= prog.nfuncs) return error.BadIr;
            if (ins.nargs > ir.MAX_ARGS) return error.BadIr;
            if (depth >= MAX_FRAMES) return error.StackOverflow;
            const callee: u32 = @intCast(off64);
            const cf = &prog.funcs[callee];
            if (cf.nblocks == 0) return error.BadIr;
            frame.waiting_dst = ins.dst;
            frame.ip = ins.next;
            const nf = &g_frames[depth];
            nf.waiting_dst = ir.NO_VAL;
            nf.fn_idx = callee;
            try ensureFrameVals(nf, cf.nvals + 16);
            nf.membase = try allocFrameMem(cf);
            var k: u8 = 0;
            while (k < ir.MAX_ARGS) : (k += 1) nf.args[k] = 0;
            k = 0;
            while (k < ins.nargs) : (k += 1) nf.args[k] = frame.vals[ins.args[k]];
            if (cf.variadic) {
                const bytes: usize = ir.MAX_ARGS * 8;
                const vbase = (g_mem_sp + 7) & ~@as(usize, 7);
                try ensureMem(vbase + bytes);
                nf.va_base = @intCast(vbase);
                g_mem_sp = vbase + bytes;
                @memset(g_mem[vbase .. vbase + bytes], 0);
                var vi: u32 = 0;
                while (vi < ins.nargs) : (vi += 1) {
                    try writeMem(@as(i64, nf.va_base) + @as(i64, vi) * 8, .i64, frame.vals[ins.args[vi]]);
                }
            }
            nf.ip = cf.blocks[0].first;
    nf.blk = 0;
    nf.prev = ir.NO_BLOCK;
            depth += 1;
        },
        .printf => {
            var fmt_buf: [512]u8 = undefined;
            const fmt = try readCStr(frame.vals[ins.a], &fmt_buf);
            const n = try interpFormat(fmt, frame.vals, ins);
            frame.vals[ins.dst] = c32(n);
            frame.ip = ins.next;
        },
        .sprintf => {
            const dest_p = frame.vals[ins.a];
            var fmt_buf: [512]u8 = undefined;
            const fmt = try readCStr(frame.vals[ins.b], &fmt_buf);
            const saved_len = out_len;
            const saved_sink = sink_ptr;
            out_len = 0;
            sink_ptr = dest_p;
            const n = interpFormat(fmt, frame.vals, ins) catch |err| {
                sink_ptr = saved_sink;
                out_len = saved_len;
                return err;
            };
            try writeMem(dest_p + @as(i64, n), .i8, 0);
            sink_ptr = saved_sink;
            out_len = saved_len;
            frame.vals[ins.dst] = c32(n);
            frame.ip = ins.next;
        },
        .puts => {
            var sb: [1024]u8 = undefined;
            const str = try readCStr(frame.vals[ins.a], &sb);
            try outSlice(str);
            try outByte('\n');
            frame.vals[ins.dst] = c32(@intCast(str.len + 1));
            frame.ip = ins.next;
        },
        .putchar => {
            const b: u8 = @truncate(@as(u64, @bitCast(frame.vals[ins.a])));
            try outByte(b);
            frame.vals[ins.dst] = c32(@intCast(b));
            frame.ip = ins.next;
        },
        .libcall => {
            if (ins.imm < 0 or ins.imm > @intFromEnum(ir.LibFn.sscanf)) return error.BadIr;
            if (ins.nargs > 6) return error.BadIr;
            const lf: ir.LibFn = @enumFromInt(ins.imm);
            var cvals: [6]i64 = .{ 0, 0, 0, 0, 0, 0 };
            var ci: u8 = 0;
            while (ci < ins.nargs) : (ci += 1) cvals[ci] = frame.vals[ins.args[ci]];
            const rv = try runLibcall(prog, lf, &cvals);
            if (g_exit_req) return null;
            if (ins.dst != ir.NO_VAL) frame.vals[ins.dst] = rv;
            frame.ip = ins.next;
        },
        .va_start => {
            if (frame.va_base == 0 or ins.imm < 0) return error.BadIr;
            try writeMem(frame.vals[ins.a], .ptr, @as(i64, frame.va_base) + 8 * ins.imm);
            frame.ip = ins.next;
        },
        .va_arg => {
            const ap_cell = frame.vals[ins.a];
            const cur_ptr = try loadMem(ap_cell, .ptr, .ptr, false);
            const res = try loadMem(cur_ptr, ins.ty, ins.ty, false);
            try writeMem(ap_cell, .ptr, cur_ptr + 8);
            frame.vals[ins.dst] = res;
            frame.ip = ins.next;
        },
        .unreach => return error.Trap,
    }
    return null;
}


