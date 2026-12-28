//! C AST. Arena-backed growable slices: capacity expands on demand.
const std = @import("std");
const pool = @import("../util/pool.zig");

pub const NO_NODE: u32 = 0xffffffff;
pub const MAX_NODES = 4096;
pub const MAX_FUNCS = 16;
pub const MAX_PARAMS = 32;
pub const MAX_STRUCTS = 16;
pub const MAX_FIELDS = 16;
pub const MAX_STRUCT_BYTES = 1 << 20;
pub const MAX_ENUMS = 16;
pub const MAX_ENUM_CONSTS = 32;
pub const MAX_TYPEDEFS = 32;
pub const MAX_SIGS = 96;
pub const MAX_ARR_DIMS = 4;

pub const NodeKind = enum(u8) {
    num,
    var_ref,
    call,
    unary,
    binary,
    assign,
    incdec,
    ternary,
    expr_stmt,
    decl,
    decl_group,
    ret,
    if_,
    while_,
    do_while,
    for_,
    break_,
    continue_,
    switch_,
    case_label,
    default_label,
    index,
    init_list,
    str_lit,
    fnum,
    cast,
    compound_lit,
    member,
    block,
    call_ptr,
    label,
    goto_,
    comma,
    sizeof_expr,
    va_start,
    va_arg,
    va_end,
};

pub const BinOp = enum(u8) {
    add,
    sub,
    mul,
    div,
    rem,
    lt,
    gt,
    le,
    ge,
    eq,
    ne,
    land,
    lor,
    band,
    bor,
    bxor,
    shl,
    shr,
};
pub const UnOp = enum(u8) { neg, not, bnot, deref, addr };
pub const MAX_GLOBAL_DEFS = 64;

pub const GlobalDef = struct {
    name: Str = .{},
    line: u32 = 0,
    ty_bits: u8 = 32,
    ty_unsigned: bool = false,
    ty_float: bool = false,
    struct_id: u16 = 0,
    is_ptr: bool = false,
    ptr_depth: u8 = 0,
    fptr: bool = false,
    sig: u16 = 0,
    is_array: bool = false,
    arr_len: u32 = 0,
    arr_dims: [MAX_ARR_DIMS]u32 = @splat(0),
    arr_ndims: u8 = 0,
    ptr_to_arr: bool = false,
    is_static: bool = false,
    is_extern: bool = false,
    init: u32 = NO_NODE, // expr or init_list node, NO_NODE when absent
};
pub const AssignOp = enum(u8) { plain, add, sub, mul, div, rem, band, bor, bxor, shl, shr };
pub const IncDecOp = enum(u8) { pre_inc, pre_dec, post_inc, post_dec };

pub const Node = struct {
    kind: NodeKind,
    line: u32 = 0,
    a: u32 = NO_NODE, // lhs / cond / init / operand / switch expr / case expr
    b: u32 = NO_NODE, // rhs / then / cond / switch body
    c: u32 = NO_NODE, // else / step
    d: u32 = NO_NODE, // for body
    next: u32 = NO_NODE, // next statement / next call argument / next declarator
    val: i32 = 0, // operator tag (BinOp/UnOp/AssignOp/IncDecOp) or fnum index
    ival: i64 = 0, // integer literal value (full 64-bit; ty_bits/ty_unsigned give its type)
    name_off: u32 = 0,
    name_len: u32 = 0,
    is_ptr: bool = false, // decl: `int *p`
    is_array: bool = false, // decl: `int a[N]`
    arr_len: u32 = 0,
    arr_dims: [MAX_ARR_DIMS]u32 = @splat(0),
    arr_ndims: u8 = 0,
    ptr_to_arr: bool = false,
    is_static: bool = false,
    is_extern: bool = false,
    ty_bits: u8 = 32, // width (8/16/32/64) of the base type
    ty_unsigned: bool = false,
    ty_float: bool = false,
    struct_id: u16 = 0,
    is_f32: bool = false, // fnum: literal written with an `f` suffix
    is_arrow: bool = false, // member: `p->x` instead of `s.x`
    ptr_depth: u8 = 0, // decl/cast: number of `*`
    fptr: bool = false, // function pointer type
    sig: u16 = 0, // signature id (1-based into Ast.sigs) when fptr
};

pub const Str = struct {
    off: u32 = 0,
    len: u32 = 0,
};

pub const FuncDef = struct {
    name: Str = .{},
    body: u32 = NO_NODE, // NO_NODE for a prototype
    nparams: u32 = 0,
    ret_void: bool = false,
    ret_bits: u8 = 32,
    ret_unsigned: bool = false,
    ret_float: bool = false,
    ret_struct: u16 = 0,
    ret_ptr: bool = false,
    ret_ptr_depth: u8 = 0,
    ret_fptr: bool = false,
    ret_sig: u16 = 0,
    is_static: bool = false,
    variadic: bool = false,
    param_ptr: [MAX_PARAMS]bool = @splat(false),
    param_depth: [MAX_PARAMS]u8 = @splat(0),
    param_bits: [MAX_PARAMS]u8 = @splat(32),
    param_unsigned: [MAX_PARAMS]bool = @splat(false),
    param_float: [MAX_PARAMS]bool = @splat(false),
    param_struct: [MAX_PARAMS]u16 = @splat(0),
    param_fptr: [MAX_PARAMS]bool = @splat(false),
    param_sig: [MAX_PARAMS]u16 = @splat(0),
    param_arr_dims: [MAX_PARAMS][MAX_ARR_DIMS]u32 = @splat(@splat(0)),
    param_arr_ndims: [MAX_PARAMS]u8 = @splat(0),
    params: [MAX_PARAMS]Str = @splat(.{}),
};

pub const FieldDef = struct {
    name: Str = .{},
    ty_bits: u8 = 32,
    ty_unsigned: bool = false,
    ty_float: bool = false,
    struct_id: u16 = 0,
    is_ptr: bool = false,
    ptr_depth: u8 = 0,
    fptr: bool = false,
    sig: u16 = 0,
    is_array: bool = false,
    arr_len: u32 = 0,
    arr_dims: [MAX_ARR_DIMS]u32 = @splat(0),
    arr_ndims: u8 = 0,
    ptr_to_arr: bool = false,
    offset: u32 = 0,
    is_bitfield: bool = false,
    bit_width: u8 = 0, // declared bit width (0 only for unnamed padding bitfields)
    bit_offset: u8 = 0, // bit offset within the storage unit at `offset`
    storage_bits: u8 = 0, // width of the bitfield storage unit (8/16/32/64)
};

pub const StructDef = struct {
    name: Str = .{},
    fields: []FieldDef = &.{},
    nfields: u32 = 0,
    size: u32 = 0,
    align_: u32 = 1,
    complete: bool = false,
    is_union: bool = false,
};

pub const EnumConst = struct {
    name: Str = .{},
    val: i32 = 0,
};

pub const EnumDef = struct {
    name: Str = .{},
    consts: []EnumConst = &.{},
    nconst: u32 = 0,
};

pub const SigDef = struct {
    variadic: bool = false,
    ret_fptr: bool = false, // returns a function pointer to signature `ret_sig`
    ret_sig: u16 = 0,
    ret_void: bool = false,
    ret_bits: u8 = 32,
    ret_unsigned: bool = false,
    ret_float: bool = false,
    ret_struct: u16 = 0,
    ret_ptr: bool = false,
    ret_ptr_depth: u8 = 0,
    nparams: u8 = 0,
    p_names: [MAX_PARAMS]Str = @splat(.{}),
    p_bits: [MAX_PARAMS]u8 = @splat(32),
    p_unsigned: [MAX_PARAMS]bool = @splat(false),
    p_float: [MAX_PARAMS]bool = @splat(false),
    p_struct: [MAX_PARAMS]u16 = @splat(0),
    p_ptr: [MAX_PARAMS]bool = @splat(false),
    p_depth: [MAX_PARAMS]u8 = @splat(0),
    p_arr_dims: [MAX_PARAMS][MAX_ARR_DIMS]u32 = @splat(@splat(0)),
    p_arr_ndims: [MAX_PARAMS]u8 = @splat(0),
};

pub const TypeDef = struct {
    name: Str = .{},
    bits: u8 = 32,
    unsigned: bool = false,
    is_float: bool = false,
    is_struct: bool = false,
    is_void: bool = false,
    struct_id: u16 = 0,
    ptr_depth: u8 = 0,
    fptr: bool = false,
    sig: u16 = 0,
    arr_dims: [MAX_ARR_DIMS]u32 = @splat(0),
    arr_ndims: u8 = 0,
    ptr_to_arr: bool = false,
    is_func: bool = false, // function typedef (`typedef int F(int);`)
};

pub const Ast = struct {
    alloc: std.mem.Allocator = std.heap.page_allocator,
    nodes: []Node = &.{},
    nnodes: u32 = 0,
    funcs: []FuncDef = &.{},
    nfuncs: u32 = 0,
    globals: []GlobalDef = &.{},
    nglobals: u32 = 0,
    strings: []u8 = &.{},
    nstrings: u32 = 0,
    fvals: []f64 = &.{},
    nfvals: u32 = 0,
    structs: []StructDef = &.{},
    nstructs: u32 = 0,
    enums: []EnumDef = &.{},
    nenums: u32 = 0,
    typedefs: []TypeDef = &.{},
    ntypedefs: u32 = 0,
    sigs: []SigDef = &.{},
    nsigs: u32 = 0,

    fn ensurePool(self: *Ast, comptime field: []const u8, used: u32, need: usize) bool {
        if (@field(self, field).len >= need) return true;
        const T = @TypeOf(@field(self, field)[0]);
        const ns = pool.grow(T, self.alloc, @field(self, field), used, need) orelse return false;
        @field(self, field) = ns;
        return true;
    }

    pub fn ensureNodesCap(self: *Ast, need: usize) bool { return self.ensurePool("nodes", self.nnodes, need); }
    pub fn ensureFuncsCap(self: *Ast, need: usize) bool { return self.ensurePool("funcs", self.nfuncs, need); }
    pub fn ensureGlobalsCap(self: *Ast, need: usize) bool { return self.ensurePool("globals", self.nglobals, need); }
    pub fn ensureStringsCap(self: *Ast, need: usize) bool { return self.ensurePool("strings", self.nstrings, need); }
    pub fn ensureFvalsCap(self: *Ast, need: usize) bool { return self.ensurePool("fvals", self.nfvals, need); }
    pub fn ensureStructsCap(self: *Ast, need: usize) bool { return self.ensurePool("structs", self.nstructs, @max(need, 2048)); }
    pub fn ensureEnumsCap(self: *Ast, need: usize) bool { return self.ensurePool("enums", self.nenums, @max(need, 1024)); }
    pub fn ensureTypedefsCap(self: *Ast, need: usize) bool { return self.ensurePool("typedefs", self.ntypedefs, need); }
    pub fn ensureSigsCap(self: *Ast, need: usize) bool { return self.ensurePool("sigs", self.nsigs, need); }

    pub fn ensureStructFields(self: *Ast, sid: usize, need: usize) bool {
        const sd = &self.structs[sid];
        if (sd.fields.len >= need) return true;
        const ns = pool.grow(FieldDef, self.alloc, sd.fields, sd.nfields, need) orelse return false;
        sd.fields = ns;
        return true;
    }

    pub fn ensureEnumConsts(self: *Ast, eidx: usize, need: usize) bool {
        const ed = &self.enums[eidx];
        if (ed.consts.len >= need) return true;
        const ns = pool.grow(EnumConst, self.alloc, ed.consts, ed.nconst, need) orelse return false;
        ed.consts = ns;
        return true;
    }

    pub fn add(self: *Ast, n: Node) u32 {
        if (!self.ensureNodesCap(@as(usize, self.nnodes) + 1)) return NO_NODE;
        const idx = self.nnodes;
        self.nodes[idx] = n;
        self.nnodes += 1;
        return idx;
    }

    pub fn slice(_: *const Ast, src: []const u8, s: Str) []const u8 {
        return src[s.off .. s.off + s.len];
    }
};
