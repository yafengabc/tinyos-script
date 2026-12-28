//! Prototype typed SSA IR (in-memory, width-carrying types, block-based CFG).
//! Widths are a property of values/instructions (Type), not of the IR's word
//! size: the same IR can later be lowered for x64 (ptr=64) or RV32 (ptr=32).
//! Memory is deliberately simple: locals are `alloca` + typed `load`/`store`;
//! a future mem2reg pass promotes them to SSA block params.
const std = @import("std");
const pool = @import("../util/pool.zig");
const target = @import("../target.zig");


pub const NO_VAL: u32 = 0xffffffff;
pub const NO_BLOCK: u32 = 0xffffffff;
pub const NO_INST: u32 = 0xffffffff;

pub const MAX_FUNCS = 64; // initial capacity hint; Program.funcs grows dynamically
pub const MAX_BLOCKS = 256; // initial capacity hint
pub const MAX_INSTS = 4096; // initial capacity hint (grows dynamically)
pub const MAX_ARGS = 36; // first 4 in regs; further args (incl. variadic & sret ptr) on stack
pub const MAX_GLOBALS = 65536; // initial global byte capacity (grows dynamically)

pub const Type = enum(u8) {
    void,
    i1,
    i8,
    i16,
    i32,
    i64,
    ptr,
    f32,
    f64,
};

pub fn isInt(t: Type) bool {
    return t == .i1 or t == .i8 or t == .i16 or t == .i32 or t == .i64;
}

pub fn bits(t: Type) u8 {
    return switch (t) {
        .i1 => 1,
        .i8 => 8,
        .i16 => 16,
        .i32 => 32,
        .i64 => 64,
        .ptr => target.ptr_bits,
        .f32 => 32,
        .f64 => 64,
        .void => 0,
    };
}

pub fn isFloat(t: Type) bool {
    return t == .f32 or t == .f64;
}

pub const Op = enum(u8) {
    arg, // value = incoming argument `imm` (0-based)
    iconst, // value = imm
    add,
    sub,
    mul,
    sdiv,
    srem,
    neg,
    not, // i1 -> i1
    eq,
    ne,
    slt,
    sle,
    sgt,
    sge, // operands i32, result i1
    zext, // i1 -> i32
    alloca, // dst: ptr to one local slot
    phi, // dst = args[edge]: one input per predecessor, in predecessor order
    load, // dst = [a], ty = loaded type
    store, // [a] = b, ty = stored type
    br, // goto target
    brcond, // if a != 0 goto target else target2
    ret, // return a (or void when a == NO_VAL)
    call, // dst = call imm(args...), imm = function index
    unreach,
    b_and,
    b_or,
    b_xor,
    shl,
    ashr,
    bnot,
    gaddr, // dst: ptr = address of global byte offset `imm`
    gsym, // dst: ptr = address of external symbol `exts[imm]` (resolved by the linker)
    gep, // dst: ptr = a + b * imm  (b is i32 element index, imm = element size)
    peq, // pointer compare, i1
    pne,
    plt,
    ple,
    pgt,
    pge,
    udiv,
    urem,
    lshr,
    ult,
    ule,
    ugt,
    uge,
    ext, // dst = extend/round `a` (low imm bits, flags bit0 = unsigned) to ty
    printf, // builtin: a = fmt ptr, args[0..nargs) = values, imm bit k = value k is 64-bit
    va_start, // a = address of va_list cell, imm = named param count (slot offset)
    va_arg, // a = address of va_list cell -> dst = loaded variadic value, advances cell
    libcall, // C runtime builtin: imm = LibFn id, args[0..nargs) = operands, param_types = operand IR types
    sprintf, // a = dest buf ptr, b = fmt ptr, args/imm mask like printf -> dst = chars written
    puts, // builtin: a = string ptr -> int
    putchar, // builtin: a = int -> int
    fconst, // value = float constant; imm holds the IEEE bit pattern
    fadd,
    fsub,
    fmul,
    fdiv,
    fneg,
    fabs,
    fsqrt,
    ffloor,
    fceil,
    feq, // float compare, i1
    fne,
    flt,
    fle,
    fgt,
    fge,
    sitofp, // signed int (src_ty i32/i64) -> float (ty f32/f64)
    uitofp, // unsigned int -> float
    fptosi, // float (src_ty f32/f64) -> int (ty i32/i64)
    fptoui, // float -> unsigned int
    fpext, // f32 -> f64
    fptrunc, // f64 -> f32
    memcpy, // [a] = [b] for imm bytes
    pzero, // dst: ptr = null pointer
    psub, // dst(i64) = (a - b) / imm  (pointer difference in elements)
    faddr, // dst: ptr = address of function imm
    call_ind, // dst = a(args...), a = function pointer value; param_types carries ABI
};

pub const LibFn = enum(i64) {
    strlen,
    strcmp,
    strncmp,
    strcpy,
    strncpy,
    strcat,
    strchr,
    memcpy,
    memmove,
    memset,
    memcmp,
    malloc,
    calloc,
    realloc,
    free,
    abs,
    atoi,
    strncat,
    strrchr,
    strspn,
    strcspn,
    strpbrk,
    strstr,
    memchr,
    strtok,
    strtol,
    strtoul,
    rand,
    srand,
    exit,
    sin,
    cos,
    tan,
    asin,
    acos,
    atan,
    atan2,
    exp,
    log,
    log10,
    pow,
    fmod,
    fopen,
    fclose,
    fgetc,
    fputc,
    ftell,
    fseek,
    remove,
    qsort,
    bsearch,
    atexit,
    sscanf,
};

pub fn libFnName(f: LibFn) []const u8 {
    return switch (f) {
        .strlen => "strlen",
        .strcmp => "strcmp",
        .strncmp => "strncmp",
        .strcpy => "strcpy",
        .strncpy => "strncpy",
        .strcat => "strcat",
        .strchr => "strchr",
        .memcpy => "memcpy",
        .memmove => "memmove",
        .memset => "memset",
        .memcmp => "memcmp",
        .malloc => "malloc",
        .calloc => "calloc",
        .realloc => "realloc",
        .free => "free",
        .abs => "abs",
        .atoi => "atoi",
        .strncat => "strncat",
        .strrchr => "strrchr",
        .strspn => "strspn",
        .strcspn => "strcspn",
        .strpbrk => "strpbrk",
        .strstr => "strstr",
        .memchr => "memchr",
        .strtok => "strtok",
        .strtol => "strtol",
        .strtoul => "strtoul",
        .rand => "rand",
        .srand => "srand",
        .exit => "exit",
        .sin => "sin",
        .cos => "cos",
        .tan => "tan",
        .asin => "asin",
        .acos => "acos",
        .atan => "atan",
        .atan2 => "atan2",
        .exp => "exp",
        .log => "log",
        .log10 => "log10",
        .pow => "pow",
        .fmod => "fmod",
        .fopen => "fopen",
        .fclose => "fclose",
        .fgetc => "fgetc",
        .fputc => "fputc",
        .ftell => "ftell",
        .fseek => "fseek",
        .remove => "remove",
        .qsort => "qsort",
        .bsearch => "bsearch",
        .atexit => "atexit",
        .sscanf => "sscanf",
    };
}

pub const Inst = struct {
    op: Op,
    ty: Type = .void,
    src_ty: Type = .void, // operand/source width for binops, casts and loads
    flags: u8 = 0,
    next: u32 = NO_INST,
    dst: u32 = NO_VAL,
    a: u32 = NO_VAL,
    b: u32 = NO_VAL,
    imm: i64 = 0,
    target: u32 = NO_BLOCK, // br / brcond true target
    target2: u32 = NO_BLOCK, // brcond false target
    args: [MAX_ARGS]u32 = @splat(NO_VAL),
    nargs: u8 = 0,
    param_types: [MAX_ARGS]Type = @splat(.i32),
};

pub const Block = struct {
    first: u32 = NO_INST,
    last: u32 = NO_INST,
};

pub const Function = struct {
    alloc: std.mem.Allocator = std.heap.page_allocator,
    name: []const u8 = "",
    nparams: u32 = 0,
    variadic: bool = false,
    ret_void: bool = false,
    defined: bool = false,
    local: bool = false, // `static`: object-local, never a global COFF symbol
    param_types: [MAX_ARGS]Type = @splat(.i32),
    blocks: []Block = &.{},
    nblocks: u32 = 0,
    insts: []Inst = &.{},
    ninst: u32 = 0,
    nvals: u32 = 0,
    nmem: u32 = 0, // number of alloca slots used by the function

    pub fn ensureInstCap(self: *Function, need: usize) bool {
        if (self.insts.len >= need) return true;
        if (pool.ensure(Inst, self.alloc, &self.insts, self.ninst, need)) return true;
        return false;
    }

    pub fn ensureBlockCap(self: *Function, need: usize) bool {
        if (self.blocks.len >= need) return true;
        return pool.ensure(Block, self.alloc, &self.blocks, self.nblocks, need);
    }

    pub fn newInst(self: *Function, inst: Inst) u32 {
        if (!self.ensureInstCap(@as(usize, self.ninst) + 1)) return NO_INST;
        const idx = self.ninst;
        self.insts[idx] = inst;
        self.ninst += 1;
        if (inst.dst != NO_VAL) {
            self.insts[idx].dst = self.nvals;
            self.nvals += 1;
        }
        return idx;
    }

    pub fn append(self: *Function, blk: u32, inst: Inst) u32 {
        if (blk >= self.nblocks) return NO_INST;
        const idx = self.newInst(inst);
        if (idx == NO_INST) return NO_INST;
        if (self.blocks[blk].first == NO_INST) {
            self.blocks[blk].first = idx;
        } else {
            self.insts[self.blocks[blk].last].next = idx;
        }
        self.blocks[blk].last = idx;
        return idx;
    }

    pub fn newBlock(self: *Function) u32 {
        if (!self.ensureBlockCap(@as(usize, self.nblocks) + 1)) return NO_BLOCK;
        const idx = self.nblocks;
        self.blocks[idx] = .{};
        self.nblocks += 1;
        return idx;
    }
};

pub const FPTR_TAG: u64 = 0x40000000;

/// Null page 8B + all globals/strings stay << FPTR_TAG, so function pointers
/// can be encoded as FPTR_TAG + function index in the interpreter.
pub fn fptrVal(fi: u32) i64 {
    return @intCast(FPTR_TAG + fi);
}

pub const RelocKind = enum(u8) { data, func };

/// Relocation of an 8-byte pointer-sized global slot: the runtime value is the
/// address of `.Lglobals + to` (data) or function `to` (func index).
pub const Reloc = struct {
    off: u32,
    kind: RelocKind = .data,
    to: i64,
};

pub const Program = struct {
    alloc: std.mem.Allocator = std.heap.page_allocator,
    funcs: []Function = &.{},
    nfuncs: u32 = 0,
    entry: u32 = NO_BLOCK,
    global_bytes: []u8 = &.{},
    global_size: u32 = 0,
    relocs: []Reloc = &.{},
    nrelocs: u32 = 0,
    name_buf: []u8 = &.{},
    name_len: u32 = 0,
    /// Data symbols exported by this object: name + byte offset inside `.Lglobals`.
    gnames: []GName = &.{},
    ngnames: u32 = 0,
    /// Names of symbols referenced but not defined here; resolved by the linker.
    exts: [][]const u8 = &.{},
    nexts: u32 = 0,
    /// Extent of every object placed in the global blob, in allocation order.
    /// A backend may move all-zero runs to `.bss` -- but never across one of
    /// these extents, because code reaches an object's interior through its
    /// own symbol (`obj + k`) and that arithmetic assumes the object is
    /// contiguous in the address space.
    gobjs: []GObj = &.{},
    ngobjs: u32 = 0,

    pub const GObj = struct {
        off: u32,
        size: u32,
        /// Immutable: the bytes may live in `.rodata`, which keeps them out of
        /// the loaded data image.
        ro: bool = false,
        /// Required start alignment inside whatever section holds the bytes.
        al: u16 = 4,
    };

    pub fn addGObj(self: *Program, off: u32, size: u32) bool {
        return self.addGObjEx(off, size, false, 4);
    }

    pub fn addGObjRO(self: *Program, off: u32, size: u32, al: u16) bool {
        return self.addGObjEx(off, size, true, al);
    }

    fn addGObjEx(self: *Program, off: u32, size: u32, ro: bool, al: u16) bool {
        if (size == 0) return true;
        if (!pool.ensure(GObj, self.alloc, &self.gobjs, self.ngobjs, @as(usize, self.ngobjs) + 1)) return false;
        self.gobjs[self.ngobjs] = .{ .off = off, .size = size, .ro = ro, .al = al };
        self.ngobjs += 1;
        return true;
    }

    pub const GName = struct {
        name: []const u8,
        off: u32,
    };

    pub fn addGName(self: *Program, name: []const u8, off: u32) bool {
        if (!pool.ensure(GName, self.alloc, &self.gnames, self.ngnames, @as(usize, self.ngnames) + 1)) return false;
        self.gnames[self.ngnames] = .{ .name = name, .off = off };
        self.ngnames += 1;
        return true;
    }

    /// Stable index for an external symbol name (deduplicated).
    pub fn internExt(self: *Program, name: []const u8) u32 {
        var i: u32 = 0;
        while (i < self.nexts) : (i += 1) {
            if (std.mem.eql(u8, self.exts[i], name)) return i;
        }
        if (!pool.ensure([]const u8, self.alloc, &self.exts, self.nexts, @as(usize, self.nexts) + 1)) return 0;
        self.exts[self.nexts] = name;
        self.nexts += 1;
        return self.nexts - 1;
    }

    pub fn ensureFuncsCap(self: *Program, need: usize) bool {
        return pool.ensure(Function, self.alloc, &self.funcs, self.nfuncs, need);
    }

    pub fn ensureRelocsCap(self: *Program, need: usize) bool {
        return pool.ensure(Reloc, self.alloc, &self.relocs, self.nrelocs, need);
    }

    pub fn ensureGlobalCap(self: *Program, need: usize) bool {
        if (self.global_bytes.len >= need) return true;
        const prev_len = self.global_bytes.len;
        const ns = pool.grow(u8, self.alloc, self.global_bytes, self.global_size, need) orelse return false;
        // Zero from old capacity to new capacity (caller tracks global_size separately).
        @memset(ns[prev_len..], 0);
        self.global_bytes = ns;
        return true;
    }

    pub fn internName(self: *Program, s: []const u8) ?[]const u8 {
        if (!pool.ensure(u8, self.alloc, &self.name_buf, self.name_len, self.name_len + s.len)) return null;
        const start = self.name_len;
        @memcpy(self.name_buf[start .. start + s.len], s);
        self.name_len += @intCast(s.len);
        return self.name_buf[start .. start + s.len];
    }

    pub fn funcNamed(self: *Program, name: []const u8) ?u32 {
        var i: u32 = 0;
        while (i < self.nfuncs) : (i += 1) {
            if (std.mem.eql(u8, self.funcs[i].name, name)) return i;
        }
        return null;
    }
};

pub fn opName(op: Op) []const u8 {
    return switch (op) {
        .arg => "arg",
        .iconst => "iconst",
        .add => "add",
        .sub => "sub",
        .mul => "mul",
        .sdiv => "sdiv",
        .srem => "srem",
        .neg => "neg",
        .not => "not",
        .eq => "eq",
        .ne => "ne",
        .slt => "slt",
        .sle => "sle",
        .sgt => "sgt",
        .sge => "sge",
        .zext => "zext",
        .alloca => "alloca",
        .phi => "phi",
        .load => "load",
        .store => "store",
        .br => "br",
        .brcond => "brcond",
        .ret => "ret",
        .call => "call",
        .unreach => "unreach",
        .b_and => "and",
        .b_or => "or",
        .b_xor => "xor",
        .shl => "shl",
        .ashr => "ashr",
        .bnot => "bnot",
        .gaddr => "gaddr",
        .gsym => "gsym",
        .gep => "gep",
        .peq => "peq",
        .pne => "pne",
        .plt => "plt",
        .ple => "ple",
        .pgt => "pgt",
        .pge => "pge",
        .udiv => "udiv",
        .urem => "urem",
        .lshr => "lshr",
        .ult => "ult",
        .ule => "ule",
        .ugt => "ugt",
        .uge => "uge",
        .ext => "ext",
        .printf => "printf",
        .va_start => "va_start",
        .va_arg => "va_arg",
        .libcall => "libcall",
        .sprintf => "sprintf",
        .puts => "puts",
        .putchar => "putchar",
        .fconst => "fconst",
        .fadd => "fadd",
        .fsub => "fsub",
        .fmul => "fmul",
        .fdiv => "fdiv",
        .fneg => "fneg",
        .fabs => "fabs",
        .fsqrt => "fsqrt",
        .ffloor => "ffloor",
        .fceil => "fceil",
        .feq => "feq",
        .fne => "fne",
        .flt => "flt",
        .fle => "fle",
        .fgt => "fgt",
        .fge => "fge",
        .sitofp => "sitofp",
        .uitofp => "uitofp",
        .fptosi => "fptosi",
        .fptoui => "fptoui",
        .fpext => "fpext",
        .fptrunc => "fptrunc",
        .memcpy => "memcpy",
        .pzero => "pzero",
        .psub => "psub",
        .faddr => "faddr",
        .call_ind => "call_ind",
    };
}

pub fn typeName(t: Type) []const u8 {
    return switch (t) {
        .void => "void",
        .i1 => "i1",
        .i8 => "i8",
        .i16 => "i16",
        .i32 => "i32",
        .i64 => "i64",
        .ptr => "ptr",
        .f32 => "f32",
        .f64 => "f64",
    };
}

pub const Writer = struct {
    buf: []u8,
    len: usize = 0,
    full: bool = false,

    pub fn print(self: *Writer, comptime fmt: []const u8, args: anytype) void {
        if (self.full) return;
        const w = std.fmt.bufPrint(self.buf[self.len..], fmt, args) catch {
            self.full = true;
            return;
        };
        self.len += w.len;
    }
};

/// Human-readable IR dump: `zsc ir file.c`.
pub fn dump(prog: *const Program, buf: []u8) []const u8 {
    var w = Writer{ .buf = buf };
    var fi: u32 = 0;
    while (fi < prog.nfuncs) : (fi += 1) {
        const f = &prog.funcs[fi];
        w.print("func {s}(", .{f.name});
        var pi: u32 = 0;
        while (pi < f.nparams) : (pi += 1) {
            if (pi != 0) w.print(", ", .{});
            w.print("{s} %arg{d}", .{ typeName(f.param_types[pi]), pi });
        }
        w.print(") -> i32 {{\n", .{});
        var bi: u32 = 0;
        while (bi < f.nblocks) : (bi += 1) {
            w.print("  bb{d}:\n", .{bi});
            var ii = f.blocks[bi].first;
            while (ii != NO_INST) {
                const ins = f.insts[ii];
                if (ins.dst != NO_VAL) {
                    w.print("    %{d}", .{ins.dst});
                } else {
                    w.print("    ", .{});
                }
                w.print(" {s}", .{opName(ins.op)});
                if (ins.ty != .void and ins.op != .alloca) w.print(" : {s}", .{typeName(ins.ty)});
                switch (ins.op) {
                    .iconst => w.print(" {d}", .{ins.imm}),
                    .arg => w.print(" {d}", .{ins.imm}),
                    .add, .sub, .mul, .sdiv, .srem, .eq, .ne, .slt, .sle, .sgt, .sge, .b_and, .b_or, .b_xor, .shl, .ashr, .peq, .pne, .plt, .ple, .pgt, .pge, .udiv, .urem, .lshr, .ult, .ule, .ugt, .uge, .fadd, .fsub, .fmul, .fdiv, .feq, .fne, .flt, .fle, .fgt, .fge, .psub => w.print(" %{d}, %{d}", .{ ins.a, ins.b }),
                    .fconst => w.print(" 0x{x}", .{@as(u64, @bitCast(ins.imm))}),
                    .ext => w.print(" %{d}, {d}", .{ ins.a, ins.imm }),
                    .puts, .putchar => w.print(" %{d}", .{ins.a}),
                    .printf => {
                        w.print(" %{d}", .{ins.a});
                        var k: u8 = 0;
                        while (k < ins.nargs) : (k += 1) w.print(", %{d}", .{ins.args[k]});
                    },
                    .gep => w.print(" %{d}, %{d}, {d}", .{ ins.a, ins.b, ins.imm }),
                    .memcpy => w.print(" %{d}, %{d}, {d}", .{ ins.a, ins.b, ins.imm }),
                    .pzero => {},
                    .gaddr => w.print(" #{d}", .{ins.imm}),
                    .gsym => w.print(" @{s}", .{prog.exts[@intCast(ins.imm)]}),
                    .faddr => w.print(" @{s}", .{prog.funcs[@intCast(ins.imm)].name}),
                    .call_ind => {
                        w.print(" %{d}(", .{ins.a});
                        var k: u8 = 0;
                        while (k < ins.nargs) : (k += 1) {
                            if (k != 0) w.print(", ", .{});
                            w.print("%{d}", .{ins.args[k]});
                        }
                        w.print(")", .{});
                    },
                    .phi => {
                        var k: u8 = 0;
                        while (k < ins.nargs) : (k += 1) w.print(" %{d}", .{ins.args[k]});
                    },
                    .neg, .not, .bnot, .zext, .alloca, .ret, .fneg, .fabs, .fsqrt, .ffloor, .fceil, .sitofp, .uitofp, .fptosi, .fptoui, .fpext, .fptrunc => {
                        if (ins.a != NO_VAL) w.print(" %{d}", .{ins.a});
                    },
                    .load => w.print(" %{d}", .{ins.a}),
                    .store => w.print(" %{d}, %{d}", .{ ins.a, ins.b }),
                    .br => w.print(" bb{d}", .{ins.target}),
                    .brcond => w.print(" %{d}, bb{d}, bb{d}", .{ ins.a, ins.target, ins.target2 }),
                    .call => {
                        w.print(" @{s}(", .{prog.funcs[@intCast(ins.imm)].name});
                        var k: u8 = 0;
                        while (k < ins.nargs) : (k += 1) {
                            if (k != 0) w.print(", ", .{});
                            w.print("%{d}", .{ins.args[k]});
                        }
                        w.print(")", .{});
                    },
                    .va_start, .va_arg => w.print(" %{d}", .{ins.a}),
                    .sprintf => {
                        w.print(" %{d}, %{d}", .{ ins.a, ins.b });
                        var k: u8 = 0;
                        while (k < ins.nargs) : (k += 1) w.print(", %{d}", .{ins.args[k]});
                    },
                    .libcall => {
                        w.print(" lib#{d}", .{ins.imm});
                        var k: u8 = 0;
                        while (k < ins.nargs) : (k += 1) w.print(", %{d}", .{ins.args[k]});
                    },
                    .unreach => {},
                }
                w.print("\n", .{});
                ii = ins.next;
            }
        }
        w.print("}}\n", .{});
    }
    return buf[0..w.len];
}
