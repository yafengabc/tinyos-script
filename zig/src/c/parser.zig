//! Recursive-descent parser for the prototype C subset.

const std = @import("std");
const lex = @import("lexer.zig");
const astm = @import("ast.zig");
const target = @import("../target.zig");

const Token = lex.Token;
const Node = astm.Node;
const Str = astm.Str;
const NO_NODE = astm.NO_NODE;

pub const TypeSpec = struct {
    bits: u8 = 32,
    unsigned: bool = false,
    is_void: bool = false,
    is_float: bool = false,
    is_struct: bool = false,
    struct_id: u16 = 0,
    ptr_depth: u8 = 0,
    inline_def: bool = false, // a struct/enum body was defined by this specifier
    is_static: bool = false,
    is_extern: bool = false,
    fptr: bool = false, // function pointer type
    sig: u16 = 0, // signature id (1-based)
    arr_dims: [astm.MAX_ARR_DIMS]u32 = @splat(0), // array typedef dimensions
    arr_ndims: u8 = 0,
    is_func: bool = false, // function type from function typedef
};

pub const DCtor = struct {
    kind: enum { ptr, arr, func },
    dims: [astm.MAX_ARR_DIMS]u32 = @splat(0),
    ndims: u8 = 0,
    sig: u16 = 0, // param fragment sig id for func ctor
};

pub const Parser = struct {
    src: []const u8,
    toks: []const Token,
    pos: usize = 0,
    ast: *astm.Ast,
    failed: bool = false,
    err_line: u32 = 0,
    dctors: [256]DCtor = undefined,
    msg_buf: [160]u8 = undefined,
    msg_len: usize = 0,

    pub fn errText(self: *const Parser) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    fn fail(self: *Parser, line: u32, comptime fmt: []const u8, args: anytype) void {
        if (self.failed) return;
        self.failed = true;
        self.err_line = line;
        const w = std.fmt.bufPrint(&self.msg_buf, fmt, args) catch self.msg_buf[0..];
        self.msg_len = w.len;
    }

    fn cur(self: *const Parser) Token {
        if (self.pos >= self.toks.len) return .{ .kind = .eof, .text = "", .line = 0 };
        return self.toks[self.pos];
    }

    fn check(self: *const Parser, k: lex.Kind) bool {
        return self.cur().kind == k;
    }

    fn checkEllipsis(self: *const Parser) bool {
        return self.pos + 2 < self.toks.len and self.toks[self.pos].kind == .dot and
            self.toks[self.pos + 1].kind == .dot and self.toks[self.pos + 2].kind == .dot;
    }

    fn eatEllipsis(self: *Parser) void {
        _ = self.bump();
        _ = self.bump();
        _ = self.bump();
    }

    fn bump(self: *Parser) Token {
        const t = self.cur();
        if (self.pos + 1 < self.toks.len) self.pos += 1;
        return t;
    }

    fn accept(self: *Parser, k: lex.Kind) bool {
        if (!self.check(k)) return false;
        _ = self.bump();
        return true;
    }

    fn expect(self: *Parser, k: lex.Kind, what: []const u8) bool {
        if (self.accept(k)) return true;
        self.fail(self.cur().line, "expected {s}", .{what});
        return false;
    }

    fn strOf(self: *const Parser, t: Token) Str {
        const base = @intFromPtr(self.src.ptr);
        const off: u32 = @intCast(@intFromPtr(t.text.ptr) - base);
        return .{ .off = off, .len = @intCast(t.text.len) };
    }

    fn mk(self: *Parser, n: Node) u32 {
        if (self.failed) return NO_NODE;
        const idx = self.ast.add(n);
        if (idx == NO_NODE) self.fail(n.line, "AST node pool exhausted ({d} nodes)", .{astm.MAX_NODES});
        return idx;
    }

    fn saveState(self: *const Parser) State {
        return .{
            .pos = self.pos,
            .failed = self.failed,
            .err_line = self.err_line,
            .msg_len = self.msg_len,
            .nnodes = self.ast.nnodes,
            .nstrings = self.ast.nstrings,
            .nfvals = self.ast.nfvals,
            .nstructs = self.ast.nstructs,
            .nenums = self.ast.nenums,
            .ntypedefs = self.ast.ntypedefs,
            .nsigs = self.ast.nsigs,
        };
    }

    fn restoreState(self: *Parser, s: State) void {
        self.pos = s.pos;
        self.failed = s.failed;
        self.err_line = s.err_line;
        self.msg_len = s.msg_len;
        self.ast.nnodes = s.nnodes;
        self.ast.nstrings = s.nstrings;
        self.ast.nfvals = s.nfvals;
        self.ast.nstructs = s.nstructs;
        self.ast.nenums = s.nenums;
        self.ast.ntypedefs = s.ntypedefs;
        self.ast.nsigs = s.nsigs;
    }

    const State = struct {
        pos: usize,
        failed: bool,
        err_line: u32,
        msg_len: usize,
        nnodes: u32,
        nstrings: u32,
        nfvals: u32,
        nstructs: u32,
        nenums: u32,
        ntypedefs: u32,
        nsigs: u32,
    };

    fn parseStars(self: *Parser) u8 {
        var d: u8 = 0;
        while (true) {
            if (self.accept(.kw_const)) continue;
            if (self.accept(.star)) {
                if (d >= 3) {
                    self.fail(self.cur().line, "pointer nesting deeper than 3 is not supported", .{});
                    break;
                }
                d += 1;
                continue;
            }
            break;
        }
        return d;
    }

    fn findTypedef(self: *const Parser, name: Str) ?astm.TypeDef {
        const want = self.ast.slice(self.src, name);
        var i: u32 = 0;
        while (i < self.ast.ntypedefs) : (i += 1) {
            if (std.mem.eql(u8, self.ast.slice(self.src, self.ast.typedefs[i].name), want)) return self.ast.typedefs[i];
        }
        return null;
    }

    fn findEnum(self: *const Parser, name: Str) ?u32 {
        const want = self.ast.slice(self.src, name);
        var i: u32 = 0;
        while (i < self.ast.nenums) : (i += 1) {
            if (std.mem.eql(u8, self.ast.slice(self.src, self.ast.enums[i].name), want)) return i;
        }
        return null;
    }

    fn findEnumConst(self: *const Parser, name: Str) ?i32 {
        const want = self.ast.slice(self.src, name);
        var i: u32 = 0;
        while (i < self.ast.nenums) : (i += 1) {
            const ed = &self.ast.enums[i];
            var k: u32 = 0;
            while (k < ed.nconst) : (k += 1) {
                if (std.mem.eql(u8, self.ast.slice(self.src, ed.consts[k].name), want)) return ed.consts[k].val;
            }
        }
        return null;
    }

    fn isTypeStartAt(self: *const Parser, idx: usize) bool {
        if (idx >= self.toks.len) return false;
        const t = self.toks[idx];
        return switch (t.kind) {
            .kw_int, .kw_char, .kw_short, .kw_long, .kw_unsigned, .kw_signed, .kw_float, .kw_double, .kw_struct, .kw_union, .kw_enum, .kw_const, .kw_void, .kw_static, .kw_extern, .kw_inline, .kw_volatile, .kw_register, .kw_auto => true,
            .ident => self.findTypedef(self.strOf(t)) != null or std.mem.eql(u8, t.text, "va_list") or std.mem.eql(u8, t.text, "__builtin_va_list"),
            else => false,
        };
    }

    fn evalConstNode(self: *Parser, node: u32, out: *i32) bool {
        const n = &self.ast.nodes[node];
        switch (n.kind) {
            .num => {
                out.* = @truncate(n.ival);
                return true;
            },
            .unary => {
                var v: i32 = 0;
                if (!self.evalConstNode(n.a, &v)) return false;
                const op: astm.UnOp = @enumFromInt(n.val);
                out.* = switch (op) {
                    .neg => 0 -% v,
                    .bnot => ~v,
                    .not => if (v == 0) 1 else 0,
                    else => return false,
                };
                return true;
            },
            .binary => {
                var a: i32 = 0;
                var b: i32 = 0;
                if (!self.evalConstNode(n.a, &a)) return false;
                if (!self.evalConstNode(n.b, &b)) return false;
                const op: astm.BinOp = @enumFromInt(n.val);
                const au: u32 = @bitCast(a);
                const bu: u32 = @bitCast(b);
                out.* = switch (op) {
                    .add => a +% b,
                    .sub => a -% b,
                    .mul => a *% b,
                    .div => blk: {
                        if (b == 0 or (a == std.math.minInt(i32) and b == -1)) return false;
                        break :blk @divTrunc(a, b);
                    },
                    .rem => blk: {
                        if (b == 0 or (a == std.math.minInt(i32) and b == -1)) return false;
                        break :blk @rem(a, b);
                    },
                    .band => @bitCast(au & bu),
                    .bor => @bitCast(au | bu),
                    .bxor => @bitCast(au ^ bu),
                    .shl => @bitCast(au << @intCast(bu & 31)),
                    .shr => a >> @intCast(bu & 31),
                    else => return false,
                };
                return true;
            },
            .cast => {
                if (n.is_ptr or n.ty_float or n.ty_bits != 32) return false;
                return self.evalConstNode(n.a, out);
            },
            else => return false,
        }
    }

    fn findStruct(self: *const Parser, name: Str, want_union: bool) ?u16 {
        const want = self.ast.slice(self.src, name);
        var i: u32 = 0;
        while (i < self.ast.nstructs) : (i += 1) {
            if (self.ast.structs[i].is_union == want_union and std.mem.eql(u8, self.ast.slice(self.src, self.ast.structs[i].name), want)) return @intCast(i + 1);
        }
        return null;
    }

    fn alignUp(v: u32, a: u32) u32 {
        return if (a <= 1) v else (v + a - 1) & ~(a - 1);
    }

    const ArrDims = struct {
        n: u8 = 0,
        dims: [astm.MAX_ARR_DIMS]u32 = @splat(0),
        total: u32 = 1,
    };

    /// Parse one or more `[N]` array dimensions (up to MAX_ARR_DIMS).
    fn parseArrDims(self: *Parser, max_len: u32, allow_unspec_first: bool) ?ArrDims {
        var r = ArrDims{};
        while (self.check(.lbracket)) {
            if (r.n >= astm.MAX_ARR_DIMS) {
                self.fail(self.cur().line, "array nesting deeper than 4 is not supported", .{});
                return null;
            }
            _ = self.bump();
            if (allow_unspec_first and r.n == 0 and self.check(.rbracket)) {
                _ = self.bump();
                r.dims[0] = 0;
                r.n = 1;
                continue;
            }
            const line = self.cur().line;
            const enode = self.parseAssignExpr();
            if (self.failed) return null;
            var iv: i32 = 0;
            if (!self.evalConstNode(enode, &iv)) {
                self.fail(line, "array size must be an integer constant expression", .{});
                return null;
            }
            if (iv <= 0 or iv > max_len) {
                self.fail(line, "unsupported array length", .{});
                return null;
            }
            r.dims[r.n] = @intCast(iv);
            r.n += 1;
            r.total *= @intCast(iv);
            if (!self.expect(.rbracket, "']'")) return null;
        }
        return r;
    }

    /// Merge declared dimensions with any dimensions inherited from an array typedef.
    fn mergeArrDims(self: *Parser, base: TypeSpec, decl: ArrDims) ?ArrDims {
        if (base.arr_ndims == 0) return decl;
        if (decl.n + base.arr_ndims > astm.MAX_ARR_DIMS) {
            self.fail(self.cur().line, "array nesting deeper than 4 is not supported", .{});
            return null;
        }
        var r = ArrDims{};
        var i: u8 = 0;
        while (i < decl.n) : (i += 1) r.dims[r.n] = decl.dims[i];
        r.n += decl.n;
        i = 0;
        while (i < base.arr_ndims) : (i += 1) r.dims[r.n] = base.arr_dims[i];
        r.n += base.arr_ndims;
        r.total = decl.total * base.arr_dims[0];
        var k: u8 = 1;
        while (k < base.arr_ndims) : (k += 1) r.total *= base.arr_dims[k];
        return r;
    }

    const ParamArr = struct {
        pdepth: u8 = 0,
        dims: [astm.MAX_ARR_DIMS]u32 = @splat(0),
        ndims: u8 = 0,
    };

    /// Array parameters decay to pointers; trailing dimensions become the pointee array.
    fn parseParamArray(self: *Parser, pb: TypeSpec, pdepth: u8) ?ParamArr {
        var r = ParamArr{ .pdepth = pdepth, .dims = pb.arr_dims, .ndims = pb.arr_ndims };
        if (pb.arr_ndims > 0 and pdepth == 0) {
            // An array typedef parameter decays by dropping its outermost dimension.
            r.pdepth = 1;
            r.ndims = pb.arr_ndims - 1;
            r.dims = @splat(0);
            var k: u8 = 0;
            while (k < r.ndims) : (k += 1) r.dims[k] = pb.arr_dims[k + 1];
            return r;
        }
        if (self.check(.lbracket)) {
            const dims = self.parseArrDims(1000000, true) orelse return null;
            r.pdepth = pdepth + 1;
            r.ndims = dims.n - 1;
            r.dims = @splat(0);
            var k: u8 = 0;
            while (k < r.ndims) : (k += 1) r.dims[k] = dims.dims[k + 1];
            if (r.pdepth > 3) {
                self.fail(self.cur().line, "pointer nesting deeper than 3 is not supported", .{});
                return null;
            }
        }
        return r;
    }

    const SizeAlign = struct { size: u32, align_: u32 };

    fn typeSizeAlign(self: *const Parser, base: TypeSpec, is_ptr: bool, arr: ArrDims) ?SizeAlign {
        var es: u32 = undefined;
        var ea: u32 = undefined;
        if (is_ptr or base.fptr) {
            es = target.ptrBytes();
            ea = target.ptrAlign();
        } else if (base.is_struct) {
            const sid = base.struct_id;
            if (sid == 0 or sid > self.ast.nstructs or !self.ast.structs[sid - 1].complete) return null;
            es = self.ast.structs[sid - 1].size;
            ea = self.ast.structs[sid - 1].align_;
        } else if (base.is_float) {
            es = base.bits / 8;
            ea = es;
        } else {
            es = @max(1, @as(u32, base.bits / 8));
            ea = @min(es, 8);
        }
        if (arr.n > 0) es *= arr.total;
        return .{ .size = es, .align_ = ea };
    }

    // ---- type names -------------------------------------------------------

    pub const FnPtrDecl = struct {
        name: Str = .{},
        sig: u16 = 0,
        ptr_depth: u8 = 0, // extra pointer layers around the fptr
        arr_dims: [astm.MAX_ARR_DIMS]u32 = @splat(0),
        arr_ndims: u8 = 0,
    };

    fn looksLikeFnPtrDecl(self: *const Parser) bool {
        return self.check(.lparen) and self.pos + 1 < self.toks.len and self.toks[self.pos + 1].kind == .star;
    }

    fn looksLikePtrArrDecl(self: *const Parser) bool {
        if (!self.looksLikeFnPtrDecl()) return false;
        var k = self.pos + 2;
        while (k < self.toks.len and self.toks[k].kind == .kw_const) k += 1;
        return k + 2 < self.toks.len and self.toks[k].kind == .ident and
            self.toks[k + 1].kind == .rparen and self.toks[k + 2].kind == .lbracket;
    }

    const PtrArrDecl = struct { name: Str = .{}, arr: ArrDims = .{} };

    /// Parse `(*name)[N][M]` into a pointer-to-array declarator.
    fn parsePtrArrDecl(self: *Parser, max_len: u32) ?PtrArrDecl {
        _ = self.bump(); // (
        _ = self.bump(); // *
        while (self.accept(.kw_const)) {}
        if (!self.check(.ident)) {
            self.fail(self.cur().line, "expected name in pointer-to-array declarator", .{});
            return null;
        }
        const nt = self.bump();
        const name = self.strOf(nt);
        if (!self.expect(.rparen, "')' after pointer-to-array name")) return null;
        const arr = self.parseArrDims(max_len, false) orelse return null;
        return .{ .name = name, .arr = arr };
    }

    fn addSig(self: *Parser, sd: astm.SigDef, line: u32) ?u16 {
        if (!self.ast.ensureSigsCap(@as(usize, self.ast.nsigs) + 1)) {
            self.fail(line, "out of memory for function signatures", .{});
            return null;
        }
        self.ast.sigs[self.ast.nsigs] = sd;
        self.ast.nsigs += 1;
        return @intCast(self.ast.nsigs);
    }

    fn fillSigRet(sd: *astm.SigDef, retSpec: TypeSpec) void {
        sd.* = .{};
        if (retSpec.is_void and retSpec.ptr_depth == 0) {
            sd.ret_void = true;
        } else {
            sd.ret_bits = retSpec.bits;
            sd.ret_unsigned = retSpec.unsigned;
            sd.ret_float = retSpec.is_float;
            sd.ret_struct = retSpec.struct_id;
            sd.ret_ptr = retSpec.ptr_depth > 0 and !retSpec.fptr;
            sd.ret_ptr_depth = retSpec.ptr_depth;
        }
    }

    fn parseFnPtrParams(self: *Parser, retSpec: TypeSpec) ?u16 {
        const open = self.cur();
        if (retSpec.fptr) {
            self.fail(open.line, "function pointer returning a function pointer is not supported", .{});
            return null;
        }
        var sd: astm.SigDef = undefined;
        fillSigRet(&sd, retSpec);
        if (!self.parseParamsInto(&sd, open.line)) return null;
        return self.addSig(sd, open.line);
    }

    fn parseParamsInto(self: *Parser, sd: *astm.SigDef, _: u32) bool {
if (!self.expect(.lparen, "'(' for function pointer parameters")) return false;
        if (self.check(.rparen)) {
            _ = self.bump();
            return true;
        }
        if (self.check(.kw_void) and self.pos + 1 < self.toks.len and self.toks[self.pos + 1].kind == .rparen) {
            _ = self.bump();
            _ = self.bump();
            return true;
        }
        while (true) {
            if (self.checkEllipsis()) {
                if (sd.nparams == 0) {
                    self.fail(self.cur().line, "variadic function requires at least one named parameter", .{});
                    return false;
                }
                self.eatEllipsis();
                sd.variadic = true;
                break;
            }
            const pb = self.parseBaseSpec();
            if (self.failed) return false;
            const pdepth = pb.ptr_depth + self.parseStars();
            if (self.failed) return false;
            const p_name_tok: ?Token = if (self.check(.ident)) self.bump() else null;
            const pa = self.parseParamArray(pb, pdepth) orelse return false;
            const p_arr_depth = pa.pdepth;
            if (p_arr_depth > 3) {
                self.fail(self.cur().line, "pointer nesting deeper than 3 is not supported", .{});
                return false;
            }

            if (pb.is_void and p_arr_depth == 0 and pa.ndims == 0) {
                self.fail(self.cur().line, "parameter cannot have type void", .{});
                return false;
            }
            const i = sd.nparams;
            if (i >= astm.MAX_PARAMS) {
                self.fail(self.cur().line, "function pointer type supports at most {d} parameters", .{astm.MAX_PARAMS});
                return false;
            }
            sd.p_names[i] = if (p_name_tok) |tk| self.strOf(tk) else .{};
            if (pb.is_func and p_arr_depth == 0) {
                sd.p_bits[i] = 64;
                sd.p_unsigned[i] = false;
                sd.p_float[i] = false;
                sd.p_struct[i] = 0;
                sd.p_ptr[i] = false;
                sd.p_depth[i] = 0;
                sd.p_arr_dims[i] = @splat(0);
                sd.p_arr_ndims[i] = 0;
                sd.nparams += 1;
                if (!self.accept(.comma)) break;
                continue;
            }
            if (pb.fptr or pb.is_func) {
                self.fail(self.cur().line, "nested function pointer parameter in this signature is not supported", .{});
                return false;
            }
            sd.p_bits[i] = if (pb.is_void) 0 else pb.bits;
            sd.p_unsigned[i] = pb.unsigned;
            sd.p_float[i] = pb.is_float;
            sd.p_struct[i] = pb.struct_id;
            sd.p_ptr[i] = p_arr_depth > 0;
            sd.p_depth[i] = p_arr_depth;
            sd.p_arr_dims[i] = pa.dims;
            sd.p_arr_ndims[i] = pa.ndims;
            sd.nparams += 1;
            if (!self.accept(.comma)) break;
        }
        if (!self.expect(.rparen, "')' after function pointer parameters")) return false;
        
        return true;
    }

    fn parseOutward(self: *Parser, out: []DCtor, n: *u32) ?Str {
        var nstars: u8 = 0;
        while (self.check(.star) or self.check(.kw_const)) {
            if (self.accept(.star)) nstars += 1 else _ = self.bump();
        }
        var name: Str = .{};
        if (self.accept(.lparen)) {
            name = self.parseOutward(out, n) orelse return null;
            if (!self.expect(.rparen, "')' in declarator")) return null;
        } else {
            if (!self.check(.ident)) {
                self.fail(self.cur().line, "expected declarator name", .{});
                return null;
            }
            name = self.strOf(self.bump());
        }
        while (true) {
            if (self.check(.lbracket)) {
                const ad = self.parseArrDims(1000000, true) orelse return null;
                if (n.* >= out.len) {
                    self.fail(self.cur().line, "declarator too complex", .{});
                    return null;
                }
                out[n.*] = .{ .kind = .arr, .dims = ad.dims, .ndims = ad.n };
                n.* += 1;
            } else if (self.check(.lparen)) {
                var sd: astm.SigDef = .{};
                if (!self.parseParamsInto(&sd, self.cur().line)) return null;
                const sid = self.addSig(sd, self.cur().line) orelse return null;
                if (n.* >= out.len) {
                    self.fail(self.cur().line, "declarator too complex", .{});
                    return null;
                }
                out[n.*] = .{ .kind = .func, .sig = sid };
                n.* += 1;
            } else break;
        }
        var st: u8 = 0;
        while (st < nstars) : (st += 1) {
            if (n.* >= out.len) {
                self.fail(self.cur().line, "declarator too complex", .{});
                return null;
            }
            out[n.*] = .{ .kind = .ptr };
            n.* += 1;
        }
        return name;
    }

    fn foldFptrCors(self: *Parser, retSpec: TypeSpec, n: u32, line: u32) ?TypeSpec {
        var t = retSpec;
        var i: usize = n;
        while (i > 0) {
            i -= 1;
            const c = self.dctors[i];
            switch (c.kind) {
                .ptr => {
                    if (t.is_func) {
                        t.is_func = false;
                        t.fptr = true;
                        t.ptr_depth = 0;
                    } else {
                        t.ptr_depth += 1;
                    }
                },
                .arr => {
                    if (t.is_func) {
                        self.fail(line, "array of functions is not supported", .{});
                        return null;
                    }
                    var merged: [astm.MAX_ARR_DIMS]u32 = @splat(0);
                    var mn: u8 = 0;
                    var k: u8 = 0;
                    while (k < c.ndims and mn < astm.MAX_ARR_DIMS) : (k += 1) {
                        merged[mn] = c.dims[k];
                        mn += 1;
                    }
                    k = 0;
                    while (k < t.arr_ndims and mn < astm.MAX_ARR_DIMS) : (k += 1) {
                        merged[mn] = t.arr_dims[k];
                        mn += 1;
                    }
                    t.arr_dims = merged;
                    t.arr_ndims = mn;
                },
                .func => {
                    if (t.arr_ndims > 0) {
                        self.fail(line, "function cannot return an array", .{});
                        return null;
                    }
                    var sd = self.ast.sigs[c.sig - 1];
                    const ret_void = t.is_void and t.ptr_depth == 0 and !t.fptr;
                    sd.ret_fptr = t.fptr;
                    sd.ret_sig = if (t.fptr) t.sig else 0;
                    sd.ret_void = ret_void;
                    sd.ret_bits = if (ret_void or t.fptr) 32 else t.bits;
                    sd.ret_unsigned = t.unsigned;
                    sd.ret_float = t.is_float;
                    sd.ret_struct = if (ret_void or t.fptr) 0 else t.struct_id;
                    sd.ret_float = !ret_void and !t.fptr and t.is_float;
                    sd.ret_ptr = !ret_void and !t.fptr and t.ptr_depth > 0;
                    sd.ret_ptr_depth = if (ret_void or t.fptr) (if (t.fptr) t.ptr_depth else 0) else t.ptr_depth;
                    const sid = self.addSig(sd, line) orelse return null;
                    t = .{ .bits = target.ptr_bits, .is_void = false, .is_func = true, .sig = sid };
                },
            }
        }
        return t;
    }

    /// Parse `(*name)(params)`, `(*name[N])(params)`, `(**name)(params)` or typedef forms.
    fn parseFnPtrDecl(self: *Parser, retSpec: TypeSpec) ?FnPtrDecl {
        if (retSpec.fptr) {
            self.fail(self.cur().line, "complex declarator over a function pointer typedef is not supported", .{});
            return null;
        }
        var n: u32 = 0;
        const name = self.parseOutward(&self.dctors, &n) orelse return null;
        const line = self.cur().line;
        const t = self.foldFptrCors(retSpec, n, line) orelse return null;
        if (t.is_func or !t.fptr or t.sig == 0) {
            self.fail(line, "expected a function pointer declarator (or use a function typedef)", .{});
            return null;
        }
        return .{
            .name = name,
            .sig = t.sig,
            .ptr_depth = t.ptr_depth,
            .arr_dims = t.arr_dims,
            .arr_ndims = t.arr_ndims,
        };
    }

    fn parseBaseSpec(self: *Parser) TypeSpec {
        var ts: TypeSpec = .{};
        while (true) {
            if (self.accept(.kw_const) or self.accept(.kw_inline) or self.accept(.kw_volatile) or self.accept(.kw_register) or self.accept(.kw_auto)) continue;
            if (self.accept(.kw_static)) {
                ts.is_static = true;
                continue;
            }
            if (self.accept(.kw_extern)) {
                ts.is_extern = true;
                continue;
            }
            break;
        }
        var unsigned = false;
        var saw_sign = false;
        if (self.accept(.kw_unsigned)) {
            unsigned = true;
            saw_sign = true;
        } else if (self.accept(.kw_signed)) {
            saw_sign = true;
        }
        while (self.accept(.kw_const)) {}
        ts.bits = 32;
        ts.unsigned = unsigned;
        switch (self.cur().kind) {
            .kw_void => {
                _ = self.bump();
                ts.is_void = true;
                ts.bits = 0;
            },
            .kw_float => {
                _ = self.bump();
                ts.bits = 32;
                ts.is_float = true;
            },
            .kw_double => {
                _ = self.bump();
                ts.bits = 64;
                ts.is_float = true;
            },
            .kw_struct, .kw_union => {
                const is_union = self.cur().kind == .kw_union;
                _ = self.bump();
                if (self.check(.ident)) {
                    const tag = self.bump();
                    const tag_str = self.strOf(tag);
                    if (self.check(.lbrace)) {
                        const sid2 = self.parseStructBody(tag_str, tag.line, is_union) orelse return ts;
                        ts.bits = 0;
                        ts.is_struct = true;
                        ts.struct_id = sid2;
                        ts.inline_def = true;
                    } else {
                        var sid2 = self.findStruct(tag_str, is_union);
                        if (sid2 == null) {
                            if (!self.ast.ensureStructsCap(@as(usize, self.ast.nstructs) + 1)) {
                                self.fail(tag.line, "out of memory for struct types", .{});
                                return ts;
                            }
                            sid2 = @intCast(self.ast.nstructs + 1);
                            self.ast.structs[self.ast.nstructs] = .{ .name = tag_str, .complete = false, .size = 0, .align_ = 1, .is_union = is_union };
                            self.ast.nstructs += 1;
                            ts.inline_def = true; // allows a standalone `struct Tag;`
                        }
                        ts.bits = 0;
                        ts.is_struct = true;
                        ts.struct_id = sid2.?;
                    }
                } else if (self.check(.lbrace)) {
                    const sid2 = self.parseStructBody(.{}, self.cur().line, is_union) orelse return ts;
                    ts.bits = 0;
                    ts.is_struct = true;
                    ts.struct_id = sid2;
                    ts.inline_def = true;
                } else {
                    self.fail(self.cur().line, "expected struct/union tag name", .{});
                }
            },
            .kw_enum => {
                _ = self.bump();
                if (self.check(.ident)) {
                    const tag = self.bump();
                    const tag_str = self.strOf(tag);
                    if (self.check(.lbrace)) {
                        if (!self.parseEnumBody(tag_str, tag.line)) return ts;
                        ts.inline_def = true;
                    } else if (self.findEnum(tag_str) == null) {
                        self.fail(tag.line, "undefined enum tag '{s}'", .{self.ast.slice(self.src, tag_str)});
                        return ts;
                    }
                } else if (self.check(.lbrace)) {
                    if (!self.parseEnumBody(.{}, self.cur().line)) return ts;
                    ts.inline_def = true;
                } else {
                    self.fail(self.cur().line, "expected enum tag name", .{});
                    return ts;
                }
                ts.bits = 32;
                ts.unsigned = false;
                ts.is_float = false;
            },
            .kw_char => {
                _ = self.bump();
                ts.bits = 8;
            },
            .kw_short => {
                _ = self.bump();
                ts.bits = 16;
                _ = self.accept(.kw_int);
            },
            .kw_int => {
                _ = self.bump();
                ts.bits = 32;
            },
            .kw_long => {
                _ = self.bump();
                if (self.accept(.kw_double)) {
                    // Win64 / MSVC ABI: long double has the same representation as double.
                    ts.bits = 64;
                    ts.is_float = true;
                } else if (self.accept(.kw_long)) {
                    // `--i64-narrow` (32-bit targets only): the back end has no
                    // 64-bit register pairs, so `long long` becomes a 32-bit
                    // integer. Values beyond 32 bits are silently truncated;
                    // the flag exists to measure/vet code, not to run programs
                    // that need the wider range.
                    ts.bits = if (target.narrow_i64) 32 else 64;
                    _ = self.accept(.kw_int);
                } else {
                    ts.bits = 32; // Win64 LLP64: long is 32-bit
                    _ = self.accept(.kw_int);
                }
            },
            else => {
                if (self.cur().kind == .ident and (std.mem.eql(u8, self.cur().text, "va_list") or std.mem.eql(u8, self.cur().text, "__builtin_va_list"))) {
                    _ = self.bump();
                    ts.bits = 8;
                    ts.unsigned = false;
                    ts.is_float = false;
                    ts.is_struct = false;
                    ts.is_void = false;
                    ts.struct_id = 0;
                    ts.ptr_depth = 1;
                    ts.fptr = false;
                    ts.is_func = false;
                    ts.sig = 0;
                    ts.arr_dims = @splat(0);
                    ts.arr_ndims = 0;
                    while (self.accept(.kw_const)) {}
                    return ts;
                }
                if (self.cur().kind == .ident) {
                    if (self.findTypedef(self.strOf(self.cur()))) |td| {
                        _ = self.bump();
                        if (saw_sign) self.fail(self.cur().line, "invalid sign specifier on typedef type", .{});
                        ts.bits = td.bits;
                        ts.unsigned = td.unsigned;
                        ts.is_float = td.is_float;
                        ts.is_struct = td.is_struct;
                        ts.is_void = td.is_void;
                        ts.struct_id = td.struct_id;
                        ts.ptr_depth = td.ptr_depth;
                        ts.fptr = td.fptr;
                        ts.is_func = td.is_func;
                        ts.sig = td.sig;
                        ts.arr_dims = td.arr_dims;
                        ts.arr_ndims = td.arr_ndims;
                        while (self.accept(.kw_const)) {}
                        return ts;
                    }
                }
                if (!saw_sign) self.fail(self.cur().line, "expected a type name", .{});
            },
        }
        while (self.accept(.kw_const)) {}
        if (ts.is_float and saw_sign) {
            self.fail(self.cur().line, "invalid sign specifier on floating type", .{});
        }
        return ts;
    }

    // ---- program / function level ----------------------------------------

    pub fn parseProgram(self: *Parser) void {
        while (!self.failed and !self.check(.eof)) {
            if (self.check(.kw_static_assert)) {
                _ = self.parseStaticAssert();
                continue;
            }
            if (self.check(.kw_typedef)) {
                self.parseTypedefDef();
                continue;
            }
            var base = self.parseBaseSpec();
            if (self.failed) return;
            if (base.inline_def and self.check(.semi)) {
                _ = self.bump();
                continue;
            }
            if (base.inline_def and base.is_struct and self.check(.semi)) {
                _ = self.bump();
                continue;
            }
            // Complex parenthesized declarator: function pointer variable or a function returning fptr.
            if (self.looksLikeFnPtrDecl()) {
                const save = self.saveState();
                var retSpec = base;
                retSpec.ptr_depth = base.ptr_depth + self.parseStars();
                var cn: u32 = 0;
                if (!self.failed) {
                    if (self.parseOutward(&self.dctors, &cn)) |dname| {
                        const line = self.cur().line;
                        if (self.foldFptrCors(retSpec, cn, line)) |ft| {
                            if (ft.is_func and ft.sig > 0) {
                                const osd = self.ast.sigs[ft.sig - 1];
                                var ffd: astm.FuncDef = .{
                                    .name = dname,
                                    .is_static = base.is_static,
                                    .ret_void = false,
                                    .ret_bits = target.ptr_bits,
                                    .ret_ptr_depth = osd.ret_ptr_depth,
                                    .ret_fptr = true,
                                    .ret_sig = osd.ret_sig,
                                    .variadic = osd.variadic,
                                    .nparams = osd.nparams,
                                };
                                var pk: u32 = 0;
                                while (pk < osd.nparams and pk < astm.MAX_PARAMS) : (pk += 1) {
                                    ffd.params[pk] = osd.p_names[pk];
                                    ffd.param_ptr[pk] = osd.p_ptr[pk];
                                    ffd.param_depth[pk] = osd.p_depth[pk];
                                    ffd.param_bits[pk] = osd.p_bits[pk];
                                    ffd.param_unsigned[pk] = osd.p_unsigned[pk];
                                    ffd.param_float[pk] = osd.p_float[pk];
                                    ffd.param_struct[pk] = osd.p_struct[pk];
                                }
                                self.finishFuncDefBody(&ffd, line);
                                continue;
                            }
                        }
                    }
                }
                self.restoreState(save);
            }
            // lookahead: `*`* IDENT `(` means a function definition/prototype
            var q = self.pos;
            var stars: u8 = 0;
            while (q < self.toks.len and self.toks[q].kind == .star) : (q += 1) {
                if (stars >= 3) {
                    self.fail(self.toks[q].line, "pointer nesting deeper than 3 is not supported", .{});
                    return;
                }
                stars += 1;
            }
            const is_func = q + 1 < self.toks.len and self.toks[q].kind == .ident and self.toks[q + 1].kind == .lparen;
            if (is_func) {
                const rtotal = base.ptr_depth + stars;
                if (rtotal > 3) {
                    self.fail(self.toks[q].line, "pointer nesting deeper than 3 is not supported", .{});
                    return;
                }
                if (base.fptr and rtotal > 0) {
                    self.fail(self.toks[q].line, "pointer to function pointer is not supported", .{});
                    return;
                }
                base.ptr_depth = rtotal;
                self.pos = q;
                self.parseFuncDefRest(base);
            } else {
                self.parseGlobalDeclList(base);
            }
        }
        if (!self.failed and self.ast.nfuncs == 0 and self.ast.nglobals == 0)
            self.fail(self.cur().line, "empty translation unit", .{});
    }

    fn parseEnumBody(self: *Parser, tag_str: Str, tag_line: u32) bool {
        if (tag_str.len > 0 and self.findEnum(tag_str) != null) {
            self.fail(tag_line, "duplicate enum tag '{s}'", .{self.ast.slice(self.src, tag_str)});
            return false;
        }
        if (!self.ast.ensureEnumsCap(@as(usize, self.ast.nenums) + 1)) {
            self.fail(tag_line, "out of memory for enum definitions", .{});
            return false;
        }
        const eidx = self.ast.nenums;
        self.ast.enums[eidx] = .{ .name = tag_str };
        self.ast.nenums += 1;
        const ed = &self.ast.enums[eidx];
        if (!self.expect(.lbrace, "'{' after enum tag")) return false;
        var next_val: i32 = 0;
        while (!self.failed and !self.check(.rbrace) and !self.check(.eof)) {
            if (!self.check(.ident)) {
                self.fail(self.cur().line, "expected enumerator name", .{});
                return false;
            }
            const nt = self.bump();
            const nstr = self.strOf(nt);
            if (self.findEnumConst(nstr) != null) {
                self.fail(nt.line, "duplicate enumerator '{s}'", .{self.ast.slice(self.src, nstr)});
                return false;
            }
            var val: i32 = next_val;
            if (self.accept(.assign)) {
                const e = self.parseAssignExpr();
                if (self.failed) return false;
                if (!self.evalConstNode(e, &val)) {
                    self.fail(nt.line, "enumerator value must be an integer constant expression", .{});
                    return false;
                }
            }
            if (!self.ast.ensureEnumConsts(eidx, @as(usize, ed.nconst) + 1)) {
                self.fail(nt.line, "out of memory for enumerators", .{});
                return false;
            }
            ed.consts[ed.nconst] = .{ .name = nstr, .val = val };
            ed.nconst += 1;
            if (val < std.math.maxInt(i32)) next_val = val + 1;
            if (!self.accept(.comma)) break;
        }
        if (!self.expect(.rbrace, "'}'")) return false;
        return true;
    }

    fn parseTypedefDef(self: *Parser) void {
        _ = self.bump(); // typedef
        const base = self.parseBaseSpec();
        if (self.failed) return;
        while (true) {
            const pre_depth = base.ptr_depth + self.parseStars();
            if (self.failed) return;
            if (self.looksLikeFnPtrDecl()) {
                var retSpec = base;
                retSpec.ptr_depth = pre_depth;
                const fpd = self.parseFnPtrDecl(retSpec) orelse return;
                if (self.findTypedef(fpd.name) != null) {
                    self.fail(self.cur().line, "duplicate typedef '{s}'", .{self.ast.slice(self.src, fpd.name)});
                    return;
                }
                if (!self.ast.ensureTypedefsCap(@as(usize, self.ast.ntypedefs) + 1)) {
                    self.fail(self.cur().line, "out of memory for typedefs", .{});
                    return;
                }
                self.ast.typedefs[self.ast.ntypedefs] = .{
                    .name = fpd.name,
                    .bits = target.ptr_bits,
                    .unsigned = false,
                    .is_float = false,
                    .is_struct = false,
                    .is_void = false,
                    .struct_id = 0,
                    .ptr_depth = fpd.ptr_depth,
                    .fptr = true,
                    .sig = fpd.sig,
                    .arr_dims = fpd.arr_dims,
                    .arr_ndims = fpd.arr_ndims,
                };
                self.ast.ntypedefs += 1;
                if (!self.accept(.comma)) break;
                continue;
            }
            const tdepth = pre_depth;
            if (tdepth > 3) {
                self.fail(self.cur().line, "pointer nesting deeper than 3 is not supported", .{});
                return;
            }
            if (base.is_void and tdepth == 0 and !base.fptr) {
                self.fail(self.cur().line, "typedef of void is not supported", .{});
                return;
            }
            if (!self.check(.ident)) {
                self.fail(self.cur().line, "expected typedef name", .{});
                return;
            }
            const nt = self.bump();
            const nstr = self.strOf(nt);
            var tdims: [astm.MAX_ARR_DIMS]u32 = base.arr_dims;
            var tndims: u8 = base.arr_ndims;
            if (self.check(.lbracket)) {
                const decl = self.parseArrDims(1000000, base.is_extern) orelse return;
                const arr = self.mergeArrDims(base, decl) orelse return;
                if (tdepth > 0) {
                    self.fail(nt.line, "pointer to array of pointers is not supported", .{});
                    return;
                }
                tdims = arr.dims;
                tndims = arr.n;
            }
            if (self.check(.lparen)) {
                if (base.is_func or tdepth > 0 and base.fptr) {
                    self.fail(nt.line, "unsupported function typedef form", .{});
                    return;
                }
                var retSpec = base;
                retSpec.ptr_depth = tdepth;
                var sd: astm.SigDef = undefined;
                fillSigRet(&sd, retSpec);
                if (!self.parseParamsInto(&sd, nt.line)) return;
                const sig = self.addSig(sd, nt.line) orelse return;
                if (self.findTypedef(nstr) != null or !self.ast.ensureTypedefsCap(@as(usize, self.ast.ntypedefs) + 1)) {
                    self.fail(nt.line, "invalid or duplicate typedef (or out of memory)", .{});
                    return;
                }
                self.ast.typedefs[self.ast.ntypedefs] = .{
                    .name = nstr,
                    .bits = base.bits,
                    .unsigned = base.unsigned,
                    .is_float = base.is_float,
                    .is_struct = base.is_struct,
                    .is_void = base.is_void,
                    .struct_id = base.struct_id,
                    .sig = sig,
                    .is_func = true,
                };
                self.ast.ntypedefs += 1;
                if (!self.accept(.comma)) break;
                continue;
            }
            if (self.findTypedef(nstr)) |existing| {
                // C11 6.7p3: an identical typedef may be repeated, and real
                // headers (TinyOS types.h vs stddef.h) rely on it.
                if (self.sameTypedef(existing, base, tdepth, tdims, tndims)) {
                    if (!self.accept(.comma)) break;
                    continue;
                }
                self.fail(nt.line, "duplicate typedef '{s}'", .{self.ast.slice(self.src, nstr)});
                return;
            }
            if (!self.ast.ensureTypedefsCap(@as(usize, self.ast.ntypedefs) + 1)) {
                self.fail(nt.line, "out of memory for typedefs", .{});
                return;
            }
            self.ast.typedefs[self.ast.ntypedefs] = .{
                .name = nstr,
                .bits = if (base.fptr) target.ptr_bits else base.bits,
                .unsigned = base.unsigned,
                .is_float = base.is_float,
                .is_struct = base.is_struct,
                .is_void = base.is_void,
                .struct_id = base.struct_id,
                .ptr_depth = tdepth,
                .fptr = base.fptr,
                .sig = base.sig,
                .arr_dims = tdims,
                .arr_ndims = tndims,
            };
            self.ast.ntypedefs += 1;
            if (!self.accept(.comma)) break;
        }
        if (!self.expect(.semi, "';' after typedef")) return;
    }

    /// Is a repeated `typedef` the same type as the one already in scope?
    fn sameTypedef(self: *const Parser, ex: astm.TypeDef, base: TypeSpec, depth: u8, dims: [astm.MAX_ARR_DIMS]u32, ndims: u8) bool {
        _ = self;
        if (ex.is_func or ex.fptr or base.fptr) return false;
        if (ex.bits != base.bits or ex.unsigned != base.unsigned) return false;
        if (ex.is_float != base.is_float or ex.is_struct != base.is_struct) return false;
        if (ex.is_void != base.is_void or ex.struct_id != base.struct_id) return false;
        if (ex.ptr_depth != depth or ex.arr_ndims != ndims) return false;
        var k: usize = 0;
        while (k < ndims) : (k += 1) {
            if (ex.arr_dims[k] != dims[k]) return false;
        }
        return true;
    }

    fn parseStructBody(self: *Parser, tag_str: Str, tag_line: u32, is_union: bool) ?u16 {        var sid: u16 = 0;
        if (tag_str.len > 0) {
            if (self.findStruct(tag_str, is_union)) |existing| {
                const ex = &self.ast.structs[existing - 1];
                if (ex.complete) {
                    self.fail(tag_line, "duplicate {s} tag '{s}'", .{ if (is_union) "union" else "struct", self.ast.slice(self.src, tag_str) });
                    return null;
                }
                sid = existing;
            }
        }
        if (sid == 0) {
            if (!self.ast.ensureStructsCap(@as(usize, self.ast.nstructs) + 1)) {
                self.fail(tag_line, "out of memory for struct/union definitions", .{});
                return null;
            }
            sid = @intCast(self.ast.nstructs + 1);
            self.ast.structs[self.ast.nstructs] = .{ .name = tag_str, .is_union = is_union };
            self.ast.nstructs += 1;
        }
        const sd = &self.ast.structs[sid - 1];
        sd.nfields = 0;
        sd.size = 0;
        sd.align_ = 1;
        sd.complete = false;
        sd.is_union = is_union;
        if (!self.expect(.lbrace, "'{' after struct/union tag")) return null;

        var cur_off: u32 = 0;
        var cur_bit: u32 = 0;
        var unit_bits: u32 = 0;
        var unit_align: u32 = 0;
        var max_align: u32 = 1;
        var max_size: u32 = 0;
        var field_off: u32 = 0;
        var storage_bits: u8 = 0;
        while (!self.failed and !self.check(.rbrace) and !self.check(.eof)) {
            const base = self.parseBaseSpec();
            if (self.failed) return null;
            while (true) {
                const pre_depth = base.ptr_depth + self.parseStars();
                if (self.failed) return null;
                var is_fptr = false;
                var fsig: u16 = 0;
                var fstr: Str = .{};
                var fname_line: u32 = self.cur().line;
                var is_ptr = false;
                var fdepth: u8 = 0;
                var is_array = false;
                var arr_len: u32 = 0;
                var adims: [astm.MAX_ARR_DIMS]u32 = @splat(0);
                var andims: u8 = 0;
                var pa: ?PtrArrDecl = null;
                if (self.looksLikePtrArrDecl()) {
                    pa = self.parsePtrArrDecl(256) orelse return null;
                    fstr = pa.?.name;
                    fdepth = 1;
                    is_ptr = true;
                }
                if (self.looksLikeFnPtrDecl() and pa == null) {
                    var retSpec = base;
                    retSpec.ptr_depth = pre_depth;
                    const fpd = self.parseFnPtrDecl(retSpec) orelse return null;
                    is_fptr = true;
                    fsig = fpd.sig;
                    fstr = fpd.name;
                    fdepth = fpd.ptr_depth;
                    is_ptr = false;
                    is_array = fpd.arr_ndims > 0;
                    arr_len = if (is_array) fpd.arr_dims[0] else 0;
                    adims = fpd.arr_dims;
                    andims = fpd.arr_ndims;
                } else {
                    fdepth = pre_depth;
                    if (fdepth > 3) {
                        self.fail(self.cur().line, "pointer nesting deeper than 3 is not supported", .{});
                        return null;
                    }
                    if (base.is_func and fdepth > 0) {
                        is_fptr = true;
                        fsig = base.sig;
                        is_ptr = false;
                        if (self.check(.ident)) {
                            const fname = self.bump();
                            fstr = self.strOf(fname);
                            fname_line = fname.line;
                        }
                    } else if (!base.is_func) {
                    is_fptr = base.fptr;
                    fsig = base.sig;
                    if (base.is_void and fdepth == 0 and !is_fptr) {
                        self.fail(self.cur().line, "field cannot have type void", .{});
                        return null;
                    }
                    is_ptr = fdepth > 0 and !is_fptr;
                    if (base.is_struct and !is_ptr and !is_fptr) {
                        if (base.struct_id == sid) {
                            self.fail(self.cur().line, "struct/union cannot contain itself by value", .{});
                            return null;
                        }
                        if (!self.ast.structs[base.struct_id - 1].complete) {
                            self.fail(self.cur().line, "field has incomplete struct type", .{});
                            return null;
                        }
                    }
                    if (self.check(.ident)) {
                        const fname = self.bump();
                        fstr = self.strOf(fname);
                        fname_line = fname.line;
                    }
                    if (pa == null and self.check(.lbracket)) {
                        const decl = self.parseArrDims(1000000, false) orelse return null;
                        const arr = self.mergeArrDims(base, decl) orelse return null;
                        is_array = true;
                        arr_len = arr.dims[0];
                        adims = arr.dims;
                        andims = arr.n;
                    } else if (base.arr_ndims > 0 and fdepth == 0) {
                        is_array = true;
                        arr_len = base.arr_dims[0];
                        adims = base.arr_dims;
                        andims = base.arr_ndims;
                    }
                    if (base.arr_ndims > 0 and fdepth > 0) {
                        adims = base.arr_dims;
                        andims = base.arr_ndims;
                    }
                    }
                    if (base.is_func and !is_fptr) {
                        self.fail(fname_line, "field cannot have function type (use a pointer)", .{});
                        return null;
                    }
                    fdepth = if (is_fptr) (if (base.is_func) fdepth - 1 else fdepth) else fdepth;
                }
                if (pa != null) {
                    adims = pa.?.arr.dims;
                    andims = pa.?.arr.n;
                }
                var sa: SizeAlign = undefined;
                if (is_fptr) {
                    var fsz: u32 = 8;
                    var fk: u8 = 0;
                    while (fk < andims) : (fk += 1) fsz *= adims[fk];
                    sa = .{ .size = fsz, .align_ = 8 };
                } else {
                    const arr = ArrDims{ .n = andims, .dims = adims, .total = if (andims > 0) blk: {
                        var t: u32 = 1;
                        var k: u8 = 0;
                        while (k < andims) : (k += 1) t *= adims[k];
                        break :blk t;
                    } else 1 };
                    sa = self.typeSizeAlign(base, is_ptr, arr) orelse {
                        self.fail(fname_line, "field has incomplete struct type", .{});
                        return null;
                    };
                }
                var is_bitfield = false;
                var bit_width: u8 = 0;
                var bit_offset: u8 = 0;
                storage_bits = 0;
                if (self.accept(.colon)) {
                    if (is_fptr or is_ptr or is_array or base.is_float or base.is_struct or base.bits == 0) {
                        self.fail(fname_line, "bitfield must have an integer type", .{});
                        return null;
                    }
                    const wnode = self.parseConditional();
                    if (self.failed) return null;
                    var w: i32 = 0;
                    if (!self.evalConstNode(wnode, &w) or w < 0 or w > @as(i32, base.bits)) {
                        self.fail(fname_line, "invalid bitfield width", .{});
                        return null;
                    }
                    if (w == 0 and fstr.len > 0) {
                        self.fail(fname_line, "named bitfield must have a positive width", .{});
                        return null;
                    }
                    is_bitfield = true;
                    bit_width = @intCast(w);
                    storage_bits = base.bits;
                }
                if (is_bitfield) {
                    const ubits: u32 = storage_bits;
                    const u_align: u32 = @min(ubits / 8, 8);
                    if (is_union) {
                        max_align = @max(max_align, u_align);
                        max_size = @max(max_size, ubits / 8);
                        bit_offset = 0;
                        field_off = 0;
                    } else if (bit_width == 0) {
                        // Zero-width bitfield: end the current storage unit and
                        // align the next field to this type's boundary.
                        if (cur_bit > 0) {
                            cur_off = alignUp(cur_off, unit_align) + unit_bits / 8;
                            cur_bit = 0;
                            unit_bits = 0;
                        }
                        cur_off = alignUp(cur_off, u_align);
                        max_align = @max(max_align, u_align);
                        max_size = @max(max_size, cur_off);
                    } else {
                        if (cur_bit > 0 and (cur_bit + bit_width > unit_bits or ubits != unit_bits or u_align != unit_align)) {
                            cur_off = alignUp(cur_off, unit_align) + unit_bits / 8;
                            cur_bit = 0;
                            unit_bits = 0;
                        }
                        if (cur_bit == 0) {
                            cur_off = alignUp(cur_off, u_align);
                            unit_bits = ubits;
                            unit_align = u_align;
                            max_align = @max(max_align, u_align);
                        }
                        field_off = cur_off;
                        bit_offset = @intCast(cur_bit);
                        cur_bit += bit_width;
                        if (cur_bit >= unit_bits) {
                            cur_off = alignUp(cur_off, unit_align) + unit_bits / 8;
                            cur_bit = 0;
                            unit_bits = 0;
                        }
                        max_size = @max(max_size, cur_off);
                    }
                    if (fstr.len == 0) {
                        if (!self.accept(.comma)) break;
                        continue;
                    }
                } else {
                    if (!is_union and cur_bit > 0) {
                        cur_off = alignUp(cur_off, unit_align) + unit_bits / 8;
                        cur_bit = 0;
                        unit_bits = 0;
                    }
                    if (is_union) {
                        field_off = 0;
                        max_align = @max(max_align, sa.align_);
                        max_size = @max(max_size, sa.size);
                    } else {
                        field_off = alignUp(cur_off, sa.align_);
                        cur_off = field_off + sa.size;
                        max_align = @max(max_align, sa.align_);
                        max_size = @max(max_size, cur_off);
                    }
                    if (field_off + sa.size > astm.MAX_STRUCT_BYTES) {
                        self.fail(fname_line, "struct exceeds {d} bytes", .{astm.MAX_STRUCT_BYTES});
                        return null;
                    }
                }
                // C11 6.7.2.1p13: an unnamed member of struct/union type is an
                // anonymous member; its own members become members of the
                // enclosing aggregate (promoted, at the anonymous member's
                // offset). Reusing FieldDef copies keeps the whole back end
                // unaware of the construct.
                if (!is_bitfield and fstr.len == 0 and fdepth == 0 and !is_fptr and !is_array and
                    base.is_struct and base.struct_id != 0 and base.struct_id != sid)
                {
                    const inner = self.ast.structs[base.struct_id - 1];
                    if (!inner.complete) {
                        self.fail(fname_line, "anonymous member has incomplete struct type", .{});
                        return null;
                    }
                    if (!self.ast.ensureStructFields(@as(usize, sid - 1), @as(usize, sd.nfields) + @as(usize, inner.nfields))) {
                        self.fail(fname_line, "out of memory for struct fields", .{});
                        return null;
                    }
                    var j: u32 = 0;
                    while (j < inner.nfields) : (j += 1) {
                        var nf = inner.fields[j];
                        nf.offset += field_off;
                        sd.fields[sd.nfields] = nf;
                        sd.nfields += 1;
                    }
                    break;
                }
                if (!self.ast.ensureStructFields(@as(usize, sid - 1), @as(usize, sd.nfields) + 1)) {
                    self.fail(fname_line, "out of memory for struct fields", .{});
                    return null;
                }
                var k: u32 = 0;
                while (k < sd.nfields) : (k += 1) {
                    if (std.mem.eql(u8, self.ast.slice(self.src, sd.fields[k].name), self.ast.slice(self.src, fstr))) {
                        self.fail(fname_line, "duplicate struct field '{s}'", .{self.ast.slice(self.src, fstr)});
                        return null;
                    }
                }
                sd.fields[sd.nfields] = .{
                    .name = fstr,
                    .ty_bits = if (is_fptr) target.ptr_bits else if (base.is_struct) 0 else base.bits,
                    .ty_unsigned = if (is_fptr) false else base.unsigned,
                    .ty_float = if (is_fptr) false else base.is_float,
                    .struct_id = if (is_fptr) 0 else base.struct_id,
                    .is_ptr = is_ptr,
                    .ptr_depth = fdepth,
                    .fptr = is_fptr,
                    .sig = fsig,
                    .is_array = is_array,
                    .arr_len = arr_len,
                    .arr_dims = adims,
                    .arr_ndims = andims,
                    .ptr_to_arr = pa != null or (base.arr_ndims > 0 and fdepth > 0),
                    .offset = field_off,
                    .is_bitfield = is_bitfield,
                    .bit_width = bit_width,
                    .bit_offset = bit_offset,
                    .storage_bits = storage_bits,
                };
                sd.nfields += 1;
                if (!self.accept(.comma)) break;
            }
            if (!self.expect(.semi, "';' after struct field")) return null;
        }
        if (!self.expect(.rbrace, "'}'")) return null;
        if (sd.nfields == 0) {
            self.fail(tag_line, "struct/union must have at least one field", .{});
            return null;
        }
        if (cur_bit > 0) {
            cur_off = alignUp(cur_off, unit_align) + unit_bits / 8;
            cur_bit = 0;
            max_size = @max(max_size, cur_off);
        }
        sd.align_ = max_align;
        sd.size = alignUp(max_size, max_align);
        sd.complete = true;
        return sid;
    }

    fn parseFuncDefRest(self: *Parser, base: TypeSpec) void {
        if (!self.check(.ident)) {
            self.fail(self.cur().line, "expected function name", .{});
            return;
        }
        const name_tok = self.bump();
        if (!self.expect(.lparen, "'('")) return;

        var fd: astm.FuncDef = .{
            .name = self.strOf(name_tok),
            .is_static = base.is_static,
            .ret_void = base.is_void and base.ptr_depth == 0,
            .ret_bits = base.bits,
            .ret_unsigned = base.unsigned,
            .ret_float = base.is_float,
            .ret_struct = base.struct_id,
            .ret_ptr = base.ptr_depth > 0 and !base.fptr,
            .ret_ptr_depth = base.ptr_depth,
            .ret_fptr = base.fptr,
            .ret_sig = base.sig,
        };
        if (!self.check(.rparen)) {
            if (self.check(.kw_void) and self.pos + 1 < self.toks.len and self.toks[self.pos + 1].kind == .rparen) {
                _ = self.bump(); // (void)
            } else {
                while (true) {
                    if (self.checkEllipsis()) {
                        if (fd.nparams == 0) {
                            self.fail(self.cur().line, "variadic function requires at least one named parameter", .{});
                            return;
                        }
                        self.eatEllipsis();
                        fd.variadic = true;
                        break;
                    }
                    const pb = self.parseBaseSpec();
                    if (self.failed) return;
                    const pdepth = pb.ptr_depth + self.parseStars();
                    if (self.failed) return;
                    const pname_tok: ?Token = if (self.check(.ident)) self.bump() else null;
                    const pa = self.parseParamArray(pb, pdepth) orelse return;
                    const p_arr_depth = pa.pdepth;
                    if (p_arr_depth > 3) {
                        self.fail(self.cur().line, "pointer nesting deeper than 3 is not supported", .{});
                        return;
                    }
                    if (p_arr_depth > 3) {
                        self.fail(self.cur().line, "parameter pointer nesting too deep", .{});
                        return;
                    }
                    var pptr = false;
                    var p_fptr = false;
                    var p_sig: u16 = 0;
                    var pname = self.cur();
                    if (self.looksLikeFnPtrDecl()) {
                        var retSpec = pb;
                        retSpec.ptr_depth = pdepth;
                        const fpd = self.parseFnPtrDecl(retSpec) orelse return;
                        pname = self.cur();
                        p_fptr = true;
                        p_sig = fpd.sig;
                        if (fd.nparams >= astm.MAX_PARAMS) {
                            self.fail(pname.line, "prototype supports at most {d} parameters", .{astm.MAX_PARAMS});
                            return;
                        }
                        fd.params[fd.nparams] = fpd.name;
                        const pdep: u8 = if (fpd.arr_ndims > 0) fpd.ptr_depth + 1 else fpd.ptr_depth;
                        fd.param_ptr[fd.nparams] = pdep > 0;
                        fd.param_depth[fd.nparams] = pdep;
                        fd.param_bits[fd.nparams] = 64;
                        fd.param_unsigned[fd.nparams] = false;
                        fd.param_float[fd.nparams] = false;
                        fd.param_struct[fd.nparams] = 0;
                        fd.param_fptr[fd.nparams] = true;
                        fd.param_sig[fd.nparams] = p_sig;
                        fd.nparams += 1;
                        if (!self.accept(.comma)) break;
                        continue;
                    }
                    var p_f_extra: u8 = p_arr_depth;
                    if (pb.fptr) {
                        p_fptr = true;
                        p_sig = pb.sig;
                    } else if (pb.is_func) {
                        p_fptr = true;
                        p_sig = pb.sig;
                        p_f_extra = if (pa.ndims > 0 or pdepth == 0) 0 else pdepth - 1;
                    } else {
                        if (pb.is_void and p_arr_depth == 0 and pa.ndims == 0) {
                            self.fail(self.cur().line, "parameter cannot have type void", .{});
                            return;
                        }
                        pptr = p_arr_depth > 0;
                    }
                    // A parameter may leave its name out in a prototype
                    // (`int foo(int);`); only a definition needs names, which
                    // finishFuncDefBody checks.
                    if (fd.nparams >= astm.MAX_PARAMS) {
                        self.fail(self.cur().line, "prototype supports at most {d} parameters", .{astm.MAX_PARAMS});
                        return;
                    }
                    fd.params[fd.nparams] = if (pname_tok) |p| self.strOf(p) else .{};
                    fd.param_ptr[fd.nparams] = if (p_fptr) p_f_extra > 0 else pptr;
                    fd.param_depth[fd.nparams] = if (p_fptr) p_f_extra else p_arr_depth;
                    fd.param_bits[fd.nparams] = if (p_fptr) target.ptr_bits else pb.bits;
                    fd.param_unsigned[fd.nparams] = if (p_fptr) false else pb.unsigned;
                    fd.param_float[fd.nparams] = if (p_fptr) false else pb.is_float;
                    fd.param_struct[fd.nparams] = if (p_fptr) 0 else pb.struct_id;
                    fd.param_fptr[fd.nparams] = p_fptr;
                    fd.param_sig[fd.nparams] = p_sig;
                    fd.param_arr_dims[fd.nparams] = pa.dims;
                    fd.param_arr_ndims[fd.nparams] = pa.ndims;
                    fd.nparams += 1;
                    if (!self.accept(.comma)) break;
                }
            }
        }
        if (!self.expect(.rparen, "')'")) return;
        self.finishFuncDefBody(&fd, name_tok.line);
    }

    fn finishFuncDefBody(self: *Parser, fdp: *astm.FuncDef, line: u32) void {
        var fd = fdp.*;
        if (self.accept(.semi)) {
            fd.body = NO_NODE;
        } else {
            fd.body = self.parseBlock();
            if (self.failed) return;
            var pi: u32 = 0;
            while (pi < fd.nparams) : (pi += 1) {
                if (fd.params[pi].len == 0) {
                    self.fail(line, "parameter name omitted in function definition", .{});
                    return;
                }
            }
        }
        if (!self.ast.ensureFuncsCap(@as(usize, self.ast.nfuncs) + 1)) {
            self.fail(line, "out of memory for function list", .{});
            return;
        }
        self.ast.funcs[self.ast.nfuncs] = fd;
        self.ast.nfuncs += 1;
    }

    fn isFloatText(t: []const u8) bool {
        if (t.len >= 2 and t[0] == '0' and (t[1] == 'x' or t[1] == 'X')) return false;
        for (t) |c| {
            if (c == '.' or c == 'e' or c == 'E') return true;
        }
        return false;
    }

    const IntLit = struct { v: u64, bits: u8, unsigned: bool };

    fn isHexChar(c: u8) bool {
        return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
    }

    /// Parse an integer token (hex/octal/decimal digits + u/U/l/L suffix) and
    /// derive its C type (int, unsigned int, long long, unsigned long long).
    fn parseIntLit(self: *Parser, t: Token) ?IntLit {
        if (isFloatText(t.text)) {
            self.fail(t.line, "integer constant expected", .{});
            return null;
        }
        const text = t.text;
        var v: u64 = 0;
        var i: usize = 0;
        var base: u64 = 10;
        if (text.len >= 2 and text[0] == '0' and (text[1] == 'x' or text[1] == 'X')) {
            base = 16;
            i = 2;
            if (i >= text.len or !isHexChar(text[i])) {
                self.fail(t.line, "invalid hexadecimal literal", .{});
                return null;
            }
            while (i < text.len) : (i += 1) {
                const c = text[i];
                if (!isHexChar(c)) break;
                const d: u64 = if (c >= '0' and c <= '9') c - '0' else if (c >= 'a' and c <= 'f') c - 'a' + 10 else c - 'A' + 10;
                if (v > (std.math.maxInt(u64) - d) / 16) {
                    self.fail(t.line, "integer literal out of range", .{});
                    return null;
                }
                v = v * 16 + d;
            }
        } else {
            var j: usize = 0;
            while (j < text.len and text[j] >= '0' and text[j] <= '9') j += 1;
            if (j == 0) {
                self.fail(t.line, "integer constant expected", .{});
                return null;
            }
            if (j > 1 and text[0] == '0') {
                base = 8;
                var k: usize = 1;
                while (k < j) : (k += 1) {
                    if (text[k] < '0' or text[k] > '7') {
                        self.fail(t.line, "invalid digit in octal literal", .{});
                        return null;
                    }
                }
            }
            i = 0;
            while (i < j) : (i += 1) {
                const d: u64 = text[i] - '0';
                if (v > (std.math.maxInt(u64) - d) / base) {
                    self.fail(t.line, "integer literal out of range", .{});
                    return null;
                }
                v = v * base + d;
            }
        }
        var has_u = false;
        var lcount: u8 = 0;
        while (i < text.len) : (i += 1) {
            const c = text[i];
            if (c == 'u' or c == 'U') {
                if (has_u) {
                    self.fail(t.line, "invalid suffix on integer constant", .{});
                    return null;
                }
                has_u = true;
            } else if (c == 'l' or c == 'L') {
                if (lcount >= 2) {
                    self.fail(t.line, "invalid suffix on integer constant", .{});
                    return null;
                }
                lcount += 1;
            } else {
                self.fail(t.line, "invalid suffix on integer constant", .{});
                return null;
            }
        }
        var bits: u8 = 32;
        var unsigned = false;
        if (has_u) {
            unsigned = true;
            bits = if (lcount >= 2 or v > 0xffffffff) 64 else 32;
        } else if (lcount >= 2) {
            bits = 64;
            unsigned = v > 0x7fffffffffffffff;
        } else if (base == 10) {
            if (v <= 0x7fffffff) {
                bits = 32;
            } else if (v <= 0x7fffffffffffffff) {
                bits = 64;
            } else {
                bits = 64;
                unsigned = true;
            }
        } else {
            if (v <= 0x7fffffff) {
                bits = 32;
            } else if (v <= 0xffffffff) {
                bits = 32;
                unsigned = true;
            } else if (v <= 0x7fffffffffffffff) {
                bits = 64;
            } else {
                bits = 64;
                unsigned = true;
            }
        }
        if (target.narrow_i64 and bits == 64 and v <= 0xffffffff) {
            // `--i64-narrow`: a 64-bit literal that still fits 32 bits is typed
            // 32-bit so the 32-bit backend can materialize it.
            bits = 32;
            unsigned = unsigned or v > 0x7fffffff;
        }
        return .{ .v = v, .bits = bits, .unsigned = unsigned };
    }
    fn numText(self: *Parser, t: Token) ?i64 {
        const lit = self.parseIntLit(t) orelse return null;
        if (lit.v > 0x7fffffffffffffff) {
            self.fail(t.line, "integer literal out of range", .{});
            return null;
        }
        return @intCast(lit.v);
    }

    fn isLvalueNode(self: *const Parser, n: u32) bool {
        if (n == NO_NODE or n >= self.ast.nnodes) return false;
        return switch (self.ast.nodes[n].kind) {
            .var_ref, .index, .member => true,
            .unary => @as(astm.UnOp, @enumFromInt(self.ast.nodes[n].val)) == .deref,
            else => false,
        };
    }

    /// `int a = 1, b[4] = {1, 2}, *p;` at file scope.
    fn parseGlobalDeclList(self: *Parser, base: TypeSpec) void {
        while (true) {
            var g: astm.GlobalDef = .{
                .line = self.cur().line,
                .ty_bits = base.bits,
                .ty_unsigned = base.unsigned,
                .ty_float = base.is_float,
                .struct_id = base.struct_id,
                .is_static = base.is_static,
                .is_extern = base.is_extern,
            };
            const start_line = self.cur().line;
            const pre_depth = base.ptr_depth + self.parseStars();
            if (self.failed) return;
            var is_fptr = false;
            var fsig: u16 = 0;
            var fp_extra: u8 = 0;
            var fp_dims: [astm.MAX_ARR_DIMS]u32 = @splat(0);
            var fp_ndims: u8 = 0;
            var gdepth: u8 = 0;
            var pa: ?PtrArrDecl = null;
            if (self.looksLikePtrArrDecl()) {
                pa = self.parsePtrArrDecl(4096) orelse return;
                g.name = pa.?.name;
                g.line = start_line;
                gdepth = 1;
                g.ptr_to_arr = true;
                g.arr_dims = pa.?.arr.dims;
                g.arr_ndims = pa.?.arr.n;
                g.arr_len = if (pa.?.arr.n > 0) pa.?.arr.dims[0] else 0;
            } else if (self.looksLikeFnPtrDecl()) {
                var retSpec = base;
                retSpec.ptr_depth = pre_depth;
                const fpd = self.parseFnPtrDecl(retSpec) orelse return;
                is_fptr = true;
                fsig = fpd.sig;
                fp_extra = fpd.ptr_depth;
                fp_dims = fpd.arr_dims;
                fp_ndims = fpd.arr_ndims;
                g.name = fpd.name;
                g.line = start_line;
            } else {
                gdepth = pre_depth;
                if (gdepth > 3) {
                    self.fail(self.cur().line, "pointer nesting deeper than 3 is not supported", .{});
                    return;
                }
                is_fptr = base.fptr or base.is_func;
                fsig = base.sig;
                if (base.is_func) {
                    if (gdepth == 0) {
                        self.fail(self.cur().line, "variable cannot have function type (use a pointer)", .{});
                        return;
                    }
                    fp_extra = gdepth - 1;
                } else if (base.fptr) {
                    fp_extra = pre_depth;
                }
                if (base.is_void and gdepth == 0 and !is_fptr) {
                    self.fail(self.cur().line, "variable cannot have type void", .{});
                    return;
                }
                if (base.is_struct and gdepth == 0 and !is_fptr and !self.ast.structs[base.struct_id - 1].complete) {
                    self.fail(self.cur().line, "variable has incomplete struct type", .{});
                    return;
                }
                if (!self.check(.ident)) {
                    self.fail(self.cur().line, "expected variable name", .{});
                    return;
                }
                const name = self.bump();
                g.name = self.strOf(name);
                g.line = name.line;
            }
            g.is_ptr = gdepth > 0 and !is_fptr;
            g.ptr_depth = if (is_fptr) fp_extra else gdepth;
            g.fptr = is_fptr;
            g.sig = fsig;
            g.ptr_to_arr = !is_fptr and (g.ptr_to_arr or (base.arr_ndims > 0 and gdepth > 0));
            if (g.ptr_to_arr and pa == null) {
                g.arr_dims = base.arr_dims;
                g.arr_ndims = base.arr_ndims;
            }

            var unspec = false;
            var adims: [astm.MAX_ARR_DIMS]u32 = @splat(0);
            var andims: u8 = 0;
            if (pa == null and self.check(.lbracket)) {
                if (self.pos + 1 < self.toks.len and self.toks[self.pos + 1].kind == .rbracket) {
                    _ = self.bump();
                    _ = self.bump();
                    unspec = true;
                    adims[0] = 0;
                    andims = 1;
                    var bi: u8 = 0;
                    while (bi < base.arr_ndims and andims < astm.MAX_ARR_DIMS) : (bi += 1) {
                        adims[andims] = base.arr_dims[bi];
                        andims += 1;
                    }
                    if (self.check(.lbracket)) {
                        const rest = self.parseArrDims(1000000, false) orelse return;
                        var ri: u8 = 0;
                        while (ri < rest.n and andims < astm.MAX_ARR_DIMS) : (ri += 1) {
                            adims[andims] = rest.dims[ri];
                            andims += 1;
                        }
                    }
                    if (self.check(.lbracket)) {
                        const rest = self.parseArrDims(1000000, false) orelse return;
                        var ri: u8 = 0;
                        while (ri < rest.n and andims < astm.MAX_ARR_DIMS) : (ri += 1) {
                            adims[andims] = rest.dims[ri];
                            andims += 1;
                        }
                    }
                } else {
                    const decl = self.parseArrDims(1000000, false) orelse return;
                    const arr = self.mergeArrDims(base, decl) orelse return;
                    adims = arr.dims;
                    andims = arr.n;
                }
                g.is_array = true;
                g.arr_len = if (andims > 0) adims[0] else 0;
                g.arr_dims = adims;
                g.arr_ndims = andims;
            } else if (base.arr_ndims > 0 and gdepth == 0) {
                g.is_array = true;
                g.arr_len = base.arr_dims[0];
                g.arr_dims = base.arr_dims;
                g.arr_ndims = base.arr_ndims;
            }
            if (is_fptr and fp_ndims > 0) {
                g.is_array = true;
                g.arr_dims = fp_dims;
                g.arr_ndims = fp_ndims;
                g.arr_len = fp_dims[0];
            }
            if (is_fptr) g.ptr_to_arr = false;
            if (self.accept(.assign)) {
                g.init = self.parseInitializer();
                if (self.failed) return;
            }
            if (unspec) {
                if (g.is_extern and g.init == NO_NODE) {
                    g.arr_len = 0;
                    g.arr_dims[0] = 0;
                } else if (g.init != NO_NODE and self.ast.nodes[g.init].kind == .str_lit and base.bits == 8 and g.ptr_depth == 0) {
                    g.arr_len = self.ast.nodes[g.init].name_len + 1;
                    g.arr_dims[0] = g.arr_len;
                    g.arr_ndims = 1;
                } else if (g.init != NO_NODE and self.ast.nodes[g.init].kind == .init_list and g.arr_ndims == 1) {
                    var cnt: u32 = 0;
                    var it = self.ast.nodes[g.init].a;
                    while (it != NO_NODE) : (it = self.ast.nodes[it].next) cnt += 1;
                    g.arr_len = cnt;
                    g.arr_dims[0] = cnt;
                    g.arr_ndims = 1;
                } else {
                    self.fail(g.line, "unspecified array size requires an extern declaration, char string or 1D brace initializer", .{});
                    return;
                }
            }
            if (!self.ast.ensureGlobalsCap(@as(usize, self.ast.nglobals) + 1)) {
                self.fail(g.line, "out of memory for global declarations", .{});
                return;
            }
            self.ast.globals[self.ast.nglobals] = g;
            self.ast.nglobals += 1;
            if (!self.accept(.comma)) break;
        }
        if (!self.expect(.semi, "';' after declaration")) return;
    }

    fn parseInitializer(self: *Parser) u32 {
        if (self.check(.lbrace)) {
            const open = self.bump();
            var first: u32 = NO_NODE;
            var last: u32 = NO_NODE;
            while (!self.check(.rbrace) and !self.check(.eof)) {
                const e = self.parseInitializer();
                if (self.failed) return NO_NODE;
                if (first == NO_NODE) first = e else self.ast.nodes[last].next = e;
                last = e;
                if (!self.accept(.comma)) break;
            }
            if (!self.expect(.rbrace, "'}'")) return NO_NODE;
            return self.mk(.{ .kind = .init_list, .line = open.line, .a = first });
        }
        return self.parseAssignExpr();
    }

    // ---- statements -------------------------------------------------------

    fn parseBlock(self: *Parser) u32 {
        const open = self.cur();
        if (!self.expect(.lbrace, "'{'")) return NO_NODE;
        var first: u32 = NO_NODE;
        var last: u32 = NO_NODE;
        while (!self.failed and !self.check(.rbrace) and !self.check(.eof)) {
            const s = self.parseStmt();
            if (self.failed or s == NO_NODE) break;
            if (first == NO_NODE) first = s else self.ast.nodes[last].next = s;
            last = s;
        }
        if (!self.expect(.rbrace, "'}'")) return NO_NODE;
        return self.mk(.{ .kind = .block, .line = open.line, .a = first });
    }

    /// Declaration statement with one or more declarators.
    fn parseDeclGroup(self: *Parser) u32 {
        const t = self.cur();
        const base = self.parseBaseSpec();
        if (self.failed) return NO_NODE;
        var first: u32 = NO_NODE;
        var last: u32 = NO_NODE;
        while (true) {
            const start_line = self.cur().line;
            const pre_depth = base.ptr_depth + self.parseStars();
            if (self.failed) return NO_NODE;
            var is_fptr = false;
            var fsig: u16 = 0;
            var fp_extra: u8 = 0;
            var fp_dims: [astm.MAX_ARR_DIMS]u32 = @splat(0);
            var fp_ndims: u8 = 0;
            var ddepth: u8 = 0;
            var name_str: Str = .{};
            var name_line: u32 = start_line;
            var pa: ?PtrArrDecl = null;
            if (self.looksLikePtrArrDecl()) {
                pa = self.parsePtrArrDecl(4096) orelse return NO_NODE;
                name_str = pa.?.name;
                ddepth = 1;
            } else if (self.looksLikeFnPtrDecl()) {
                var retSpec = base;
                retSpec.ptr_depth = pre_depth;
                const fpd = self.parseFnPtrDecl(retSpec) orelse return NO_NODE;
                is_fptr = true;
                fsig = fpd.sig;
                fp_extra = fpd.ptr_depth;
                fp_dims = fpd.arr_dims;
                fp_ndims = fpd.arr_ndims;
                name_str = fpd.name;
                name_line = start_line;
            } else {
                ddepth = pre_depth;
                if (ddepth > 3) {
                    self.fail(self.cur().line, "pointer nesting deeper than 3 is not supported", .{});
                    return NO_NODE;
                }
                is_fptr = base.fptr or base.is_func;
                fsig = base.sig;
                if (base.is_func) {
                    if (ddepth == 0) {
                        self.fail(self.cur().line, "variable cannot have function type (use a pointer)", .{});
                        return NO_NODE;
                    }
                    fp_extra = ddepth - 1;
                } else if (base.fptr) {
                    fp_extra = pre_depth;
                }
                if (base.is_void and ddepth == 0 and !is_fptr) {
                    self.fail(t.line, "variable cannot have type void", .{});
                    return NO_NODE;
                }
                if (base.is_struct and ddepth == 0 and !is_fptr and !self.ast.structs[base.struct_id - 1].complete) {
                    self.fail(self.cur().line, "variable has incomplete struct type", .{});
                    return NO_NODE;
                }
                if (!self.check(.ident)) {
                    self.fail(self.cur().line, "expected variable name", .{});
                    return NO_NODE;
                }
                const name = self.bump();
                name_str = self.strOf(name);
                name_line = name.line;
            }
            const is_ptr = ddepth > 0 and !is_fptr;
            var is_array = false;
            var arr_len: u32 = 0;
            var adims: [astm.MAX_ARR_DIMS]u32 = @splat(0);
            var andims: u8 = 0;
            var unspec = false;
            if (pa == null and self.check(.lbracket)) {
                if (self.pos + 1 < self.toks.len and self.toks[self.pos + 1].kind == .rbracket) {
                    _ = self.bump();
                    _ = self.bump();
                    unspec = true;
                    is_array = true;
                    arr_len = 0;
                    adims[0] = 0;
                    andims = 1;
                    var bi: u8 = 0;
                    while (bi < base.arr_ndims and andims < astm.MAX_ARR_DIMS) : (bi += 1) {
                        adims[andims] = base.arr_dims[bi];
                        andims += 1;
                    }
                } else {
                    const decl = self.parseArrDims(1000000, base.is_extern) orelse return NO_NODE;
                    const arr = self.mergeArrDims(base, decl) orelse return NO_NODE;
                    adims = arr.dims;
                    andims = arr.n;
                    is_array = true;
                    arr_len = adims[0];
                }
            } else if (base.arr_ndims > 0 and ddepth == 0) {
                is_array = true;
                adims = base.arr_dims;
                andims = base.arr_ndims;
                arr_len = adims[0];
            }
            if (pa != null) {
                adims = pa.?.arr.dims;
                andims = pa.?.arr.n;
            }
            if (is_fptr and fp_ndims > 0) {
                is_array = true;
                arr_len = fp_dims[0];
                adims = fp_dims;
                andims = fp_ndims;
            }
            const ptr_to_arr = !is_fptr and (pa != null or (base.arr_ndims > 0 and ddepth > 0));
            if (ptr_to_arr and pa == null) {
                adims = base.arr_dims;
                andims = base.arr_ndims;
            }
            var init_node: u32 = NO_NODE;
            if (self.accept(.assign)) {
                init_node = self.parseInitializer();
                if (self.failed) return NO_NODE;
            }
            if (unspec) {
                if (base.is_extern and init_node == NO_NODE) {
                    arr_len = 0;
                    adims[0] = 0;
                    andims = 1;
                } else if (init_node != NO_NODE and self.ast.nodes[init_node].kind == .str_lit and base.bits == 8 and ddepth == 0) {
                    arr_len = self.ast.nodes[init_node].name_len + 1;
                    adims[0] = arr_len;
                    andims = 1;
                } else if (init_node != NO_NODE and self.ast.nodes[init_node].kind == .init_list and andims == 1) {
                    var cnt: u32 = 0;
                    var it = self.ast.nodes[init_node].a;
                    while (it != NO_NODE) : (it = self.ast.nodes[it].next) cnt += 1;
                    arr_len = cnt;
                    adims[0] = cnt;
                } else {
                    self.fail(name_line, "unspecified array size requires an extern declaration, char string or 1D brace initializer", .{});
                    return NO_NODE;
                }
            }
            const d = self.mk(.{
                .kind = .decl,
                .line = name_line,
                .name_off = name_str.off,
                .name_len = name_str.len,
                .b = init_node,
                .is_ptr = is_ptr,
                .ptr_depth = if (is_fptr) fp_extra else ddepth,
                .fptr = is_fptr,
                .sig = fsig,
                .is_array = is_array,
                .arr_len = arr_len,
                .arr_dims = adims,
                .arr_ndims = andims,
                .ptr_to_arr = ptr_to_arr,
                .ty_bits = if (is_fptr) target.ptr_bits else base.bits,
                .ty_unsigned = if (is_fptr) false else base.unsigned,
                .ty_float = if (is_fptr) false else base.is_float,
                .struct_id = if (is_fptr) 0 else base.struct_id,
                .is_static = base.is_static,
                .is_extern = base.is_extern,
            });
            if (self.failed) return NO_NODE;
            if (first == NO_NODE) first = d else self.ast.nodes[last].next = d;
            last = d;
            if (!self.accept(.comma)) break;
        }
        if (!self.expect(.semi, "';'")) return NO_NODE;
        if (first != NO_NODE and self.ast.nodes[first].next == NO_NODE) return first;
        return self.mk(.{ .kind = .decl_group, .line = t.line, .a = first });
    }

    /// `_Static_assert ( constant-expression , string-literal ) ;` — nothing is
    /// emitted; the condition is diagnosed only when it folds to a constant
    /// here (conditions using sizeof or anything else unmodelled are skipped
    /// instead of guessed at).
    fn parseStaticAssert(self: *Parser) bool {
        const t = self.bump();
        if (!self.expect(.lparen, "'(' after _Static_assert")) return false;
        const cond = self.parseAssignExpr();
        if (self.failed) return false;
        var msg: Str = .{ .off = 0, .len = 0 };
        if (self.accept(.comma)) {
            if (self.check(.str)) msg = self.strOf(self.bump());
        }
        if (!self.expect(.rparen, "')'")) return false;
        if (!self.expect(.semi, "';'")) return false;
        var v: i32 = 0;
        if (self.evalConstNode(cond, &v) and v == 0) {
            const text = if (msg.len >= 2) self.ast.slice(self.src, .{ .off = msg.off + 1, .len = msg.len - 2 }) else "";
            self.fail(t.line, "static assertion failed: {s}", .{text});
            return false;
        }
        return true;
    }

    fn parseStmt(self: *Parser) u32 {
        const t = self.cur();
        if (t.kind == .kw_static_assert) {
            _ = self.parseStaticAssert();
            if (self.failed) return NO_NODE;
            return self.mk(.{ .kind = .block, .line = t.line });
        }
        if (t.kind == .ident and self.pos + 1 < self.toks.len and self.toks[self.pos + 1].kind == .colon) {
            const name = self.bump();
            _ = self.bump(); // ':'
            const s = self.strOf(name);
            return self.mk(.{ .kind = .label, .line = t.line, .name_off = s.off, .name_len = s.len });
        }
        if (self.isTypeStartAt(self.pos)) {
            if (t.kind == .kw_enum and self.pos + 2 < self.toks.len and
                self.toks[self.pos + 1].kind == .ident and self.toks[self.pos + 2].kind == .lbrace)
            {
                self.fail(t.line, "enum definitions are only supported at file scope", .{});
                return NO_NODE;
            }
            return self.parseDeclGroup();
        }
        if (t.kind == .kw_typedef) {
            self.parseTypedefDef();
            if (self.failed) return NO_NODE;
            return self.mk(.{ .kind = .block, .line = t.line });
        }
        switch (t.kind) {
            .kw_return => {
                _ = self.bump();
                var e: u32 = NO_NODE;
                if (!self.check(.semi)) {
                    e = self.parseExpr();
                    if (self.failed) return NO_NODE;
                }
                if (!self.expect(.semi, "';'")) return NO_NODE;
                return self.mk(.{ .kind = .ret, .line = t.line, .a = e });
            },
            .kw_if => {
                _ = self.bump();
                if (!self.expect(.lparen, "'(' after if")) return NO_NODE;
                const cond = self.parseExpr();
                if (self.failed) return NO_NODE;
                if (!self.expect(.rparen, "')'")) return NO_NODE;
                const then_s = self.parseStmt();
                if (self.failed) return NO_NODE;
                var else_s: u32 = NO_NODE;
                if (self.accept(.kw_else)) {
                    else_s = self.parseStmt();
                    if (self.failed) return NO_NODE;
                }
                return self.mk(.{ .kind = .if_, .line = t.line, .a = cond, .b = then_s, .c = else_s });
            },
            .kw_while => {
                _ = self.bump();
                if (!self.expect(.lparen, "'(' after while")) return NO_NODE;
                const cond = self.parseExpr();
                if (self.failed) return NO_NODE;
                if (!self.expect(.rparen, "')'")) return NO_NODE;
                const body = self.parseStmt();
                if (self.failed) return NO_NODE;
                return self.mk(.{ .kind = .while_, .line = t.line, .a = cond, .b = body });
            },
            .kw_do => {
                _ = self.bump();
                const body = self.parseStmt();
                if (self.failed) return NO_NODE;
                if (!self.expect(.kw_while, "'while' after do body")) return NO_NODE;
                if (!self.expect(.lparen, "'(' after while")) return NO_NODE;
                const cond = self.parseExpr();
                if (self.failed) return NO_NODE;
                if (!self.expect(.rparen, "')'")) return NO_NODE;
                if (!self.expect(.semi, "';' after do-while")) return NO_NODE;
                return self.mk(.{ .kind = .do_while, .line = t.line, .a = cond, .b = body });
            },
            .kw_for => {
                _ = self.bump();
                if (!self.expect(.lparen, "'(' after for")) return NO_NODE;
                var init_node: u32 = NO_NODE;
                if (self.accept(.semi)) {
                    init_node = NO_NODE;
                } else if (self.isTypeStartAt(self.pos)) {
                    init_node = self.parseDeclGroup();
                    if (self.failed) return NO_NODE;
                } else {
                    init_node = self.parseExpr();
                    if (self.failed) return NO_NODE;
                    if (!self.expect(.semi, "';' after for-init")) return NO_NODE;
                }
                var cond: u32 = NO_NODE;
                if (!self.check(.semi)) {
                    cond = self.parseExpr();
                    if (self.failed) return NO_NODE;
                }
                if (!self.expect(.semi, "';' after for-condition")) return NO_NODE;
                var step: u32 = NO_NODE;
                if (!self.check(.rparen)) {
                    step = self.parseExpr();
                    if (self.failed) return NO_NODE;
                }
                if (!self.expect(.rparen, "')' after for")) return NO_NODE;
                const body = self.parseStmt();
                if (self.failed) return NO_NODE;
                return self.mk(.{ .kind = .for_, .line = t.line, .a = init_node, .b = cond, .c = step, .d = body });
            },
            .kw_break => {
                _ = self.bump();
                if (!self.expect(.semi, "';' after break")) return NO_NODE;
                return self.mk(.{ .kind = .break_, .line = t.line });
            },
            .kw_continue => {
                _ = self.bump();
                if (!self.expect(.semi, "';' after continue")) return NO_NODE;
                return self.mk(.{ .kind = .continue_, .line = t.line });
            },
            .kw_goto => {
                _ = self.bump();
                if (!self.check(.ident)) {
                    self.fail(self.cur().line, "expected label name after goto", .{});
                    return NO_NODE;
                }
                const l = self.bump();
                if (!self.expect(.semi, "';' after goto")) return NO_NODE;
                const s = self.strOf(l);
                return self.mk(.{ .kind = .goto_, .line = t.line, .name_off = s.off, .name_len = s.len });
            },
            .kw_switch => {
                _ = self.bump();
                if (!self.expect(.lparen, "'(' after switch")) return NO_NODE;
                const e = self.parseExpr();
                if (self.failed) return NO_NODE;
                if (!self.expect(.rparen, "')'")) return NO_NODE;
                const body = self.parseStmt();
                if (self.failed) return NO_NODE;
                return self.mk(.{ .kind = .switch_, .line = t.line, .a = e, .b = body });
            },
            .kw_case => {
                _ = self.bump();
                const e = self.parseExpr();
                if (self.failed) return NO_NODE;
                if (!self.expect(.colon, "':' after case")) return NO_NODE;
                return self.mk(.{ .kind = .case_label, .line = t.line, .a = e });
            },
            .kw_default => {
                _ = self.bump();
                if (!self.expect(.colon, "':' after default")) return NO_NODE;
                return self.mk(.{ .kind = .default_label, .line = t.line });
            },
            .lbrace => return self.parseBlock(),
            .semi => {
                _ = self.bump();
                return self.mk(.{ .kind = .block, .line = t.line });
            },
            else => {
                const e = self.parseExpr();
                if (self.failed) return NO_NODE;
                if (!self.expect(.semi, "';'")) return NO_NODE;
                return self.mk(.{ .kind = .expr_stmt, .line = t.line, .a = e });
            },
        }
    }

    // ---- expressions ------------------------------------------------------

    fn assignOpOf(k: lex.Kind) ?astm.AssignOp {
        return switch (k) {
            .assign => .plain,
            .pluseq => .add,
            .minuseq => .sub,
            .stareq => .mul,
            .slasheq => .div,
            .percenteq => .rem,
            .ampeq => .band,
            .pipeeq => .bor,
            .careteq => .bxor,
            .shleq => .shl,
            .shreq => .shr,
            else => null,
        };
    }

    fn parseExpr(self: *Parser) u32 {
        var lhs = self.parseAssignExpr();
        if (self.failed) return NO_NODE;
        while (self.accept(.comma)) {
            const rhs = self.parseAssignExpr();
            if (self.failed) return NO_NODE;
            lhs = self.mk(.{ .kind = .comma, .line = condLine(self, lhs), .a = lhs, .b = rhs });
            if (self.failed) return NO_NODE;
        }
        return lhs;
    }

    fn parseAssignExpr(self: *Parser) u32 {
        const lhs = self.parseConditional();
        if (self.failed) return NO_NODE;
        if (assignOpOf(self.cur().kind)) |op| {
            if (!self.isLvalueNode(lhs)) {
                self.fail(self.cur().line, "assignment target must be an lvalue", .{});
                return NO_NODE;
            }
            const t = self.bump();
            const rhs = self.parseAssignExpr();
            if (self.failed) return NO_NODE;
            const tag: i32 = @intFromEnum(op);
            return self.mk(.{ .kind = .assign, .line = t.line, .a = lhs, .b = rhs, .val = tag });
        }
        return lhs;
    }

    fn condLine(self: *const Parser, node: u32) u32 {
        if (node == NO_NODE or node >= self.ast.nnodes) return self.cur().line;
        return self.ast.nodes[node].line;
    }

    fn parseConditional(self: *Parser) u32 {
        const cond = self.parseLogicalOr();
        if (self.failed) return NO_NODE;
        if (self.accept(.question)) {
            const then_e = self.parseExpr();
            if (self.failed) return NO_NODE;
            if (!self.expect(.colon, "':' in conditional expression")) return NO_NODE;
            const else_e = self.parseConditional();
            if (self.failed) return NO_NODE;
            return self.mk(.{ .kind = .ternary, .line = condLine(self, cond), .a = cond, .b = then_e, .c = else_e });
        }
        return cond;
    }

    fn parseBinary(self: *Parser, ops: []const lex.Kind, tags: []const astm.BinOp, lower: fn (*Parser) u32) u32 {
        var lhs = lower(self);
        if (self.failed) return NO_NODE;
        while (true) {
            var found: ?usize = null;
            for (ops, 0..) |k, i| {
                if (self.check(k)) {
                    found = i;
                    break;
                }
            }
            const i = found orelse break;
            const t = self.bump();
            const rhs = lower(self);
            if (self.failed) return NO_NODE;
            const tag: i32 = @intCast(@intFromEnum(tags[i]));
            lhs = self.mk(.{ .kind = .binary, .line = t.line, .a = lhs, .b = rhs, .val = tag });
            if (self.failed) return NO_NODE;
        }
        return lhs;
    }

    fn parseLogicalOr(self: *Parser) u32 {
        return self.parseBinary(&.{.oror}, &.{.lor}, parseLogicalAnd);
    }
    fn parseLogicalAnd(self: *Parser) u32 {
        return self.parseBinary(&.{.andand}, &.{.land}, parseBitOr);
    }
    fn parseBitOr(self: *Parser) u32 {
        return self.parseBinary(&.{.pipe}, &.{.bor}, parseBitXor);
    }
    fn parseBitXor(self: *Parser) u32 {
        return self.parseBinary(&.{.caret}, &.{.bxor}, parseBitAnd);
    }
    fn parseBitAnd(self: *Parser) u32 {
        return self.parseBinary(&.{.amp}, &.{.band}, parseEquality);
    }
    fn parseEquality(self: *Parser) u32 {
        return self.parseBinary(&.{ .eqeq, .ne }, &.{ .eq, .ne }, parseRelational);
    }
    fn parseRelational(self: *Parser) u32 {
        return self.parseBinary(&.{ .lt, .le, .gt, .ge }, &.{ .lt, .le, .gt, .ge }, parseShift);
    }
    fn parseShift(self: *Parser) u32 {
        return self.parseBinary(&.{ .shl, .shr }, &.{ .shl, .shr }, parseAdditive);
    }
    fn parseAdditive(self: *Parser) u32 {
        return self.parseBinary(&.{ .plus, .minus }, &.{ .add, .sub }, parseMultiplicative);
    }
    fn parseMultiplicative(self: *Parser) u32 {
        return self.parseBinary(&.{ .star, .slash, .percent }, &.{ .mul, .div, .rem }, parseUnary);
    }

    fn parseUnary(self: *Parser) u32 {
        const t = self.cur();
        if (t.kind == .lparen and self.pos + 1 < self.toks.len) {
            const nk = self.toks[self.pos + 1].kind;
            if (self.isTypeStartAt(self.pos + 1) or nk == .kw_void) {
                _ = self.bump(); // (
                const base = self.parseBaseSpec();
                if (self.failed) return NO_NODE;
                const cdepth = base.ptr_depth + self.parseStars();
                if (self.failed) return NO_NODE;
                if (cdepth > 3) {
                    self.fail(self.cur().line, "pointer nesting deeper than 3 is not supported", .{});
                    return NO_NODE;
                }
                if (base.fptr and cdepth > 0) {
                    self.fail(t.line, "pointer to function pointer is not supported", .{});
                    return NO_NODE;
                }
                const is_ptr = cdepth > 0 and !base.fptr;
                if (!self.expect(.rparen, "')' after cast type")) return NO_NODE;
                if (self.check(.lbrace)) {
                    // C11 6.5.2.5: `(type){ initializer }` is a compound
                    // literal — an unnamed object of that type whose value (or
                    // address, for aggregates) the expression yields.
                    if (is_ptr or base.fptr or base.is_float or base.is_void) {
                        self.fail(t.line, "compound literal of this type is not supported", .{});
                        return NO_NODE;
                    }
                    const init = self.parseInitializer();
                    if (self.failed) return NO_NODE;
                    return self.mk(.{
                        .kind = .compound_lit,
                        .line = t.line,
                        .a = init,
                        .ty_bits = base.bits,
                        .ty_unsigned = base.unsigned,
                        .ty_float = base.is_float,
                        .struct_id = base.struct_id,
                        .arr_dims = base.arr_dims,
                        .arr_ndims = base.arr_ndims,
                    });
                }
                const e = self.parseUnary();
                if (self.failed) return NO_NODE;
                if (base.is_struct and !is_ptr and !base.fptr) {
                    self.fail(t.line, "cast to a struct type is not supported", .{});
                    return NO_NODE;
                }
                return self.mk(.{
                    .kind = .cast,
                    .line = t.line,
                    .a = e,
                    .is_ptr = is_ptr,
                    .ptr_depth = cdepth,
                    .ty_bits = if (base.fptr) target.ptr_bits else base.bits,
                    .ty_unsigned = if (base.fptr) false else base.unsigned,
                    .ty_float = if (base.fptr) false else base.is_float,
                    .struct_id = if (base.fptr) 0 else base.struct_id,
                    .fptr = base.fptr,
                    .sig = base.sig,
                });
            }
        }
        switch (t.kind) {
            .kw_sizeof => {
                _ = self.bump();
                if (self.check(.lparen)) {
                    const save = self.saveState();
                    _ = self.bump();
                    const tb = self.parseBaseSpec();
                    const sdepth = if (self.failed) 0 else tb.ptr_depth + self.parseStars();
                    const sdims = if (self.failed or sdepth > 3 or (tb.fptr and sdepth > 0) or !self.check(.lbracket)) null else self.parseArrDims(1000000, false);
                    if (!self.failed and sdepth <= 3 and !(tb.fptr and sdepth > 0) and self.check(.rparen)) {
                        _ = self.bump();
                        const is_ptr = sdepth > 0 and !tb.fptr;
                        var sz: i32 = undefined;
                        if (is_ptr or tb.fptr) {
                            sz = 8;
                        } else if (tb.is_void) {
                            self.fail(t.line, "sizeof void is not supported", .{});
                            return NO_NODE;
                        } else if (tb.is_struct) {
                            if (tb.struct_id == 0 or !self.ast.structs[tb.struct_id - 1].complete) {
                                self.fail(t.line, "sizeof incomplete struct type", .{});
                                return NO_NODE;
                            }
                            sz = @intCast(self.ast.structs[tb.struct_id - 1].size);
                        } else {
                            sz = @intCast(tb.bits / 8);
                        }
                        if (tb.arr_ndims > 0) {
                            if (is_ptr or tb.fptr) {
                                self.fail(t.line, "sizeof of pointer to array is not supported", .{});
                                return NO_NODE;
                            }
                            var k: u8 = 0;
                            while (k < tb.arr_ndims) : (k += 1) sz *= @intCast(tb.arr_dims[k]);
                        }
                        if (sdims) |arr| {
                            if (is_ptr or tb.fptr) {
                                self.fail(t.line, "sizeof of pointer array is not supported", .{});
                                return NO_NODE;
                            }
                            sz *= @intCast(arr.total);
                        }
                        return self.mk(.{ .kind = .num, .line = t.line, .val = sz, .ival = sz, .ty_bits = 32, .ty_unsigned = false });
                    }
                    self.restoreState(save);
                }
                const e = self.parseUnary();
                if (self.failed) return NO_NODE;
                return self.mk(.{ .kind = .sizeof_expr, .line = t.line, .a = e });
            },
            .minus, .bang, .plus, .tilde, .star, .amp => {
                _ = self.bump();
                const e = self.parseUnary();
                if (self.failed) return NO_NODE;
                if (t.kind == .plus) return e;
                const tag: i32 = switch (t.kind) {
                    .minus => @intFromEnum(astm.UnOp.neg),
                    .bang => @intFromEnum(astm.UnOp.not),
                    .tilde => @intFromEnum(astm.UnOp.bnot),
                    .star => @intFromEnum(astm.UnOp.deref),
                    .amp => @intFromEnum(astm.UnOp.addr),
                    else => unreachable,
                };
                return self.mk(.{ .kind = .unary, .line = t.line, .a = e, .val = tag });
            },
            .plusplus, .minusminus => {
                _ = self.bump();
                const e = self.parseUnary();
                if (self.failed) return NO_NODE;
                if (!self.isLvalueNode(e)) {
                    self.fail(t.line, "operand of ++/-- must be a variable", .{});
                    return NO_NODE;
                }
                const tag: i32 = if (t.kind == .plusplus) @intFromEnum(astm.IncDecOp.pre_inc) else @intFromEnum(astm.IncDecOp.pre_dec);
                return self.mk(.{ .kind = .incdec, .line = t.line, .a = e, .val = tag });
            },
            else => return self.parsePostfix(),
        }
    }

    fn parsePostfix(self: *Parser) u32 {
        var base: u32 = undefined;
        if (self.check(.ident)) {
            const name = self.bump();
            if (self.check(.lparen) and isVaBuiltin(name.text)) {
                base = self.parseVaBuiltin(name) orelse return NO_NODE;
            } else if (self.accept(.lparen)) {
                var first: u32 = NO_NODE;
                var last: u32 = NO_NODE;
                if (!self.check(.rparen)) {
                    while (true) {
                        const arg = self.parseAssignExpr();
                        if (self.failed) return NO_NODE;
                        if (first == NO_NODE) first = arg else self.ast.nodes[last].next = arg;
                        last = arg;
                        if (!self.accept(.comma)) break;
                    }
                }
                if (!self.expect(.rparen, "')' after arguments")) return NO_NODE;
                const s = self.strOf(name);
                base = self.mk(.{ .kind = .call, .line = name.line, .a = first, .name_off = s.off, .name_len = s.len });
            } else {
                const s = self.strOf(name);
                if (self.findEnumConst(s)) |ev| {
                    base = self.mk(.{ .kind = .num, .line = name.line, .val = ev, .ival = ev, .ty_bits = 32, .ty_unsigned = false });
                } else {
                    base = self.mk(.{ .kind = .var_ref, .line = name.line, .name_off = s.off, .name_len = s.len });
                }
            }
        } else {
            base = self.parsePrimary();
        }
        if (self.failed) return NO_NODE;
        while (true) {
            if (self.check(.lbracket)) {
                const lb = self.bump();
                const idx = self.parseExpr();
                if (self.failed) return NO_NODE;
                if (!self.expect(.rbracket, "']'")) return NO_NODE;
                base = self.mk(.{ .kind = .index, .line = lb.line, .a = base, .b = idx });
                if (self.failed) return NO_NODE;
                continue;
            }
            if (self.check(.plusplus) or self.check(.minusminus)) {
                if (!self.isLvalueNode(base)) {
                    self.fail(self.cur().line, "operand of ++/-- must be a variable", .{});
                    return NO_NODE;
                }
                const op = self.bump();
                const tag: i32 = if (op.kind == .plusplus) @intFromEnum(astm.IncDecOp.post_inc) else @intFromEnum(astm.IncDecOp.post_dec);
                return self.mk(.{ .kind = .incdec, .line = op.line, .a = base, .val = tag });
            }
            if (self.check(.dot) or self.check(.arrow)) {
                const op = self.bump();
                if (!self.check(.ident)) {
                    self.fail(self.cur().line, "expected member name", .{});
                    return NO_NODE;
                }
                const m = self.bump();
                const s = self.strOf(m);
                base = self.mk(.{
                    .kind = .member,
                    .line = op.line,
                    .a = base,
                    .name_off = s.off,
                    .name_len = s.len,
                    .is_arrow = op.kind == .arrow,
                });
                if (self.failed) return NO_NODE;
                continue;
            }
            if (self.check(.lparen)) {
                const op = self.bump();
                var first: u32 = NO_NODE;
                var last: u32 = NO_NODE;
                if (!self.check(.rparen)) {
                    while (true) {
                        const arg = self.parseAssignExpr();
                        if (self.failed) return NO_NODE;
                        if (first == NO_NODE) first = arg else self.ast.nodes[last].next = arg;
                        last = arg;
                        if (!self.accept(.comma)) break;
                    }
                }
                if (!self.expect(.rparen, "')' after arguments")) return NO_NODE;
                base = self.mk(.{ .kind = .call_ptr, .line = op.line, .a = base, .b = first });
                if (self.failed) return NO_NODE;
                continue;
            }
            break;
        }
        return base;
    }

    fn decodeEscape(self: *Parser, raw: []const u8, i: *usize, line: u32) ?u8 {
        if (i.* >= raw.len) {
            self.fail(line, "unterminated escape sequence", .{});
            return null;
        }
        const c = raw[i.*];
        i.* += 1;
        switch (c) {
            'n' => return '\n',
            't' => return '\t',
            'r' => return '\r',
            'a' => return 7,
            'b' => return 8,
            'f' => return 12,
            'v' => return 11,
            '\\' => return '\\',
            '\'' => return '\'',
            '"' => return '"',
            '?' => return '?',
            'x' => {
                var v: u32 = 0;
                var n: u32 = 0;
                while (i.* < raw.len and n < 2) : (n += 1) {
                    const h = raw[i.*];
                    const d: u32 = if (h >= '0' and h <= '9') h - '0' else if (h >= 'a' and h <= 'f') h - 'a' + 10 else if (h >= 'A' and h <= 'F') h - 'A' + 10 else break;
                    v = v * 16 + d;
                    i.* += 1;
                }
                if (n == 0) {
                    self.fail(line, "invalid \\x escape", .{});
                    return null;
                }
                return @truncate(v);
            },
            '0'...'7' => {
                var v: u32 = c - '0';
                var n: u32 = 1;
                while (i.* < raw.len and n < 3) : (n += 1) {
                    const h = raw[i.*];
                    if (h < '0' or h > '7') break;
                    v = v * 8 + (h - '0');
                    i.* += 1;
                }
                return @truncate(v);
            },
            else => {
                self.fail(line, "unknown escape sequence", .{});
                return null;
            },
        }
    }

    fn decodeString(self: *Parser, raw: []const u8, line: u32) ?Str {
        const off = self.ast.nstrings;
        var i: usize = 0;
        while (i < raw.len) {
            var b: u8 = undefined;
            if (raw[i] == '\\') {
                i += 1;
                b = self.decodeEscape(raw, &i, line) orelse return null;
            } else {
                b = raw[i];
                i += 1;
            }
            if (!self.ast.ensureStringsCap(@as(usize, self.ast.nstrings) + 1)) {
                self.fail(line, "out of memory for string literals", .{});
                return null;
            }
            self.ast.strings[self.ast.nstrings] = b;
            self.ast.nstrings += 1;
        }
        return .{ .off = off, .len = self.ast.nstrings - off };
    }

    fn decodeChar(self: *Parser, raw: []const u8, line: u32) ?i32 {
        if (raw.len == 0) {
            self.fail(line, "empty character literal", .{});
            return null;
        }
        var i: usize = 0;
        var b: u8 = undefined;
        if (raw[0] == '\\') {
            i = 1;
            b = self.decodeEscape(raw, &i, line) orelse return null;
        } else {
            b = raw[0];
            i = 1;
        }
        if (i != raw.len) {
            self.fail(line, "multi-character character literals are not supported", .{});
            return null;
        }
        return @as(i32, @as(i8, @bitCast(b)));
    }

    /// `va_arg`/`__builtin_va_arg` (and the start/end pair) are compiler
    /// intrinsics; the `__builtin_` spelling is what real `<stdarg.h>` shims
    /// expand to, so both forms are accepted.
    fn isVaBuiltin(text: []const u8) bool {
        const nm = stripBuiltin(text);
        return std.mem.eql(u8, nm, "va_start") or std.mem.eql(u8, nm, "va_arg") or std.mem.eql(u8, nm, "va_end");
    }

    fn stripBuiltin(text: []const u8) []const u8 {
        const p = "__builtin_";
        if (std.mem.startsWith(u8, text, p)) return text[p.len..];
        return text;
    }

    fn parseVaBuiltin(self: *Parser, name: Token) ?u32 {
        const nm = stripBuiltin(name.text);
        _ = self.bump(); // '('
        if (std.mem.eql(u8, nm, "va_arg")) {
            const ap = self.parseAssignExpr();
            if (self.failed) return null;
            if (!self.isLvalueNode(ap)) {
                self.fail(name.line, "va_arg first argument must be a modifiable va_list", .{});
                return null;
            }
            if (!self.expect(.comma, "',' after va_list in va_arg")) return null;
            const tb = self.parseBaseSpec();
            if (self.failed) return null;
            var depth = tb.ptr_depth + self.parseStars();
            if (self.failed) return null;
            if (tb.arr_ndims > 0 and depth == 0) {
                // array typedef in va_arg decays to pointer to element
                depth = 1;
            }
            if (depth > 3 or (tb.fptr and depth > 0)) {
                self.fail(name.line, "unsupported va_arg pointer type", .{});
                return null;
            }
            if (tb.is_void and depth == 0) {
                self.fail(name.line, "va_arg cannot have type void", .{});
                return null;
            }
            if (tb.is_float and tb.bits == 32) {
                self.fail(name.line, "va_arg with float is invalid (float promotes to double; use double)", .{});
                return null;
            }
            if (tb.struct_id != 0 and depth == 0) {
                self.fail(name.line, "va_arg of struct by value is not supported", .{});
                return null;
            }
            if (!self.expect(.rparen, "')' after va_arg type")) return null;
            const is_ptr = depth > 0 and !tb.fptr;
            return self.mk(.{
                .kind = .va_arg,
                .line = name.line,
                .a = ap,
                .ty_bits = if (tb.fptr) target.ptr_bits else tb.bits,
                .ty_unsigned = tb.unsigned,
                .ty_float = tb.is_float and !tb.fptr,
                .struct_id = if (is_ptr) tb.struct_id else if (tb.fptr) 0 else tb.struct_id,
                .is_ptr = is_ptr,
                .ptr_depth = if (tb.fptr) 0 else depth,
                .fptr = tb.fptr,
                .sig = tb.sig,
            });
        }
        if (std.mem.eql(u8, nm, "va_start")) {
            const ap = self.parseAssignExpr();
            if (self.failed) return null;
            if (!self.expect(.comma, "',' in va_start")) return null;
            const last = self.parseAssignExpr();
            if (self.failed) return null;
            if (!self.expect(.rparen, "')' after va_start")) return null;
            return self.mk(.{ .kind = .va_start, .line = name.line, .a = ap, .b = last });
        }
        // va_end
        const ap = self.parseAssignExpr();
        if (self.failed) return null;
        if (!self.expect(.rparen, "')' after va_end")) return null;
        return self.mk(.{ .kind = .va_end, .line = name.line, .a = ap });
    }

    fn parsePrimary(self: *Parser) u32 {
        const t = self.cur();
        if (t.kind == .str) {
            _ = self.bump();
            const s = self.decodeString(t.text, t.line) orelse return NO_NODE;
            var total_len = s.len;
            while (self.check(.str)) {
                const nt = self.bump();
                const s2 = self.decodeString(nt.text, nt.line) orelse return NO_NODE;
                total_len += s2.len;
            }
            return self.mk(.{ .kind = .str_lit, .line = t.line, .name_off = s.off, .name_len = total_len });
        }
        if (t.kind == .char_lit) {
            _ = self.bump();
            const cv = self.decodeChar(t.text, t.line) orelse return NO_NODE;
            return self.mk(.{ .kind = .num, .line = t.line, .val = cv, .ival = cv, .ty_bits = 32, .ty_unsigned = false });
        }
        if (t.kind == .num) {
            _ = self.bump();
            if (isFloatText(t.text)) {
                var body = t.text;
                var f32_suffix = false;
                const last = body[body.len - 1];
                if (last == 'f' or last == 'F') {
                    f32_suffix = true;
                    body = body[0 .. body.len - 1];
                } else if (last == 'l' or last == 'L') {
                    body = body[0 .. body.len - 1];
                }
                const fv = std.fmt.parseFloat(f64, body) catch {
                    self.fail(t.line, "invalid floating constant", .{});
                    return NO_NODE;
                };
                if (!self.ast.ensureFvalsCap(@as(usize, self.ast.nfvals) + 1)) {
                    self.fail(t.line, "out of memory for floating literals", .{});
                    return NO_NODE;
                }
                const idx = self.ast.nfvals;
                self.ast.fvals[idx] = fv;
                self.ast.nfvals += 1;
                return self.mk(.{ .kind = .fnum, .line = t.line, .val = @intCast(idx), .is_f32 = f32_suffix });
            }
            const lit = self.parseIntLit(t) orelse return NO_NODE;
            const ival: i64 = @bitCast(lit.v);
            return self.mk(.{ .kind = .num, .line = t.line, .ival = ival, .ty_bits = lit.bits, .ty_unsigned = lit.unsigned });
        }
        if (t.kind == .lparen) {
            _ = self.bump();
            const e = self.parseExpr();
            if (self.failed) return NO_NODE;
            if (!self.expect(.rparen, "')'")) return NO_NODE;
            return e;
        }
        self.fail(t.line, "expected expression", .{});
        return NO_NODE;
    }
};
