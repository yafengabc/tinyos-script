//! Lower the AST to the prototype typed SSA IR.
//! Supports integer types char/short/int/long/long long (+unsigned), pointers
//! (one level, typed pointee), arrays, globals, and C integer promotions /
//! usual arithmetic conversions. Narrow values are canonicalised in 32-bit SSA
//! values; 64-bit types use i64 SSA values; memory ops carry the object width.

const std = @import("std");
const pool = @import("../util/pool.zig");
const astm = @import("../c/ast.zig");
const ir = @import("ir.zig");
const tg = @import("../target.zig");

const Node = astm.Node;
const NO_NODE = astm.NO_NODE;
const MAX_NEST = 256;
const MAX_GLOBALS = astm.MAX_GLOBAL_DEFS;

/// Debug switch (`--trace-strings`): print every string interned into the
/// global blob: offset, length and a preview.
pub var trace_strings: bool = false;

/// C type. `bits` is the object width (8/16/32/64; 1 for a bool value, 64 for
/// pointers). Pointer types additionally remember their pointee width/sign.
const CTy = struct {
    bits: u16 = 32,
    signed: bool = true,
    ptr: bool = false,
    ptr_depth: u8 = 0, // when ptr: 1 = T*, 2 = T**, ...; elem_* describe the base type T
    float_: bool = false,
    struct_id: u16 = 0,
    arr_len: u32 = 0, // outermost dimension count (legacy alias for arr_dims[0])
    arr_dims: [astm.MAX_ARR_DIMS]u32 = @splat(0), // array dimensions, outermost first
    arr_ndims: u8 = 0, // number of array dimensions
    elem_bits: u8 = 32,
    elem_signed: bool = true,
    elem_float: bool = false,
    elem_struct: u16 = 0,
    elem_void: bool = false,
    elem_size: u16 = 0, // byte size of the immediate pointee (for pointer arithmetic)
    elem_arr_dims: [astm.MAX_ARR_DIMS]u32 = @splat(0), // when pointee is an array
    elem_arr_ndims: u8 = 0,
    elem_fptr: bool = false,
    elem_sig: u16 = 0, // interned Lower sig index of pointee function when elem_fptr
    fptr: bool = false, // function pointer (ptr=true, ptr_depth=0, sig identifies signature)
    sig: u16 = 0, // 1-based index into Lower.sigs when fptr
};

const INT = CTy{ .bits = 32, .signed = true };
const BOOL = CTy{ .bits = 1, .signed = false };
const F32 = CTy{ .bits = 32, .signed = true, .float_ = true };
const F64 = CTy{ .bits = 64, .signed = true, .float_ = true };

fn ptrdiffCty() CTy {
    return .{ .bits = tg.ptr_bits, .signed = true };
}
/// `size_t` follows the target's pointer width, exactly as the built-in
/// headers spell it (see pp.builtinText).
fn sizeTCty() CTy {
    return .{ .bits = tg.ptr_bits, .signed = false };
}
fn sizeTIr() ir.Type {
    return if (tg.ptr_bits == 32) .i32 else .i64;
}
fn ctyOf(bits: u8, unsigned: bool, is_float: bool) CTy {
    if (is_float) return .{ .bits = bits, .signed = true, .float_ = true };
    return .{ .bits = bits, .signed = !unsigned };
}
fn ctyOfT(bits: u8, unsigned: bool, is_float: bool, struct_id: u16) CTy {
    if (struct_id != 0) return .{ .bits = 0, .signed = false, .struct_id = struct_id };
    return ctyOf(bits, unsigned, is_float);
}
fn ptrElemBytes(t: CTy) i64 {
    return @as(i64, t.elem_size);
}
fn c32v(v: i64) i64 {
    return @as(i64, @as(i32, @truncate(v)));
}
fn constToF64(v: i64, t: CTy) f64 {
    if (t.bits >= 64) {
        if (t.signed) return @floatFromInt(v);
        return @floatFromInt(@as(u64, @bitCast(v)));
    }
    if (t.signed) return @floatFromInt(@as(i32, @truncate(v)));
    return @floatFromInt(@as(u32, @truncate(@as(u64, @bitCast(v)))));
}

fn memIr(t: CTy) ir.Type {
    if (t.ptr) return .ptr;
    if (t.float_) return if (t.bits == 32) .f32 else .f64;
    return switch (t.bits) {
        1 => .i1,
        8 => .i8,
        16 => .i16,
        32 => .i32,
        else => .i64,
    };
}
fn valIr(t: CTy) ir.Type {
    // A struct value is carried as a pointer to its object bytes.
    if (t.struct_id != 0 and !t.ptr and t.arr_ndims == 0) return .ptr;
    if (t.ptr) return .ptr;
    if (t.float_) return if (t.bits == 32) .f32 else .f64;
    return switch (t.bits) {
        1 => .i1,
        64 => .i64,
        else => .i32,
    };
}
fn defaultCty(ty: ir.Type) CTy {
    return switch (ty) {
        .void => .{ .bits = 0 },
        .i1 => BOOL,
        .i8 => .{ .bits = 8 },
        .i16 => .{ .bits = 16 },
        .i32 => INT,
        .i64 => .{ .bits = 64 },
        .ptr => .{ .bits = tg.ptr_bits, .signed = false, .ptr = true, .ptr_depth = 1, .elem_bits = 32, .elem_signed = true, .elem_size = 4 },
        .f32 => F32,
        .f64 => F64,
    };
}

const Sym = struct {
    name: []const u8,
    ty: CTy = INT, // array symbols store the ELEMENT type
    is_array: bool = false,
    arr_dims: [astm.MAX_ARR_DIMS]u32 = @splat(0),
    arr_ndims: u8 = 0,
    is_global: bool = false,
    tu: u16 = 0, // defining translation unit (for static globals)
    is_static: bool = false,
    is_ext: bool = false, // declared extern here, defined in another object
    addr: u32 = 0, // local: SSA ptr value id; global: byte offset
};

const Lv = struct {
    addr: u32,
    ty: CTy,
    array: bool = false,
    direct_fptr: bool = false,
    arr_dims: [astm.MAX_ARR_DIMS]u32 = @splat(0),
    arr_ndims: u8 = 0,
    bf_width: u8 = 0, // >0: bitfield lvalue (addr = storage unit address)
    bf_off: u8 = 0, // bit offset within the storage unit
    bf_signed: bool = false,
    bf_storage_bits: u8 = 0,
};

const AddrConst = struct {
    off: u32 = 0,
    ty: CTy = INT,
    addend: i64 = 0,
    is_null: bool = false,
    is_func: bool = false,
    func_idx: u32 = 0,
};

const GSig = struct {
    ret: CTy = INT,
    nparams: u8 = 0,
    variadic: bool = false,
    params: [ir.MAX_ARGS]CTy = @splat(INT),
};

const LabelEnt = struct {
    name: []const u8,
    blk: u32,
    defined: bool = false,
};

const MAX_GSIGS = 64;
const MAX_LABELS = 32;

fn assignIrOp(op: astm.AssignOp) ?astm.BinOp {
    return switch (op) {
        .plain => null,
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .rem => .rem,
        .band => .band,
        .bor => .bor,
        .bxor => .bxor,
        .shl => .shl,
        .shr => .shr,
    };
}

const BinRes = struct { v: u32, cty: CTy };

pub const MAX_TUS = 4096; // practical TU limit
pub const TuInput = struct { src: []const u8, ast: *const astm.Ast };

pub const Lower = struct {
    src: []const u8 = "",
    ast: *const astm.Ast = undefined,
    prog: *ir.Program,
    lib_mode: bool = false,
    /// Compiling a single translation unit to an object: undefined externals are
    /// resolved by the linker, so do not reject them here.
    allow_undef: bool = false,
    failed: bool = false,
    err_line: u32 = 0,
    /// Line of the statement currently being lowered, used for diagnostics
    /// raised deep inside expression helpers that never see an AST node.
    stmt_line: u32 = 0,
    msg_buf: [200]u8 = undefined,
    msg_len: usize = 0,

    tus: []TuInput = &.{},
    ntus: u32 = 0,
    cur_tu: u16 = 0,

    fn_: *ir.Function = undefined,
    cur_fi: u32 = 0,
    cur_nparams: u32 = 0,
    cur_variadic: bool = false,
    cur_blk: u32 = ir.NO_BLOCK,
    syms: []Sym = &.{},
    nsyms: u32 = 0,
    gsyms: []Sym = &.{},
    ngsyms: u32 = 0,
    extsyms: []Sym = &.{}, // extern declarations resolved by the linker
    nextsyms: u32 = 0,
    val_types: []ir.Type = &.{},
    val_cty: []CTy = &.{},
    next_alloca: u32 = 0,
    break_stack: [MAX_NEST]u32 = undefined,
    break_n: u32 = 0,
    cont_stack: [MAX_NEST]u32 = undefined,
    cont_n: u32 = 0,

    def_fd: []u32 = &.{},
    def_tu: []u16 = &.{},
    fn_ret_cty: []CTy = &.{},
    fn_param_cty: [][ir.MAX_ARGS]CTy = &.{},
    fn_orig: [][]const u8 = &.{},
    fn_is_static: []bool = &.{},
    fn_tu: []u16 = &.{},
    fn_fptr_cty: []CTy = &.{},
    ret_slot_v: u32 = ir.NO_VAL,
    sigs: []GSig = &.{},
    nsigs: u32 = 0,
    labels: []LabelEnt = &.{},
    nlabels: u32 = 0,

    fn ensureFuncTables(self: *Lower, need: usize) bool {
        if (self.fn_ret_cty.len >= need) return true;
        const a = self.prog.alloc;
        if (!pool.ensure(u32, a, &self.def_fd, self.prog.nfuncs, need)) return false;
        if (!pool.ensure(u16, a, &self.def_tu, self.prog.nfuncs, need)) return false;
        if (!pool.ensure(CTy, a, &self.fn_ret_cty, self.prog.nfuncs, need)) return false;
        if (!pool.ensure([ir.MAX_ARGS]CTy, a, &self.fn_param_cty, self.prog.nfuncs, need)) return false;
        if (!pool.ensure([]const u8, a, &self.fn_orig, self.prog.nfuncs, need)) return false;
        if (!pool.ensure(bool, a, &self.fn_is_static, self.prog.nfuncs, need)) return false;
        if (!pool.ensure(u16, a, &self.fn_tu, self.prog.nfuncs, need)) return false;
        if (!pool.ensure(CTy, a, &self.fn_fptr_cty, self.prog.nfuncs, need)) return false;
        return true;
    }

    fn ensureValTables(self: *Lower, need: usize) bool {
        if (self.val_cty.len >= need) return true;
        const a = self.prog.alloc;
        const old_n = self.val_cty.len;
        if (!pool.ensure(ir.Type, a, &self.val_types, old_n, need)) return false;
        if (!pool.ensure(CTy, a, &self.val_cty, old_n, need)) return false;
        return true;
    }

    pub fn errText(self: *const Lower) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    fn fail(self: *Lower, line: u32, comptime fmt: []const u8, args: anytype) void {
        if (self.failed) return;
        self.failed = true;
        self.err_line = line;
        const w = std.fmt.bufPrint(&self.msg_buf, fmt, args) catch self.msg_buf[0..];
        self.msg_len = w.len;
    }

    fn emitVal(self: *Lower, inst_in: ir.Inst, ty: ir.Type) u32 {
        if (self.failed) return ir.NO_VAL;
        var inst = inst_in;
        inst.dst = 0;
        inst.ty = ty;
        const idx = self.fn_.append(self.cur_blk, inst);
        if (idx == ir.NO_INST or !self.ensureValTables(@as(usize, self.fn_.nvals) + 1)) {
            self.fail(0, "out of memory emitting IR instructions", .{});
            return ir.NO_VAL;
        }
        const v = self.fn_.insts[idx].dst;
        self.val_types[v] = ty;
        self.val_cty[v] = defaultCty(ty);
        return v;
    }

    fn emitValT(self: *Lower, inst: ir.Inst, ty: ir.Type, t: CTy) u32 {
        const v = self.emitVal(inst, ty);
        if (v != ir.NO_VAL) self.val_cty[v] = t;
        return v;
    }

    fn emitVoid(self: *Lower, inst_in: ir.Inst) void {
        if (self.failed) return;
        var inst = inst_in;
        inst.dst = ir.NO_VAL;
        const idx = self.fn_.append(self.cur_blk, inst);
        if (idx == ir.NO_INST) self.fail(0, "out of memory emitting IR instruction", .{});
    }

    fn newBlock(self: *Lower) u32 {
        const b = self.fn_.newBlock();
        if (b == ir.NO_BLOCK) self.fail(0, "out of memory allocating basic block", .{});
        return b;
    }

    fn terminated(self: *const Lower, blk: u32) bool {
        if (blk >= self.fn_.nblocks) return false;
        const last = self.fn_.blocks[blk].last;
        if (last == ir.NO_INST) return false;
        return switch (self.fn_.insts[last].op) {
            .br, .brcond, .ret, .unreach => true,
            else => false,
        };
    }

    fn emitBr(self: *Lower, target: u32) void {
        self.emitVoid(.{ .op = .br, .target = target });
    }

    fn pushBreak(self: *Lower, blk: u32) void {
        if (self.break_n >= MAX_NEST) {
            self.fail(0, "break nesting limit ({d}) exceeded", .{MAX_NEST});
            return;
        }
        self.break_stack[self.break_n] = blk;
        self.break_n += 1;
    }
    fn popBreak(self: *Lower) void {
        if (self.break_n > 0) self.break_n -= 1;
    }
    fn pushCont(self: *Lower, blk: u32) void {
        if (self.cont_n >= MAX_NEST) {
            self.fail(0, "continue nesting limit ({d}) exceeded", .{MAX_NEST});
            return;
        }
        self.cont_stack[self.cont_n] = blk;
        self.cont_n += 1;
    }
    fn popCont(self: *Lower) void {
        if (self.cont_n > 0) self.cont_n -= 1;
    }

    fn findLabel(self: *const Lower, name: []const u8) ?usize {
        var i: usize = 0;
        while (i < self.nlabels) : (i += 1) {
            if (std.mem.eql(u8, self.labels[i].name, name)) return i;
        }
        return null;
    }

    fn getLabelBlock(self: *Lower, name: []const u8, line: u32) u32 {
        if (self.findLabel(name)) |i| return self.labels[i].blk;
        if (!pool.ensure(LabelEnt, self.prog.alloc, &self.labels, self.nlabels, @as(usize, self.nlabels) + 1)) {
            self.fail(line, "out of memory for labels", .{});
            return ir.NO_BLOCK;
        }
        const blk = self.newBlock();
        if (self.failed) return ir.NO_BLOCK;
        self.labels[self.nlabels] = .{ .name = name, .blk = blk, .defined = false };
        self.nlabels += 1;
        return blk;
    }

    fn defineLabel(self: *Lower, name: []const u8, line: u32) u32 {
        const blk = self.getLabelBlock(name, line);
        if (self.failed) return ir.NO_BLOCK;
        const idx = self.findLabel(name).?;
        if (self.labels[idx].defined) {
            self.fail(line, "duplicate label '{s}'", .{name});
            return ir.NO_BLOCK;
        }
        self.labels[idx].defined = true;
        return blk;
    }

    // ---- program level ----------------------------------------------------

    pub fn lowerAll(self: *Lower) void {
        var one = [_]TuInput{.{ .src = self.src, .ast = self.ast }};
        self.lowerTus(&one);
    }

    fn setTu(self: *Lower, tu: u32) void {
        self.src = self.tus[tu].src;
        self.ast = self.tus[tu].ast;
    }

    pub fn lowerTus(self: *Lower, inputs: []const TuInput) void {
        if (inputs.len == 0 or inputs.len > MAX_TUS) {
            self.fail(0, "translation unit limit ({d}) exceeded", .{MAX_TUS});
            return;
        }
        if (!self.ensureFuncTables(@max(256, self.prog.nfuncs + 64))) {
            self.fail(0, "out of memory initializing function tables", .{});
            return;
        }
        if (!pool.ensure(Sym, self.prog.alloc, &self.gsyms, 0, 256) or
            !pool.ensure(Sym, self.prog.alloc, &self.syms, 0, 256) or
            !self.ensureValTables(4096) or
            !pool.ensure(GSig, self.prog.alloc, &self.sigs, 0, 256) or
            !pool.ensure(LabelEnt, self.prog.alloc, &self.labels, 0, 128) or
            !self.prog.ensureGlobalCap(65536))
        {
            self.fail(0, "out of memory initializing lowerer pools", .{});
            return;
        }
        self.tus = self.prog.alloc.alloc(TuInput, inputs.len) catch {
            self.fail(0, "out of memory for TU list", .{});
            return;
        };
        @memset(self.prog.global_bytes, 0);
        // Reserve the first 8 bytes as a null page so no real global/string
        // object ever lives at address 0 (keeps NULL distinguishable in interp).
        self.prog.global_size = 8;
        self.prog.nrelocs = 0;
        self.prog.nfuncs = 0;
        self.prog.entry = ir.NO_BLOCK;
        self.prog.name_len = 0;
        self.ngsyms = 0;
        self.ntus = @intCast(inputs.len);
        var t: u32 = 0;
        while (t < self.ntus) : (t += 1) self.tus[t] = inputs[t];

        // Phase 1: register all function declarations/definitions across TUs.
        t = 0;
        while (t < self.ntus and !self.failed) : (t += 1) {
            self.setTu(t);
            self.registerFunctions(@intCast(t));
        }
        if (self.failed) return;

        // Phase 2: allocate all global storage (so cross-TU / forward
        // references are visible when initializers are evaluated).
        t = 0;
        while (t < self.ntus and !self.failed) : (t += 1) {
            self.setTu(t);
            self.allocGlobals(@intCast(t));
        }
        if (self.failed) return;

        // Phase 3: evaluate static initializers (may emit relocations).
        t = 0;
        while (t < self.ntus and !self.failed) : (t += 1) {
            self.setTu(t);
            self.cur_tu = @intCast(t);
            if (!self.initGlobals(@intCast(t))) return;
        }

        // Entry point and completeness checks.
        if (self.lib_mode) {
            self.prog.entry = 0;
        } else {
            const entry = self.findGlobalFunc("main") orelse {
                self.fail(0, "no 'main' function", .{});
                return;
            };
            const main_np = self.prog.funcs[entry].nparams;
            if (self.prog.funcs[entry].ret_void or (main_np != 0 and main_np != 2)) {
                self.fail(0, "'main' must be 'int main()' or 'int main(int, char **)'", .{});
                return;
            }
            self.prog.entry = entry;
        }

        var fi: u32 = 0;
        while (fi < self.prog.nfuncs and !self.failed and !self.lib_mode and !self.allow_undef) : (fi += 1) {
            if (!self.prog.funcs[fi].defined and self.builtinRetCty(self.fn_orig[fi]) == null) {
                self.fail(0, "function '{s}' declared but not defined", .{self.fn_orig[fi]});
                return;
            }
        }

        // Phase 4: lower function bodies. A prototype with no body has nothing
        // to lower (also its def_fd slot was never filled in).
        fi = 0;
        while (fi < self.prog.nfuncs and !self.failed) : (fi += 1) {
            if (!self.prog.funcs[fi].defined) continue;
            const tu = self.def_tu[fi];
            self.setTu(tu);
            self.cur_tu = tu;
            self.lowerFunc(fi, self.def_fd[fi]);
        }
    }

    fn paramCty(self: *Lower, bits: u8, unsigned: bool, is_float: bool, struct_id: u16, is_ptr: bool, depth: u8, arr_dims: [astm.MAX_ARR_DIMS]u32, arr_ndims: u8) CTy {
        const elem = ctyOfT(bits, unsigned, is_float, struct_id);
        if (arr_ndims > 0) return self.ptrCty(self.ctyFromDims(elem, arr_dims, arr_ndims));
        return self.wrapPtr(elem, is_ptr, depth);
    }

    fn registerFunctions(self: *Lower, tu: u16) void {
        var i: u32 = 0;
        while (i < self.ast.nfuncs and !self.failed) : (i += 1) {
            const fd = &self.ast.funcs[i];
            const name = self.ast.slice(self.src, fd.name);
            const has_body = fd.body != NO_NODE;
            const ret_c: CTy = if (fd.ret_void) .{ .bits = 0 } else self.makeCty(fd.ret_bits, fd.ret_unsigned, fd.ret_float, fd.ret_struct, fd.ret_ptr, fd.ret_ptr_depth, fd.ret_fptr, fd.ret_sig);
            var params: [ir.MAX_ARGS]CTy = @splat(INT);
            {
                var k: u32 = 0;
                while (k < fd.nparams) : (k += 1) {
                    if (fd.param_fptr[k]) {
                        params[k] = self.wrapPtr(self.ctyFromSigAst(fd.param_sig[k]), fd.param_depth[k] > 0, fd.param_depth[k]);
                    } else {
                        params[k] = self.paramCty(fd.param_bits[k], fd.param_unsigned[k], fd.param_float[k], fd.param_struct[k], fd.param_ptr[k], fd.param_depth[k], fd.param_arr_dims[k], fd.param_arr_ndims[k]);
                    }
                }
            }
            var found: ?u32 = null;
            var conflict = false;
            var s: u32 = 0;
            while (s < self.prog.nfuncs) : (s += 1) {
                if (!std.mem.eql(u8, self.fn_orig[s], name)) continue;
                if (fd.is_static) {
                    if (self.fn_is_static[s] and self.fn_tu[s] == tu) {
                        found = s;
                        break;
                    }
                    if (!self.fn_is_static[s] and self.fn_tu[s] == tu) conflict = true;
                } else {
                    if (self.fn_is_static[s]) {
                        if (self.fn_tu[s] == tu) conflict = true;
                    } else {
                        found = s;
                        break;
                    }
                }
            }
            if (conflict) {
                self.fail(0, "conflicting declaration of '{s}'", .{name});
                return;
            }
            if (found) |idx| {
                const ex = &self.prog.funcs[idx];
                var bad = ex.nparams != fd.nparams or ex.ret_void != fd.ret_void or ex.variadic != fd.variadic;
                if (!bad) {
                    if (!fd.ret_void) {
                        const a = self.fn_ret_cty[idx];
                        if (!self.sameCty(a, ret_c)) bad = true;
                    }
                }
                if (!bad) {
                    var k: u32 = 0;
                    while (k < fd.nparams) : (k += 1) {
                        const a = self.fn_param_cty[idx][k];
                        const b = params[k];
                        if (!self.sameCty(a, b)) {
                            bad = true;
                            break;
                        }
                    }
                }
                if (bad) {
                    self.fail(0, "conflicting declaration of '{s}'", .{name});
                    return;
                }
                if (has_body) {
                    if (ex.defined) {
                        self.fail(0, "duplicate definition of '{s}'", .{name});
                        return;
                    }
                    ex.defined = true;
                    self.def_fd[idx] = i;
                    self.def_tu[idx] = tu;
                }
                continue;
            }
            if (!self.ensureFuncTables(@as(usize, self.prog.nfuncs) + 16) or !self.prog.ensureFuncsCap(@as(usize, self.prog.nfuncs) + 16)) {
                self.fail(0, "out of memory for functions", .{});
                return;
            }
            const idx = self.prog.nfuncs;
            var emitted_name: []const u8 = name;
            if (fd.is_static) {
                var nb: [48]u8 = undefined;
                const m = std.fmt.bufPrint(&nb, "__st{d}_{s}", .{ tu, name }) catch {
                    self.fail(0, "function name too long", .{});
                    return;
                };
                emitted_name = self.prog.internName(m) orelse {
                    self.fail(0, "symbol name pool exhausted", .{});
                    return;
                };
            }
            self.prog.funcs[idx] = .{
                .alloc = self.prog.alloc,
                .name = emitted_name,
                .nparams = fd.nparams,
                .variadic = fd.variadic,
                .ret_void = fd.ret_void,
                .defined = has_body,
                .local = fd.is_static,
            };
            var k: u32 = 0;
            while (k < fd.nparams) : (k += 1) {
                self.prog.funcs[idx].param_types[k] = valIr(params[k]);
            }
            self.fn_ret_cty[idx] = ret_c;
            self.fn_param_cty[idx] = params;
            self.fn_fptr_cty[idx] = self.internSigCty(ret_c, params, @intCast(fd.nparams), fd.variadic);
            self.fn_orig[idx] = name;
            self.fn_is_static[idx] = fd.is_static;
            self.fn_tu[idx] = tu;
            self.def_fd[idx] = i;
            self.def_tu[idx] = tu;
            self.prog.nfuncs += 1;
        }
    }

    fn findFunc(self: *const Lower, name: []const u8) ?u32 {
        var i: u32 = 0;
        while (i < self.prog.nfuncs) : (i += 1) {
            if (self.fn_is_static[i] and self.fn_tu[i] == self.cur_tu and std.mem.eql(u8, self.fn_orig[i], name)) return i;
        }
        i = 0;
        while (i < self.prog.nfuncs) : (i += 1) {
            if (!self.fn_is_static[i] and std.mem.eql(u8, self.fn_orig[i], name)) return i;
        }
        return null;
    }

    fn findGlobalFunc(self: *const Lower, name: []const u8) ?u32 {
        var i: u32 = 0;
        while (i < self.prog.nfuncs) : (i += 1) {
            if (!self.fn_is_static[i] and std.mem.eql(u8, self.fn_orig[i], name)) return i;
        }
        return null;
    }

    fn globalAlloc(self: *Lower, bytes: u32, alignment: u32) u32 {
        const off = (self.prog.global_size + alignment - 1) & ~(alignment - 1);
        if (!self.prog.ensureGlobalCap(@as(usize, off) + bytes)) {
            self.fail(0, "out of memory for global storage ({d} bytes)", .{off + bytes});
            return 0;
        }
        const old_size = self.prog.global_size;
        if (@as(usize, off) + bytes > old_size) @memset(self.prog.global_bytes[old_size .. @as(usize, off) + bytes], 0);
        self.prog.global_size = off + bytes;
        return off;
    }

    fn putGlobN(self: *Lower, off: u32, n: u8, v: i64) void {
        const u: u64 = @bitCast(v);
        var i: u8 = 0;
        while (i < n) : (i += 1) {
            const sh: u6 = @intCast(8 * i);
            self.prog.global_bytes[off + i] = @truncate(u >> sh);
        }
    }

    /// `extern T x;` with no definition in this program: the address comes from
    /// the linker, so it is kept apart from defining symbols in `gsyms`.
    fn addExtSym(self: *Lower, name: []const u8, ty: CTy, is_array: bool, dims: [astm.MAX_ARR_DIMS]u32, ndims: u8, tu: u16) void {
        if (!pool.ensure(Sym, self.prog.alloc, &self.extsyms, self.nextsyms, @as(usize, self.nextsyms) + 1)) {
            self.fail(0, "out of memory for external symbols", .{});
            return;
        }
        self.extsyms[self.nextsyms] = .{
            .name = name,
            .ty = ty,
            .is_array = is_array,
            .arr_dims = dims,
            .arr_ndims = ndims,
            .is_global = true,
            .tu = tu,
            .is_static = false,
            .is_ext = true,
            .addr = 0,
        };
        self.nextsyms += 1;
    }

    fn addGSym(self: *Lower, name: []const u8, ty: CTy, is_array: bool, dims: [astm.MAX_ARR_DIMS]u32, ndims: u8, off: u32, tu: u16, is_static: bool) void {
        if (!pool.ensure(Sym, self.prog.alloc, &self.gsyms, self.ngsyms, @as(usize, self.ngsyms) + 1)) {
            self.fail(0, "out of memory for global symbols", .{});
            return;
        }
        self.gsyms[self.ngsyms] = .{
            .name = name,
            .ty = ty,
            .is_array = is_array,
            .arr_dims = dims,
            .arr_ndims = ndims,
            .is_global = true,
            .tu = tu,
            .is_static = is_static,
            .addr = off,
        };
        self.ngsyms += 1;
    }

    fn findGlobalSym(self: *const Lower, name: []const u8) ?Sym {
        var g: u32 = 0;
        while (g < self.ngsyms) : (g += 1) {
            if (self.gsyms[g].is_static and self.gsyms[g].tu == self.cur_tu and std.mem.eql(u8, self.gsyms[g].name, name)) return self.gsyms[g];
        }
        g = 0;
        while (g < self.ngsyms) : (g += 1) {
            if (!self.gsyms[g].is_static and std.mem.eql(u8, self.gsyms[g].name, name)) return self.gsyms[g];
        }
        return null;
    }

    fn emitAddrOffset(self: *Lower, base: u32, off: u32, res_cty: CTy) u32 {
        // gep computes base + idx*scale, so index 1 turns `imm` into a byte offset
        const one = self.emitValT(.{ .op = .iconst, .imm = 1 }, .i32, INT);
        return self.emitValT(.{ .op = .gep, .a = base, .b = one, .imm = off }, .ptr, res_cty);
    }

    fn emitZeroBytes(self: *Lower, addr: u32, size: u32) void {
        const zp = self.emitValT(.{ .op = .gaddr, .imm = 0 }, .ptr, CTy{ .bits = 8, .signed = false, .ptr = true, .ptr_depth = 1, .elem_bits = 8, .elem_size = 1 });
        if (self.failed) return;
        var off_: u32 = 0;
        while (off_ < size) {
            const step: u32 = @min(8, size - off_);
            const dst = self.emitAddrOffset(addr, off_, CTy{ .bits = 8, .signed = false, .ptr = true, .ptr_depth = 1, .elem_bits = 8, .elem_size = 1 });
            if (self.failed) return;
            self.emitVoid(.{ .op = .memcpy, .a = dst, .b = zp, .imm = step });
            off_ += step;
        }
    }

    fn emitZeroAt(self: *Lower, addr: u32, ty: CTy) void {
        if (self.failed) return;
        if (ty.arr_ndims > 0) {
            const e = arrElem(ty);
            const es = self.ctySize(e);
            var i: u32 = 0;
            while (i < arrCount(ty)) : (i += 1) {
                const ea = self.emitAddrOffset(addr, i * es, self.ptrCty(e));
                if (self.failed) return;
                self.emitZeroAt(ea, e);
            }
            return;
        }
        if (ty.struct_id != 0) {
            const sd = &self.ast.structs[ty.struct_id - 1];
            if (sd.is_union) {
                self.emitZeroBytes(addr, sd.size);
                return;
            }
            var fi: u32 = 0;
            while (fi < sd.nfields) : (fi += 1) {
                const f = sd.fields[fi];
                const fcty = self.fieldCty(f);
                const bty = arrBase(fcty);
                const fa = self.emitAddrOffset(addr, f.offset, self.ptrCty(bty));
                if (self.failed) return;
                self.emitZeroAt(fa, fcty);
            }
            return;
        }
        if (ty.ptr) {
            const z = self.emitValT(.{ .op = .pzero }, .ptr, ty);
            if (self.failed) return;
            self.emitVoid(.{ .op = .store, .ty = .ptr, .a = addr, .b = z });
            return;
        }
        if (ty.float_) {
            const z = self.emitFloatConst(0.0, ty);
            if (self.failed) return;
            self.emitVoid(.{ .op = .store, .ty = memIr(ty), .a = addr, .b = z });
            return;
        }
        const z0 = self.emitValT(.{ .op = .iconst, .imm = 0 }, .i32, INT);
        const zc = self.castTo(z0, INT, ty);
        if (self.failed) return;
        self.emitVoid(.{ .op = .store, .ty = memIr(ty), .a = addr, .b = zc });
    }

    fn isCharArray(ty: CTy) bool {
        if (ty.arr_ndims != 1) return false;
        const e = arrBase(ty);
        return e.bits == 8 and !e.float_ and !e.ptr and !e.fptr and e.struct_id == 0;
    }

    fn isAggregateTy(_: *Lower, ty: CTy) bool {
        if (ty.arr_ndims > 0) return true;
        return ty.struct_id != 0;
    }

    fn lowerLocalInit(self: *Lower, addr: u32, ty: CTy, node: u32, line: u32) void {
        if (self.failed) return;
        const in = &self.ast.nodes[node];
        if (in.kind == .init_list and (ty.arr_ndims > 0 or ty.struct_id != 0)) {
            var cur = in.a;
            self.initLocalAggLoop(addr, ty, &cur, line);
            // Like gcc/goc, silently drop excess initializers beyond aggregate capacity.
            return;
        }
        if (ty.arr_ndims > 0) {
            self.lowerLocalCharArray(addr, ty, node, line);
            return;
        }
        if (ty.struct_id != 0) {
            const sd = &self.ast.structs[ty.struct_id - 1];
            if (in.kind != .init_list) {
                const src = self.genStructValue(node, line) orelse return;
                if (self.val_cty[src].struct_id != ty.struct_id) {
                    self.fail(line, "incompatible struct initializer", .{});
                    return;
                }
                self.emitVoid(.{ .op = .memcpy, .a = addr, .b = src, .imm = sd.size });
                return;
            }
        }
        self.lowerLocalScalarNode(addr, ty, node, line);
    }

    fn lowerLocalCharArray(self: *Lower, addr: u32, ty: CTy, node: u32, line: u32) void {
        const e = arrElem(ty);
        const es = self.ctySize(e);
        const in = &self.ast.nodes[node];
        if (in.kind == .str_lit and e.bits == 8 and !e.float_ and e.struct_id == 0 and !e.ptr) {
            const sb = self.ast.strings[in.name_off .. in.name_off + in.name_len];
            if (sb.len + 1 > arrCount(ty)) {
                self.fail(line, "initializer string too long", .{});
                return;
            }
            var i: u32 = 0;
            while (i < arrCount(ty)) : (i += 1) {
                const ch: i32 = if (i < sb.len) sb[i] else 0;
                const cv = self.emitValT(.{ .op = .iconst, .imm = ch }, .i32, INT);
                const ea = self.emitAddrOffset(addr, i * es, self.ptrCty(e));
                if (self.failed) return;
                self.emitVoid(.{ .op = .store, .ty = .i8, .a = ea, .b = cv });
            }
            return;
        }
        if (in.kind != .init_list) {
            self.fail(line, "array initializer must be a brace list", .{});
        }
    }

    /// Consume one logical initializer for `ty` from the cursor `cur` (a linked
    /// list of initializer AST nodes). Implements C brace elision.
    fn initLocalItem(self: *Lower, addr: u32, ty: CTy, cur: *u32, line: u32) void {
        if (self.failed) return;
        const idx = cur.*;
        if (idx == NO_NODE) {
            self.emitZeroAt(addr, ty);
            return;
        }
        const n = &self.ast.nodes[idx];
        if (n.kind == .init_list or (n.kind == .str_lit and isCharArray(ty))) {
            cur.* = n.next;
            self.lowerLocalInit(addr, ty, idx, n.line);
            return;
        }
        if (ty.struct_id != 0) {
            if (self.exprCTy(idx)) |et| {
                if (et.struct_id == ty.struct_id and !et.ptr and et.arr_ndims == 0) {
                    cur.* = n.next;
                    self.lowerLocalInit(addr, ty, idx, n.line);
                    return;
                }
            }
        }
        if (self.isAggregateTy(ty)) {
            self.initLocalAggLoop(addr, ty, cur, line);
            return;
        }
        cur.* = n.next;
        if (ty.struct_id != 0 and !self.ast.structs[ty.struct_id - 1].is_union) {
            self.lowerLocalInit(addr, ty, idx, n.line);
        } else if (ty.struct_id != 0) {
            const sd = &self.ast.structs[ty.struct_id - 1];
            if (sd.nfields > 0) self.lowerLocalScalarNode(addr, self.fieldCty(sd.fields[0]), idx, line);
        } else {
            self.lowerLocalScalarNode(addr, ty, idx, line);
        }
    }

    /// Initialize an aggregate's direct fields/elements from `cur` (which is
    /// positioned at the first item *inside* the aggregate's brace list, or at
    /// the enclosing list position when braces were elided).
    fn initLocalAggLoop(self: *Lower, addr: u32, ty: CTy, cur: *u32, line: u32) void {
        if (self.failed) return;
        if (ty.arr_ndims > 0) {
            const e = arrElem(ty);
            const es = self.ctySize(e);
            if (isCharArray(ty) and cur.* != NO_NODE and self.ast.nodes[cur.*].kind == .str_lit) {
                const sidx = cur.*;
                cur.* = self.ast.nodes[sidx].next;
                self.lowerLocalCharArray(addr, ty, sidx, line);
                return;
            }
            if (isCharArray(ty) and cur.* != NO_NODE and self.ast.nodes[cur.*].kind != .init_list) {
                // A bare string was not given; treat elements individually.
            }
            var i: u32 = 0;
            while (i < arrCount(ty)) : (i += 1) {
                const ea = self.emitAddrOffset(addr, i * es, self.ptrCty(e));
                if (self.failed) return;
                self.initLocalItem(ea, e, cur, line);
                if (self.failed) return;
            }
            return;
        }
        const sd = &self.ast.structs[ty.struct_id - 1];
        if (sd.is_union) {
            self.emitZeroBytes(addr, sd.size);
            self.initLocalUnionFields(addr, sd, cur, line);
            return;
        }
        var fi: u32 = 0;
        while (fi < sd.nfields) : (fi += 1) {
            const f = sd.fields[fi];
            if (f.is_bitfield and f.bit_width == 0) continue;
            const fcty = self.fieldCty(f);
            const bty = arrBase(fcty);
            const fa = self.emitAddrOffset(addr, f.offset, self.ptrCty(bty));
            if (self.failed) return;
            if (f.is_bitfield) {
                self.initLocalBitfield(fa, f, fcty, cur, line);
            } else {
                self.initLocalItem(fa, fcty, cur, line);
            }
            if (self.failed) return;
        }
    }

    fn initLocalUnionFields(self: *Lower, addr: u32, sd: *const astm.StructDef, cur: *u32, line: u32) void {
        if (cur.* == NO_NODE) return;
        const idx = cur.*;
        const n = &self.ast.nodes[idx];
        if (n.kind == .init_list) {
            var sub = n.a;
            cur.* = n.next;
            self.initLocalUnionFields(addr, sd, &sub, line);
            return;
        }
        cur.* = n.next;
        const f = sd.fields[0];
        const fa = self.emitAddrOffset(addr, f.offset, self.ptrCty(arrBase(self.fieldCty(f))));
        if (self.failed) return;
        if (f.is_bitfield) {
            const fcty = self.fieldCty(f);
            const lv = Lv{ .addr = fa, .ty = fcty, .bf_width = f.bit_width, .bf_off = f.bit_offset, .bf_signed = !f.ty_unsigned, .bf_storage_bits = f.storage_bits };
            const v = self.genExpr(idx);
            if (self.failed) return;
            const canon = self.castTo(v, self.val_cty[v], lv.ty);
            if (self.failed) return;
            self.emitBitStore(fa, canon, lv);
        } else {
            self.lowerLocalScalarNode(fa, self.fieldCty(f), idx, line);
        }
    }

    fn initLocalBitfield(self: *Lower, fa: u32, f: astm.FieldDef, fcty: CTy, cur: *u32, _: u32) void {
        const lv = Lv{ .addr = fa, .ty = fcty, .bf_width = f.bit_width, .bf_off = f.bit_offset, .bf_signed = !f.ty_unsigned, .bf_storage_bits = f.storage_bits };
        var node = cur.*;
        if (node == NO_NODE) {
            const z = self.emitValT(.{ .op = .iconst, .imm = 0 }, .i32, INT);
            self.emitBitStore(fa, z, lv);
            return;
        }
        if (self.ast.nodes[node].kind == .init_list) {
            const a = self.ast.nodes[node].a;
            cur.* = self.ast.nodes[node].next;
            if (a == NO_NODE) {
                const z = self.emitValT(.{ .op = .iconst, .imm = 0 }, .i32, INT);
                self.emitBitStore(fa, z, lv);
                return;
            }
            node = a;
        } else {
            cur.* = self.ast.nodes[node].next;
        }
        const v = self.genExpr(node);
        if (self.failed) return;
        const canon = self.castTo(v, self.val_cty[v], fcty);
        if (self.failed) return;
        self.emitBitStore(fa, canon, lv);
    }

    fn lowerLocalScalarNode(self: *Lower, addr: u32, ty: CTy, node: u32, line: u32) void {
        if (self.failed) return;
        const n = &self.ast.nodes[node];
        if (n.kind == .init_list) {
            if (n.a != NO_NODE and self.ast.nodes[n.a].next == NO_NODE) {
                self.lowerLocalScalarNode(addr, ty, n.a, line);
            } else if (n.a != NO_NODE) {
                self.fail(line, "too many initializers for scalar", .{});
            }
            return;
        }
        if (ty.arr_ndims > 0) {
            self.lowerLocalCharArray(addr, ty, node, line);
            return;
        }
        if (ty.struct_id != 0 and !self.ast.structs[ty.struct_id - 1].is_union) {
            self.lowerLocalInit(addr, ty, node, line);
            return;
        }
        if (ty.ptr or ty.fptr) {
            const pv = self.genPtrExpr(node, ty, line, "initializer");
            if (self.failed) return;
            self.emitVoid(.{ .op = .store, .ty = .ptr, .a = addr, .b = pv });
            return;
        }
        const v = self.genExpr(node);
        if (self.failed) return;
        if (v == ir.NO_VAL) {
            self.fail(line, "void value used in an initializer", .{});
            return;
        }
        if (self.val_cty[v].struct_id != 0 and ty.struct_id == 0) {
            self.fail(line, "struct value used where a scalar is expected", .{});
            return;
        }
        const canon = self.castTo(v, self.val_cty[v], ty);
        if (self.failed) return;
        self.emitVoid(.{ .op = .store, .ty = memIr(ty), .a = addr, .b = canon });
    }

    fn initGlobalAgg(self: *Lower, off: u32, ty: CTy, node: u32, line: u32) bool {
        const in = &self.ast.nodes[node];
        if (in.kind == .init_list and (ty.arr_ndims > 0 or ty.struct_id != 0)) {
            var cur = in.a;
            if (!self.initGlobalAggLoop(off, ty, &cur, line)) return false;
            // Excess initializers ignored.
            return true;
        }
        if (ty.arr_ndims > 0) {
            const e = arrElem(ty);
            if (in.kind == .str_lit and isCharArray(ty)) {
                const sb = self.ast.strings[in.name_off .. in.name_off + in.name_len];
                if (sb.len + 1 > arrCount(ty)) {
                    self.fail(line, "initializer string too long", .{});
                    return false;
                }
                var si: usize = 0;
                while (si < sb.len) : (si += 1) self.prog.global_bytes[off + si] = sb[si];
                self.prog.global_bytes[off + sb.len] = 0;
                return true;
            }
            _ = e;
            self.fail(line, "array initializer must be a brace list", .{});
            return false;
        }
        if (ty.struct_id != 0) {
            self.fail(line, "struct initializer must be a brace list", .{});
            return false;
        }
        return self.initGlobalScalarNode(off, ty, node, line);
    }

    fn initGlobalItem(self: *Lower, off: u32, ty: CTy, cur: *u32, line: u32) bool {
        if (self.failed) return false;
        const idx = cur.*;
        if (idx == NO_NODE) return true; // global storage is zero-initialized
        const n = &self.ast.nodes[idx];
        if (n.kind == .init_list or (n.kind == .str_lit and isCharArray(ty))) {
            cur.* = n.next;
            return self.initGlobalAgg(off, ty, idx, n.line);
        }
        if (self.isAggregateTy(ty)) {
            return self.initGlobalAggLoop(off, ty, cur, line);
        }
        cur.* = n.next;
        return self.initGlobalScalarNode(off, ty, idx, line);
    }

    fn initGlobalAggLoop(self: *Lower, off: u32, ty: CTy, cur: *u32, line: u32) bool {
        if (self.failed) return false;
        if (ty.arr_ndims > 0) {
            const e = arrElem(ty);
            const es = self.ctySize(e);
            if (isCharArray(ty) and cur.* != NO_NODE and self.ast.nodes[cur.*].kind == .str_lit) {
                const sidx = cur.*;
                cur.* = self.ast.nodes[sidx].next;
                return self.initGlobalAgg(off, ty, sidx, line);
            }
            var i: u32 = 0;
            while (i < arrCount(ty)) : (i += 1) {
                if (!self.initGlobalItem(off + i * es, e, cur, line)) return false;
            }
            return true;
        }
        const sd = &self.ast.structs[ty.struct_id - 1];
        if (sd.is_union) {
            if (cur.* == NO_NODE) return true;
            const f = sd.fields[0];
            const fcty = self.fieldCty(f);
            return self.initGlobalField(off + f.offset, f, fcty, cur, line);
        }
        var fi: u32 = 0;
        while (fi < sd.nfields) : (fi += 1) {
            const f = sd.fields[fi];
            if (f.is_bitfield and f.bit_width == 0) continue;
            if (cur.* == NO_NODE) break;
            const fcty = self.fieldCty(f);
            if (f.is_bitfield) {
                if (!self.initGlobalField(off + f.offset, f, fcty, cur, line)) return false;
            } else {
                if (!self.initGlobalItem(off + f.offset, fcty, cur, line)) return false;
            }
        }
        return true;
    }

    fn initGlobalScalarNode(self: *Lower, off: u32, ty: CTy, node: u32, line: u32) bool {
        const n = &self.ast.nodes[node];
        if (n.kind == .init_list) {
            if (n.a != NO_NODE and self.ast.nodes[n.a].next == NO_NODE) {
                return self.initGlobalScalarNode(off, ty, n.a, line);
            }
            self.fail(line, "too many initializers for scalar", .{});
            return false;
        }
        if (ty.struct_id != 0) {
            self.fail(line, "struct initializer must be a brace list", .{});
            return false;
        }
        if (ty.ptr or ty.fptr) {
            return self.initGlobalPtr(off, ty, node, line);
        }
        if (ty.float_) {
            var fv: f64 = 0;
            if (!self.constEvalF(node, &fv)) {
                self.fail(line, "global initializer must be a constant", .{});
                return false;
            }
            self.putGlobFloat(off, ty.bits, fv);
            return true;
        }
        var cv: i64 = 0;
        var cvt: CTy = INT;
        if (!self.constEvalInt(node, &cv, &cvt)) {
            self.fail(line, "global initializer must be a constant", .{});
            return false;
        }
        self.putGlobN(off, @intCast(self.ctySize(ty)), cv);
        return true;
    }

    fn initGlobalField(self: *Lower, off: u32, f: astm.FieldDef, fcty: CTy, cur: *u32, line: u32) bool {
        if (!f.is_bitfield) {
            const idx = cur.*;
            if (idx == NO_NODE) return true;
            const n = &self.ast.nodes[idx];
            if (n.kind == .init_list) {
                cur.* = n.next;
                return self.initGlobalAgg(off, fcty, idx, n.line);
            }
            cur.* = n.next;
            return self.initGlobalScalarNode(off, fcty, idx, line);
        }
        var idx = cur.*;
        if (idx == NO_NODE) return true;
        if (self.ast.nodes[idx].kind == .init_list) {
            const a = self.ast.nodes[idx].a;
            cur.* = self.ast.nodes[idx].next;
            if (a == NO_NODE) return true;
            idx = a;
        } else {
            cur.* = self.ast.nodes[idx].next;
        }
        if (cur.* != NO_NODE and self.ast.nodes[idx].kind != .init_list) {
            // Bitfield consumed one scalar item; leftover belongs to subsequent fields.
        }
        var cv: i64 = 0;
        var cvt: CTy = INT;
        if (!self.constEvalInt(idx, &cv, &cvt)) {
            self.fail(line, "global initializer must be a constant", .{});
            return false;
        }
        const width: u6 = @intCast(f.bit_width);
        const boff: u32 = f.bit_offset;
        const mask: u64 = (@as(u64, 1) << width) - 1;
        const first_byte: u32 = boff / 8;
        const last_byte: u32 = (boff + f.bit_width + 7) / 8;
        const bit_in_byte: u6 = @intCast(boff - 8 * first_byte);
        const bits: u64 = (@as(u64, @bitCast(cv)) & mask) << bit_in_byte;
        var k: u32 = first_byte;
        while (k < last_byte) : (k += 1) {
            const shift: u6 = @intCast(8 * (k - first_byte));
            const bmask: u8 = @truncate((mask << bit_in_byte) >> shift);
            const bval: u8 = @truncate(bits >> shift);
            self.prog.global_bytes[off + k] = (self.prog.global_bytes[off + k] & ~bmask) | bval;
        }
        return true;
    }

    fn addReloc(self: *Lower, off: u32, kind: ir.RelocKind, to: i64) bool {
        if (!self.prog.ensureRelocsCap(@as(usize, self.prog.nrelocs) + 1)) {
            self.fail(0, "out of memory for global relocations", .{});
            return false;
        }
        self.prog.relocs[self.prog.nrelocs] = .{ .off = off, .kind = kind, .to = to };
        self.prog.nrelocs += 1;
        return true;
    }

    fn initGlobalPtr(self: *Lower, off: u32, ty: CTy, node: u32, line: u32) bool {
        if (self.isNullConstNode(node)) return true;
        var ac: AddrConst = undefined;
        if (!self.constAddrOf(node, &ac)) {
            self.fail(line, "global pointer initializer must be a constant address", .{});
            return false;
        }
        if (!ac.is_null and !self.ptrCompatible(ty, ac.ty)) {
            self.fail(line, "incompatible pointer initializer", .{});
            return false;
        }
        if (ac.is_func) {
            if (!ty.fptr) {
                self.fail(line, "function address initializer requires a function pointer", .{});
                return false;
            }
            self.putGlobN(off, @intCast(tg.ptrBytes()), ir.fptrVal(ac.func_idx));
            return self.addReloc(off, .func, @intCast(ac.func_idx));
        }
        var total: i64 = 0;
        if (!ac.is_null) total = @as(i64, ac.off) + ac.addend;
        if (total < 0 or total > 0x7fffffff) {
            self.fail(line, "global pointer initializer offset out of range", .{});
            return false;
        }
        self.putGlobN(off, @intCast(tg.ptrBytes()), total);
        if (!ac.is_null) {
            if (!self.addReloc(off, .data, total)) return false;
        }
        return true;
    }

    /// Compile-time lvalue within global storage (no pointer loads).
    fn constLvalue(self: *Lower, node: u32, out_off: *u32, out_ty: *CTy, out_arr: *bool) bool {
        if (node == NO_NODE or node >= self.ast.nnodes) return false;
        const n = &self.ast.nodes[node];
        switch (n.kind) {
            .var_ref => {
                const name = self.src[n.name_off .. n.name_off + n.name_len];
                const gs = self.findGlobalSym(name) orelse return false;
                out_off.* = gs.addr;
                const full = self.ctyFromDims(gs.ty, gs.arr_dims, gs.arr_ndims);
                out_ty.* = if (gs.is_array and gs.arr_ndims > 0) arrElem(full) else gs.ty;
                out_arr.* = gs.is_array;
                return true;
            },
            .index => {
                var base: AddrConst = undefined;
                if (!self.constAddrOf(n.a, &base)) return false;
                if (!base.ty.ptr or base.is_null or self.isVoidPtr(base.ty) or base.ty.fptr or base.is_func) return false;
                var iv: i64 = 0;
                var ict: CTy = INT;
                if (!self.constEvalInt(n.b, &iv, &ict)) return false;
                if (ict.ptr or ict.float_) return false;
                const esz: i64 = @intCast(base.ty.elem_size);
                const total = @as(i64, base.off) + base.addend + iv * esz;
                if (total < 0 or total > 0x7fffffff) return false;
                out_off.* = @intCast(total);
                const pt = self.pointeeCty(base.ty);
                out_ty.* = pt;
                out_arr.* = pt.arr_ndims > 0;
                return true;
            },
            .member => {
                if (n.is_arrow) return false;
                var boff: u32 = 0;
                var bty: CTy = INT;
                var barr: bool = false;
                if (!self.constLvalue(n.a, &boff, &bty, &barr)) return false;
                if (barr or bty.struct_id == 0) return false;
                const sd = &self.ast.structs[bty.struct_id - 1];
                const fname = self.src[n.name_off .. n.name_off + n.name_len];
                var fi: u32 = 0;
                while (fi < sd.nfields) : (fi += 1) {
                    if (std.mem.eql(u8, self.ast.slice(self.src, sd.fields[fi].name), fname)) break;
                }
                if (fi >= sd.nfields) return false;
                const f = sd.fields[fi];
                var fcty = self.fieldCty(f);
                out_off.* = boff + f.offset;
                if (fcty.arr_ndims > 0) {
                    out_arr.* = true;
                    fcty = arrElem(fcty);
                } else {
                    out_arr.* = false;
                }
                out_ty.* = fcty;
                return true;
            },
            else => return false,
        }
    }

    /// Resolve a static address constant (object address / array decay / string
    /// literal, optionally plus a constant byte offset).
    fn constAddrOf(self: *Lower, node: u32, out: *AddrConst) bool {
        if (node == NO_NODE or node >= self.ast.nnodes) return false;
        const n = &self.ast.nodes[node];
        switch (n.kind) {
            .str_lit => {
                const off = self.internString(n.name_off, n.name_len) orelse return false;
                out.* = .{ .off = off, .ty = self.ptrCty(ctyOf(8, false, false)), .addend = 0 };
                return true;
            },
            .var_ref, .member => {
                var off: u32 = 0;
                var ty: CTy = INT;
                var arr: bool = false;
                if (self.constLvalue(node, &off, &ty, &arr)) {
                    if (arr and !ty.fptr) {
                        out.* = .{ .off = off, .ty = self.ptrCty(ty), .addend = 0 };
                        return true;
                    }
                    return false;
                }
                if (n.kind == .var_ref) {
                    const nm = self.src[n.name_off .. n.name_off + n.name_len];
                    if (self.findSym(nm) == null) {
                        if (self.findFunc(nm)) |fi| {
                            out.* = .{ .off = 0, .ty = self.fn_fptr_cty[fi], .addend = 0, .is_func = true, .func_idx = fi };
                            return true;
                        }
                    }
                }
                return false;
            },
            .unary => {
                const op: astm.UnOp = @enumFromInt(n.val);
                if (op != .addr) return false;
                var off: u32 = 0;
                var ty: CTy = INT;
                var arr: bool = false;
                if (self.constLvalue(n.a, &off, &ty, &arr)) {
                    if (ty.fptr) return false;
                    out.* = .{ .off = off, .ty = self.ptrCty(ty), .addend = 0 };
                    return true;
                }
                const operand = &self.ast.nodes[n.a];
                if (operand.kind == .var_ref) {
                    const nm = self.src[operand.name_off .. operand.name_off + operand.name_len];
                    if (self.findSym(nm) == null) {
                        if (self.findFunc(nm)) |fi| {
                            out.* = .{ .off = 0, .ty = self.fn_fptr_cty[fi], .addend = 0, .is_func = true, .func_idx = fi };
                            return true;
                        }
                    }
                }
                return false;
            },
            .binary => {
                const op: astm.BinOp = @enumFromInt(n.val);
                if (op != .add and op != .sub) return false;
                var base: AddrConst = undefined;
                var have_base = false;
                var iv: i64 = 0;
                var ict: CTy = INT;
                if (op == .add) {
                    if (self.constAddrOf(n.a, &base)) {
                        if (!self.constEvalInt(n.b, &iv, &ict)) return false;
                        have_base = true;
                    } else if (self.constEvalInt(n.a, &iv, &ict) and self.constAddrOf(n.b, &base)) {
                        have_base = true;
                    }
                } else if (self.constAddrOf(n.a, &base)) {
                    if (!self.constEvalInt(n.b, &iv, &ict)) return false;
                    have_base = true;
                }
                if (!have_base) return false;
                if (ict.ptr or ict.float_) return false;
                if (!base.ty.ptr or base.is_null or self.isVoidPtr(base.ty) or base.ty.fptr or base.is_func) return false;
                const delta = iv * @as(i64, base.ty.elem_size);
                out.* = base;
                if (op == .sub) {
                    out.addend -= delta;
                } else {
                    out.addend += delta;
                }
                return true;
            },
            .cast => {
                const base = ctyOfT(n.ty_bits, n.ty_unsigned, n.ty_float, n.struct_id);
                const target = if (n.fptr) self.ctyFromSigAst(n.sig) else self.wrapPtr(base, n.is_ptr, n.ptr_depth);
                if (!target.ptr) return false;
                var inner: AddrConst = undefined;
                if (self.constAddrOf(n.a, &inner)) {
                    inner.ty = target;
                    out.* = inner;
                    return true;
                }
                var iv: i64 = 0;
                var ict: CTy = INT;
                if (self.constEvalInt(n.a, &iv, &ict) and iv == 0) {
                    out.* = .{ .off = 0, .ty = target, .addend = 0, .is_null = true };
                    return true;
                }
                return false;
            },
            else => return false,
        }
    }

    fn allocGlobals(self: *Lower, tu: u16) void {
        var i: u32 = 0;
        while (i < self.ast.nglobals and !self.failed) : (i += 1) {
            const g = &self.ast.globals[i];
            const is_def = !g.is_extern or g.init != NO_NODE;
            if (!is_def) {
                // `extern T x;` — remember the declaration so the name resolves;
                // with no definition in this program the linker fills in the
                // address (`.gsym` → a REL32 fixup on the external symbol).
                const xname = self.ast.slice(self.src, g.name);
                const xt = self.makeCtyDims(g.ty_bits, g.ty_unsigned, g.ty_float, g.struct_id, g.is_ptr, g.ptr_depth, g.fptr, g.sig, g.arr_dims, g.arr_ndims, g.ptr_to_arr);
                self.addExtSym(xname, xt, g.is_array, g.arr_dims, g.arr_ndims, tu);
                continue;
            }
            const name = self.ast.slice(self.src, g.name);
            // File-scope variable may not share a name with a function in this TU.
            var f: u32 = 0;
            while (f < self.ast.nfuncs) : (f += 1) {
                if (std.mem.eql(u8, self.ast.slice(self.src, self.ast.funcs[f].name), name)) {
                    self.fail(g.line, "global '{s}' conflicts with a function", .{name});
                    return;
                }
            }
            var sym_dup = false;
            var k: u32 = 0;
            while (k < self.ngsyms) : (k += 1) {
                if (!std.mem.eql(u8, self.gsyms[k].name, name)) continue;
                if (g.is_static) {
                    if (self.gsyms[k].is_static) {
                        if (self.gsyms[k].tu == tu) sym_dup = true;
                    } else if (self.gsyms[k].tu == tu) {
                        sym_dup = true;
                    }
                } else {
                    if (!self.gsyms[k].is_static) {
                        sym_dup = true;
                    } else if (self.gsyms[k].tu == tu) {
                        sym_dup = true;
                    }
                }
                if (sym_dup) break;
            }
            if (sym_dup) {
                self.fail(g.line, "duplicate global '{s}'", .{name});
                return;
            }
            const base = self.makeCtyDims(g.ty_bits, g.ty_unsigned, g.ty_float, g.struct_id, g.is_ptr, g.ptr_depth, g.fptr, g.sig, g.arr_dims, g.arr_ndims, g.ptr_to_arr);
            var off: u32 = 0;
            var gsize: u32 = 0;
            if (g.is_array) {
                gsize = self.ctySize(base);
                off = self.globalAlloc(gsize, self.ctyAlign(base));
                if (self.failed) return;
            } else if (base.ptr) {
                gsize = tg.ptrBytes();
                off = self.globalAlloc(gsize, gsize);
                if (self.failed) return;
            } else if (base.struct_id != 0) {
                gsize = self.ctySize(base);
                off = self.globalAlloc(gsize, self.ctyAlign(base));
                if (self.failed) return;
            } else {
                const esize = self.ctySize(base);
                gsize = esize;
                off = self.globalAlloc(esize, esize);
                if (self.failed) return;
            }
            if (!self.prog.addGObj(off, gsize)) {
                self.fail(0, "out of memory for global extents", .{});
                return;
            }
            self.addGSym(name, base, g.is_array, g.arr_dims, g.arr_ndims, off, tu, g.is_static);
            if (self.failed) return;
            // Non-static globals also become COFF data symbols so another object
            // can link against them (extern references resolve by name).
            if (!g.is_static) {
                if (!self.prog.addGName(name, off)) {
                    self.fail(0, "out of memory for global names", .{});
                    return;
                }
            }
        }
    }

    fn initGlobals(self: *Lower, tu: u16) bool {
        _ = tu;
        var i: u32 = 0;
        while (i < self.ast.nglobals) : (i += 1) {
            const g = &self.ast.globals[i];
            const is_def = !g.is_extern or g.init != NO_NODE;
            if (!is_def or g.init == NO_NODE) continue;
            const name = self.ast.slice(self.src, g.name);
            const sym = self.findGlobalSym(name) orelse {
                self.fail(g.line, "internal error: global '{s}' has no storage", .{name});
                return false;
            };
            const base = self.makeCtyDims(g.ty_bits, g.ty_unsigned, g.ty_float, g.struct_id, g.is_ptr, g.ptr_depth, g.fptr, g.sig, g.arr_dims, g.arr_ndims, g.ptr_to_arr);
            if (!self.initGlobalAgg(sym.addr, base, g.init, g.line)) return false;
        }
        return true;
    }

    fn lowerFunc(self: *Lower, fi: u32, fdi: u32) void {
        const fd = &self.ast.funcs[fdi];
        self.fn_ = &self.prog.funcs[fi];
        self.cur_fi = fi;
        self.cur_nparams = fd.nparams;
        self.cur_variadic = fd.variadic;
        self.nsyms = 0;
        self.nlabels = 0;
        self.next_alloca = 0;
        self.break_n = 0;
        self.cont_n = 0;
        const entry = self.newBlock();
        self.cur_blk = entry;
        if (self.failed) return;

        self.ret_slot_v = ir.NO_VAL;
        const ret_c = self.fn_ret_cty[fi];
        if (ret_c.struct_id != 0 and !ret_c.ptr) {
            // Hidden struct-return pointer is passed as the last argument.
            self.ret_slot_v = self.emitValT(.{ .op = .arg, .imm = @intCast(fd.nparams) }, .ptr, self.ptrCty(ret_c));
            if (self.failed) return;
        }

        var pi: u32 = 0;
        while (pi < fd.nparams) : (pi += 1) {
            const pcty = self.fn_param_cty[fi][pi];
            const arg_ty = valIr(pcty);
            const arg = self.emitValT(.{ .op = .arg, .imm = @intCast(pi) }, arg_ty, pcty);
            var slot: u32 = undefined;
            if (pcty.struct_id != 0 and !pcty.ptr) {
                const sz = self.ctySize(pcty);
                slot = self.allocMem(sz);
                if (self.failed) return;
                self.emitVoid(.{ .op = .memcpy, .a = slot, .b = arg, .imm = sz });
            } else {
                slot = self.allocVar();
                self.emitVoid(.{ .op = .store, .ty = memIr(pcty), .a = slot, .b = arg });
            }
            const name = self.ast.slice(self.src, fd.params[pi]);
            self.addSym(name, pcty, false, slot);
        }
        self.lowerStmt(fd.body);
        if (self.failed) return;
        var li: u32 = 0;
        while (li < self.nlabels) : (li += 1) {
            if (!self.labels[li].defined) {
                self.fail(0, "label '{s}' is not defined", .{self.labels[li].name});
                return;
            }
        }
        if (!self.terminated(self.cur_blk)) {
            if (fd.ret_void) {
                self.emitVoid(.{ .op = .ret });
            } else {
                const rc = self.fn_ret_cty[fi];
                if (rc.struct_id != 0 and !rc.ptr) {
                    self.fail(0, "non-void function must return a value", .{});
                    return;
                }
                const zc = if (rc.ptr)
                    self.emitValT(.{ .op = .pzero }, .ptr, rc)
                else blk: {
                    const z = self.emitValT(.{ .op = .iconst, .imm = 0 }, .i32, INT);
                    break :blk self.castTo(z, INT, rc);
                };
                if (self.failed) return;
                self.emitVoid(.{ .op = .ret, .ty = valIr(rc), .a = zc });
            }
        }
        self.fn_.nmem = self.next_alloca;
    }

    // ---- symbols & storage ------------------------------------------------

    fn allocMem(self: *Lower, bytes: u32) u32 {
        const slots = (bytes + 7) / 8;
        if (self.next_alloca + slots > 100000000) {
            self.fail(0, "too many local stack bytes in one function", .{});
            return ir.NO_VAL;
        }
        const base_slot = self.next_alloca;
        self.next_alloca += slots;
        return self.emitVal(.{ .op = .alloca, .imm = @intCast(base_slot) }, .ptr);
    }

    fn allocVar(self: *Lower) u32 {
        return self.allocMem(8);
    }

    fn addSym(self: *Lower, name: []const u8, ty: CTy, is_array: bool, addr: u32) void {
        self.addSymArr(name, ty, is_array, @splat(0), 0, addr);
    }

    fn addSymArr(self: *Lower, name: []const u8, ty: CTy, is_array: bool, dims: [astm.MAX_ARR_DIMS]u32, ndims: u8, addr: u32) void {
        if (!pool.ensure(Sym, self.prog.alloc, &self.syms, self.nsyms, @as(usize, self.nsyms) + 1)) {
            self.fail(0, "out of memory for local symbols", .{});
            return;
        }
        self.syms[self.nsyms] = .{ .name = name, .ty = ty, .is_array = is_array, .arr_dims = dims, .arr_ndims = ndims, .is_global = false, .addr = addr };
        self.nsyms += 1;
    }

    fn findExtDecl(self: *const Lower, name: []const u8) ?Sym {
        var k: u32 = 0;
        while (k < self.nextsyms) : (k += 1) {
            if (std.mem.eql(u8, self.extsyms[k].name, name)) return self.extsyms[k];
        }
        return null;
    }

    fn findSym(self: *const Lower, name: []const u8) ?Sym {
        var i: usize = self.nsyms;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.syms[i].name, name)) return self.syms[i];
        }
        if (self.findGlobalSym(name)) |s| return s;
        // Only fall back to an extern declaration when nothing in this program
        // defines the name; otherwise the definition's offset would be ignored.
        if (self.findExtDecl(name)) |s| return s;
        return null;
    }

    fn storagePtr(self: *Lower, s: Sym, as_ptr_ty: CTy) u32 {
        if (!s.is_global) {
            self.val_cty[s.addr] = as_ptr_ty;
            return s.addr;
        }
        if (s.is_ext) {
            const idx = self.prog.internExt(s.name);
            if (self.prog.nexts == 0) {
                self.fail(0, "out of memory for external symbols", .{});
                return ir.NO_VAL;
            }
            return self.emitValT(.{ .op = .gsym, .imm = @intCast(idx) }, .ptr, as_ptr_ty);
        }
        return self.emitValT(.{ .op = .gaddr, .imm = @intCast(s.addr) }, .ptr, as_ptr_ty);
    }

    // ---- type helpers -----------------------------------------------------

    fn normCty(_: *Lower, t: CTy) CTy {
        if (t.ptr or t.float_) return t;
        if (t.bits == 1 or t.bits < 32) return INT;
        return t;
    }
    fn promoteType(_: *Lower, t: CTy) CTy {
        if (t.ptr or t.float_) return t;
        if (t.bits < 32) return INT;
        return t;
    }
    fn arrBase(t: CTy) CTy {
        var b = t;
        b.arr_ndims = 0;
        b.arr_dims = @splat(0);
        b.arr_len = 0;
        return b;
    }
    fn lvCty(self: *Lower, lv: Lv) CTy {
        return self.ctyFromDims(lv.ty, lv.arr_dims, lv.arr_ndims);
    }
    fn arrCount(t: CTy) u32 {
        return if (t.arr_ndims > 0) t.arr_dims[0] else 0;
    }
    fn arrElem(t: CTy) CTy {
        var e = t;
        e.arr_ndims -= 1;
        e.arr_dims = @splat(0);
        var k: u8 = 0;
        while (k < e.arr_ndims) : (k += 1) e.arr_dims[k] = t.arr_dims[k + 1];
        e.arr_len = if (e.arr_ndims > 0) e.arr_dims[0] else 0;
        return e;
    }
    fn ctyFromDims(_: *Lower, base: CTy, dims: [astm.MAX_ARR_DIMS]u32, ndims: u8) CTy {
        var t = base;
        t.arr_dims = dims;
        t.arr_ndims = ndims;
        t.arr_len = if (ndims > 0) dims[0] else 0;
        return t;
    }
    fn decayCty(self: *Lower, t: CTy) CTy {
        if (t.arr_ndims == 0) return t;
        return self.ptrCty(arrElem(t));
    }
    fn ctySize(self: *Lower, t: CTy) u32 {
        if (t.arr_ndims > 0) {
            var total: u32 = 1;
            var k: u8 = 0;
            while (k < t.arr_ndims) : (k += 1) total *= t.arr_dims[k];
            var e = arrElem(t);
            e.arr_ndims = 0;
            e.arr_dims = @splat(0);
            e.arr_len = 0;
            return total * self.ctySize(e);
        }
        if (t.ptr) return tg.ptrBytes();
        if (t.float_) return t.bits / 8;
        if (t.struct_id != 0) return self.ast.structs[t.struct_id - 1].size;
        if (t.bits == 0) return 0; // void
        return @max(1, @as(u32, t.bits / 8));
    }

    fn ctyAlign(self: *Lower, t: CTy) u32 {
        if (t.arr_ndims > 0) {
            var e = arrElem(t);
            e.arr_ndims = 0;
            e.arr_dims = @splat(0);
            e.arr_len = 0;
            return self.ctyAlign(e);
        }
        if (t.ptr) return tg.ptrBytes();
        if (t.float_) return t.bits / 8;
        if (t.struct_id != 0) return self.ast.structs[t.struct_id - 1].align_;
        return @min(@max(1, @as(u32, t.bits / 8)), 8);
    }

    fn ptrCty(self: *Lower, elem: CTy) CTy {
        var p = CTy{ .bits = tg.ptr_bits, .signed = false, .ptr = true };
        const base = if (elem.arr_ndims > 0) blk: {
            var b = arrElem(elem);
            b.arr_ndims = 0;
            b.arr_dims = @splat(0);
            b.arr_len = 0;
            break :blk b;
        } else elem;
        if (elem.arr_ndims > 0) {
            p.elem_arr_ndims = elem.arr_ndims;
            p.elem_arr_dims = elem.arr_dims;
        }
        if (base.ptr) {
            p.ptr_depth = base.ptr_depth + 1;
            if (base.fptr) {
                p.elem_fptr = true;
                p.elem_sig = base.sig;
            } else {
                p.elem_fptr = base.elem_fptr;
                p.elem_sig = base.elem_sig;
            }
            p.elem_bits = base.elem_bits;
            p.elem_signed = base.elem_signed;
            p.elem_float = base.elem_float;
            p.elem_struct = base.elem_struct;
            p.elem_void = base.elem_void;
            // A pointer to a pointer: the pointee is one pointer wide, which is
            // 8 on the x64 host bed and 4 on rv32.
            p.elem_size = @intCast(tg.ptrBytes());
        } else {
            p.ptr_depth = 1;
            p.elem_size = @intCast(@min(self.ctySize(elem), 0xffff));
            if (base.struct_id != 0) {
                p.elem_struct = base.struct_id;
                p.elem_bits = 0;
                p.elem_signed = false;
            } else if (base.bits == 0) {
                p.elem_void = true;
                p.elem_bits = 0;
                p.elem_signed = false;
            } else if (base.float_) {
                p.elem_float = true;
                p.elem_bits = @intCast(base.bits);
            } else {
                const eb: u8 = switch (base.bits) {
                    8 => 8,
                    16 => 16,
                    64 => 64,
                    else => 32,
                };
                p.elem_bits = eb;
                p.elem_signed = base.signed;
            }
        }
        return p;
    }

    fn wrapPtr(self: *Lower, base: CTy, is_ptr: bool, depth: u8) CTy {
        if (!is_ptr) return base;
        var d: u8 = if (depth == 0) 1 else depth;
        var c = base;
        while (d > 0) : (d -= 1) c = self.ptrCty(c);
        return c;
    }

    fn ptrBaseSize(self: *Lower, t: CTy) u16 {
        if (t.elem_struct != 0) return @intCast(@min(self.ast.structs[t.elem_struct - 1].size, 0xffff));
        if (t.elem_void) return 0;
        return @intCast(@max(1, @as(u32, t.elem_bits) / 8));
    }

    fn pointeeCty(self: *Lower, t: CTy) CTy {
        const base: CTy = if (t.elem_void) .{ .bits = 0, .signed = false }
        else if (t.elem_struct != 0) .{ .bits = 0, .signed = false, .struct_id = t.elem_struct }
        else if (t.elem_float) .{ .bits = t.elem_bits, .signed = true, .float_ = true }
        else .{ .bits = t.elem_bits, .signed = t.elem_signed };
        if (t.elem_fptr and t.ptr_depth == 1) {
            return .{ .bits = tg.ptr_bits, .signed = false, .ptr = true, .fptr = true, .sig = t.elem_sig };
        }
        if (t.elem_arr_ndims > 0) {
            return self.ctyFromDims(base, t.elem_arr_dims, t.elem_arr_ndims);
        }
        if (t.ptr_depth > 1) {
            var e = CTy{ .bits = tg.ptr_bits, .signed = false, .ptr = true, .ptr_depth = t.ptr_depth - 1, .elem_fptr = t.elem_fptr, .elem_sig = t.elem_sig };
            e.elem_bits = t.elem_bits;
            e.elem_signed = t.elem_signed;
            e.elem_float = t.elem_float;
            e.elem_struct = t.elem_struct;
            e.elem_void = t.elem_void;
            e.elem_size = if (e.ptr_depth > 1) @intCast(tg.ptrBytes()) else self.ptrBaseSize(t);
            return e;
        }
        return base;
    }

    fn sameCty(_: *Lower, a: CTy, b: CTy) bool {
        return a.bits == b.bits and a.signed == b.signed and a.ptr == b.ptr and a.ptr_depth == b.ptr_depth and
            a.float_ == b.float_ and a.struct_id == b.struct_id and a.arr_len == b.arr_len and
            a.elem_bits == b.elem_bits and a.elem_signed == b.elem_signed and a.elem_float == b.elem_float and
            a.elem_struct == b.elem_struct and a.elem_void == b.elem_void and a.elem_size == b.elem_size and
            a.fptr == b.fptr and a.sig == b.sig and a.arr_ndims == b.arr_ndims and
            std.mem.eql(u32, a.arr_dims[0..a.arr_ndims], b.arr_dims[0..b.arr_ndims]) and
            a.elem_arr_ndims == b.elem_arr_ndims and a.elem_fptr == b.elem_fptr and a.elem_sig == b.elem_sig and
            std.mem.eql(u32, a.elem_arr_dims[0..a.elem_arr_ndims], b.elem_arr_dims[0..b.elem_arr_ndims]);
    }

    fn samePtr(self: *Lower, a: CTy, b: CTy) bool {
        _ = self;
        if (a.fptr or b.fptr) {
            return a.ptr and b.ptr and a.fptr and b.fptr and a.sig == b.sig and a.ptr_depth == 0 and b.ptr_depth == 0;
        }
        return a.ptr and b.ptr and a.ptr_depth == b.ptr_depth and a.elem_bits == b.elem_bits and
            a.elem_signed == b.elem_signed and a.elem_float == b.elem_float and a.elem_struct == b.elem_struct and
            a.elem_void == b.elem_void and a.elem_arr_ndims == b.elem_arr_ndims and
            a.elem_fptr == b.elem_fptr and a.elem_sig == b.elem_sig and
            std.mem.eql(u32, a.elem_arr_dims[0..a.elem_arr_ndims], b.elem_arr_dims[0..b.elem_arr_ndims]);
    }

    fn isVoidPtr(self: *Lower, t: CTy) bool {
        _ = self;
        return t.ptr and !t.fptr and t.ptr_depth == 1 and t.elem_void;
    }

    /// Implicitly compatible pointer types: identical, or either is `void *`.
    fn ptrCompatible(self: *Lower, a: CTy, b: CTy) bool {
        if (a.fptr or b.fptr) return self.samePtr(a, b);
        return self.samePtr(a, b) or self.isVoidPtr(a) or self.isVoidPtr(b);
    }

    fn makeCty(self: *Lower, bits: u8, unsigned: bool, is_float: bool, struct_id: u16, is_ptr: bool, ptr_depth: u8, fptr: bool, ast_sig: u16) CTy {
        if (fptr) return self.wrapPtr(self.ctyFromSigAst(ast_sig), ptr_depth > 0, ptr_depth);
        return self.wrapPtr(ctyOfT(bits, unsigned, is_float, struct_id), is_ptr, ptr_depth);
    }

    fn makeCtyDims(self: *Lower, bits: u8, unsigned: bool, is_float: bool, struct_id: u16, is_ptr: bool, ptr_depth: u8, fptr: bool, ast_sig: u16, dims: [astm.MAX_ARR_DIMS]u32, ndims: u8, ptr_to_arr: bool) CTy {
        if (fptr) {
            const fp = self.wrapPtr(self.ctyFromSigAst(ast_sig), ptr_depth > 0, ptr_depth);
            return self.ctyFromDims(fp, dims, ndims);
        }
        const base = ctyOfT(bits, unsigned, is_float, struct_id);
        const t = if (ptr_to_arr) self.wrapPtr(self.ctyFromDims(base, dims, ndims), is_ptr, ptr_depth)
        else self.ctyFromDims(self.wrapPtr(base, is_ptr, ptr_depth), dims, ndims);
        return t;
    }

    fn ctyFromSigAst(self: *Lower, ast_sig: u16) CTy {
        if (ast_sig == 0 or ast_sig > self.ast.nsigs) {
            self.fail(0, "internal error: unknown function signature", .{});
            return INT;
        }
        const sd = &self.ast.sigs[ast_sig - 1];
        const ret: CTy = if (sd.ret_void) .{ .bits = 0 }
        else if (sd.ret_fptr) self.wrapPtr(self.ctyFromSigAst(sd.ret_sig), sd.ret_ptr_depth > 0, sd.ret_ptr_depth)
        else self.wrapPtr(ctyOfT(sd.ret_bits, sd.ret_unsigned, sd.ret_float, sd.ret_struct), sd.ret_ptr, sd.ret_ptr_depth);
        var params: [ir.MAX_ARGS]CTy = @splat(INT);
        var k: u32 = 0;
        while (k < sd.nparams) : (k += 1) {
            params[k] = self.paramCty(sd.p_bits[k], sd.p_unsigned[k], sd.p_float[k], sd.p_struct[k], sd.p_ptr[k], sd.p_depth[k], sd.p_arr_dims[k], sd.p_arr_ndims[k]);
        }
        return self.internSigCty(ret, params, sd.nparams, sd.variadic);
    }

    fn internSigCty(self: *Lower, ret: CTy, params: [ir.MAX_ARGS]CTy, nparams: u8, variadic: bool) CTy {
        var i: u32 = 0;
        while (i < self.nsigs) : (i += 1) {
            const s = &self.sigs[i];
            if (s.nparams == nparams and s.variadic == variadic and self.sameCty(s.ret, ret)) {
                var k: u8 = 0;
                var ok = true;
                while (k < nparams) : (k += 1) {
                    if (!self.sameCty(s.params[k], params[k])) {
                        ok = false;
                        break;
                    }
                }
                if (ok) return .{ .bits = tg.ptr_bits, .signed = false, .ptr = true, .fptr = true, .sig = @intCast(i + 1) };
            }
        }
        if (self.nsigs >= 60000 or !pool.ensure(GSig, self.prog.alloc, &self.sigs, self.nsigs, @as(usize, self.nsigs) + 1)) {
            self.fail(0, "too many function signatures (limit {d})", .{60000});
            return .{ .bits = tg.ptr_bits, .signed = false, .ptr = true, .fptr = true, .sig = 0 };
        }
        const idx = self.nsigs;
        self.sigs[idx] = .{ .ret = ret, .nparams = nparams, .variadic = variadic, .params = params };
        self.nsigs += 1;
        return .{ .bits = tg.ptr_bits, .signed = false, .ptr = true, .fptr = true, .sig = @intCast(idx + 1) };
    }

    fn fieldCty(self: *Lower, f: astm.FieldDef) CTy {
        var c: CTy = undefined;
        if (f.fptr) {
            c = self.wrapPtr(self.ctyFromSigAst(f.sig), f.ptr_depth > 0, f.ptr_depth);
        } else {
            const base = ctyOfT(f.ty_bits, f.ty_unsigned, f.ty_float, f.struct_id);
            c = self.wrapPtr(base, f.is_ptr, f.ptr_depth);
        }
        if (f.is_array) {
            c.arr_dims = f.arr_dims;
            c.arr_ndims = f.arr_ndims;
            c.arr_len = if (f.arr_ndims > 0) f.arr_dims[0] else 0;
        } else if (f.ptr_to_arr) {
            const base = ctyOfT(f.ty_bits, f.ty_unsigned, f.ty_float, f.struct_id);
            c = self.wrapPtr(self.ctyFromDims(base, f.arr_dims, f.arr_ndims), f.is_ptr, f.ptr_depth);
        }
        return c;
    }

    fn usualArith(self: *Lower, a: CTy, b: CTy) CTy {
        if (a.float_ or b.float_) {
            if ((a.float_ and a.bits == 64) or (b.float_ and b.bits == 64)) return F64;
            return F32;
        }
        const pa = self.promoteType(a);
        const pb = self.promoteType(b);
        if (pa.bits == pb.bits) return .{ .bits = pa.bits, .signed = pa.signed and pb.signed };
        if (pa.bits > pb.bits) return .{ .bits = pa.bits, .signed = pa.signed };
        return .{ .bits = pb.bits, .signed = pb.signed };
    }

    /// Convert value `v` (current type `from`) to C type `to`, returning a
    /// canonical SSA value annotated with the target value type.
    fn castTo(self: *Lower, v: u32, from: CTy, to: CTy) u32 {
        if (self.failed) return ir.NO_VAL;
        if (from.struct_id != 0 or to.struct_id != 0) {
            self.fail(0, "struct values cannot be converted", .{});
            return ir.NO_VAL;
        }
        if (from.ptr or to.ptr) {
            if (from.ptr and to.ptr) {
                if (!self.ptrCompatible(from, to)) {
                    self.fail(0, "incompatible pointer types", .{});
                    return ir.NO_VAL;
                }
                if (self.samePtr(from, to)) return v;
                return self.emitValT(.{ .op = .ext, .a = v, .imm = 64 }, .ptr, to);
            }
            self.fail(0, "incompatible pointer/integer conversion", .{});
            return ir.NO_VAL;
        }
        if (from.float_ and to.float_) {
            if (from.bits == to.bits) return v;
            if (from.bits == 32) {
                return self.emitValT(.{ .op = .fpext, .a = v, .src_ty = .f32 }, .f64, F64);
            }
            return self.emitValT(.{ .op = .fptrunc, .a = v, .src_ty = .f64 }, .f32, F32);
        }
        if (from.float_) {
            const wide: CTy = if (to.bits <= 32) INT else .{ .bits = 64, .signed = true };
            const ty: ir.Type = if (to.bits <= 32) .i32 else .i64;
            const fop: ir.Op = if (to.signed) .fptosi else .fptoui;
            const src_ir: ir.Type = if (from.bits == 32) .f32 else .f64;
            const wv = self.emitValT(.{ .op = fop, .a = v, .src_ty = src_ir }, ty, wide);
            if (self.failed) return ir.NO_VAL;
            if (to.bits >= 32) {
                self.val_cty[wv] = if (to.bits == 32) .{ .bits = 32, .signed = to.signed } else .{ .bits = 64, .signed = to.signed };
                return wv;
            }
            return self.emitValT(.{ .op = .ext, .a = wv, .imm = to.bits, .flags = if (to.signed) 0 else 1 }, .i32, INT);
        }
        if (to.float_) {
            const src_ir: ir.Type = if (from.bits == 64) .i64 else .i32;
            const uns = !from.signed and from.bits >= 32;
            const op: ir.Op = if (uns) .uitofp else .sitofp;
            const dst_ir: ir.Type = if (to.bits == 32) .f32 else .f64;
            return self.emitValT(.{ .op = op, .a = v, .src_ty = src_ir }, dst_ir, to);
        }
        const fbits: u16 = if (from.bits == 1) 1 else if (from.bits < 32) 32 else from.bits;
        if (fbits == to.bits and from.signed == to.signed and to.bits >= 32) return v;
        var dst_ty: ir.Type = .i32;
        var imm: i64 = 32;
        var uns = false;
        var out_cty: CTy = INT;
        if (to.bits < 32) {
            dst_ty = .i32;
            imm = to.bits;
            uns = !to.signed;
            out_cty = INT;
        } else if (to.bits == 32) {
            dst_ty = .i32;
            if (fbits == 1) {
                imm = 1;
                uns = true;
            } else {
                imm = if (fbits >= 32) 32 else fbits;
                uns = !from.signed and fbits < 32;
            }
            out_cty = .{ .bits = 32, .signed = to.signed };
        } else {
            dst_ty = .i64;
            if (fbits == 1) {
                imm = 1;
                uns = true;
            } else if (fbits < 64) {
                imm = fbits;
                uns = !from.signed;
            } else {
                imm = 64;
                uns = false;
            }
            out_cty = .{ .bits = 64, .signed = to.signed };
        }
        return self.emitValT(.{
            .op = .ext,
            .a = v,
            .imm = imm,
            .flags = if (uns) 1 else 0,
        }, dst_ty, out_cty);
    }

    fn emitLoad(self: *Lower, addr: u32, obj: CTy) u32 {
        if (self.failed) return ir.NO_VAL;
        if (obj.ptr) {
            return self.emitValT(.{ .op = .load, .ty = .ptr, .src_ty = .ptr, .a = addr }, .ptr, obj);
        }
        if (obj.struct_id != 0) {
            self.fail(self.stmt_line, "struct value used where a scalar is expected", .{});
            return ir.NO_VAL;
        }
        if (obj.float_) {
            if (obj.bits == 32) {
                return self.emitValT(.{ .op = .load, .ty = .f32, .src_ty = .f32, .a = addr }, .f32, F32);
            }
            return self.emitValT(.{ .op = .load, .ty = .f64, .src_ty = .f64, .a = addr }, .f64, F64);
        }
        const mty = memIr(obj);
        if (obj.bits == 8 or obj.bits == 16) {
            // integer promotion: value becomes int (signed 32) after sign/zero extension
            return self.emitValT(.{
                .op = .load,
                .ty = .i32,
                .src_ty = mty,
                .a = addr,
                .flags = if (obj.signed) 0 else 1,
            }, .i32, INT);
        }
        if (obj.bits == 64) {
            return self.emitValT(.{ .op = .load, .ty = .i64, .src_ty = .i64, .a = addr }, .i64, obj);
        }
        return self.emitValT(.{ .op = .load, .ty = .i32, .src_ty = .i32, .a = addr }, .i32, obj);
    }

    fn emitBitLoad(self: *Lower, addr: u32, lv: Lv) u32 {
        if (self.failed) return ir.NO_VAL;
        const w64 = lv.bf_storage_bits == 64;
        const lty: ir.Type = if (w64) .i64 else .i32;
        const mty: ir.Type = switch (lv.bf_storage_bits) {
            8 => .i8,
            16 => .i16,
            64 => .i64,
            else => .i32,
        };
        const ucty: CTy = if (w64) .{ .bits = 64, .signed = false } else .{ .bits = 32, .signed = false };
        const raw = self.emitValT(.{ .op = .load, .ty = lty, .src_ty = mty, .a = addr, .flags = 1 }, lty, ucty);
        const sh = self.emitValT(.{ .op = .iconst, .imm = lv.bf_off }, lty, ucty);
        const shifted = self.emitValT(.{ .op = .lshr, .a = raw, .b = sh, .src_ty = lty }, lty, ucty);
        const mask: u64 = (@as(u64, 1) << @as(u6, @intCast(lv.bf_width))) - 1;
        const mv = self.emitValT(if (w64)
            .{ .op = .iconst, .imm = @bitCast(mask) }
        else
            .{ .op = .iconst, .imm = @intCast(@as(u32, @truncate(mask))) }, lty, ucty);
        const masked = self.emitValT(.{ .op = .b_and, .a = shifted, .b = mv, .src_ty = lty }, lty, ucty);
        if (lv.bf_signed) {
            const pad: u8 = lv.bf_storage_bits - lv.bf_width;
            const lsh = self.emitValT(.{ .op = .iconst, .imm = pad }, lty, ucty);
            const rsh = self.emitValT(.{ .op = .iconst, .imm = pad }, lty, ucty);
            const up = self.emitValT(.{ .op = .shl, .a = masked, .b = lsh, .src_ty = lty }, lty, ucty);
            return self.emitValT(.{ .op = .ashr, .a = up, .b = rsh, .src_ty = lty }, lty, lv.ty);
        }
        return self.castTo(masked, ucty, lv.ty);
    }

    fn emitBitStore(self: *Lower, addr: u32, val: u32, lv: Lv) void {
        if (self.failed) return;
        const w64 = lv.bf_storage_bits == 64;
        const lty: ir.Type = if (w64) .i64 else .i32;
        const mty: ir.Type = switch (lv.bf_storage_bits) {
            8 => .i8,
            16 => .i16,
            64 => .i64,
            else => .i32,
        };
        const ucty: CTy = if (w64) .{ .bits = 64, .signed = false } else .{ .bits = 32, .signed = false };
        const old = self.emitValT(.{ .op = .load, .ty = lty, .src_ty = mty, .a = addr, .flags = 1 }, lty, ucty);
        const mask: u64 = (@as(u64, 1) << @as(u6, @intCast(lv.bf_width))) - 1;
        const smask: u64 = mask << @as(u6, @intCast(lv.bf_off));
        const full: u64 = if (lv.bf_storage_bits == 64) ~@as(u64, 0) else (@as(u64, 1) << @as(u6, @intCast(lv.bf_storage_bits))) - 1;
        const clear: u64 = full & ~smask;
        const cmv = self.emitValT(if (w64)
            .{ .op = .iconst, .imm = @bitCast(clear) }
        else
            .{ .op = .iconst, .imm = @intCast(@as(u32, @truncate(clear))) }, lty, ucty);
        const base = self.emitValT(.{ .op = .b_and, .a = old, .b = cmv, .src_ty = lty }, lty, ucty);
        const mv = self.emitValT(if (w64)
            .{ .op = .iconst, .imm = @bitCast(mask) }
        else
            .{ .op = .iconst, .imm = @intCast(@as(u32, @truncate(mask))) }, lty, ucty);
        const sh = self.emitValT(.{ .op = .iconst, .imm = lv.bf_off }, lty, ucty);
        const v = self.castTo(val, self.val_cty[val], ucty);
        if (self.failed) return;
        const vm = self.emitValT(.{ .op = .b_and, .a = v, .b = mv, .src_ty = lty }, lty, ucty);
        const vs = self.emitValT(.{ .op = .shl, .a = vm, .b = sh, .src_ty = lty }, lty, ucty);
        const neu = self.emitValT(.{ .op = .b_or, .a = base, .b = vs, .src_ty = lty }, lty, ucty);
        if (self.failed) return;
        self.emitVoid(.{ .op = .store, .ty = mty, .a = addr, .b = neu });
    }

    fn internString(self: *Lower, off: u32, len: u32) ?u32 {
        const bytes = self.ast.strings[off .. off + len];
        const goff = self.prog.global_size;
        if (!self.prog.ensureGlobalCap(@as(usize, goff) + bytes.len + 1)) {
            self.fail(0, "out of memory for string storage", .{});
            return null;
        }
        var i: usize = 0;
        while (i < bytes.len) : (i += 1) self.prog.global_bytes[goff + i] = bytes[i];
        self.prog.global_bytes[goff + bytes.len] = 0;
        self.prog.global_size = goff + @as(u32, @intCast(bytes.len)) + 1;
        if (!self.prog.addGObjRO(goff, @as(u32, @intCast(bytes.len)) + 1, 1)) {
            self.fail(0, "out of memory for global extents", .{});
            return null;
        }
        if (trace_strings) {
            std.debug.print("str @{d} len {d}: {s}\n", .{ goff, bytes.len, bytes });
        }
        return goff;
    }

    // ---- lvalues ----------------------------------------------------------

    fn lvalueAddr(self: *Lower, node: u32) ?Lv {
        if (self.failed) return null;
        const n = &self.ast.nodes[node];
        switch (n.kind) {
            .var_ref => {
                const name = self.src[n.name_off .. n.name_off + n.name_len];
                const sym = self.findSym(name) orelse {
                    self.fail(n.line, "use of undeclared variable '{s}'", .{name});
                    return null;
                };
                const full = self.ctyFromDims(sym.ty, sym.arr_dims, sym.arr_ndims);
                const pt = if (sym.is_array) self.decayCty(full) else self.ptrCty(sym.ty);
                const addr = self.storagePtr(sym, pt);
                if (self.failed) return null;
                return .{ .addr = addr, .ty = sym.ty, .array = sym.is_array, .arr_dims = sym.arr_dims, .arr_ndims = sym.arr_ndims };
            },
            .unary => {
                const op: astm.UnOp = @enumFromInt(n.val);
                if (op != .deref) {
                    self.fail(n.line, "expected an lvalue", .{});
                    return null;
                }
                const v = self.genExpr(n.a);
                if (self.failed) return null;
                if (v == ir.NO_VAL or !self.val_cty[v].ptr) {
                    self.fail(n.line, "dereference of non-pointer", .{});
                    return null;
                }
                if (self.val_cty[v].fptr) return .{ .addr = v, .ty = self.val_cty[v], .direct_fptr = true };
                if (self.isVoidPtr(self.val_cty[v])) {
                    self.fail(n.line, "dereference of a void pointer", .{});
                    return null;
                }
                const pt = self.pointeeCty(self.val_cty[v]);
                return .{
                    .addr = v,
                    .ty = arrBase(pt),
                    .array = pt.arr_ndims > 0,
                    .arr_dims = pt.arr_dims,
                    .arr_ndims = pt.arr_ndims,
                };
            },
            .index => {
                const basev = self.genExpr(n.a);
                if (self.failed) return null;
                if (basev == ir.NO_VAL or !self.val_cty[basev].ptr) {
                    self.fail(n.line, "subscripted value is not a pointer or array", .{});
                    return null;
                }
                const bt = self.val_cty[basev];
                if (bt.fptr) {
                    self.fail(n.line, "subscript of a function pointer", .{});
                    return null;
                }
                if (self.isVoidPtr(bt)) {
                    self.fail(n.line, "subscript of a void pointer", .{});
                    return null;
                }
                const idx = self.genValue(n.b);
                if (self.failed) return null;
                const pt = self.pointeeCty(bt);
                const elem = arrBase(pt);
                const addr = self.emitValT(.{ .op = .gep, .a = basev, .b = idx, .imm = ptrElemBytes(bt) }, .ptr, self.ptrCty(elem));
                if (self.failed) return null;
                return .{
                    .addr = addr,
                    .ty = elem,
                    .array = pt.arr_ndims > 0,
                    .arr_dims = pt.arr_dims,
                    .arr_ndims = pt.arr_ndims,
                };
            },
            .member => {
                var base_addr: u32 = undefined;
                var sid: u16 = 0;
                if (n.is_arrow) {
                    const bv = self.genExpr(n.a);
                    if (self.failed) return null;
                    if (bv == ir.NO_VAL or !self.val_cty[bv].ptr or self.val_cty[bv].ptr_depth != 1 or self.val_cty[bv].elem_struct == 0) {
                        self.fail(n.line, "'->' requires a pointer to struct", .{});
                        return null;
                    }
                    base_addr = bv;
                    sid = self.val_cty[bv].elem_struct;
                } else if (self.ast.nodes[n.a].kind == .call or self.ast.nodes[n.a].kind == .call_ptr) {
                    const bv = self.genExpr(n.a);
                    if (self.failed) return null;
                    if (bv == ir.NO_VAL or self.val_cty[bv].struct_id == 0) {
                        self.fail(n.line, "'.' requires a struct operand", .{});
                        return null;
                    }
                    base_addr = bv;
                    sid = self.val_cty[bv].struct_id;
                } else {
                    const blv = self.lvalueAddr(n.a) orelse return null;
                    if (blv.array or blv.ty.struct_id == 0) {
                        self.fail(n.line, "'.' requires a struct operand", .{});
                        return null;
                    }
                    if (blv.bf_width > 0) {
                        self.fail(n.line, "'.' requires a struct operand", .{});
                        return null;
                    }
                    base_addr = blv.addr;
                    sid = blv.ty.struct_id;
                }
                const sd = &self.ast.structs[sid - 1];
                const fname = self.src[n.name_off .. n.name_off + n.name_len];
                var fi: u32 = 0;
                while (fi < sd.nfields) : (fi += 1) {
                    if (std.mem.eql(u8, self.ast.slice(self.src, sd.fields[fi].name), fname)) break;
                }
                if (fi >= sd.nfields) {
                    self.fail(n.line, "struct has no member named '{s}'", .{fname});
                    return null;
                }
                const f = sd.fields[fi];
                const fcty = self.fieldCty(f);
                const base_ty = arrBase(fcty);
                const one = self.emitValT(.{ .op = .iconst, .imm = 1 }, .i32, INT);
                const faddr = self.emitValT(.{ .op = .gep, .a = base_addr, .b = one, .imm = f.offset }, .ptr, self.ptrCty(base_ty));
                if (self.failed) return null;
                if (f.is_bitfield) {
                    return .{
                        .addr = faddr,
                        .ty = base_ty,
                        .bf_width = f.bit_width,
                        .bf_off = f.bit_offset,
                        .bf_signed = !f.ty_unsigned,
                        .bf_storage_bits = f.storage_bits,
                    };
                }
                return .{
                    .addr = faddr,
                    .ty = base_ty,
                    .array = fcty.arr_ndims > 0,
                    .arr_dims = fcty.arr_dims,
                    .arr_ndims = fcty.arr_ndims,
                };
            },
            else => {
                self.fail(n.line, "expression is not an lvalue", .{});
                return null;
            },
        }
    }

    // ---- conditions -------------------------------------------------------

    fn genCond(self: *Lower, node: u32, t_blk: u32, f_blk: u32) void {
        if (self.failed) return;
        const n = &self.ast.nodes[node];
        if (n.kind == .binary) {
            const op: astm.BinOp = @enumFromInt(n.val);
            if (op == .land) {
                const mid = self.newBlock();
                self.genCond(n.a, mid, f_blk);
                self.cur_blk = mid;
                self.genCond(n.b, t_blk, f_blk);
                return;
            }
            if (op == .lor) {
                const mid = self.newBlock();
                self.genCond(n.a, t_blk, mid);
                self.cur_blk = mid;
                self.genCond(n.b, t_blk, f_blk);
                return;
            }
        }
        if (n.kind == .unary and @as(astm.UnOp, @enumFromInt(n.val)) == .not) {
            self.genCond(n.a, f_blk, t_blk);
            return;
        }
        const v = self.genExpr(node);
        if (self.failed) return;
        if (v == ir.NO_VAL) {
            self.fail(n.line, "void value used in a condition", .{});
            return;
        }
        var cond: u32 = undefined;
        const t = self.val_cty[v];
        if (t.float_) {
            const z = self.emitFloatConst(0.0, t);
            if (self.failed) return;
            const c = self.emitVal(.{ .op = .fne, .a = v, .b = z, .src_ty = valIr(t) }, .i1);
            if (self.failed) return;
            self.emitVoid(.{ .op = .brcond, .a = c, .target = t_blk, .target2 = f_blk });
            return;
        } else if (t.bits == 1) {
            cond = v;
        } else if (t.ptr) {
            const z = self.emitValT(.{ .op = .pzero }, .ptr, t);
            if (self.failed) return;
            cond = self.emitVal(.{ .op = .pne, .a = v, .b = z }, .i1);
        } else if (t.bits == 64) {
            const z0 = self.emitValT(.{ .op = .iconst, .imm = 0 }, .i32, INT);
            const z = self.castTo(z0, INT, .{ .bits = 64, .signed = true });
            if (self.failed) return;
            cond = self.emitVal(.{ .op = .ne, .a = v, .b = z, .src_ty = .i64 }, .i1);
        } else {
            const z0 = self.emitValT(.{ .op = .iconst, .imm = 0 }, .i32, INT);
            cond = self.emitVal(.{ .op = .ne, .a = v, .b = z0, .src_ty = .i32 }, .i1);
        }
        if (self.failed) return;
        self.emitVoid(.{ .op = .brcond, .a = cond, .target = t_blk, .target2 = f_blk });
    }

    // ---- expressions ------------------------------------------------------

    fn isNullConstNode(self: *Lower, node: u32) bool {
        if (node == NO_NODE or node >= self.ast.nnodes) return false;
        var v: i64 = 0;
        var cty: CTy = INT;
        if (self.constEvalInt(node, &v, &cty)) return v == 0;
        const n = &self.ast.nodes[node];
        if (n.kind == .cast and n.is_ptr) return self.isNullConstNode(n.a);
        return false;
    }

    /// Generate a pointer-typed expression, accepting the null pointer constant 0.
    fn genPtrExpr(self: *Lower, node: u32, want: CTy, line: u32, what: []const u8) u32 {
        const v = self.genExpr(node);
        if (self.failed) return ir.NO_VAL;
        if (v == ir.NO_VAL) {
            self.fail(line, "void value used where a pointer is expected ({s})", .{what});
            return ir.NO_VAL;
        }
        if (self.val_cty[v].ptr) {
            if (self.samePtr(self.val_cty[v], want)) return v;
            if (self.ptrCompatible(self.val_cty[v], want)) {
                return self.emitValT(.{ .op = .ext, .a = v, .imm = 64 }, .ptr, want);
            }
            self.fail(line, "incompatible pointer types ({s})", .{what});
            return ir.NO_VAL;
        }
        if (self.val_cty[v].struct_id == 0 and self.val_cty[v].float_ == false and self.isNullConstNode(node)) {
            return self.emitValT(.{ .op = .pzero }, .ptr, want);
        }
        self.fail(line, "cannot convert non-pointer to pointer ({s})", .{what});
        return ir.NO_VAL;
    }

    /// Evaluate a struct-valued expression to an SSA pointer holding its bytes.
    fn genStructValue(self: *Lower, node: u32, line: u32) ?u32 {
        if (self.failed) return null;
        const v = self.genExpr(node);
        if (self.failed) return null;
        if (v == ir.NO_VAL) {
            self.fail(line, "void value used where a struct is expected", .{});
            return null;
        }
        const t = self.val_cty[v];
        if (t.struct_id == 0 or t.ptr) {
            self.fail(line, "expected a struct value", .{});
            return null;
        }
        return v;
    }

    fn genValue(self: *Lower, node: u32) u32 {
        const v = self.genExpr(node);
        if (self.failed) return v;
        if (v == ir.NO_VAL) {
            const n = &self.ast.nodes[node];
            self.fail(n.line, "void value used in an expression", .{});
            return ir.NO_VAL;
        }
        const t = self.val_cty[v];
        if (t.struct_id != 0) {
            const n = &self.ast.nodes[node];
            self.fail(n.line, "struct value used where a scalar is expected", .{});
            return ir.NO_VAL;
        }
        if (t.float_) {
            const n = &self.ast.nodes[node];
            self.fail(n.line, "floating-point value used where an integer is expected", .{});
            return ir.NO_VAL;
        }
        if (t.ptr) {
            const n = &self.ast.nodes[node];
            self.fail(n.line, "pointer value used where an integer is expected", .{});
            return ir.NO_VAL;
        }
        if (t.bits == 1) return self.castTo(v, t, INT);
        if (t.bits == 64) return self.castTo(v, t, INT);
        return v;
    }

    fn emitFuncAddr(self: *Lower, fi: u32) u32 {
        return self.emitValT(.{ .op = .faddr, .imm = @intCast(fi) }, .ptr, self.fn_fptr_cty[fi]);
    }

    fn emitFloatConst(self: *Lower, v: f64, t: CTy) u32 {
        if (t.bits == 32) {
            const u: u32 = @bitCast(@as(f32, @floatCast(v)));
            return self.emitValT(.{ .op = .fconst, .imm = @as(i64, u) }, .f32, F32);
        }
        return self.emitValT(.{ .op = .fconst, .imm = @bitCast(v) }, .f64, F64);
    }

    fn emitIntBin(self: *Lower, op: astm.BinOp, a: u32, b: u32, line: u32) BinRes {
        const at = self.normCty(self.val_cty[a]);
        const bt = self.normCty(self.val_cty[b]);
        if (at.struct_id != 0 or bt.struct_id != 0) {
            self.fail(line, "invalid operand of struct type", .{});
            return .{ .v = ir.NO_VAL, .cty = INT };
        }
        if (at.float_ or bt.float_) {
            const rule = self.usualArith(at, bt);
            const ac = self.castTo(a, self.val_cty[a], rule);
            const bc = self.castTo(b, self.val_cty[b], rule);
            if (self.failed) return .{ .v = ir.NO_VAL, .cty = rule };
            const rty = valIr(rule);
            switch (op) {
                .add, .sub, .mul, .div => {
                    const irop: ir.Op = switch (op) {
                        .add => .fadd,
                        .sub => .fsub,
                        .mul => .fmul,
                        .div => .fdiv,
                        else => unreachable,
                    };
                    const v = self.emitValT(.{ .op = irop, .a = ac, .b = bc, .src_ty = rty }, rty, rule);
                    return .{ .v = v, .cty = rule };
                },
                .eq, .ne, .lt, .le, .gt, .ge => {
                    const irop: ir.Op = switch (op) {
                        .eq => .feq,
                        .ne => .fne,
                        .lt => .flt,
                        .le => .fle,
                        .gt => .fgt,
                        .ge => .fge,
                        else => unreachable,
                    };
                    const v = self.emitVal(.{ .op = irop, .a = ac, .b = bc, .src_ty = rty }, .i1);
                    return .{ .v = v, .cty = BOOL };
                },
                else => {
                    self.fail(line, "invalid operator on floating-point operands", .{});
                    return .{ .v = ir.NO_VAL, .cty = rule };
                },
            }
        }
        if (op == .shl or op == .shr) {
            const lt = self.promoteType(at);
            const rt = self.promoteType(bt);
            const ac = self.castTo(a, self.val_cty[a], lt);
            const bc = self.castTo(b, self.val_cty[b], rt);
            if (self.failed) return .{ .v = ir.NO_VAL, .cty = lt };
            const irop: ir.Op = if (op == .shl) .shl else if (lt.signed) .ashr else .lshr;
            const v = self.emitValT(.{ .op = irop, .a = ac, .b = bc, .src_ty = valIr(lt) }, valIr(lt), lt);
            if (self.failed) return .{ .v = ir.NO_VAL, .cty = lt };
            return .{ .v = v, .cty = lt };
        }
        const rule = self.usualArith(at, bt);
        const ac = self.castTo(a, self.val_cty[a], rule);
        const bc = self.castTo(b, self.val_cty[b], rule);
        if (self.failed) return .{ .v = ir.NO_VAL, .cty = rule };
        const rty = valIr(rule);
        switch (op) {
            .eq, .ne, .lt, .le, .gt, .ge => {
                const irop: ir.Op = switch (op) {
                    .eq => .eq,
                    .ne => .ne,
                    .lt => if (rule.signed) .slt else .ult,
                    .le => if (rule.signed) .sle else .ule,
                    .gt => if (rule.signed) .sgt else .ugt,
                    .ge => if (rule.signed) .sge else .uge,
                    else => unreachable,
                };
                const v = self.emitVal(.{ .op = irop, .a = ac, .b = bc, .src_ty = rty }, .i1);
                return .{ .v = v, .cty = BOOL };
            },
            else => {
                const irop: ir.Op = switch (op) {
                    .add => .add,
                    .sub => .sub,
                    .mul => .mul,
                    .div => if (rule.signed) .sdiv else .udiv,
                    .rem => if (rule.signed) .srem else .urem,
                    .band => .b_and,
                    .bor => .b_or,
                    .bxor => .b_xor,
                    else => unreachable,
                };
                const v = self.emitValT(.{ .op = irop, .a = ac, .b = bc, .src_ty = rty }, rty, rule);
                return .{ .v = v, .cty = rule };
            },
        }
    }

    /// Static C type of an expression, used by sizeof(expr). Emits no IR.
    fn exprCTy(self: *Lower, node: u32) ?CTy {
        if (node == NO_NODE or node >= self.ast.nnodes) {
            return null;
        }
        const n = &self.ast.nodes[node];
        switch (n.kind) {
            .num => return CTy{ .bits = if (n.ty_bits >= 64) 64 else 32, .signed = !n.ty_unsigned },
            .fnum => return if (n.is_f32) F32 else F64,
            .str_lit => {
                var t = ctyOf(8, false, false);
                t.arr_ndims = 1;
                t.arr_dims[0] = n.name_len + 1;
                t.arr_len = n.name_len + 1;
                return t;
            },
            .var_ref => {
                const name = self.src[n.name_off .. n.name_off + n.name_len];
                if (self.findSym(name)) |sym| {
                    return self.ctyFromDims(sym.ty, sym.arr_dims, sym.arr_ndims);
                }
                if (self.findFunc(name)) |fi| return self.fn_fptr_cty[fi];
                return null;
            },
            .index => {
                const bt = self.exprCTy(n.a) orelse return null;
                if (bt.arr_ndims > 0) return arrElem(bt);
                if (bt.ptr and !bt.fptr and !bt.elem_void) return self.pointeeCty(bt);
                return null;
            },
            .member => {
                var sid: u16 = 0;
                if (n.is_arrow) {
                    const bt = self.exprCTy(n.a) orelse return null;
                    if (!bt.ptr or bt.ptr_depth != 1 or bt.elem_struct == 0) {
                        return null;
                    }
                    sid = bt.elem_struct;
                } else {
                    const bt = self.exprCTy(n.a) orelse return null;
                    sid = bt.struct_id;
                    if (sid == 0 or bt.ptr) {
                        return null;
                    }
                }
                const sd = &self.ast.structs[sid - 1];
                const fname = self.src[n.name_off .. n.name_off + n.name_len];
                var fi: u32 = 0;
                while (fi < sd.nfields) : (fi += 1) {
                    if (std.mem.eql(u8, self.ast.slice(self.src, sd.fields[fi].name), fname)) break;
                }
                if (fi >= sd.nfields) {
                    return null;
                }
                const f = sd.fields[fi];
                const fcty = self.fieldCty(f);
                if (f.is_bitfield) return INT;
                return fcty;
            },
            .assign, .incdec => return self.exprCTy(n.a),
            .comma => return self.exprCTy(n.b),
            .sizeof_expr => return INT,
            .unary => {
                const op: astm.UnOp = @enumFromInt(n.val);
                const t = self.exprCTy(n.a) orelse return null;
                return switch (op) {
                    .addr => self.ptrCty(t),
                    .deref => if (t.ptr and !t.fptr) self.pointeeCty(t) else null,
                    .not => INT,
                    .neg, .bnot => self.promoteType(self.normCty(t)),
                };
            },
            .binary => {
                const op: astm.BinOp = @enumFromInt(n.val);
                const ta = self.exprCTy(n.a) orelse return null;
                const tb = self.exprCTy(n.b) orelse return null;
                switch (op) {
                    .eq, .ne, .lt, .le, .gt, .ge, .land, .lor => return INT,
                    .add, .sub => {
                        const da = if (ta.arr_ndims > 0) self.decayCty(ta) else ta;
                        const db = if (tb.arr_ndims > 0) self.decayCty(tb) else tb;
                        if (da.ptr and !db.ptr) return da;
                        if (db.ptr and !da.ptr and op == .add) return db;
                        if (da.ptr and db.ptr and op == .sub) return ptrdiffCty();
                    },
                    else => {},
                }
                return self.usualArith(self.normCty(ta), self.normCty(tb));
            },
            .ternary => {
                const tt = self.exprCTy(n.b) orelse return null;
                const ft = self.exprCTy(n.c) orelse return null;
                if (tt.ptr) return tt;
                if (ft.ptr) return ft;
                return self.usualArith(self.normCty(tt), self.normCty(ft));
            },
            .call => {
                const name = self.src[n.name_off .. n.name_off + n.name_len];
                if (self.findFunc(name)) |fi| return self.fn_ret_cty[fi];
                if (self.builtinRetCty(name)) |bt| return bt;
                return null;
            },
            .call_ptr => {
                const ft = self.exprCTy(n.a) orelse return null;
                if (!ft.fptr) {
                    return null;
                }
                return self.sigs[ft.sig - 1].ret;
            },
            .cast => {
                const base = ctyOfT(n.ty_bits, n.ty_unsigned, n.ty_float, n.struct_id);
                if (n.fptr) return self.ctyFromSigAst(n.sig);
                return self.wrapPtr(base, n.is_ptr, n.ptr_depth);
            },
            else => {
                return null;
            },
        }
    }

    fn genExpr(self: *Lower, node: u32) u32 {
        if (self.failed) return ir.NO_VAL;
        const n = &self.ast.nodes[node];
        switch (n.kind) {
            .comma => {
                _ = self.genExpr(n.a);
                if (self.failed) return ir.NO_VAL;
                return self.genExpr(n.b);
            },
            .va_start => {
                if (!self.cur_variadic) {
                    self.fail(n.line, "va_start used inside a non-variadic function", .{});
                    return ir.NO_VAL;
                }
                const lv = self.lvalueAddr(n.a) orelse return ir.NO_VAL;
                if (!lv.ty.ptr) {
                    self.fail(n.line, "va_start first argument must be a va_list variable", .{});
                    return ir.NO_VAL;
                }
                self.emitVoid(.{ .op = .va_start, .a = lv.addr, .imm = @intCast(self.cur_nparams) });
                return ir.NO_VAL;
            },
            .va_arg => {
                const lv = self.lvalueAddr(n.a) orelse return ir.NO_VAL;
                if (!lv.ty.ptr) {
                    self.fail(n.line, "va_arg first argument must be a va_list", .{});
                    return ir.NO_VAL;
                }
                var rcty: CTy = undefined;
                if (n.fptr) {
                    rcty = self.ctyFromSigAst(n.sig);
                } else if (n.is_ptr) {
                    rcty = self.wrapPtr(ctyOfT(n.ty_bits, n.ty_unsigned, n.ty_float, n.struct_id), true, n.ptr_depth);
                } else if (n.ty_float) {
                    rcty = F64;
                } else {
                    rcty = if (n.ty_bits >= 64) ctyOfT(64, n.ty_unsigned, false, 0) else ctyOfT(32, n.ty_unsigned, false, 0);
                }
                if (self.failed) return ir.NO_VAL;
                const irty = valIr(rcty);
                const uns_v: u32 = if (n.ty_unsigned and !n.ty_float) 1 else 0;
                return self.emitValT(.{ .op = .va_arg, .a = lv.addr, .imm = uns_v }, irty, rcty);
            },
            .va_end => {
                _ = self.genExpr(n.a);
                return ir.NO_VAL;
            },
            .sizeof_expr => {
                const t = self.exprCTy(n.a) orelse {
                    self.fail(n.line, "invalid expression in sizeof", .{});
                    return ir.NO_VAL;
                };
                if (t.bits == 0 and !t.ptr and !t.fptr and t.arr_ndims == 0 and t.struct_id == 0) {
                    self.fail(n.line, "sizeof void expression is not supported", .{});
                    return ir.NO_VAL;
                }
                const sz = self.ctySize(t);
                return self.emitValT(.{ .op = .iconst, .imm = @intCast(sz) }, .i32, INT);
            },
            .num => {
                const lty = CTy{ .bits = if (n.ty_bits >= 64) 64 else 32, .signed = !n.ty_unsigned };
                if (lty.bits == 64) return self.emitValT(.{ .op = .iconst, .imm = n.ival }, .i64, lty);
                return self.emitValT(.{ .op = .iconst, .imm = n.ival }, .i32, lty);
            },
            .fnum => {
                const fv = self.ast.fvals[@intCast(n.val)];
                const t: CTy = if (n.is_f32) F32 else F64;
                return self.emitFloatConst(fv, t);
            },
            .var_ref => {
                const name = self.src[n.name_off .. n.name_off + n.name_len];
                const sym_opt = self.findSym(name);
                if (sym_opt == null) {
                    if (self.findFunc(name)) |fi| return self.emitFuncAddr(fi);
                    self.fail(n.line, "use of undeclared variable '{s}'", .{name});
                    return ir.NO_VAL;
                }
                const sym = sym_opt.?;
                const full = self.ctyFromDims(sym.ty, sym.arr_dims, sym.arr_ndims);
                const pt = if (sym.is_array) self.decayCty(full) else self.ptrCty(sym.ty);
                const addr = self.storagePtr(sym, pt);
                if (self.failed) return ir.NO_VAL;
                if (!sym.is_array and sym.ty.struct_id != 0 and !sym.ty.ptr) {
                    return self.emitValT(.{ .op = .ext, .a = addr, .imm = 64 }, .ptr, sym.ty);
                }
                if (sym.is_array) return addr; // array-to-pointer decay
                return self.emitLoad(addr, sym.ty);
            },
            .index => {
                const lv = self.lvalueAddr(node) orelse return ir.NO_VAL;
                if (lv.array) {
                    self.val_cty[lv.addr] = self.decayCty(self.lvCty(lv));
                    return lv.addr;
                }
                if (!lv.array and lv.ty.struct_id != 0 and !lv.ty.ptr) {
                    return self.emitValT(.{ .op = .ext, .a = lv.addr, .imm = 64 }, .ptr, lv.ty);
                }
                return self.emitLoad(lv.addr, lv.ty);
            },
            .member => {
                const lv = self.lvalueAddr(node) orelse return ir.NO_VAL;
                if (lv.bf_width > 0) return self.emitBitLoad(lv.addr, lv);
                if (lv.array) {
                    self.val_cty[lv.addr] = self.decayCty(self.lvCty(lv));
                    return lv.addr;
                }
                if (!lv.array and lv.ty.struct_id != 0 and !lv.ty.ptr) {
                    return self.emitValT(.{ .op = .ext, .a = lv.addr, .imm = 64 }, .ptr, lv.ty);
                }
                return self.emitLoad(lv.addr, lv.ty);
            },
            .assign => {
                const lv = self.lvalueAddr(n.a) orelse return ir.NO_VAL;
                if (lv.array) {
                    self.fail(n.line, "assignment to an array is not allowed", .{});
                    return ir.NO_VAL;
                }
                const op: astm.AssignOp = @enumFromInt(n.val);
                if (lv.bf_width > 0) {
                    const old = self.emitBitLoad(lv.addr, lv);
                    if (self.failed) return ir.NO_VAL;
                    if (op == .plain) {
                        const rv = self.genExpr(n.b);
                        if (self.failed or rv == ir.NO_VAL) {
                            if (!self.failed) self.fail(n.line, "void value used in an assignment", .{});
                            return ir.NO_VAL;
                        }
                        const canon = self.castTo(rv, self.val_cty[rv], lv.ty);
                        if (self.failed) return ir.NO_VAL;
                        self.emitBitStore(lv.addr, canon, lv);
                        return canon;
                    }
                    const bop = assignIrOp(op) orelse unreachable;
                    const rv = self.genValue(n.b);
                    if (self.failed) return ir.NO_VAL;
                    const res = self.emitIntBin(bop, old, rv, n.line);
                    if (self.failed) return ir.NO_VAL;
                    const canon = self.castTo(res.v, res.cty, lv.ty);
                    if (self.failed) return ir.NO_VAL;
                    self.emitBitStore(lv.addr, canon, lv);
                    return canon;
                }
                if (lv.ty.struct_id != 0) {
                    if (op != .plain) {
                        self.fail(n.line, "compound assignment on struct is not supported", .{});
                        return ir.NO_VAL;
                    }
                    const src = self.genStructValue(n.b, n.line) orelse return ir.NO_VAL;
                    const st = self.val_cty[src];
                    if (st.struct_id != lv.ty.struct_id) {
                        self.fail(n.line, "incompatible struct assignment", .{});
                        return ir.NO_VAL;
                    }
                    const sz = self.ast.structs[lv.ty.struct_id - 1].size;
                    self.emitVoid(.{ .op = .memcpy, .a = lv.addr, .b = src, .imm = sz });
                    return self.emitValT(.{ .op = .ext, .a = lv.addr, .imm = 64 }, .ptr, lv.ty);
                }
                if (op == .plain) {
                    var canon: u32 = undefined;
                    if (lv.ty.ptr) {
                        canon = self.genPtrExpr(n.b, lv.ty, n.line, "assignment");
                    } else {
                        const rv = self.genExpr(n.b);
                        if (self.failed) return ir.NO_VAL;
                        if (rv == ir.NO_VAL) {
                            self.fail(n.line, "void value used in an assignment", .{});
                            return ir.NO_VAL;
                        }
                        canon = self.castTo(rv, self.val_cty[rv], lv.ty);
                    }
                    if (self.failed) return ir.NO_VAL;
                    self.emitVoid(.{ .op = .store, .ty = memIr(lv.ty), .a = lv.addr, .b = canon });
                    return canon;
                }
                const bop = assignIrOp(op) orelse unreachable;
                if (lv.ty.ptr) {
                    if (bop != .add and bop != .sub) {
                        self.fail(n.line, "unsupported compound assignment on pointer", .{});
                        return ir.NO_VAL;
                    }
                    if (self.isVoidPtr(lv.ty)) {
                        self.fail(n.line, "arithmetic on a void pointer", .{});
                        return ir.NO_VAL;
                    }
                    if (lv.ty.fptr) {
                        self.fail(n.line, "arithmetic on a function pointer", .{});
                        return ir.NO_VAL;
                    }
                    const old = self.emitValT(.{ .op = .load, .ty = .ptr, .src_ty = .ptr, .a = lv.addr }, .ptr, lv.ty);
                    if (self.failed) return ir.NO_VAL;
                    var idx = self.genValue(n.b);
                    if (self.failed) return ir.NO_VAL;
                    var scale = ptrElemBytes(lv.ty);
                    if (bop == .sub) {
                        idx = self.emitValT(.{ .op = .neg, .a = idx, .src_ty = .i32 }, .i32, INT);
                        scale = -scale;
                    }
                    const nv = self.emitValT(.{ .op = .gep, .a = old, .b = idx, .imm = scale }, .ptr, lv.ty);
                    if (self.failed) return ir.NO_VAL;
                    self.emitVoid(.{ .op = .store, .ty = .ptr, .a = lv.addr, .b = nv });
                    return nv;
                }
                const old = self.emitLoad(lv.addr, lv.ty);
                if (self.failed) return ir.NO_VAL;
                const rv = self.genExpr(n.b);
                if (self.failed) return ir.NO_VAL;
                if (rv == ir.NO_VAL) {
                    self.fail(n.line, "void value used in an assignment", .{});
                    return ir.NO_VAL;
                }
                const res = self.emitIntBin(bop, old, rv, n.line);
                if (self.failed) return ir.NO_VAL;
                const canon = self.castTo(res.v, res.cty, lv.ty);
                if (self.failed) return ir.NO_VAL;
                self.emitVoid(.{ .op = .store, .ty = memIr(lv.ty), .a = lv.addr, .b = canon });
                return canon;
            },
            .incdec => {
                const lv = self.lvalueAddr(n.a) orelse return ir.NO_VAL;
                if (lv.array) {
                    self.fail(n.line, "++/-- on an array is not allowed", .{});
                    return ir.NO_VAL;
                }
                if (lv.ty.struct_id != 0) {
                    self.fail(n.line, "'++/--' on a struct is not supported", .{});
                    return ir.NO_VAL;
                }
                const op: astm.IncDecOp = @enumFromInt(n.val);
                const inc = op == .pre_inc or op == .post_inc;
                const pre = op == .pre_inc or op == .pre_dec;
                if (lv.ty.ptr) {
                    if (self.isVoidPtr(lv.ty)) {
                        self.fail(n.line, "arithmetic on a void pointer", .{});
                        return ir.NO_VAL;
                    }
                    if (lv.ty.fptr) {
                        self.fail(n.line, "arithmetic on a function pointer", .{});
                        return ir.NO_VAL;
                    }
                    const old = self.emitValT(.{ .op = .load, .ty = .ptr, .src_ty = .ptr, .a = lv.addr }, .ptr, lv.ty);
                    if (self.failed) return ir.NO_VAL;
                    const one = self.emitValT(.{ .op = .iconst, .imm = 1 }, .i32, INT);
                    const scale: i64 = if (inc) ptrElemBytes(lv.ty) else -ptrElemBytes(lv.ty);
                    const nv = self.emitValT(.{ .op = .gep, .a = old, .b = one, .imm = scale }, .ptr, lv.ty);
                    if (self.failed) return ir.NO_VAL;
                    self.emitVoid(.{ .op = .store, .ty = .ptr, .a = lv.addr, .b = nv });
                    return if (pre) nv else old;
                }
                if (lv.bf_width > 0) {
                    const old = self.emitBitLoad(lv.addr, lv);
                    if (self.failed) return ir.NO_VAL;
                    const one = self.emitValT(.{ .op = .iconst, .imm = 1 }, .i32, INT);
                    const res = self.emitIntBin(if (inc) .add else .sub, old, one, n.line);
                    if (self.failed) return ir.NO_VAL;
                    const canon = self.castTo(res.v, res.cty, lv.ty);
                    if (self.failed) return ir.NO_VAL;
                    self.emitBitStore(lv.addr, canon, lv);
                    return if (pre) canon else old;
                }
                const old = self.emitLoad(lv.addr, lv.ty);
                if (self.failed) return ir.NO_VAL;
                const one = self.emitValT(.{ .op = .iconst, .imm = 1 }, .i32, INT);
                const pty = self.promoteType(self.normCty(lv.ty));
                const res = self.emitIntBin(if (inc) .add else .sub, old, one, n.line);
                if (self.failed) return ir.NO_VAL;
                const canon = self.castTo(res.v, res.cty, lv.ty);
                if (self.failed) return ir.NO_VAL;
                self.emitVoid(.{ .op = .store, .ty = memIr(lv.ty), .a = lv.addr, .b = canon });
                _ = pty;
                return if (pre) canon else old;
            },
            .ternary => {
                const res_slot = self.allocVar();
                const t_blk = self.newBlock();
                const f_blk = self.newBlock();
                const end_blk = self.newBlock();
                self.genCond(n.a, t_blk, f_blk);
                if (self.failed) return ir.NO_VAL;

                self.cur_blk = t_blk;
                const vt = self.genExpr(n.b);
                if (self.failed) return ir.NO_VAL;
                const tt = self.val_cty[vt];
                const f_pre = self.cur_blk;

                // Evaluate the false arm in its own block to learn its type.
                self.cur_blk = f_blk;
                const vf = self.genExpr(n.c);
                if (self.failed) return ir.NO_VAL;
                const ft = self.val_cty[vf];
                var common: CTy = undefined;
                var t_store = vt;
                var f_store = vf;
                if (tt.ptr or ft.ptr) {
                    if (tt.ptr and ft.ptr) {
                        if (self.samePtr(tt, ft)) {
                            common = tt;
                        } else if (self.ptrCompatible(tt, ft)) {
                            common = if (self.isVoidPtr(tt)) ft else tt;
                        } else {
                            self.fail(n.line, "incompatible pointer types in conditional expression", .{});
                            return ir.NO_VAL;
                        }
                    } else if (tt.ptr and !ft.ptr and self.isNullConstNode(n.c)) {
                        common = tt;
                    } else if (ft.ptr and !tt.ptr and self.isNullConstNode(n.b)) {
                        common = ft;
                    } else {
                        self.fail(n.line, "conditional between pointer and integer", .{});
                        return ir.NO_VAL;
                    }
                } else {
                    common = self.emitCommon(tt, ft, n.line);
                    if (self.failed) return ir.NO_VAL;
                }
                const f_end = self.cur_blk;
                const common_ir = valIr(common);
                if (common.ptr) {
                    self.cur_blk = f_pre;
                    if (!tt.ptr) {
                        t_store = self.emitValT(.{ .op = .pzero }, .ptr, common);
                    } else if (!self.samePtr(tt, common)) {
                        t_store = self.emitValT(.{ .op = .ext, .a = vt, .imm = 64 }, .ptr, common);
                    }
                    if (self.failed) return ir.NO_VAL;
                    self.emitVoid(.{ .op = .store, .ty = .ptr, .a = res_slot, .b = t_store });
                    self.emitBr(end_blk);

                    self.cur_blk = f_end;
                    if (!ft.ptr) {
                        f_store = self.emitValT(.{ .op = .pzero }, .ptr, common);
                    } else if (!self.samePtr(ft, common)) {
                        f_store = self.emitValT(.{ .op = .ext, .a = vf, .imm = 64 }, .ptr, common);
                    }
                    if (self.failed) return ir.NO_VAL;
                    self.emitVoid(.{ .op = .store, .ty = .ptr, .a = res_slot, .b = f_store });
                    self.emitBr(end_blk);
                } else {
                    self.cur_blk = f_pre;
                    t_store = self.castTo(t_store, tt, common);
                    if (self.failed) return ir.NO_VAL;
                    self.emitVoid(.{ .op = .store, .ty = common_ir, .a = res_slot, .b = t_store });
                    self.emitBr(end_blk);

                    self.cur_blk = f_end;
                    f_store = self.castTo(f_store, ft, common);
                    if (self.failed) return ir.NO_VAL;
                    self.emitVoid(.{ .op = .store, .ty = common_ir, .a = res_slot, .b = f_store });
                    self.emitBr(end_blk);
                }

                self.cur_blk = end_blk;
                if (common.ptr) {
                    return self.emitValT(.{ .op = .load, .ty = .ptr, .src_ty = .ptr, .a = res_slot }, .ptr, common);
                }
                return self.emitValT(.{ .op = .load, .ty = common_ir, .src_ty = common_ir, .a = res_slot }, common_ir, common);
            },
            .call => return self.lowerCall(n),
            .call_ptr => return self.lowerCallPtr(n),
            .str_lit => {
                const off = self.internString(n.name_off, n.name_len) orelse return ir.NO_VAL;
                return self.emitValT(.{ .op = .gaddr, .imm = @intCast(off) }, .ptr, self.ptrCty(ctyOf(8, false, false)));
            },
            .compound_lit => {
                // `(T){...}`: an unnamed local object, initialized in place.
                // Aggregates yield their address (the usual struct-value
                // convention), scalars yield a loaded value.
                var ct = ctyOfT(n.ty_bits, n.ty_unsigned, n.ty_float, n.struct_id);
                ct.arr_dims = n.arr_dims;
                ct.arr_ndims = n.arr_ndims;
                const bytes = self.ctySize(ct);
                if (bytes == 0) {
                    self.fail(n.line, "compound literal of incomplete type", .{});
                    return ir.NO_VAL;
                }
                const addr = self.allocMem(bytes);
                if (self.failed) return ir.NO_VAL;
                if (ct.struct_id != 0 and !self.ast.structs[ct.struct_id - 1].is_union) {
                    self.lowerLocalInit(addr, ct, n.a, n.line);
                } else {
                    self.lowerLocalScalarNode(addr, ct, n.a, n.line);
                }
                if (self.failed) return ir.NO_VAL;
                if (ct.struct_id != 0 or ct.arr_ndims > 0) {
                    self.val_cty[addr] = ct;
                    return addr;
                }
                return self.emitValT(.{ .op = .load, .ty = memIr(ct), .src_ty = memIr(ct), .a = addr }, valIr(ct), ct);
            },
            .cast => {
                const v = self.genExpr(n.a);
                if (self.failed) return ir.NO_VAL;
                if (v == ir.NO_VAL) {
                    if (n.ty_bits == 0 and !n.is_ptr and !n.fptr) return ir.NO_VAL;
                    self.fail(n.line, "void value used in a cast", .{});
                    return ir.NO_VAL;
                }
                const src = self.val_cty[v];
                const base = ctyOfT(n.ty_bits, n.ty_unsigned, n.ty_float, n.struct_id);
                const target = if (n.fptr) self.ctyFromSigAst(n.sig) else self.wrapPtr(base, n.is_ptr, n.ptr_depth);
                if (target.ptr) {
                    if (src.ptr) {
                        return self.emitValT(.{ .op = .ext, .a = v, .imm = 64 }, .ptr, target);
                    }
                    if (src.struct_id != 0 or src.float_) {
                        self.fail(n.line, "cast to pointer from non-integer value", .{});
                        return ir.NO_VAL;
                    }
                    if (self.isNullConstNode(n.a)) {
                        return self.emitValT(.{ .op = .pzero }, .ptr, target);
                    }
                    const from_bits: i64 = if (src.bits == 1) 1 else if (src.bits >= 64) 64 else 32;
                    return self.emitValT(.{
                        .op = .ext,
                        .a = v,
                        .imm = from_bits,
                        .flags = if (src.signed) 0 else 1,
                    }, .ptr, target);
                }
                if (base.bits == 0) {
                    // (void)expr: evaluate for side effects and discard the value.
                    return ir.NO_VAL;
                }
                if (src.ptr) {
                    if (base.float_) {
                        self.fail(n.line, "cast from pointer to floating-point is not supported", .{});
                        return ir.NO_VAL;
                    }
                    if (base.bits == 64) {
                        return self.emitValT(.{ .op = .ext, .a = v, .imm = 64 }, .i64, base);
                    }
                    const wide_cty = CTy{ .bits = 64, .signed = false };
                    const wide = self.emitValT(.{ .op = .ext, .a = v, .imm = 64 }, .i64, wide_cty);
                    if (self.failed) return ir.NO_VAL;
                    return self.castTo(wide, wide_cty, base);
                }
                // 32-bit targets have no 64-bit registers: with
                // `--i64-narrow` a widen-cast of a 32-bit value stays 32-bit
                // arithmetic (the value must fit, which is what such casts are
                // used for — range checks written defensively).
                if (tg.narrow_i64 and !src.ptr and !src.float_ and src.bits <= 32 and
                    !base.ptr and !base.float_ and base.bits == 64)
                {
                    return self.castTo(v, src, CTy{ .bits = 32, .signed = src.signed });
                }
                const cv = self.castTo(v, src, base);
                if (self.failed) {
                    self.fail(n.line, "unsupported cast", .{});
                    return ir.NO_VAL;
                }
                return cv;
            },
            .unary => {
                const op: astm.UnOp = @enumFromInt(n.val);
                if (op == .deref) {
                    const lv = self.lvalueAddr(node) orelse return ir.NO_VAL;
                    if (lv.ty.fptr and lv.direct_fptr) return lv.addr;
                    if (lv.array) {
                        self.val_cty[lv.addr] = self.decayCty(self.lvCty(lv));
                        return lv.addr;
                    }
                    // A struct is never loaded through a register: the value of a
                    // struct lvalue is its address, tagged with the struct type.
                    if (lv.ty.struct_id != 0 and !lv.ty.ptr) {
                        return self.emitValT(.{ .op = .ext, .a = lv.addr, .imm = 64 }, .ptr, lv.ty);
                    }
                    return self.emitLoad(lv.addr, lv.ty);
                }
                if (op == .addr) {
                    const operand = &self.ast.nodes[n.a];
                    if (operand.kind == .var_ref) {
                        const nm = self.src[operand.name_off .. operand.name_off + operand.name_len];
                        if (self.findSym(nm) == null) {
                            if (self.findFunc(nm)) |fi| return self.emitFuncAddr(fi);
                        }
                    }
                    const lv = self.lvalueAddr(n.a) orelse return ir.NO_VAL;
                    if (lv.bf_width > 0) {
                        self.fail(n.line, "cannot take address of a bitfield", .{});
                        return ir.NO_VAL;
                    }
                    if (lv.ty.fptr) {
                        self.val_cty[lv.addr] = self.ptrCty(self.lvCty(lv));
                        return lv.addr;
                    }
                    const pt = self.ptrCty(self.lvCty(lv));
                    self.val_cty[lv.addr] = pt;
                    return lv.addr;
                }
                if (op == .neg or op == .bnot) {
                    const v = self.genExpr(n.a);
                    if (self.failed) return ir.NO_VAL;
                    if (v == ir.NO_VAL) {
                        self.fail(n.line, "void value used in an expression", .{});
                        return ir.NO_VAL;
                    }
                    if (self.val_cty[v].ptr) {
                        self.fail(n.line, "unary operator on pointer is not supported", .{});
                        return ir.NO_VAL;
                    }
                    if (self.val_cty[v].float_) {
                        if (op == .bnot) {
                            self.fail(n.line, "'~' on a floating-point value is not supported", .{});
                            return ir.NO_VAL;
                        }
                        const ft = self.val_cty[v];
                        return self.emitValT(.{ .op = .fneg, .a = v, .src_ty = valIr(ft) }, valIr(ft), ft);
                    }
                    const pt = self.promoteType(self.normCty(self.val_cty[v]));
                    const canon = self.castTo(v, self.val_cty[v], pt);
                    if (self.failed) return ir.NO_VAL;
                    const irop: ir.Op = if (op == .neg) .neg else .bnot;
                    return self.emitValT(.{ .op = irop, .a = canon, .src_ty = valIr(pt) }, valIr(pt), pt);
                }
                // '!' yields i1
                const v = self.genExpr(n.a);
                if (self.failed) return ir.NO_VAL;
                if (v == ir.NO_VAL) {
                    self.fail(n.line, "void value used in an expression", .{});
                    return ir.NO_VAL;
                }
                if (self.val_cty[v].bits == 1) return self.emitVal(.{ .op = .not, .a = v }, .i1);
                if (self.val_cty[v].ptr) {
                    const pt = self.val_cty[v];
                    const z = self.emitValT(.{ .op = .pzero }, .ptr, pt);
                    if (self.failed) return ir.NO_VAL;
                    return self.emitVal(.{ .op = .peq, .a = v, .b = z }, .i1);
                }
                if (self.val_cty[v].float_) {
                    const ft = self.val_cty[v];
                    const z = self.emitFloatConst(0.0, ft);
                    if (self.failed) return ir.NO_VAL;
                    return self.emitVal(.{ .op = .feq, .a = v, .b = z, .src_ty = valIr(ft) }, .i1);
                }
                const pt = self.promoteType(self.normCty(self.val_cty[v]));
                const canon = self.castTo(v, self.val_cty[v], pt);
                if (self.failed) return ir.NO_VAL;
                const z0 = self.emitValT(.{ .op = .iconst, .imm = 0 }, .i32, INT);
                const z = self.castTo(z0, INT, pt);
                if (self.failed) return ir.NO_VAL;
                return self.emitVal(.{ .op = .eq, .a = canon, .b = z, .src_ty = valIr(pt) }, .i1);
            },
            .binary => {
                const op: astm.BinOp = @enumFromInt(n.val);
                if (op == .land or op == .lor) return self.genLogicValue(node);
                const a = self.genExpr(n.a);
                const b = self.genExpr(n.b);
                if (self.failed) return ir.NO_VAL;
                if (a == ir.NO_VAL or b == ir.NO_VAL) {
                    self.fail(n.line, "void value used in an expression", .{});
                    return ir.NO_VAL;
                }
                const ta = self.val_cty[a];
                const tb = self.val_cty[b];
                if (!ta.ptr and !tb.ptr) {
                    const res = self.emitIntBin(op, a, b, n.line);
                    return res.v;
                }
                // pointer cases
                switch (op) {
                    .eq, .ne => {
                        var pa = a;
                        var pb = b;
                        if (ta.ptr and tb.ptr) {
                            if ((ta.fptr or tb.fptr) and !self.samePtr(ta, tb)) {
                                self.fail(n.line, "comparison between incompatible function pointer types", .{});
                                return ir.NO_VAL;
                            }
                        } else if (ta.ptr and !tb.ptr and self.isNullConstNode(n.b)) {
                            pb = self.emitValT(.{ .op = .pzero }, .ptr, ta);
                        } else if (tb.ptr and !ta.ptr and self.isNullConstNode(n.a)) {
                            pa = self.emitValT(.{ .op = .pzero }, .ptr, tb);
                        } else {
                            self.fail(n.line, "comparison between pointer and integer is not supported", .{});
                            return ir.NO_VAL;
                        }
                        if (self.failed) return ir.NO_VAL;
                        return self.emitVal(.{ .op = if (op == .eq) .peq else .pne, .a = pa, .b = pb }, .i1);
                    },
                    .lt, .le, .gt, .ge => {
                        if (!(ta.ptr and tb.ptr)) {
                            self.fail(n.line, "comparison between pointer and integer is not supported", .{});
                            return ir.NO_VAL;
                        }
                        if (ta.fptr or tb.fptr) {
                            self.fail(n.line, "relational comparison on function pointers is not supported", .{});
                            return ir.NO_VAL;
                        }
                        const irop: ir.Op = switch (op) {
                            .lt => .plt,
                            .le => .ple,
                            .gt => .pgt,
                            .ge => .pge,
                            else => unreachable,
                        };
                        return self.emitVal(.{ .op = irop, .a = a, .b = b }, .i1);
                    },
                    .add, .sub => {
                        if (ta.fptr or tb.fptr) {
                            self.fail(n.line, "arithmetic on a function pointer", .{});
                            return ir.NO_VAL;
                        }
                        if (op == .add) {
                            if (ta.ptr and tb.ptr) {
                                self.fail(n.line, "cannot add two pointers", .{});
                                return ir.NO_VAL;
                            }
                            if (ta.ptr) {
                                if (self.isVoidPtr(ta)) {
                                    self.fail(n.line, "arithmetic on a void pointer", .{});
                                    return ir.NO_VAL;
                                }
                                const idx = self.genValue(n.b);
                                if (self.failed) return ir.NO_VAL;
                                return self.emitValT(.{ .op = .gep, .a = a, .b = idx, .imm = ptrElemBytes(ta) }, .ptr, ta);
                            }
                            if (tb.ptr) {
                                if (self.isVoidPtr(tb)) {
                                    self.fail(n.line, "arithmetic on a void pointer", .{});
                                    return ir.NO_VAL;
                                }
                                const idx = self.genValue(n.a);
                                if (self.failed) return ir.NO_VAL;
                                return self.emitValT(.{ .op = .gep, .a = b, .b = idx, .imm = ptrElemBytes(tb) }, .ptr, tb);
                            }
                        } else {
                            if (ta.ptr and tb.ptr) {
                                if (ta.ptr_depth != tb.ptr_depth or ta.elem_size != tb.elem_size or ta.elem_struct != tb.elem_struct or ta.elem_void != tb.elem_void) {
                                    self.fail(n.line, "pointer difference of incompatible pointer types", .{});
                                    return ir.NO_VAL;
                                }
                                if (ta.elem_size == 0) {
                                    self.fail(n.line, "pointer difference on void pointer", .{});
                                    return ir.NO_VAL;
                                }
                                return self.emitValT(.{ .op = .psub, .a = a, .b = b, .imm = ta.elem_size }, if (tg.ptr_bits == 32) .i32 else .i64, ptrdiffCty());
                            }
                            if (ta.ptr) {
                                if (self.isVoidPtr(ta)) {
                                    self.fail(n.line, "arithmetic on a void pointer", .{});
                                    return ir.NO_VAL;
                                }
                                var idx = self.genValue(n.b);
                                if (self.failed) return ir.NO_VAL;
                                idx = self.emitValT(.{ .op = .neg, .a = idx, .src_ty = .i32 }, .i32, INT);
                                if (self.failed) return ir.NO_VAL;
                                return self.emitValT(.{ .op = .gep, .a = a, .b = idx, .imm = -ptrElemBytes(ta) }, .ptr, ta);
                            }
                        }
                        self.fail(n.line, "invalid pointer arithmetic", .{});
                        return ir.NO_VAL;
                    },
                    else => {
                        self.fail(n.line, "invalid pointer operand", .{});
                        return ir.NO_VAL;
                    },
                }
            },
            else => {
                self.fail(n.line, "unsupported expression node", .{});
                return ir.NO_VAL;
            },
        }
    }

    fn castToPtrElem(_: *Lower, v: u32, from: CTy, to: CTy) u32 {
        _ = from;
        _ = to;
        return v;
    }

    fn emitCommon(self: *Lower, a: CTy, b: CTy, line: u32) CTy {
        _ = line;
        return self.usualArith(self.normCty(a), self.normCty(b));
    }

    fn genLogicValue(self: *Lower, node: u32) u32 {
        const res_slot = self.allocVar();
        const t_blk = self.newBlock();
        const f_blk = self.newBlock();
        const end_blk = self.newBlock();
        self.genCond(node, t_blk, f_blk);
        if (self.failed) return ir.NO_VAL;

        self.cur_blk = t_blk;
        const one = self.emitValT(.{ .op = .iconst, .imm = 1 }, .i32, INT);
        self.emitVoid(.{ .op = .store, .ty = .i1, .a = res_slot, .b = one });
        self.emitBr(end_blk);

        self.cur_blk = f_blk;
        const zero = self.emitValT(.{ .op = .iconst, .imm = 0 }, .i32, INT);
        self.emitVoid(.{ .op = .store, .ty = .i1, .a = res_slot, .b = zero });
        self.emitBr(end_blk);

        self.cur_blk = end_blk;
        return self.emitVal(.{ .op = .load, .ty = .i1, .a = res_slot }, .i1);
    }

    fn coerceArg(self: *Lower, arg_node: u32, want: CTy, line: u32, fname: []const u8, argno: u8) ?u32 {
        const raw = self.genExpr(arg_node);
        if (self.failed) return null;
        if (raw == ir.NO_VAL) {
            self.fail(line, "void value passed as an argument", .{});
            return null;
        }
        const rcty = self.val_cty[raw];
        if (want.ptr and !rcty.ptr) {
            if (rcty.struct_id == 0 and !rcty.float_ and self.isNullConstNode(arg_node)) {
                return self.emitValT(.{ .op = .pzero }, .ptr, want);
            }
            self.fail(line, "argument {d} of '{s}' has an incompatible type", .{ @as(u32, argno) + 1, fname });
            return null;
        }
        const conv = self.castTo(raw, rcty, want);
        if (self.failed) {
            self.fail(line, "argument {d} of '{s}' has an incompatible type", .{ @as(u32, argno) + 1, fname });
            return null;
        }
        return conv;
    }

    fn variadicExtraType(self: *Lower, node: u32, line: u32) ?CTy {
        var t = self.exprCTy(node) orelse {
            self.fail(line, "unsupported variadic argument expression", .{});
            return null;
        };
        if (t.arr_ndims > 0) t = self.decayCty(t);
        if (t.struct_id != 0 and !t.ptr) {
            self.fail(line, "struct value as variadic argument is not supported", .{});
            return null;
        }
        if (t.float_ and t.bits == 32) return F64;
        if (!t.ptr and !t.float_ and t.bits < 32) return INT;
        return t;
    }

    fn lowerDirectCall(self: *Lower, callee: u32, name: []const u8, n: *const Node) u32 {
        const pctys = self.fn_param_cty[callee];
        const is_var = self.prog.funcs[callee].variadic;
        const n_named = self.prog.funcs[callee].nparams;
        var args: [ir.MAX_ARGS]u32 = @splat(ir.NO_VAL);
        var ptypes: [ir.MAX_ARGS]ir.Type = @splat(.i32);
        var nargs: u8 = 0;
        var arg_node = n.a;
        while (arg_node != NO_NODE) {
            if (nargs >= ir.MAX_ARGS) {
                self.fail(n.line, "call supports at most {d} arguments in total", .{ir.MAX_ARGS});
                return ir.NO_VAL;
            }
            if (is_var and nargs >= n_named) {
                const vt = self.variadicExtraType(arg_node, n.line) orelse return ir.NO_VAL;
                const conv = self.coerceArg(arg_node, vt, n.line, name, nargs) orelse return ir.NO_VAL;
                args[nargs] = conv;
                ptypes[nargs] = valIr(vt);
                nargs += 1;
                arg_node = self.ast.nodes[arg_node].next;
                continue;
            }
            const want: CTy = pctys[nargs];
            if (want.struct_id != 0 and !want.ptr) {
                const sv = self.genStructValue(arg_node, n.line) orelse return ir.NO_VAL;
                const st = self.val_cty[sv];
                if (st.struct_id != want.struct_id) {
                    self.fail(n.line, "argument {d} of '{s}' has an incompatible type", .{ @as(u32, nargs) + 1, name });
                    return ir.NO_VAL;
                }
                const sz = self.ast.structs[want.struct_id - 1].size;
                const temp = self.allocMem(sz);
                if (self.failed) return ir.NO_VAL;
                self.emitVoid(.{ .op = .memcpy, .a = temp, .b = sv, .imm = sz });
                args[nargs] = temp;
                ptypes[nargs] = .ptr;
            } else {
                const conv = self.coerceArg(arg_node, want, n.line, name, nargs) orelse return ir.NO_VAL;
                args[nargs] = conv;
                ptypes[nargs] = valIr(want);
            }
            nargs += 1;
            arg_node = self.ast.nodes[arg_node].next;
        }
        const want = self.prog.funcs[callee].nparams;
        if (if (is_var) nargs < want else nargs != want) {
            self.fail(n.line, "function '{s}' expects {d} argument(s), got {d}", .{ name, want, nargs });
            return ir.NO_VAL;
        }
        const rc = self.fn_ret_cty[callee];
        const is_struct_ret = rc.struct_id != 0 and !rc.ptr;
        if (is_struct_ret) {
            if (nargs >= ir.MAX_ARGS) {
                self.fail(n.line, "argument limit exceeded for struct return", .{});
                return ir.NO_VAL;
            }
            const sz = self.ast.structs[rc.struct_id - 1].size;
            const temp = self.allocMem(sz);
            if (self.failed) return ir.NO_VAL;
            args[nargs] = temp;
            ptypes[nargs] = .ptr;
            nargs += 1;
        }
        if (self.prog.funcs[callee].ret_void) {
            self.emitVoid(.{
                .op = .call, .flags = if (is_var) 1 else 0,
                .ty = .void,
                .imm = @intCast(callee),
                .args = args,
                .nargs = nargs,
                .param_types = ptypes,
            });
            return ir.NO_VAL;
        }
        return self.emitValT(.{
            .op = .call, .flags = if (is_var) 1 else 0,
            .imm = @intCast(callee),
            .args = args,
            .nargs = nargs,
            .param_types = ptypes,
        }, valIr(rc), rc);
    }

    fn lowerIndirectCall(self: *Lower, callee_v: u32, callee_cty: CTy, arg_head: u32, name: []const u8, line: u32) u32 {
        if (!callee_cty.fptr or callee_cty.sig == 0) {
            self.fail(line, "called object '{s}' is not a function pointer", .{name});
            return ir.NO_VAL;
        }
        const sig = &self.sigs[callee_cty.sig - 1];
        const is_var = sig.variadic;
        var args: [ir.MAX_ARGS]u32 = @splat(ir.NO_VAL);
        var ptypes: [ir.MAX_ARGS]ir.Type = @splat(.i32);
        var nargs: u8 = 0;
        var arg_node = arg_head;
        while (arg_node != NO_NODE) {
            if (nargs >= ir.MAX_ARGS) {
                self.fail(line, "prototype supports at most {d} call arguments", .{ir.MAX_ARGS});
                return ir.NO_VAL;
            }
            if (is_var and nargs >= sig.nparams) {
                const vt = self.variadicExtraType(arg_node, line) orelse return ir.NO_VAL;
                const conv = self.coerceArg(arg_node, vt, line, name, nargs) orelse return ir.NO_VAL;
                args[nargs] = conv;
                ptypes[nargs] = valIr(vt);
                nargs += 1;
                arg_node = self.ast.nodes[arg_node].next;
                continue;
            }
            const want: CTy = if (nargs < sig.nparams) sig.params[nargs] else INT;
            if (nargs < sig.nparams and want.struct_id != 0 and !want.ptr) {
                const sv = self.genStructValue(arg_node, line) orelse return ir.NO_VAL;
                const st = self.val_cty[sv];
                if (st.struct_id != want.struct_id) {
                    self.fail(line, "argument {d} of '{s}' has an incompatible type", .{ @as(u32, nargs) + 1, name });
                    return ir.NO_VAL;
                }
                const sz = self.ast.structs[want.struct_id - 1].size;
                const temp = self.allocMem(sz);
                if (self.failed) return ir.NO_VAL;
                self.emitVoid(.{ .op = .memcpy, .a = temp, .b = sv, .imm = sz });
                args[nargs] = temp;
                ptypes[nargs] = .ptr;
            } else {
                const conv = self.coerceArg(arg_node, want, line, name, nargs) orelse return ir.NO_VAL;
                args[nargs] = conv;
                ptypes[nargs] = valIr(want);
            }
            nargs += 1;
            arg_node = self.ast.nodes[arg_node].next;
        }
        if (if (is_var) nargs < sig.nparams else nargs != sig.nparams) {
            self.fail(line, "function pointer expects {d} argument(s), got {d}", .{ sig.nparams, nargs });
            return ir.NO_VAL;
        }
        const rc = sig.ret;
        if (rc.struct_id != 0 and !rc.ptr) {
            if (nargs >= ir.MAX_ARGS) {
                self.fail(line, "argument limit exceeded for struct return", .{});
                return ir.NO_VAL;
            }
            const sz = self.ast.structs[rc.struct_id - 1].size;
            const temp = self.allocMem(sz);
            if (self.failed) return ir.NO_VAL;
            args[nargs] = temp;
            ptypes[nargs] = .ptr;
            nargs += 1;
            return self.emitValT(.{
                .op = .call_ind, .flags = if (is_var) 1 else 0,
                .a = callee_v,
                .args = args,
                .nargs = nargs,
                .param_types = ptypes,
            }, .ptr, rc);
        }
        if (rc.bits == 0 and !rc.ptr) {
            self.emitVoid(.{
                .op = .call_ind, .flags = if (is_var) 1 else 0,
                .ty = .void,
                .a = callee_v,
                .args = args,
                .nargs = nargs,
                .param_types = ptypes,
            });
            return ir.NO_VAL;
        }
        return self.emitValT(.{
            .op = .call_ind, .flags = if (is_var) 1 else 0,
            .a = callee_v,
            .args = args,
            .nargs = nargs,
            .param_types = ptypes,
        }, valIr(rc), rc);
    }

    fn lowerCall(self: *Lower, n: *const Node) u32 {
        const name = self.src[n.name_off .. n.name_off + n.name_len];
        if (std.mem.eql(u8, name, "__builtin_unreachable")) {
            if (!self.terminated(self.cur_blk)) self.emitVoid(.{ .op = .unreach });
            return ir.NO_VAL;
        }
        if (self.findFunc(name)) |callee| {
            // User-defined functions take priority; an undefined prototype of a known builtin
            // falls through to the builtin lowering so both native and interp work.
            if (self.prog.funcs[callee].defined or self.builtinRetCty(name) == null) {
                return self.lowerDirectCall(callee, name, n);
            }
        }
        if (self.lowerStdBuiltin(name, n)) |res| return res;
        if (self.failed) return ir.NO_VAL;
        if (std.mem.eql(u8, name, "sqrt")) return self.lowerMath1(n, .fsqrt);
        if (std.mem.eql(u8, name, "fabs")) return self.lowerMath1(n, .fabs);
        if (std.mem.eql(u8, name, "floor")) return self.lowerMath1(n, .ffloor);
        if (std.mem.eql(u8, name, "ceil")) return self.lowerMath1(n, .fceil);
        if (std.mem.eql(u8, name, "sprintf")) return self.lowerSprintf(n);
        if (std.mem.eql(u8, name, "printf")) return self.lowerPrintf(n);
        if (std.mem.eql(u8, name, "puts")) return self.lowerPut(n, false);
        if (std.mem.eql(u8, name, "putchar")) return self.lowerPut(n, true);
        if (self.findSym(name)) |sym| {
            if (!sym.ty.fptr) {
                self.fail(n.line, "called object '{s}' is not a function", .{name});
                return ir.NO_VAL;
            }
            const pt = self.ptrCty(sym.ty);
            const addr = self.storagePtr(sym, pt);
            if (self.failed) return ir.NO_VAL;
            const callee_v = self.emitValT(.{ .op = .load, .ty = .ptr, .src_ty = .ptr, .a = addr }, .ptr, sym.ty);
            if (self.failed) return ir.NO_VAL;
            return self.lowerIndirectCall(callee_v, sym.ty, n.a, name, n.line);
        }
        self.fail(n.line, "call to undefined function '{s}'", .{name});
        return ir.NO_VAL;
    }

    fn lowerCallPtr(self: *Lower, n: *const Node) u32 {
        const callee_v = self.genExpr(n.a);
        if (self.failed) return ir.NO_VAL;
        if (callee_v == ir.NO_VAL) {
            self.fail(n.line, "void value used as a function", .{});
            return ir.NO_VAL;
        }
        return self.lowerIndirectCall(callee_v, self.val_cty[callee_v], n.b, "function pointer", n.line);
    }

    fn lowerPut(self: *Lower, n: *const Node, is_char: bool) u32 {
        const first = n.a;
        if (first == NO_NODE or self.ast.nodes[first].next != NO_NODE) {
            self.fail(n.line, "{s} expects exactly 1 argument", .{if (is_char) "putchar" else "puts"});
            return ir.NO_VAL;
        }
        if (is_char) {
            const v = self.genValue(first);
            if (self.failed) return ir.NO_VAL;
            return self.emitValT(.{ .op = .putchar, .a = v }, .i32, INT);
        }
        const v = self.genExpr(first);
        if (self.failed) return ir.NO_VAL;
        if (v == ir.NO_VAL or !self.val_cty[v].ptr) {
            self.fail(n.line, "puts expects a char pointer", .{});
            return ir.NO_VAL;
        }
        return self.emitValT(.{ .op = .puts, .a = v }, .i32, INT);
    }

    const LibKind = enum { str, size, int_, float_, anyptr };

    fn lowerStdBuiltin(self: *Lower, name: []const u8, n: *const Node) ?u32 {
        if (std.mem.eql(u8, name, "div") or std.mem.eql(u8, name, "ldiv")) return self.lowerDivCall(n, name);
        // ctype predicates / conversions (inlined IR -> exact 0/1 predicate results)
        if (std.mem.eql(u8, name, "isdigit")) return self.lowerCtype(n, 0);
        if (std.mem.eql(u8, name, "isalpha")) return self.lowerCtype(n, 1);
        if (std.mem.eql(u8, name, "isalnum")) return self.lowerCtype(n, 2);
        if (std.mem.eql(u8, name, "isupper")) return self.lowerCtype(n, 3);
        if (std.mem.eql(u8, name, "islower")) return self.lowerCtype(n, 4);
        if (std.mem.eql(u8, name, "isspace")) return self.lowerCtype(n, 5);
        if (std.mem.eql(u8, name, "iscntrl")) return self.lowerCtype(n, 9);
        if (std.mem.eql(u8, name, "isgraph")) return self.lowerCtype(n, 10);
        if (std.mem.eql(u8, name, "isprint")) return self.lowerCtype(n, 11);
        if (std.mem.eql(u8, name, "ispunct")) return self.lowerCtype(n, 12);
        if (std.mem.eql(u8, name, "isxdigit")) return self.lowerCtype(n, 6);
        if (std.mem.eql(u8, name, "toupper")) return self.lowerCtype(n, 7);
        if (std.mem.eql(u8, name, "tolower")) return self.lowerCtype(n, 8);

        var lf: ir.LibFn = undefined;
        if (std.mem.eql(u8, name, "strlen")) lf = .strlen
        else if (std.mem.eql(u8, name, "strcmp")) lf = .strcmp
        else if (std.mem.eql(u8, name, "strncmp")) lf = .strncmp
        else if (std.mem.eql(u8, name, "strcpy")) lf = .strcpy
        else if (std.mem.eql(u8, name, "strncpy")) lf = .strncpy
        else if (std.mem.eql(u8, name, "strcat")) lf = .strcat
        else if (std.mem.eql(u8, name, "strchr")) lf = .strchr
        else if (std.mem.eql(u8, name, "memcpy")) lf = .memcpy
        else if (std.mem.eql(u8, name, "memmove")) lf = .memmove
        else if (std.mem.eql(u8, name, "memset")) lf = .memset
        else if (std.mem.eql(u8, name, "memcmp")) lf = .memcmp
        else if (std.mem.eql(u8, name, "malloc")) lf = .malloc
        else if (std.mem.eql(u8, name, "calloc")) lf = .calloc
        else if (std.mem.eql(u8, name, "realloc")) lf = .realloc
        else if (std.mem.eql(u8, name, "free")) lf = .free
        else if (std.mem.eql(u8, name, "abs")) lf = .abs
        else if (std.mem.eql(u8, name, "atoi") or std.mem.eql(u8, name, "atol")) lf = .atoi
        else if (std.mem.eql(u8, name, "labs")) lf = .abs
        else if (std.mem.eql(u8, name, "strncat")) lf = .strncat
        else if (std.mem.eql(u8, name, "strrchr")) lf = .strrchr
        else if (std.mem.eql(u8, name, "strspn")) lf = .strspn
        else if (std.mem.eql(u8, name, "strcspn")) lf = .strcspn
        else if (std.mem.eql(u8, name, "strpbrk")) lf = .strpbrk
        else if (std.mem.eql(u8, name, "strstr")) lf = .strstr
        else if (std.mem.eql(u8, name, "memchr")) lf = .memchr
        else if (std.mem.eql(u8, name, "strtok")) lf = .strtok
        else if (std.mem.eql(u8, name, "strtol")) lf = .strtol
        else if (std.mem.eql(u8, name, "strtoul")) lf = .strtoul
        else if (std.mem.eql(u8, name, "rand")) lf = .rand
        else if (std.mem.eql(u8, name, "srand")) lf = .srand
        else if (std.mem.eql(u8, name, "exit")) lf = .exit
        else if (std.mem.eql(u8, name, "sin")) lf = .sin
        else if (std.mem.eql(u8, name, "cos")) lf = .cos
        else if (std.mem.eql(u8, name, "tan")) lf = .tan
        else if (std.mem.eql(u8, name, "asin")) lf = .asin
        else if (std.mem.eql(u8, name, "acos")) lf = .acos
        else if (std.mem.eql(u8, name, "atan")) lf = .atan
        else if (std.mem.eql(u8, name, "atan2")) lf = .atan2
        else if (std.mem.eql(u8, name, "exp")) lf = .exp
        else if (std.mem.eql(u8, name, "log")) lf = .log
        else if (std.mem.eql(u8, name, "log10")) lf = .log10
        else if (std.mem.eql(u8, name, "pow")) lf = .pow
        else if (std.mem.eql(u8, name, "fmod")) lf = .fmod
        else if (std.mem.eql(u8, name, "fopen")) lf = .fopen
        else if (std.mem.eql(u8, name, "fclose")) lf = .fclose
        else if (std.mem.eql(u8, name, "fgetc")) lf = .fgetc
        else if (std.mem.eql(u8, name, "fputc")) lf = .fputc
        else if (std.mem.eql(u8, name, "ftell")) lf = .ftell
        else if (std.mem.eql(u8, name, "fseek")) lf = .fseek
        else if (std.mem.eql(u8, name, "remove")) lf = .remove
        else if (std.mem.eql(u8, name, "qsort")) lf = .qsort
        else if (std.mem.eql(u8, name, "bsearch")) lf = .bsearch
        else if (std.mem.eql(u8, name, "atexit")) lf = .atexit
        else if (std.mem.eql(u8, name, "sscanf")) lf = .sscanf
        else return null;

        return self.lowerLibCall(n, lf);
    }

    fn lowerDivCall(self: *Lower, n: *const Node, name: []const u8) ?u32 {
        var cnt: u8 = 0;
        var it = n.a;
        while (it != NO_NODE) : (it = self.ast.nodes[it].next) cnt += 1;
        if (cnt != 2) {
            self.fail(n.line, "{s} expects 2 integer arguments", .{name});
            return null;
        }
        var sid: u16 = 0;
        const tname = if (std.mem.eql(u8, name, "div")) "div_t" else "ldiv_t";
        var ti: u32 = 0;
        outer: while (ti < self.ntus) : (ti += 1) {
            const ast = self.tus[ti].ast;
            const src = self.tus[ti].src;
            var k: u32 = 0;
            while (k < ast.ntypedefs) : (k += 1) {
                const td = ast.typedefs[k];
                if (td.struct_id != 0 and std.mem.eql(u8, src[td.name.off .. td.name.off + td.name.len], tname)) {
                    sid = td.struct_id;
                    break :outer;
                }
            }
        }
        if (sid == 0) {
            self.fail(n.line, "{s} requires <stdlib.h> div_t/ldiv_t typedef", .{name});
            return null;
        }
        const a1n = n.a;
        const a2n = self.ast.nodes[a1n].next;
        const v1 = self.genValue(a1n);
        if (self.failed) return null;
        const a = self.castTo(v1, self.val_cty[v1], INT);
        const v2 = self.genValue(a2n);
        if (self.failed) return null;
        const b = self.castTo(v2, self.val_cty[v2], INT);
        const q = self.emitValT(.{ .op = .sdiv, .a = a, .b = b, .src_ty = .i32 }, .i32, INT);
        const r = self.emitValT(.{ .op = .srem, .a = a, .b = b, .src_ty = .i32 }, .i32, INT);
        if (self.failed) return null;
        const addr = self.allocMem(8);
        self.emitVoid(.{ .op = .store, .ty = .i32, .a = addr, .b = q });
        const addr2 = self.emitAddrOffset(addr, 4, self.ptrCty(INT));
        self.emitVoid(.{ .op = .store, .ty = .i32, .a = addr2, .b = r });
        self.val_cty[addr] = .{ .bits = 32, .signed = true, .struct_id = sid };
        return addr;
    }

    fn lowerLibCall(self: *Lower, n: *const Node, lf: ir.LibFn) ?u32 {
        var kinds: [6]LibKind = .{ .str, .str, .str, .str, .str, .str };
        var want_n: u8 = 0;
        switch (lf) {
            .free => { want_n = 1; kinds[0] = .str; },
            .abs => { want_n = 1; kinds[0] = .int_; },
            .malloc => { want_n = 1; kinds[0] = .size; },
            .strcmp, .strcpy, .strcat, .strpbrk, .strstr, .strtok, .strspn, .strcspn => { want_n = 2; },
            .strrchr, .strchr => { want_n = 2; kinds[1] = .int_; },
            .strncat, .strncmp, .strncpy, .memcpy, .memmove, .memcmp => { want_n = 3; kinds[2] = .size; },
            .memchr, .memset => { want_n = 3; kinds[1] = .int_; kinds[2] = .size; },
            .calloc => { want_n = 2; kinds[0] = .size; kinds[1] = .size; },
            .realloc => { want_n = 2; kinds[0] = .str; kinds[1] = .size; },
            .strtol, .strtoul => { want_n = 3; kinds[2] = .int_; },
            .rand => want_n = 0,
            .srand, .exit => { want_n = 1; kinds[0] = .int_; },
            .sin, .cos, .tan, .asin, .acos, .atan, .exp, .log, .log10 => { want_n = 1; kinds[0] = .float_; },
            .atan2, .pow, .fmod => { want_n = 2; kinds[0] = .float_; kinds[1] = .float_; },
            .fopen => { want_n = 2; },
            .fclose, .fgetc, .ftell, .remove => { want_n = 1; },
            .fputc => { want_n = 2; kinds[0] = .int_; },
            .fseek => { want_n = 3; kinds[1] = .int_; kinds[2] = .int_; },
            .qsort => { want_n = 4; kinds[1] = .size; kinds[2] = .size; kinds[3] = .anyptr; },
            .bsearch => { want_n = 5; kinds[2] = .size; kinds[3] = .size; kinds[4] = .anyptr; },
            .atexit => { want_n = 1; kinds[0] = .anyptr; },
            .sscanf => {
                want_n = 0; // variable count checked below
            },
            else => {},
        }
        if (lf == .strlen or lf == .atoi) {
            want_n = 1;
            kinds[0] = .str;
        }

        var count: u8 = 0;
        var it = n.a;
        while (it != NO_NODE) : (it = self.ast.nodes[it].next) count += 1;
        if (lf == .sscanf) {
            if (count < 2 or count > 5) {
                self.fail(n.line, "sscanf supports 1 to 3 output arguments", .{});
                return null;
            }
            want_n = count;
        } else if (count != want_n) {
            self.fail(n.line, "library function expects {d} arguments, got {d}", .{ want_n, count });
            return null;
        }
        const void_ptr = self.ptrCty(.{ .bits = 0, .signed = false });
        var args: [ir.MAX_ARGS]u32 = @splat(ir.NO_VAL);
        var ptypes: [ir.MAX_ARGS]ir.Type = @splat(.i32);
        var k: u8 = 0;
        var arg_node = n.a;
        while (arg_node != NO_NODE) : (arg_node = self.ast.nodes[arg_node].next) {
            switch (kinds[k]) {
                .float_ => {
                    const v = self.genExpr(arg_node);
                    if (self.failed or v == ir.NO_VAL) {
                        if (!self.failed) self.fail(n.line, "invalid math argument to library function", .{});
                        return ir.NO_VAL;
                    }
                    const t = self.val_cty[v];
                    if (t.ptr or t.struct_id != 0) {
                        self.fail(n.line, "math argument must be arithmetic", .{});
                        return ir.NO_VAL;
                    }
                    const cv = self.castTo(v, t, F64);
                    if (self.failed) return ir.NO_VAL;
                    args[k] = cv;
                    ptypes[k] = .f64;
                },
                .anyptr => {
                    const av = self.genExpr(arg_node);
                    if (self.failed or av == ir.NO_VAL) {
                        if (!self.failed) self.fail(n.line, "invalid function pointer argument", .{});
                        return ir.NO_VAL;
                    }
                    args[k] = av;
                    ptypes[k] = .ptr;
                },
                .str => {
                    const pv = self.genPtrExpr(arg_node, void_ptr, n.line, "library pointer argument");
                    if (self.failed) return ir.NO_VAL;
                    args[k] = pv;
                    ptypes[k] = .ptr;
                },
                .size => {
                    const v = self.genExpr(arg_node);
                    if (self.failed or v == ir.NO_VAL) {
                        if (!self.failed) self.fail(n.line, "invalid size argument to library function", .{});
                        return ir.NO_VAL;
                    }
                    const cv = self.castTo(v, self.val_cty[v], sizeTCty());
                    if (self.failed) return ir.NO_VAL;
                    args[k] = cv;
                    ptypes[k] = sizeTIr();
                },
                .int_ => {
                    const v = self.genExpr(arg_node);
                    if (self.failed or v == ir.NO_VAL) {
                        if (!self.failed) self.fail(n.line, "invalid int argument to library function", .{});
                        return ir.NO_VAL;
                    }
                    const cv = self.castTo(v, self.val_cty[v], INT);
                    if (self.failed) return ir.NO_VAL;
                    args[k] = cv;
                    ptypes[k] = .i32;
                },
            }
            k += 1;
        }

        const inst = ir.Inst{
            .op = .libcall,
            .imm = @intFromEnum(lf),
            .args = args,
            .nargs = want_n,
            .param_types = ptypes,
        };
        if (lf == .free or lf == .srand or lf == .exit) {
            self.emitVoid(inst);
            return ir.NO_VAL;
        }
        var rcty: CTy = INT;
        var irty: ir.Type = .i32;
        switch (lf) {
            .fopen => {
                rcty = void_ptr;
                irty = .ptr;
            },
            .qsort, .fclose, .fgetc, .fputc, .ftell, .fseek, .remove, .sscanf, .atexit => {
                rcty = INT;
                irty = .i32;
            },
            .bsearch => {
                rcty = void_ptr;
                irty = .ptr;
            },
            .strlen => {
                rcty = sizeTCty();
                irty = sizeTIr();
            },
            .strcpy, .strncpy, .strcat, .strchr, .strncat, .strrchr, .strpbrk, .strstr, .strtok => {
                rcty = self.ptrCty(.{ .bits = 8, .signed = true });
                irty = .ptr;
            },
            .strspn, .strcspn => {
                rcty = sizeTCty();
                irty = sizeTIr();
            },
            .strtoul => {
                rcty = CTy{ .bits = 32, .signed = false };
                irty = .i32;
            },
            .sin, .cos, .tan, .asin, .acos, .atan, .atan2, .exp, .log, .log10, .pow, .fmod => {
                rcty = F64;
                irty = .f64;
            },
            .memchr, .memcpy, .memmove, .memset, .malloc, .calloc, .realloc => {
                rcty = void_ptr;
                irty = .ptr;
            },
            else => {},
        }
        return self.emitValT(inst, irty, rcty);
    }

    fn ctK(self: *Lower, imm: i64) u32 {
        return self.emitValT(.{ .op = .iconst, .imm = imm }, .i32, INT);
    }
    fn ctRel(self: *Lower, cv: u32, op: ir.Op, imm: i64) u32 {
        const b = self.ctK(imm);
        const cmp = self.emitValT(.{ .op = op, .a = cv, .b = b, .src_ty = .i32 }, .i1, BOOL);
        return self.emitValT(.{ .op = .zext, .a = cmp }, .i32, INT);
    }
    fn ctBin(self: *Lower, cv_a: u32, cv_b: u32, op: ir.Op) u32 {
        return self.emitValT(.{ .op = op, .a = cv_a, .b = cv_b, .src_ty = .i32 }, .i32, INT);
    }
    fn ctRange(self: *Lower, cv: u32, lo: i64, hi: i64) u32 {
        return self.ctBin(self.ctRel(cv, .sge, lo), self.ctRel(cv, .sle, hi), .b_and);
    }
    fn ctIsDigit(self: *Lower, cv: u32) u32 {
        return self.ctRange(cv, '0', '9');
    }
    fn ctIsUpper(self: *Lower, cv: u32) u32 {
        return self.ctRange(cv, 'A', 'Z');
    }
    fn ctIsLower(self: *Lower, cv: u32) u32 {
        return self.ctRange(cv, 'a', 'z');
    }
    fn ctIsAlpha(self: *Lower, cv: u32) u32 {
        return self.ctBin(self.ctIsUpper(cv), self.ctIsLower(cv), .b_or);
    }

    fn lowerCtype(self: *Lower, n: *const Node, which: u8) ?u32 {
        if (n.a == NO_NODE or self.ast.nodes[n.a].next != NO_NODE) {
            self.fail(n.line, "ctype function expects exactly 1 argument", .{});
            return null;
        }
        const v = self.genValue(n.a);
        if (self.failed or v == ir.NO_VAL) {
            if (!self.failed) self.fail(n.line, "ctype argument must be an integer", .{});
            return null;
        }
        const cv = self.castTo(v, self.val_cty[v], INT);
        if (self.failed) return null;
        return switch (which) {
            0 => self.ctIsDigit(cv),
            1 => self.ctIsAlpha(cv),
            2 => self.ctBin(self.ctIsAlpha(cv), self.ctIsDigit(cv), .b_or),
            3 => self.ctIsUpper(cv),
            4 => self.ctIsLower(cv),
            5 => blk: {
                var r = self.ctRel(cv, .eq, ' ');
                const codes = [_]i64{ '\t', '\n', 11, 12, '\r' };
                for (codes) |ch| r = self.ctBin(r, self.ctRel(cv, .eq, ch), .b_or);
                break :blk r;
            },
            6 => self.ctBin(self.ctIsDigit(cv), self.ctBin(self.ctRange(cv, 'A', 'F'), self.ctRange(cv, 'a', 'f'), .b_or), .b_or),
            7 => blk: {
                // toupper: subtract 32 if lowercase (0/1 int flag * 32)
                const d = self.ctBin(self.ctIsLower(cv), self.ctK(32), .mul);
                break :blk self.ctBin(cv, d, .sub);
            },
            9 => self.ctBin(self.ctRange(cv, 0, 31), self.ctRel(cv, .eq, 127), .b_or),
            10 => self.ctRange(cv, 33, 126),
            11 => self.ctRange(cv, 32, 126),
            12 => self.ctBin(self.ctRange(cv, 33, 126), self.ctBin(self.ctK(1), self.ctBin(self.ctIsAlpha(cv), self.ctIsDigit(cv), .b_or), .sub), .b_and),
            else => blk: {
                // tolower
                const d = self.ctBin(self.ctIsUpper(cv), self.ctK(32), .mul);
                break :blk self.ctBin(cv, d, .add);
            },
        };
    }

    fn builtinRetCty(self: *Lower, name: []const u8) ?CTy {
        const eq = std.mem.eql;
        if (eq(u8, name, "printf") or eq(u8, name, "sprintf") or eq(u8, name, "puts") or eq(u8, name, "putchar") or
            eq(u8, name, "abs") or eq(u8, name, "atoi") or eq(u8, name, "atol") or eq(u8, name, "strcmp") or
            eq(u8, name, "strncmp") or eq(u8, name, "memcmp") or eq(u8, name, "strtol") or
            eq(u8, name, "isdigit") or eq(u8, name, "isalpha") or eq(u8, name, "isalnum") or eq(u8, name, "isupper") or
            eq(u8, name, "islower") or eq(u8, name, "isspace") or eq(u8, name, "isxdigit") or
            eq(u8, name, "iscntrl") or eq(u8, name, "isgraph") or eq(u8, name, "isprint") or eq(u8, name, "ispunct") or
            eq(u8, name, "toupper") or eq(u8, name, "tolower")) return INT;
        if (eq(u8, name, "labs")) return INT;
        if (eq(u8, name, "strtoul")) return .{ .bits = 32, .signed = false };
        if (eq(u8, name, "fopen") or eq(u8, name, "bsearch")) return self.ptrCty(.{ .bits = 0, .signed = false });
        if (eq(u8, name, "fclose") or eq(u8, name, "fgetc") or eq(u8, name, "fputc") or eq(u8, name, "ftell") or
            eq(u8, name, "fseek") or eq(u8, name, "remove") or eq(u8, name, "sscanf") or eq(u8, name, "atexit")) return INT;
        if (eq(u8, name, "strlen") or eq(u8, name, "strspn") or eq(u8, name, "strcspn")) return .{ .bits = 64, .signed = false };
        if (eq(u8, name, "strcpy") or eq(u8, name, "strncpy") or eq(u8, name, "strcat") or eq(u8, name, "strncat") or
            eq(u8, name, "strchr") or eq(u8, name, "strrchr") or eq(u8, name, "strpbrk") or eq(u8, name, "strstr") or
            eq(u8, name, "strtok")) return self.ptrCty(.{ .bits = 8, .signed = true });
        if (eq(u8, name, "memcpy") or eq(u8, name, "memmove") or eq(u8, name, "memset") or eq(u8, name, "memchr") or
            eq(u8, name, "malloc") or eq(u8, name, "calloc") or eq(u8, name, "realloc")) return self.ptrCty(.{ .bits = 0, .signed = false });
        if (eq(u8, name, "sqrt") or eq(u8, name, "fabs") or eq(u8, name, "floor") or eq(u8, name, "ceil") or
            eq(u8, name, "sin") or eq(u8, name, "cos") or eq(u8, name, "tan") or eq(u8, name, "asin") or
            eq(u8, name, "acos") or eq(u8, name, "atan") or eq(u8, name, "atan2") or eq(u8, name, "exp") or
            eq(u8, name, "log") or eq(u8, name, "log10") or eq(u8, name, "pow") or eq(u8, name, "fmod")) return F64;
        return null;
    }

    fn lowerMath1(self: *Lower, n: *const Node, op: ir.Op) u32 {
        const first = n.a;
        if (first == NO_NODE or self.ast.nodes[first].next != NO_NODE) {
            self.fail(n.line, "math builtin expects exactly 1 argument", .{});
            return ir.NO_VAL;
        }
        const v = self.genExpr(first);
        if (self.failed or v == ir.NO_VAL) {
            if (!self.failed) self.fail(n.line, "math builtin argument cannot be void", .{});
            return ir.NO_VAL;
        }
        const t = self.val_cty[v];
        if (t.ptr or t.struct_id != 0) {
            self.fail(n.line, "math builtin requires an arithmetic argument", .{});
            return ir.NO_VAL;
        }
        const cv = self.castTo(v, t, F64);
        if (self.failed) return ir.NO_VAL;
        return self.emitValT(.{ .op = op, .a = cv, .src_ty = .f64 }, .f64, F64);
    }

    fn lowerSprintf(self: *Lower, n: *const Node) u32 {
        const first = n.a;
        if (first == NO_NODE) {
            self.fail(n.line, "sprintf expects a destination buffer and a format string", .{});
            return ir.NO_VAL;
        }
        const second = self.ast.nodes[first].next;
        if (second == NO_NODE) {
            self.fail(n.line, "sprintf expects a format string", .{});
            return ir.NO_VAL;
        }
        const destv = self.genExpr(first);
        if (self.failed) return ir.NO_VAL;
        if (destv == ir.NO_VAL or !self.val_cty[destv].ptr) {
            self.fail(n.line, "sprintf destination must be a char pointer", .{});
            return ir.NO_VAL;
        }
        const fmtv = self.genExpr(second);
        if (self.failed) return ir.NO_VAL;
        if (fmtv == ir.NO_VAL or !self.val_cty[fmtv].ptr) {
            self.fail(n.line, "sprintf format must be a char pointer", .{});
            return ir.NO_VAL;
        }
        var vals: [ir.MAX_ARGS]u32 = @splat(ir.NO_VAL);
        var nvals: u8 = 0;
        var mask: i64 = 0;
        var arg_node = self.ast.nodes[second].next;
        while (arg_node != NO_NODE) {
            if (nvals >= 24) {
                self.fail(n.line, "sprintf supports at most 24 values", .{});
                return ir.NO_VAL;
            }
            const v = self.genExpr(arg_node);
            if (self.failed or v == ir.NO_VAL) {
                if (!self.failed) self.fail(n.line, "void value passed to sprintf", .{});
                return ir.NO_VAL;
            }
            const t = self.val_cty[v];
            var vv = v;
            var kind: i64 = 0;
            if (t.ptr) {
                kind = 1;
            } else if (t.float_) {
                if (t.bits == 32) {
                    vv = self.castTo(v, t, F64);
                    if (self.failed) return ir.NO_VAL;
                }
                kind = 2;
            } else if (t.bits == 64) {
                kind = 1;
            }
            mask |= kind << @intCast(2 * nvals);
            vals[nvals] = vv;
            nvals += 1;
            arg_node = self.ast.nodes[arg_node].next;
        }
        return self.emitValT(.{
            .op = .sprintf,
            .a = destv,
            .b = fmtv,
            .args = vals,
            .nargs = nvals,
            .imm = mask,
        }, .i32, INT);
    }

    fn lowerPrintf(self: *Lower, n: *const Node) u32 {
        const first = n.a;
        if (first == NO_NODE) {
            self.fail(n.line, "printf expects a format string", .{});
            return ir.NO_VAL;
        }
        const fmtv = self.genExpr(first);
        if (self.failed) return ir.NO_VAL;
        if (fmtv == ir.NO_VAL or !self.val_cty[fmtv].ptr) {
            self.fail(n.line, "printf format must be a char pointer", .{});
            return ir.NO_VAL;
        }
        var vals: [ir.MAX_ARGS]u32 = @splat(ir.NO_VAL);
        var nvals: u8 = 0;
        var mask: i64 = 0;
        var arg_node = self.ast.nodes[first].next;
        while (arg_node != NO_NODE) {
            if (nvals >= 24) {
                self.fail(n.line, "printf supports at most 24 values", .{});
                return ir.NO_VAL;
            }
            const v = self.genExpr(arg_node);
            if (self.failed) return ir.NO_VAL;
            if (v == ir.NO_VAL) {
                self.fail(n.line, "void value passed to printf", .{});
                return ir.NO_VAL;
            }
            const t = self.val_cty[v];
            var vv = v;
            var kind: i64 = 0;
            if (t.ptr) {
                kind = 1;
            } else if (t.float_) {
                if (t.bits == 32) {
                    vv = self.castTo(v, t, F64);
                    if (self.failed) return ir.NO_VAL;
                }
                kind = 2;
            } else if (t.bits == 64) {
                kind = 1;
            }
            mask |= kind << @intCast(2 * nvals);
            vals[nvals] = vv;
            nvals += 1;
            arg_node = self.ast.nodes[arg_node].next;
        }
        return self.emitValT(.{
            .op = .printf,
            .a = fmtv,
            .args = vals,
            .nargs = nvals,
            .imm = mask,
        }, .i32, INT);
    }

    // ---- compile-time constants -------------------------------------------

    fn putGlobFloat(self: *Lower, off: u32, bits: u16, v: f64) void {
        if (bits == 32) {
            const u: u32 = @bitCast(@as(f32, @floatCast(v)));
            self.putGlobN(off, 4, @as(i64, u));
        } else {
            self.putGlobN(off, 8, @bitCast(v));
        }
    }

    fn isIntConstExpr(self: *Lower, node: u32) bool {
        const n = &self.ast.nodes[node];
        return switch (n.kind) {
            .num => true,
            .fnum, .str_lit => false,
            .unary => blk: {
                const op: astm.UnOp = @enumFromInt(n.val);
                if (op != .neg and op != .bnot and op != .not) break :blk false;
                break :blk self.isIntConstExpr(n.a);
            },
            .cast => !n.is_ptr and !n.ty_float and self.isIntConstExpr(n.a),
            .binary => blk: {
                const op: astm.BinOp = @enumFromInt(n.val);
                if (op == .land or op == .lor) break :blk false;
                break :blk self.isIntConstExpr(n.a) and self.isIntConstExpr(n.b);
            },
            else => false,
        };
    }

    fn convConst(_: *Lower, v: i64, from: CTy, to: CTy) i64 {
        if (to.bits < 32) {
            const mask: u64 = (@as(u64, 1) << @intCast(to.bits)) - 1;
            const raw: u64 = @as(u64, @bitCast(v)) & mask;
            if (to.signed) {
                const sh: u6 = @intCast(64 - to.bits);
                return @as(i64, @bitCast(raw << sh)) >> sh;
            }
            return @as(i64, @intCast(raw));
        }
        if (to.bits == 32) return c32v(v);
        // 64-bit target
        if (from.bits == 1) return v & 1;
        if (from.bits >= 64) return v;
        const fbits: u16 = from.bits;
        const mask: u64 = (@as(u64, 1) << @intCast(fbits)) - 1;
        const raw: u64 = @as(u64, @bitCast(v)) & mask;
        if (from.signed) {
            const sh: u6 = @intCast(64 - fbits);
            return @as(i64, @bitCast(raw << sh)) >> sh;
        }
        return @bitCast(raw);
    }

    fn constEvalInt(self: *Lower, node: u32, out: *i64, out_ty: *CTy) bool {
        if (node == NO_NODE or node >= self.ast.nnodes) return false;
        const n = &self.ast.nodes[node];
        switch (n.kind) {
            .num => {
                const ty = CTy{ .bits = if (n.ty_bits >= 64) 64 else 32, .signed = !n.ty_unsigned };
                out.* = if (ty.bits >= 64) n.ival else c32v(n.ival);
                out_ty.* = ty;
                return true;
            },
            .unary => {
                var av: i64 = 0;
                var at: CTy = INT;
                if (!self.constEvalInt(n.a, &av, &at)) return false;
                if (at.ptr or at.float_) return false;
                const op: astm.UnOp = @enumFromInt(n.val);
                const pt = self.promoteType(at);
                const cv = self.convConst(av, at, pt);
                switch (op) {
                    .neg => {
                        out.* = if (pt.bits >= 64) (0 -% cv) else c32v(0 -% cv);
                        out_ty.* = pt;
                        return true;
                    },
                    .bnot => {
                        out.* = if (pt.bits >= 64) ~cv else c32v(~cv);
                        out_ty.* = pt;
                        return true;
                    },
                    .not => {
                        out.* = if (cv == 0) 1 else 0;
                        out_ty.* = INT;
                        return true;
                    },
                    else => return false,
                }
            },
            .binary => {
                const op: astm.BinOp = @enumFromInt(n.val);
                if (op == .land or op == .lor) {
                    var av: i64 = 0;
                    var at: CTy = INT;
                    if (!self.constEvalInt(n.a, &av, &at)) return false;
                    if (at.ptr or at.float_) return false;
                    const atruth = av != 0;
                    var bv: i64 = 0;
                    var bt: CTy = INT;
                    if (!self.constEvalInt(n.b, &bv, &bt)) return false;
                    if (bt.ptr or bt.float_) return false;
                    const btruth = bv != 0;
                    out.* = if (op == .land) @intFromBool(atruth and btruth) else @intFromBool(atruth or btruth);
                    out_ty.* = INT;
                    return true;
                }
                var av: i64 = 0;
                var bv: i64 = 0;
                var at: CTy = INT;
                var bt: CTy = INT;
                if (!self.constEvalInt(n.a, &av, &at)) return false;
                if (!self.constEvalInt(n.b, &bv, &bt)) return false;
                if (at.ptr or bt.ptr or at.float_ or bt.float_) return false;
                if (op == .shl or op == .shr) {
                    const lt = self.promoteType(at);
                    const rt = self.promoteType(bt);
                    const ac = self.convConst(av, at, lt);
                    const bc = self.convConst(bv, bt, rt);
                    if (lt.bits >= 64) {
                        const sh: u6 = @intCast(@as(u64, @bitCast(bc)) & 63);
                        const raw: u64 = @bitCast(ac);
                        out.* = switch (op) {
                            .shl => @bitCast(raw << sh),
                            .shr => if (lt.signed) ac >> sh else @bitCast(raw >> sh),
                            else => unreachable,
                        };
                    } else {
                        const sh32: u5 = @intCast(@as(u32, @truncate(@as(u64, @bitCast(bc)))) & 31);
                        const au: u32 = @truncate(@as(u64, @bitCast(ac)));
                        const ai: i32 = @bitCast(au);
                        out.* = switch (op) {
                            .shl => c32v(@as(i64, @as(i32, @bitCast(au << sh32)))),
                            .shr => c32v(if (lt.signed) @as(i64, ai >> sh32) else @as(i64, @as(i32, @bitCast(au >> sh32)))),
                            else => unreachable,
                        };
                    }
                    out_ty.* = lt;
                    return true;
                }
                const rule = self.usualArith(at, bt);
                if (rule.float_) return false;
                const ac = self.convConst(av, at, rule);
                const bc = self.convConst(bv, bt, rule);
                const is_cmp = switch (op) {
                    .eq, .ne, .lt, .le, .gt, .ge => true,
                    else => false,
                };
                if (is_cmp) {
                    var cond: bool = undefined;
                    if (rule.bits >= 64) {
                        const au: u64 = @bitCast(ac);
                        const bu: u64 = @bitCast(bc);
                        cond = switch (op) {
                            .eq => ac == bc,
                            .ne => ac != bc,
                            .lt => if (rule.signed) ac < bc else au < bu,
                            .le => if (rule.signed) ac <= bc else au <= bu,
                            .gt => if (rule.signed) ac > bc else au > bu,
                            .ge => if (rule.signed) ac >= bc else au >= bu,
                            else => unreachable,
                        };
                    } else {
                        const ai: i32 = @truncate(ac);
                        const bi: i32 = @truncate(bc);
                        const au: u32 = @bitCast(ai);
                        const bu: u32 = @bitCast(bi);
                        cond = switch (op) {
                            .eq => ai == bi,
                            .ne => ai != bi,
                            .lt => if (rule.signed) ai < bi else au < bu,
                            .le => if (rule.signed) ai <= bi else au <= bu,
                            .gt => if (rule.signed) ai > bi else au > bu,
                            .ge => if (rule.signed) ai >= bi else au >= bu,
                            else => unreachable,
                        };
                    }
                    out.* = @intFromBool(cond);
                    out_ty.* = INT;
                    return true;
                }
                if (rule.bits >= 64) {
                    const au: u64 = @bitCast(ac);
                    const bu: u64 = @bitCast(bc);
                    const r: i64 = switch (op) {
                        .add => ac +% bc,
                        .sub => ac -% bc,
                        .mul => ac *% bc,
                        .band => @bitCast(au & bu),
                        .bor => @bitCast(au | bu),
                        .bxor => @bitCast(au ^ bu),
                        .div => blk: {
                            if (bc == 0) return false;
                            if (!rule.signed) break :blk @bitCast(au / bu);
                            if (ac == std.math.minInt(i64) and bc == -1) return false;
                            break :blk @divTrunc(ac, bc);
                        },
                        .rem => blk: {
                            if (bc == 0) return false;
                            if (!rule.signed) break :blk @bitCast(au % bu);
                            if (ac == std.math.minInt(i64) and bc == -1) return false;
                            break :blk @rem(ac, bc);
                        },
                        else => unreachable,
                    };
                    out.* = r;
                    out_ty.* = rule;
                    return true;
                }
                const ai: i32 = @truncate(ac);
                const bi: i32 = @truncate(bc);
                const au: u32 = @bitCast(ai);
                const bu: u32 = @bitCast(bi);
                const r: i32 = switch (op) {
                    .add => ai +% bi,
                    .sub => ai -% bi,
                    .mul => ai *% bi,
                    .band => @bitCast(au & bu),
                    .bor => @bitCast(au | bu),
                    .bxor => @bitCast(au ^ bu),
                    .div => blk: {
                        if (bi == 0) return false;
                        if (!rule.signed) break :blk @bitCast(au / bu);
                        if (ai == std.math.minInt(i32) and bi == -1) return false;
                        break :blk @divTrunc(ai, bi);
                    },
                    .rem => blk: {
                        if (bi == 0) return false;
                        if (!rule.signed) break :blk @bitCast(au % bu);
                        if (ai == std.math.minInt(i32) and bi == -1) return false;
                        break :blk @rem(ai, bi);
                    },
                    else => unreachable,
                };
                out.* = @as(i64, r);
                out_ty.* = rule;
                return true;
            },
            .comma => return self.constEvalInt(n.b, out, out_ty),
            .sizeof_expr => {
                const t = self.exprCTy(n.a) orelse return false;
                if (t.bits == 0 and !t.ptr and !t.fptr and t.arr_ndims == 0 and t.struct_id == 0) return false;
                out.* = @intCast(self.ctySize(t));
                out_ty.* = INT;
                return true;
            },
            .cast => {
                if (n.is_ptr or n.fptr) return false;
                const base = ctyOfT(n.ty_bits, n.ty_unsigned, n.ty_float, n.struct_id);
                if (base.float_ or base.bits == 0 or base.struct_id != 0) return false;
                var av: i64 = 0;
                var at: CTy = INT;
                if (!self.constEvalInt(n.a, &av, &at)) return false;
                if (at.ptr or at.float_) return false;
                out.* = self.convConst(av, at, base);
                out_ty.* = if (base.bits < 32) INT else CTy{ .bits = base.bits, .signed = base.signed };
                return true;
            },
            else => return false,
        }
    }

    fn constEvalF(self: *Lower, node: u32, out: *f64) bool {
        const n = &self.ast.nodes[node];
        switch (n.kind) {
            .fnum => {
                out.* = self.ast.fvals[@intCast(n.val)];
                return true;
            },
            .num => {
                if (n.ty_unsigned and n.ty_bits >= 64) {
                    out.* = @floatFromInt(@as(u64, @bitCast(n.ival)));
                } else {
                    out.* = @floatFromInt(n.ival);
                }
                return true;
            },
            .unary => {
                const op: astm.UnOp = @enumFromInt(n.val);
                if (op == .neg) {
                    if (self.isIntConstExpr(node)) {
                        var iv: i64 = 0;
                        var ict: CTy = INT;
                        if (self.constEvalInt(node, &iv, &ict)) {
                            out.* = constToF64(iv, ict);
                            return true;
                        }
                    }
                    var v: f64 = 0;
                    if (!self.constEvalF(n.a, &v)) return false;
                    out.* = -v;
                    return true;
                }
                return false;
            },
            .cast => {
                if (n.is_ptr or n.fptr) return false;
                if (n.ty_float) {
                    var fv: f64 = 0;
                    var iv: i64 = 0;
                    var ict: CTy = INT;
                    if (self.isIntConstExpr(n.a) and self.constEvalInt(n.a, &iv, &ict)) {
                        fv = constToF64(iv, ict);
                    } else if (!self.constEvalF(n.a, &fv)) {
                        return false;
                    }
                    out.* = if (n.ty_bits == 32) @as(f64, @as(f32, @floatCast(fv))) else fv;
                    return true;
                }
                return false;
            },
            .binary => {
                const op: astm.BinOp = @enumFromInt(n.val);
                if (self.isIntConstExpr(n.a) and self.isIntConstExpr(n.b)) {
                    var iv: i64 = 0;
                    var ict: CTy = INT;
                    if (!self.constEvalInt(node, &iv, &ict)) return false;
                    out.* = constToF64(iv, ict);
                    return true;
                }
                var a: f64 = 0;
                var b: f64 = 0;
                if (!self.constEvalF(n.a, &a)) return false;
                if (!self.constEvalF(n.b, &b)) return false;
                out.* = switch (op) {
                    .add => a + b,
                    .sub => a - b,
                    .mul => a * b,
                    .div => blk: {
                        if (b == 0) return false;
                        break :blk a / b;
                    },
                    else => return false,
                };
                return true;
            },
            else => return false,
        }
    }

    fn constEval(self: *Lower, node: u32, out: *i32) bool {
        var v: i64 = 0;
        var cty: CTy = INT;
        if (!self.constEvalInt(node, &v, &cty)) return false;
        out.* = @truncate(v);
        return true;
    }

    // ---- statements -------------------------------------------------------

    fn lowerStmt(self: *Lower, node: u32) void {
        if (self.failed or node == NO_NODE or node == astm.NO_NODE) return;
        const n = &self.ast.nodes[node];
        self.stmt_line = n.line;
        // `__builtin_unreachable();` ends the block: nothing after it can run.
        if (n.kind == .call) {
            const nm = self.src[n.name_off .. n.name_off + n.name_len];
            if (std.mem.eql(u8, nm, "__builtin_unreachable")) {
                if (!self.terminated(self.cur_blk)) self.emitVoid(.{ .op = .unreach });
                return;
            }
        }
        switch (n.kind) {
            .block => {
                const mark = self.nsyms;
                var s = n.a;
                while (s != NO_NODE) : (s = self.ast.nodes[s].next) {
                    if (self.failed) break;
                    if (self.terminated(self.cur_blk)) {
                        const dead = self.newBlock();
                        self.cur_blk = dead;
                    }
                    self.lowerStmt(s);
                }
                self.nsyms = mark;
            },
            .decl_group => {
                var s = n.a;
                while (s != NO_NODE) : (s = self.ast.nodes[s].next) {
                    if (self.failed) break;
                    self.lowerStmt(s);
                }
            },
            .decl => {
                const name = self.src[n.name_off .. n.name_off + n.name_len];
                const base = self.makeCtyDims(n.ty_bits, n.ty_unsigned, n.ty_float, n.struct_id, n.is_ptr, n.ptr_depth, n.fptr, n.sig, n.arr_dims, n.arr_ndims, n.ptr_to_arr);
                if (n.is_extern) {
                    if (n.b != NO_NODE) {
                        self.fail(n.line, "extern local variable cannot have an initializer", .{});
                        return;
                    }
                    var gs: Sym = undefined;
                    var ext = false;
                    if (self.findGlobalSym(name)) |g| {
                        gs = g;
                    } else if (self.findExtDecl(name)) |e| {
                        gs = e;
                        ext = true;
                    } else if (self.lib_mode or self.allow_undef) {
                        // `-c`/lib mode: the definition may live in another
                        // object, so declare it as an external symbol.
                        self.addExtSym(name, base, n.is_array, n.arr_dims, n.arr_ndims, self.cur_tu);
                        if (self.failed) return;
                        gs = self.extsyms[self.nextsyms - 1];
                        ext = true;
                    } else {
                        self.fail(n.line, "extern local variable '{s}' has no definition in the program", .{name});
                        return;
                    }
                    self.addSymArr(name, gs.ty, gs.is_array, gs.arr_dims, gs.arr_ndims, gs.addr);
                    if (self.nsyms > 0) {
                        self.syms[self.nsyms - 1].is_global = true;
                        self.syms[self.nsyms - 1].is_ext = ext;
                    }
                    return;
                }
                if (n.is_static) {
                    var bytes: u32 = 0;
                    var align_: u32 = 1;
                    if (n.is_array) {
                        bytes = self.ctySize(base);
                        align_ = self.ctyAlign(base);
                    } else if (base.ptr) {
                        bytes = tg.ptrBytes();
                        align_ = bytes;
                    } else if (base.struct_id != 0) {
                        bytes = self.ctySize(base);
                        align_ = self.ctyAlign(base);
                    } else {
                        bytes = self.ctySize(base);
                        align_ = bytes;
                    }
                    const off = self.globalAlloc(bytes, align_);
                    if (self.failed) return;
                    if (!self.prog.addGObj(off, bytes)) {
                        self.fail(n.line, "out of memory for global extents", .{});
                        return;
                    }
                    self.addSymArr(name, base, n.is_array, n.arr_dims, n.arr_ndims, off);
                    if (self.failed) return;
                    if (self.nsyms > 0) self.syms[self.nsyms - 1].is_global = true;
                    if (n.b != NO_NODE) {
                        if (!self.initGlobalAgg(off, base, n.b, n.line)) return;
                    }
                    return;
                }
                if (n.is_array) {
                    const esize: u32 = self.ctySize(base);
                    const ptr_ty = self.ptrCty(base);
                    const basev = self.allocMem(esize);
                    if (self.failed) return;
                    self.val_cty[basev] = ptr_ty;
                    self.addSymArr(name, base, true, n.arr_dims, n.arr_ndims, basev);
                    if (n.b != NO_NODE) {
                        self.lowerLocalInit(basev, base, n.b, n.line);
                    }
                } else if (base.ptr) {
                    const slot = self.allocVar();
                    if (self.failed) return;
                    self.addSym(name, base, false, slot);
                    if (n.b != NO_NODE) {
                        const v = self.genPtrExpr(n.b, base, n.line, "initializer");
                        if (self.failed) return;
                        self.emitVoid(.{ .op = .store, .ty = .ptr, .a = slot, .b = v });
                    }
                } else if (base.struct_id != 0) {
                    const sz = self.ast.structs[base.struct_id - 1].size;
                    const slot = self.allocMem(sz);
                    if (self.failed) return;
                    self.val_cty[slot] = self.ptrCty(base);
                    self.addSym(name, base, false, slot);
                    if (n.b != NO_NODE) {
                        self.lowerLocalInit(slot, base, n.b, n.line);
                    }
                } else {
                    const slot = self.allocVar();
                    if (self.failed) return;
                    self.addSym(name, base, false, slot);
                    if (n.b != NO_NODE) {
                        const v = self.genExpr(n.b);
                        if (self.failed) return;
                        const canon = self.castTo(v, self.val_cty[v], base);
                        if (self.failed) return;
                        self.emitVoid(.{ .op = .store, .ty = memIr(base), .a = slot, .b = canon });
                    }
                }
            },
            .ret => {
                const rc = self.fn_ret_cty[self.cur_fi];
                if (self.fn_.ret_void) {
                    if (n.a != NO_NODE) {
                        self.fail(n.line, "void function should not return a value", .{});
                        return;
                    }
                    self.emitVoid(.{ .op = .ret });
                } else {
                    if (n.a == NO_NODE) {
                        self.fail(n.line, "non-void function must return a value", .{});
                        return;
                    }
                    var canon: u32 = undefined;
                    if (rc.ptr) {
                        canon = self.genPtrExpr(n.a, rc, n.line, "return value");
                        if (self.failed) return;
                        self.emitVoid(.{ .op = .ret, .ty = valIr(rc), .a = canon });
                    } else if (rc.struct_id != 0) {
                        const sv = self.genStructValue(n.a, n.line) orelse return;
                        if (self.val_cty[sv].struct_id != rc.struct_id) {
                            self.fail(n.line, "incompatible struct return type", .{});
                            return;
                        }
                        const sz = self.ast.structs[rc.struct_id - 1].size;
                        self.emitVoid(.{ .op = .memcpy, .a = self.ret_slot_v, .b = sv, .imm = sz });
                        self.emitVoid(.{ .op = .ret, .ty = .ptr, .a = self.ret_slot_v });
                    } else {
                        const v = self.genExpr(n.a);
                        if (self.failed) return;
                        canon = self.castTo(v, self.val_cty[v], rc);
                        if (self.failed) {
                            self.fail(n.line, "incompatible return value type", .{});
                            return;
                        }
                        self.emitVoid(.{ .op = .ret, .ty = valIr(rc), .a = canon });
                    }
                }
            },
            .expr_stmt => {
                _ = self.genExpr(n.a);
            },
            .if_ => {
                const t_blk = self.newBlock();
                const f_blk = self.newBlock();
                const end_blk = self.newBlock();
                self.genCond(n.a, t_blk, f_blk);
                if (self.failed) return;

                self.cur_blk = t_blk;
                self.lowerStmt(n.b);
                if (self.failed) return;
                if (!self.terminated(self.cur_blk)) self.emitBr(end_blk);

                self.cur_blk = f_blk;
                if (n.c != NO_NODE) {
                    self.lowerStmt(n.c);
                    if (self.failed) return;
                }
                if (!self.terminated(self.cur_blk)) self.emitBr(end_blk);

                self.cur_blk = end_blk;
            },
            .while_ => {
                const cond_blk = self.newBlock();
                const body_blk = self.newBlock();
                const end_blk = self.newBlock();
                self.emitBr(cond_blk);

                self.cur_blk = cond_blk;
                self.genCond(n.a, body_blk, end_blk);
                if (self.failed) return;

                self.pushBreak(end_blk);
                self.pushCont(cond_blk);
                self.cur_blk = body_blk;
                self.lowerStmt(n.b);
                self.popBreak();
                self.popCont();
                if (self.failed) return;
                if (!self.terminated(self.cur_blk)) self.emitBr(cond_blk);

                self.cur_blk = end_blk;
            },
            .do_while => {
                const body_blk = self.newBlock();
                const cond_blk = self.newBlock();
                const end_blk = self.newBlock();
                self.emitBr(body_blk);

                self.pushBreak(end_blk);
                self.pushCont(cond_blk);
                self.cur_blk = body_blk;
                self.lowerStmt(n.b);
                self.popBreak();
                self.popCont();
                if (self.failed) return;
                if (!self.terminated(self.cur_blk)) self.emitBr(cond_blk);

                self.cur_blk = cond_blk;
                self.genCond(n.a, body_blk, end_blk);
                if (self.failed) return;
                self.cur_blk = end_blk;
            },
            .for_ => {
                const mark = self.nsyms;
                if (n.a != NO_NODE) {
                    const ik = self.ast.nodes[n.a].kind;
                    if (ik == .decl or ik == .decl_group) {
                        self.lowerStmt(n.a);
                    } else {
                        _ = self.genExpr(n.a);
                    }
                    if (self.failed) {
                        self.nsyms = mark;
                        return;
                    }
                }
                const cond_blk = self.newBlock();
                const body_blk = self.newBlock();
                const step_blk = self.newBlock();
                const end_blk = self.newBlock();
                self.emitBr(cond_blk);

                self.cur_blk = cond_blk;
                if (n.b != NO_NODE) {
                    self.genCond(n.b, body_blk, end_blk);
                } else {
                    self.emitBr(body_blk);
                }
                if (self.failed) {
                    self.nsyms = mark;
                    return;
                }

                self.pushBreak(end_blk);
                self.pushCont(step_blk);
                self.cur_blk = body_blk;
                self.lowerStmt(n.d);
                self.popBreak();
                self.popCont();
                if (self.failed) {
                    self.nsyms = mark;
                    return;
                }
                if (!self.terminated(self.cur_blk)) self.emitBr(step_blk);

                self.cur_blk = step_blk;
                if (n.c != NO_NODE) {
                    _ = self.genExpr(n.c);
                    if (self.failed) {
                        self.nsyms = mark;
                        return;
                    }
                }
                if (!self.terminated(self.cur_blk)) self.emitBr(cond_blk);

                self.nsyms = mark;
                self.cur_blk = end_blk;
            },
            .break_ => {
                if (self.break_n == 0) {
                    self.fail(n.line, "'break' outside loop or switch", .{});
                    return;
                }
                self.emitBr(self.break_stack[self.break_n - 1]);
            },
            .continue_ => {
                if (self.cont_n == 0) {
                    self.fail(n.line, "'continue' outside loop", .{});
                    return;
                }
                self.emitBr(self.cont_stack[self.cont_n - 1]);
            },
            .label => {
                const nm = self.src[n.name_off .. n.name_off + n.name_len];
                const blk = self.defineLabel(nm, n.line);
                if (self.failed) return;
                if (!self.terminated(self.cur_blk)) self.emitBr(blk);
                self.cur_blk = blk;
            },
            .goto_ => {
                const nm = self.src[n.name_off .. n.name_off + n.name_len];
                const blk = self.getLabelBlock(nm, n.line);
                if (self.failed) return;
                self.emitBr(blk);
            },
            .switch_ => self.lowerSwitch(n),
            else => {
                self.fail(n.line, "unsupported statement node", .{});
            },
        }
    }

    fn lowerSwitch(self: *Lower, n: *const Node) void {
        const MAX_CASES = 512;
        const MAX_STMTS = 1024;

        var stmts: [MAX_STMTS]u32 = @splat(NO_NODE);
        var nstmt: u32 = 0;
        const body = n.b;
        if (body == NO_NODE) {
            self.fail(n.line, "switch requires a body", .{});
            return;
        }
        const bn = &self.ast.nodes[body];
        if (bn.kind == .block) {
            var s = bn.a;
            while (s != NO_NODE) : (s = self.ast.nodes[s].next) {
                if (nstmt >= MAX_STMTS) {
                    self.fail(n.line, "switch body too large (limit {d} statements)", .{MAX_STMTS});
                    return;
                }
                stmts[nstmt] = s;
                nstmt += 1;
            }
        } else {
            stmts[0] = body;
            nstmt = 1;
        }

        var case_nodes: [MAX_CASES]u32 = @splat(NO_NODE);
        var case_vals: [MAX_CASES]i32 = @splat(0);
        var case_blks: [MAX_CASES]u32 = @splat(ir.NO_BLOCK);
        var ncases: u32 = 0;
        var default_node: u32 = NO_NODE;
        var default_blk: u32 = ir.NO_BLOCK;

        var si: u32 = 0;
        while (si < nstmt) : (si += 1) {
            const sn = &self.ast.nodes[stmts[si]];
            if (sn.kind == .case_label) {
                if (ncases >= MAX_CASES) {
                    self.fail(sn.line, "too many case labels (limit {d})", .{MAX_CASES});
                    return;
                }
                var cv: i32 = 0;
                if (!self.constEval(sn.a, &cv)) {
                    self.fail(sn.line, "case label must be an integer constant", .{});
                    return;
                }
                const cb = self.newBlock();
                if (self.failed) return;
                case_nodes[ncases] = stmts[si];
                case_vals[ncases] = cv;
                case_blks[ncases] = cb;
                ncases += 1;
            } else if (sn.kind == .default_label) {
                if (default_node != NO_NODE) {
                    self.fail(sn.line, "duplicate default label", .{});
                    return;
                }
                default_node = stmts[si];
                default_blk = self.newBlock();
                if (self.failed) return;
            }
        }

        // Sort the labels by value.  The dispatch chain below is a pure
        // by-value lookup, so the order is free to change, and sorting turns
        // shuffled labels into runs of consecutive values — which is exactly
        // the shape the backend needs to fold a chain into a jump table.
        if (ncases > 1) {
            var a: u32 = 1;
            while (a < ncases) : (a += 1) {
                const v = case_vals[a];
                const nd = case_nodes[a];
                const bl = case_blks[a];
                var j: u32 = a;
                while (j > 0 and case_vals[j - 1] > v) : (j -= 1) {
                    case_vals[j] = case_vals[j - 1];
                    case_nodes[j] = case_nodes[j - 1];
                    case_blks[j] = case_blks[j - 1];
                }
                case_vals[j] = v;
                case_nodes[j] = nd;
                case_blks[j] = bl;
            }
        }

        const end_blk = self.newBlock();
        if (self.failed) return;

        const val = self.genValue(n.a);
        if (self.failed) return;
        if (ncases == 0) {
            if (default_node != NO_NODE) self.emitBr(default_blk) else self.emitBr(end_blk);
        } else {
            var ci: u32 = 0;
            while (ci < ncases) : (ci += 1) {
                const cv = self.emitValT(.{ .op = .iconst, .imm = case_vals[ci] }, .i32, INT);
                const eqv = self.emitVal(.{ .op = .eq, .a = val, .b = cv, .src_ty = .i32 }, .i1);
                if (self.failed) return;
                var next_blk: u32 = undefined;
                if (ci + 1 < ncases) {
                    next_blk = self.newBlock();
                    if (self.failed) return;
                } else if (default_node != NO_NODE) {
                    next_blk = default_blk;
                } else {
                    next_blk = end_blk;
                }
                self.emitVoid(.{ .op = .brcond, .a = eqv, .target = case_blks[ci], .target2 = next_blk });
                if (ci + 1 < ncases) self.cur_blk = next_blk;
            }
        }

        const mark = self.nsyms;
        self.pushBreak(end_blk);
        self.cur_blk = self.newBlock();
        var seen_label = false;
        si = 0;
        while (si < nstmt) : (si += 1) {
            if (self.failed) break;
            const s = stmts[si];
            const sn = &self.ast.nodes[s];
            if (sn.kind == .case_label) {
                var lbl_blk: u32 = ir.NO_BLOCK;
                var k: u32 = 0;
                while (k < ncases) : (k += 1) {
                    if (case_nodes[k] == s) lbl_blk = case_blks[k];
                }
                if (!self.terminated(self.cur_blk)) self.emitBr(lbl_blk);
                self.cur_blk = lbl_blk;
                seen_label = true;
                continue;
            }
            if (sn.kind == .default_label) {
                if (!self.terminated(self.cur_blk)) self.emitBr(default_blk);
                self.cur_blk = default_blk;
                seen_label = true;
                continue;
            }
            if (seen_label and self.terminated(self.cur_blk)) {
                const dead = self.newBlock();
                self.cur_blk = dead;
            }
            self.lowerStmt(s);
        }
        if (!self.failed) {
            if (seen_label and !self.terminated(self.cur_blk)) self.emitBr(end_blk);
        }
        self.popBreak();
        self.nsyms = mark;
        if (self.failed) return;
        self.cur_blk = end_blk;
    }
};
