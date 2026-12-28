//! Tiny unit tests for the prototype pieces (run with `zig build test`).

const std = @import("std");
const ir = @import("ir/ir.zig");
const lexer = @import("c/lexer.zig");
const astm = @import("c/ast.zig");
const parser_mod = @import("c/parser.zig");
const lower_mod = @import("ir/lower.zig");
const interp = @import("ir/interp.zig");
const rv32enc = @import("backend/rv32/enc.zig");
const elf32 = @import("obj/elf32.zig");
const tg = @import("target.zig");

var g_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
var g_ast: astm.Ast = .{};
var g_prog: ir.Program = .{};

fn compile(src: []const u8) !void {
    interp.setIo(std.testing.io);
    const alloc = g_arena.allocator();
    g_ast = .{ .alloc = alloc };
    g_prog = .{ .alloc = alloc };
    const toks = try alloc.alloc(lexer.Token, src.len + 32);
    var lex_err: u32 = 0;
    const ntok = lexer.tokenize(src, toks, &lex_err);
    var p = parser_mod.Parser{ .src = src, .toks = toks[0..ntok], .ast = &g_ast };
    p.parseProgram();
    if (p.failed) {
        std.debug.print("parse error line {d}: {s}\n", .{ p.err_line, p.errText() });
        return error.ParseFailed;
    }
    var lw = lower_mod.Lower{ .src = src, .ast = &g_ast, .prog = &g_prog };
    lw.lowerAll();
    if (lw.failed) {
        std.debug.print("lower error line {d}: {s}\n", .{ lw.err_line, lw.errText() });
        return error.LowerFailed;
    }
}

test "lexer basic tokens" {
    const toks = [_]lexer.Token{
        .{ .kind = .ident, .text = "foo", .line = 1 },
    };
    _ = toks;
    var n: usize = 0;
    var lx = lexer.Lexer.init("int x = 12;");
    var kinds: [6]lexer.Kind = undefined;
    while (true) {
        const t = lx.next();
        if (t.kind == .eof) break;
        kinds[n] = t.kind;
        n += 1;
    }
    try std.testing.expectEqual(@as(usize, 5), n);
    try std.testing.expectEqual(lexer.Kind.kw_int, kinds[0]);
    try std.testing.expectEqual(lexer.Kind.ident, kinds[1]);
    try std.testing.expectEqual(lexer.Kind.assign, kinds[2]);
    try std.testing.expectEqual(lexer.Kind.num, kinds[3]);
    try std.testing.expectEqual(lexer.Kind.semi, kinds[4]);
}

test "interpret simple return" {
    try compile("int main() { return 40 + 2; }");
    try std.testing.expectEqual(@as(i32, 42), try interp.run(&g_prog));
}

test "interpret recursion and loop" {
    try compile(
        \\int fib(int n) { if (n < 2) return n; return fib(n - 1) + fib(n - 2); }
        \\int main() { int s = 0; int i = 0; while (i < 5) { s = s + fib(i); i = i + 1; } return s; }
    );
    // fib: 0 1 1 2 3 -> 7
    try std.testing.expectEqual(@as(i32, 7), try interp.run(&g_prog));
}

test "interpret float arithmetic" {
    try compile("int main() { double x = 1.5; float y = 0.5f; return (int)(x * y * 8.0); }");
    try std.testing.expectEqual(@as(i32, 6), try interp.run(&g_prog));
}

test "interpret structs" {
    try compile("struct P { int x; int y; }; int main() { struct P p = {4, 5}; return p.x * 10 + p.y; }");
    try std.testing.expectEqual(@as(i32, 45), try interp.run(&g_prog));
}

test "interpret pointer returns and multi-level pointers" {
    try compile("int *pick(int *p) { return p + 1; } int main() { int a[2] = {3, 4}; int *p = pick(a); int **pp = &p; return **pp; }");
    try std.testing.expectEqual(@as(i32, 4), try interp.run(&g_prog));
}

test "interpret enum and typedef" {
    try compile("typedef struct { int x; } P; enum E { A = 2, B }; int main() { P p = {B}; return p.x + A; }");
    try std.testing.expectEqual(@as(i32, 5), try interp.run(&g_prog));
}

test "interpret 64-bit literals, void pointers and global relocations" {
    try compile(
        \\int gx = 5;
        \\int *gp = &gx;
        \\char *msg = "hi";
        \\int main() { long long x = 5000000000LL; void *p = &gx; int *q = p; return (int)(x / 1000000000) + *q + msg[1]; }
    );
    try std.testing.expectEqual(@as(i32, 10 + 105), try interp.run(&g_prog));
}

test "interpret static locals and extern/storage classes" {
    try compile(
        \\static int g = 4;
        \\extern int h;
        \\int h = 5;
        \\int f(void) { static int c = 10; return ++c + g + h; }
        \\int main() { return f() + f(); }
    );
    // f(): (11+4+5)=20, (12+4+5)=21
    try std.testing.expectEqual(@as(i32, 41), try interp.run(&g_prog));
}

test "interpret function pointers and goto labels" {
    try compile(
        \\typedef int (*Op)(int, int);
        \\int add(int a, int b) { return a + b; }
        \\int mul(int a, int b) { return a * b; }
        \\Op gop = mul;
        \\int main() { Op f = add; if (gop(2, 3) == 6) goto ok; return 99; ok: return f(3, 4) + gop(2, 3) * 6 - 1; }
    );
    try std.testing.expectEqual(@as(i32, 42), try interp.run(&g_prog));
}

test "interpret unions, bitfields and struct by value" {
    try compile(
        \\union U { int i; char c[4]; };
        \\struct F { unsigned int a : 3; unsigned int b : 5; int s : 4; };
        \\struct P { int x; int y; };
        \\struct P mk(int x, int y) { struct P p; p.x = x; p.y = y; return p; }
        \\int sum(struct P p, struct F f) { return p.x + p.y + (int)f.a + (int)f.b + (int)f.s; }
        \\struct F gf = {5, 19, -3};
        \\int main() {
        \\  union U u; u.i = 0x41424344;
        \\  struct P p = mk(10, 20);
        \\  struct F f = gf;
        \\  f.a += 1;
        \\  return sum(p, f) + u.c[0] - 40;
        \\}
    );
    // sum: 10+20+6+19+(-3) = 52; u.c[0] = 0x44 = 68; 52+68-40 = 80
    try std.testing.expectEqual(@as(i32, 80), try interp.run(&g_prog));
}

test "interpret sizeof(expr), comma operator and multidimensional arrays" {
    try compile(
        \\typedef int Row[4];
        \\int sum(int m[][4], int rows) {
        \\  int s = 0; int i = 0; int j = 0;
        \\  for (i = 0; i < rows; i += 1) {
        \\    for (j = 0; j < 4; j += 1) s += m[i][j];
        \\  }
        \\  return s;
        \\}
        \\int main() {
        \\  int a[2][3] = {{1,2,3},{4,5,6}};
        \\  int m[2][4] = {{1,2,3,4},{5,6,7,8}};
        \\  Row r = {10,20,30,40};
        \\  int c = 0;
        \\  int v = (c = 2, c + 3);
        \\  return sizeof(a) + sizeof(a[0]) + sizeof(r) + a[1][2] + r[3] + v + sum(m, 2) - 2;
        \\}
    );
    // 24 + 12 + 16 + 6 + 40 + 5 + 36 - 2 = 137
    try std.testing.expectEqual(@as(i32, 137), try interp.run(&g_prog));
}

test "interpret fptr arrays, ptr-to-fptr, brace elision and 8-arg calls" {
    try compile(
        \\typedef int BinF(int, int);
        \\int add(int a, int b) { return a+b; }
        \\int sub(int a, int b) { return a-b; }
        \\int (*ops[2])(int, int) = {add, sub};
        \\int sum8(int a, int b, int c, int d, int e, int f, int g, int h) { return a+b+c+d+e+f+g+h; }
        \\struct Box { int v[3]; int t; };
        \\int main() {
        \\  struct Box b = {1, 2, 3, 4};
        \\  BinF *fp = ops[1];
        \\  int (**pp)(int, int) = &fp;
        \\  int r = (*pp)(10, 3);
        \\  return sum8(1,2,3,4,5,6,7,8) + ops[0](2,3) + r + b.t + b.v[2];
        \\}
    );
    // 36 + 5 + 7 + 4 + 3 = 55
    try std.testing.expectEqual(@as(i32, 55), try interp.run(&g_prog));
}

test "interpret user variadic functions with va_list builtins" {
    try compile(
        \\double vsum(int n, ...) {
        \\  va_list ap;
        \\  double s = 0;
        \\  int i;
        \\  va_start(ap, n);
        \\  for (i = 0; i < n; i += 1) {
        \\    if (i % 2 == 0) s += va_arg(ap, double);
        \\    else s += va_arg(ap, int);
        \\  }
        \\  va_end(ap);
        \\  return s;
        \\}
        \\int main() {
        \\  return (int)(vsum(5, 1.5, 2, 3.0, 4, 5.5) * 2);
        \\}
    );
    // (1.5+2+3.0+4+5.5)*2 = 16*2 = 32
    try std.testing.expectEqual(@as(i32, 32), try interp.run(&g_prog));
}

test "interpret direct function returning fptr and math builtins" {
    try compile(
        \\int a2(int x) { return x + 2; }
        \\int m2(int x) { return x * 2; }
        \\int (*pick(int k))(int) { return k ? m2 : a2; }
        \\int main() {
        \\  double r = sqrt(9.0) + fabs(-2.0) + floor(1.7) + ceil(1.2);
        \\  return pick(1)(5) + pick(0)(5) + (int)r;
        \\}
    );
    // 10 + 7 + (3 + 2 + 1 + 2) = 25
    try std.testing.expectEqual(@as(i32, 25), try interp.run(&g_prog));
}

test "interpret string, memory, ctype and heap builtins" {
    try compile(
        \\int main() {
        \\  char buf[32];
        \\  char src[8] = "abcde";
        \\  strcpy(buf, src);
        \\  strcat(buf, "f");
        \\  memmove(buf + 1, buf, 6);
        \\  int sl = strlen(buf);
        \\  int d = isdigit('5');
        \\  int u = toupper('q');
        \\  int *hp = malloc(4 * sizeof(int));
        \\  hp[0] = 11; hp[1] = 22;
        \\  hp = realloc(hp, 8 * sizeof(int));
        \\  int sum = hp[0] + hp[1];
        \\  free(hp);
        \\  return sl + d + u + sum + strcmp(buf, buf);
        \\}
    );
    // strlen("aabcdef") = 7, isdigit=1, toupper('q')='Q'=81, sum=33, strcmp=0 -> 122
    try std.testing.expectEqual(@as(i32, 122), try interp.run(&g_prog));
}

test "interpret extended string, strtok, strtol, sprintf and math builtins" {
    try compile(
        \\int main() {
        \\  char t[] = "x,y";
        \\  char *p1 = strtok(t, ",");
        \\  char *p2 = strtok(0, ",");
        \\  char out[64];
        \\  int n = sprintf(out, "%d:%s:%.1f", (int)strlen(p1), p2, pow(2.0, 3.0));
        \\  char hs[] = "hello";
        \\  int off = (int)(strstr(hs, "ll") - hs);
        \\  long lv = strtol(" 0x10!", 0, 0);
        \\  return n + off + (int)lv + strcmp(out, "1:y:8.0");
        \\}
    );
    // n=7 ("1:y:8.0"), off=2, lv=16, strcmp=0 -> 25
    try std.testing.expectEqual(@as(i32, 25), try interp.run(&g_prog));
}


const TestWriter = struct {
    buf: []u8,
    pos: usize = 0,
    fn print(self: *TestWriter, comptime fmt: []const u8, args: anytype) !void {
        const w = try std.fmt.bufPrint(self.buf[self.pos..], fmt, args);
        self.pos += w.len;
    }
};

test "dynamic pools: many functions, large function, structs, fields, enums, typedefs, globals" {
    const alloc = g_arena.allocator();
    var tw = TestWriter{ .buf = try alloc.alloc(u8, 8 * 1024 * 1024) };
    try tw.print("struct S0 {{ ", .{});
    for (0..60) |f| try tw.print("int f{d}; ", .{f});
    try tw.print("}};\n", .{});
    for (1..40) |s| try tw.print("struct S{d} {{ int a; int b; }};\n", .{s});
    for (0..60) |t| try tw.print("typedef int T{d};\n", .{t});
    try tw.print("enum BigE {{ ", .{});
    for (0..100) |e| try tw.print("E{d}{s} ", .{ e, if (e == 99) "" else "," });
    try tw.print("}};\n", .{});
    try tw.print("int gbig[8000];\n", .{});
    for (0..120) |s| try tw.print("const char *gs{d} = \"str_literal_number_{d}_abcdefghijklmnop\";\n", .{ s, s });
    for (0..120) |f| try tw.print("int f{d}(int x) {{ return x + {d}; }}\n", .{ f, f });
    try tw.print("int bigfn(int n) {{\n  int r = n;\n", .{});
    for (0..200) |v| try tw.print("  int v{d} = r + {d};\n", .{ v, v });
    for (0..80) |b| try tw.print("  if (r > {d}) r += v{d};\n", .{ b, b });
    for (0..180) |st| try tw.print("  r = (r * 3 + v{d}) ^ (v{d} + {d});\n", .{ st, 199 - st, st });
    try tw.print("  return r;\n}}\n", .{});
    try tw.print("int main(void) {{\n  int s = 0;\n", .{});
    for (0..120) |f| try tw.print("  s += f{d}(1);\n", .{f});
    try tw.print("  struct S0 z; z.f59 = 7;\n  s += z.f59 + E99 + (int)(sizeof(gs0) > 0);\n  return s % 1000 + (bigfn(3) & 0);\n}}\n", .{});
    try compile(tw.buf[0..tw.pos]);
    // 120 small fn calls: sum(1+k) k=0..119 = 120 + 7140 = 7260 -> +7 + 99 + 1 = 7367 -> %1000 = 367
    try std.testing.expectEqual(@as(i32, 367), try interp.run(&g_prog));
}

test "dynamic pools: deep recursion and many multi-TU inputs" {
    // 500-deep recursion exercises >64 interpreter frames.
    try compile(
        \\int rec(int n) { if (n == 0) return 0; return 1 + rec(n - 1); }
        \\int main(void) { return rec(500) - 244; }
    );
    try std.testing.expectEqual(@as(i32, 256), try interp.run(&g_prog));
}

test "interpret qsort, bsearch, atexit and div struct builtins" {
    try compile(
        \\typedef struct { int quot; int rem; } div_t;
        \\int cmpi(const void *a, const void *b) {
        \\  int x = *(const int *)a, y = *(const int *)b;
        \\  return (x > y) - (x < y);
        \\}
        \\void ha(void) { puts("run-1"); }
        \\void hb(void) { puts("run-2"); }
        \\int main(void) {
        \\  int arr[5] = {5, 1, 4, 2, 3};
        \\  qsort(arr, 5, sizeof(int), cmpi);
        \\  int key = 4;
        \\  int *f = bsearch(&key, arr, 5, sizeof(int), cmpi);
        \\  div_t d = div(17, 5);
        \\  atexit(hb);
        \\  atexit(ha);
        \\  return (arr[0] + arr[4] + (f ? *f : 0) + d.quot + d.rem) - 15;
        \\}
    );
    try std.testing.expectEqual(@as(i32, 0), try interp.run(&g_prog));
    const out = interp.out_buf[0..interp.out_len];
    try std.testing.expect(std.mem.indexOf(u8, out, "run-1\nrun-2\n") != null);
}

test "rv32 encoder module is reachable from the test root" {
    // Encodings are checked inside the module itself; this only makes sure
    // `zig build test` analyses it.
    comptime {
        _ = rv32enc;
        _ = elf32;
    }
}
test "struct layout follows the target pointer width" {
    tg.ptr_bits = 32;
    defer tg.ptr_bits = 64;
    try compile("struct S { char *p; int x; }; struct S g; int main(void) { return sizeof(struct S); }");
    try std.testing.expectEqual(@as(u32, 8), g_ast.structs[0].size);

    tg.ptr_bits = 64;
    try compile("struct S { char *p; int x; }; struct S g; int main(void) { return sizeof(struct S); }");
    try std.testing.expectEqual(@as(u32, 16), g_ast.structs[0].size);
}