//! Text-level C preprocessor for the prototype.
//! Supports: comment stripping, backslash-newline splicing, #include "..."
//! and #include <...>, object-like and function-like #define/#undef (including
//! variadic macros, # stringize and ## token pasting), #ifdef/#ifndef/#if/#elif/
//! #else/#endif, #pragma once, #error, __LINE__/__FILE__, and a small integer
//! constant evaluator for #if (defined(NAME), macros, ! ~ + - * / % and
//! comparison/logical operators).

const std = @import("std");
const stdhdr = @import("stdhdr.zig");
const pool = @import("../util/pool.zig");
const Io = std.Io;

const MAX_MACROS = 256;
const MAX_PARAMS = 16;
const MAX_CONDS = 32;
const MAX_ONCE = 32;
const MAX_INCLUDE_DEPTH = 128;
const MAX_EXPAND_DEPTH = 128;
const MAX_PARTS = 1024;
const MAX_BODY_PARTS = 512;

const Macro = struct {
    name: []const u8,
    body: []const u8,
    is_func: bool = false,
    nparams: u8 = 0,
    variadic: bool = false,
    params: [MAX_PARAMS][]const u8 = undefined,
};

const Cond = struct {
    parent: bool,
    taken: bool,
    active_branch: bool,
    in_else: bool = false,
};

const Buf = struct {
    data: []u8,
    len: usize = 0,

    fn put(self: *Buf, s: []const u8) bool {
        if (self.len + s.len > self.data.len) return false;
        @memcpy(self.data[self.len .. self.len + s.len], s);
        self.len += s.len;
        return true;
    }
    fn putByte(self: *Buf, b: u8) bool {
        if (self.len >= self.data.len) return false;
        self.data[self.len] = b;
        self.len += 1;
        return true;
    }
};

const Part = struct {
    text: []const u8,
    ws: []const u8 = "",
    paste: bool = false, // preceded by ##
};

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\r' or c == '\n';
}
fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}
fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or (c >= '0' and c <= '9');
}

const PUNCTS = [_][]const u8{
    "...", "<<=", ">>=",
    "##", "->", "++", "--", "<<", ">>", "<=", ">=", "==", "!=", "&&", "||",
    "+=", "-=", "*=", "/=", "%=", "&=", "|=", "^=",
};

/// Split text into preprocessing tokens, preserving leading whitespace in
/// Part.ws. When `pastes` is true, `##` is consumed and marks the following
/// part with paste = true.
fn tokenizeParts(self: *Pp, s: []const u8, max: usize, pastes: bool) ?[]Part {
    var list = self.alloc.alloc(Part, max) catch return null;
    var n: usize = 0;
    var i: usize = 0;
    var pending_paste = false;
    while (i < s.len) {
        const ws_start = i;
        while (i < s.len and isSpace(s[i])) i += 1;
        if (i >= s.len) break;
        const ws = s[ws_start..i];
        const c = s[i];
        if (pastes and c == '#' and i + 1 < s.len and s[i + 1] == '#') {
            pending_paste = true;
            i += 2;
            continue;
        }
        const start = i;
        if (c == '"' or c == '\'') {
            const q = c;
            i += 1;
            while (i < s.len) {
                if (s[i] == '\\' and i + 1 < s.len) {
                    i += 2;
                    continue;
                }
                if (s[i] == q) {
                    i += 1;
                    break;
                }
                i += 1;
            }
        } else if (isIdentStart(c)) {
            i += 1;
            while (i < s.len and isIdentChar(s[i])) i += 1;
        } else if (c >= '0' and c <= '9') {
            i += 1;
            while (i < s.len and (isIdentChar(s[i]) or s[i] == '.')) i += 1;
        } else {
            var matched: []const u8 = "";
            for (PUNCTS) |p| {
                if (i + p.len <= s.len and std.mem.eql(u8, s[i .. i + p.len], p)) {
                    matched = p;
                    break;
                }
            }
            if (matched.len > 0) {
                i += matched.len;
            } else {
                i += 1;
            }
        }
        if (!pool.ensure(Part, self.alloc, &list, n, n + 1)) return null;
        list[n] = .{ .text = s[start..i], .ws = ws, .paste = pending_paste };
        n += 1;
        pending_paste = false;
    }
    return list[0..n];
}

pub const Pp = struct {
    io: Io,
    alloc: std.mem.Allocator,
    out: []u8,
    out_len: usize = 0,
    macros: []Macro = &.{},
    nmacros: u32 = 0,
    conds: []Cond = &.{},
    nconds: u32 = 0,
    once: [][]const u8 = &.{},
    nonce: u32 = 0,
    active: [MAX_EXPAND_DEPTH][]const u8 = undefined,
    nactive: u32 = 0,
    depth: u32 = 0,
    /// `-I` search directories, tried after the including file's own directory.
    incdirs: []const []const u8 = &.{},
    /// Target pointer width, so the built-in `size_t`/`ptrdiff_t` typedefs are
    /// XLEN-wide instead of always 64-bit.
    ptr_bits: u8 = 64,
    /// `-D` command-line macros, already spelled as `#define NAME value` lines;
    /// they are fed to the preprocessor ahead of the translation unit.
    prelude: []const []const u8 = &.{},
    diag_path: []const u8 = "",
    diag_line: u32 = 0,

    pub fn init(io: Io, alloc: std.mem.Allocator, out: []u8) Pp {
        return .{ .io = io, .alloc = alloc, .out = out };
    }

    fn err(self: *Pp, path: []const u8, line: u32, msg: []const u8) void {
        _ = self;
        if (line != 0) {
            std.debug.print("zsc: {s}:{d}: {s}\n", .{ path, line, msg });
        } else {
            std.debug.print("zsc: {s}: {s}\n", .{ path, msg });
        }
    }

    pub fn run(self: *Pp, path: []const u8) ?[]const u8 {
        if (!self.runPrelude()) return null;
        if (!self.processFile(path)) return null;
        return self.out[0..self.out_len];
    }

    /// Define the `-D` macros before anything is read from disk. The output is
    /// empty for a pure `#define`, so feeding it through `processText` leaves
    /// the translation unit text unchanged.
    fn runPrelude(self: *Pp) bool {
        if (self.prelude.len == 0) return true;
        var buf: std.ArrayListUnmanaged(u8) = .empty;
        for (self.prelude) |d| {
            buf.appendSlice(self.alloc, d) catch return false;
            buf.append(self.alloc, '\n') catch return false;
        }
        return self.processText(buf.items, "<command-line>");
    }

    /// Like `run`, but the translation unit text comes from memory (used for the
    /// compiler's embedded runtime); `#include` still resolves against the
    /// built-in headers and the current directory.
    pub fn runText(self: *Pp, path: []const u8, raw: []const u8) ?[]const u8 {
        if (self.depth >= MAX_INCLUDE_DEPTH) {
            self.err(path, 0, "include nesting too deep");
            return null;
        }
        if (!self.runPrelude()) return null;
        const text = self.stripComments(raw, path) orelse return null;
        self.depth += 1;
        const ok = self.processText(text, path);
        self.depth -= 1;
        if (!ok) return null;
        return self.out[0..self.out_len];
    }

    fn append(self: *Pp, bytes: []const u8) bool {
        if (self.out_len + bytes.len > self.out.len) {
            self.err(self.diag_path, self.diag_line, "preprocessed output too large");
            return false;
        }
        @memcpy(self.out[self.out_len .. self.out_len + bytes.len], bytes);
        self.out_len += bytes.len;
        return true;
    }

    fn appendByte(self: *Pp, b: u8) bool {
        if (self.out_len >= self.out.len) {
            self.err(self.diag_path, self.diag_line, "preprocessed output too large");
            return false;
        }
        self.out[self.out_len] = b;
        self.out_len += 1;
        return true;
    }

    fn findMacro(self: *Pp, name: []const u8) ?*const Macro {
        var i: u32 = 0;
        while (i < self.nmacros) : (i += 1) {
            if (std.mem.eql(u8, self.macros[i].name, name)) return &self.macros[i];
        }
        return null;
    }

    fn defineMacro(self: *Pp, m: Macro) void {
        var i: u32 = 0;
        while (i < self.nmacros) : (i += 1) {
            if (std.mem.eql(u8, self.macros[i].name, m.name)) {
                self.macros[i] = m;
                return;
            }
        }
        if (pool.ensure(Macro, self.alloc, &self.macros, self.nmacros, @as(usize, self.nmacros) + 1)) {
            self.macros[self.nmacros] = m;
            self.nmacros += 1;
        }
    }

    fn removeMacro(self: *Pp, name: []const u8) void {
        var i: u32 = 0;
        while (i < self.nmacros) : (i += 1) {
            if (std.mem.eql(u8, self.macros[i].name, name)) {
                self.macros[i] = self.macros[self.nmacros - 1];
                self.nmacros -= 1;
                return;
            }
        }
    }

    fn isActiveMacro(self: *const Pp, name: []const u8) bool {
        var i: u32 = 0;
        while (i < self.nactive) : (i += 1) {
            if (std.mem.eql(u8, self.active[i], name)) return true;
        }
        return false;
    }

    fn pushActive(self: *Pp, name: []const u8) bool {
        if (self.nactive >= MAX_EXPAND_DEPTH) return false;
        self.active[self.nactive] = name;
        self.nactive += 1;
        return true;
    }

    fn isOnce(self: *const Pp, path: []const u8) bool {
        var i: u32 = 0;
        while (i < self.nonce) : (i += 1) {
            if (std.mem.eql(u8, self.once[i], path)) return true;
        }
        return false;
    }

    fn addOnce(self: *Pp, path: []const u8) void {
        if (self.isOnce(path)) return;
        if (pool.ensure([]const u8, self.alloc, &self.once, self.nonce, @as(usize, self.nonce) + 1)) {
            self.once[self.nonce] = path;
            self.nonce += 1;
        }
    }

    fn isActive(self: *const Pp) bool {
        if (self.nconds == 0) return true;
        const c = self.conds[self.nconds - 1];
        return c.parent and c.active_branch;
    }

    /// Built-in headers spell `size_t`/`ptrdiff_t` as 64-bit; on a 32-bit
    /// target they must be XLEN-wide, both for correctness and so that a
    /// project header defining the same typedef stays identical (C11 6.7p3).
    fn builtinText(self: *Pp, text: []const u8) []const u8 {
        if (self.ptr_bits == 64) return text;
        const a = std.mem.replaceOwned(u8, self.alloc, text, "unsigned long long size_t", "unsigned int size_t") catch return text;
        return std.mem.replaceOwned(u8, self.alloc, a, "long long ptrdiff_t", "int ptrdiff_t") catch a;
    }

    /// Drop GNU `__attribute__ ((...))` specifiers. Everything they carry
    /// (noreturn, packed, aligned, ...) is a hint this compiler has no model
    /// for, so the honest treatment is to remove them rather than let them
    /// break the declaration. String and character literals are copied
    /// verbatim, so a literal spelling the keyword is untouched.
    fn stripAttributes(self: *Pp, text: []const u8) ?[]const u8 {
        const kw = "__attribute__";
        if (std.mem.indexOf(u8, text, kw) == null) return text;
        const buf = self.alloc.alloc(u8, text.len) catch return null;
        var w: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const c = text[i];
            if (c == '"' or c == '\'') {
                const q = c;
                buf[w] = c;
                w += 1;
                i += 1;
                while (i < text.len) {
                    if (text[i] == '\\' and i + 1 < text.len) {
                        buf[w] = text[i];
                        buf[w + 1] = text[i + 1];
                        w += 2;
                        i += 2;
                        continue;
                    }
                    const ch = text[i];
                    buf[w] = ch;
                    w += 1;
                    i += 1;
                    if (ch == q) break;
                }
                continue;
            }
            if (c == '_' and i + kw.len <= text.len and std.mem.eql(u8, text[i .. i + kw.len], kw)) {
                var j = i + kw.len;
                while (j < text.len and (text[j] == ' ' or text[j] == '\t' or text[j] == '\n' or text[j] == '\r')) j += 1;
                if (j < text.len and text[j] == '(') {
                    var depth: u32 = 0;
                    while (j < text.len) : (j += 1) {
                        if (text[j] == '(') {
                            depth += 1;
                        } else if (text[j] == ')') {
                            depth -= 1;
                            if (depth == 0) {
                                j += 1;
                                break;
                            }
                        }
                    }
                    i = j;
                    continue;
                }
            }
            buf[w] = c;
            w += 1;
            i += 1;
        }
        return buf[0..w];
    }

    fn processFile(self: *Pp, path: []const u8) bool {
        const r = self.processFileIfReadable(path) orelse {
            var buf: [240]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "cannot read file", .{}) catch "cannot read file";
            self.err(path, 0, msg);
            return false;
        };
        return r;
    }

    /// Read and preprocess `path`; null means the file does not exist (no
    /// diagnostic), so `#include` can fall through to the next search dir.
    fn processFileIfReadable(self: *Pp, path: []const u8) ?bool {
        if (self.depth >= MAX_INCLUDE_DEPTH) {
            self.err(path, 0, "include nesting too deep");
            return false;
        }
        if (self.isOnce(path)) return true;
        const raw = Io.Dir.cwd().readFileAlloc(self.io, path, self.alloc, .limited(64 << 20)) catch return null;
        const text = self.stripAttributes(self.stripComments(raw, path) orelse return false) orelse return false;
        self.depth += 1;
        const ok = self.processText(text, path);
        self.depth -= 1;
        return ok;
    }

    fn stripComments(self: *Pp, raw: []const u8, path: []const u8) ?[]const u8 {
        const buf = self.alloc.alloc(u8, raw.len) catch {
            self.err(path, 0, "out of memory");
            return null;
        };
        var w: usize = 0;
        var i: usize = 0;
        var line: u32 = 1;
        while (i < raw.len) {
            const c = raw[i];
            if (c == '"' or c == '\'') {
                const q = c;
                buf[w] = c;
                w += 1;
                i += 1;
                var closed = false;
                while (i < raw.len) {
                    const ch = raw[i];
                    if (ch == '\n') {
                        self.err(path, line, "unterminated literal");
                        return null;
                    }
                    buf[w] = ch;
                    w += 1;
                    i += 1;
                    if (ch == '\\' and i < raw.len) {
                        buf[w] = raw[i];
                        w += 1;
                        i += 1;
                        continue;
                    }
                    if (ch == q) {
                        closed = true;
                        break;
                    }
                }
                if (!closed) {
                    self.err(path, line, "unterminated literal");
                    return null;
                }
                continue;
            }
            if (c == '/' and i + 1 < raw.len and raw[i + 1] == '/') {
                i += 2;
                while (i < raw.len and raw[i] != '\n') i += 1;
                continue;
            }
            if (c == '/' and i + 1 < raw.len and raw[i + 1] == '*') {
                i += 2;
                var closed = false;
                buf[w] = ' ';
                w += 1;
                while (i < raw.len) {
                    if (raw[i] == '*' and i + 1 < raw.len and raw[i + 1] == '/') {
                        i += 2;
                        closed = true;
                        break;
                    }
                    if (raw[i] == '\n') {
                        buf[w] = '\n';
                        w += 1;
                        line += 1;
                    }
                    i += 1;
                }
                if (!closed) {
                    self.err(path, line, "unterminated block comment");
                    return null;
                }
                continue;
            }
            buf[w] = c;
            w += 1;
            if (c == '\n') line += 1;
            i += 1;
        }
        return buf[0..w];
    }

    /// Join backslash-terminated physical lines into logical lines (phase 2),
    /// then process each logical line. Ordinary lines borrow directly from
    /// `text` so macro names/bodies remain stable; spliced lines get their own
    /// arena buffer.
    fn processText(self: *Pp, text: []const u8, path: []const u8) bool {
        var pos: usize = 0;
        var line_no: u32 = 1;
        while (pos < text.len) {
            const start_line = line_no;
            var end = pos;
            while (end < text.len and text[end] != '\n') end += 1;
            var line = text[pos..end];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            pos = if (end < text.len) end + 1 else text.len;
            line_no += 1;
            if (line.len > 0 and line[line.len - 1] == '\\') {
                const joined = self.alloc.alloc(u8, text.len) catch {
                    self.err(path, start_line, "out of memory");
                    return false;
                };
                var lw: usize = 0;
                @memcpy(joined[0 .. line.len - 1], line[0 .. line.len - 1]);
                lw = line.len - 1;
                while (true) {
                    if (pos >= text.len) break;
                    var ne = pos;
                    while (ne < text.len and text[ne] != '\n') ne += 1;
                    var next = text[pos..ne];
                    if (next.len > 0 and next[next.len - 1] == '\r') next = next[0 .. next.len - 1];
                    const cont = next.len > 0 and next[next.len - 1] == '\\';
                    if (cont) next = next[0 .. next.len - 1];
                    if (lw + next.len > joined.len) {
                        self.err(path, line_no, "line too long");
                        return false;
                    }
                    @memcpy(joined[lw .. lw + next.len], next);
                    lw += next.len;
                    pos = if (ne < text.len) ne + 1 else text.len;
                    line_no += 1;
                    if (!cont) break;
                }
                line = joined[0..lw];
            }
            if (!self.processLine(line, path, start_line)) return false;
        }
        return true;
    }

    fn processLine(self: *Pp, line: []const u8, path: []const u8, line_no: u32) bool {
        self.diag_path = path;
        self.diag_line = line_no;
        var k: usize = 0;
        while (k < line.len and (line[k] == ' ' or line[k] == '\t')) k += 1;
        if (k < line.len and line[k] == '#') {
            k += 1;
            while (k < line.len and (line[k] == ' ' or line[k] == '\t')) k += 1;
            var ke = k;
            while (ke < line.len and isIdentChar(line[ke])) ke += 1;
            const kw = line[k..ke];
            const rest = std.mem.trim(u8, line[ke..], " \t\r");
            if (std.mem.eql(u8, kw, "ifdef") or std.mem.eql(u8, kw, "ifndef")) {
                const parent = self.isActive();
                var cond = false;
                if (parent) {
                    const nm = parseIdent(rest) orelse {
                        self.err(path, line_no, "expected macro name after #ifdef/#ifndef");
                        return false;
                    };
                    cond = self.isDefined(nm);
                    if (std.mem.eql(u8, kw, "ifndef")) cond = !cond;
                }
                if (!pool.ensure(Cond, self.alloc, &self.conds, self.nconds, @as(usize, self.nconds) + 1)) {
                    self.err(path, line_no, "out of memory for conditionals");
                    return false;
                }
                self.conds[self.nconds] = .{ .parent = parent, .taken = cond, .active_branch = parent and cond };
                self.nconds += 1;
                return self.appendByte('\n');
            }
            if (std.mem.eql(u8, kw, "if")) {
                const parent = self.isActive();
                var cond = false;
                if (parent) {
                    const v = self.evalIf(rest) orelse {
                        self.err(path, line_no, "invalid #if expression");
                        return false;
                    };
                    cond = v != 0;
                }
                if (!pool.ensure(Cond, self.alloc, &self.conds, self.nconds, @as(usize, self.nconds) + 1)) {
                    self.err(path, line_no, "out of memory for conditionals");
                    return false;
                }
                self.conds[self.nconds] = .{ .parent = parent, .taken = cond, .active_branch = parent and cond };
                self.nconds += 1;
                return self.appendByte('\n');
            }
            if (std.mem.eql(u8, kw, "elif")) {
                if (self.nconds == 0) {
                    self.err(path, line_no, "#elif without #if");
                    return false;
                }
                const top = &self.conds[self.nconds - 1];
                if (top.in_else) {
                    self.err(path, line_no, "#elif after #else");
                    return false;
                }
                if (top.parent) {
                    if (top.taken) {
                        top.active_branch = false;
                    } else {
                        const v = self.evalIf(rest) orelse {
                            self.err(path, line_no, "invalid #elif expression");
                            return false;
                        };
                        top.active_branch = v != 0;
                        if (v != 0) top.taken = true;
                    }
                } else {
                    top.active_branch = false;
                }
                return self.appendByte('\n');
            }
            if (std.mem.eql(u8, kw, "else")) {
                if (self.nconds == 0) {
                    self.err(path, line_no, "#else without #if");
                    return false;
                }
                const top = &self.conds[self.nconds - 1];
                if (top.in_else) {
                    self.err(path, line_no, "duplicate #else");
                    return false;
                }
                top.in_else = true;
                top.active_branch = top.parent and !top.taken;
                top.taken = true;
                return self.appendByte('\n');
            }
            if (std.mem.eql(u8, kw, "endif")) {
                if (self.nconds == 0) {
                    self.err(path, line_no, "#endif without #if");
                    return false;
                }
                self.nconds -= 1;
                return self.appendByte('\n');
            }
            if (!self.isActive()) return self.appendByte('\n');
            if (std.mem.eql(u8, kw, "include")) {
                if (!self.handleInclude(path, line_no, rest)) return false;
                return self.appendByte('\n');
            }
            if (std.mem.eql(u8, kw, "define")) {
                if (!self.handleDefine(path, line_no, line, ke)) return false;
                return self.appendByte('\n');
            }
            if (std.mem.eql(u8, kw, "undef")) {
                const nm = parseIdent(rest) orelse {
                    self.err(path, line_no, "expected macro name after #undef");
                    return false;
                };
                self.removeMacro(nm);
                return self.appendByte('\n');
            }
            if (std.mem.eql(u8, kw, "pragma")) {
                if (std.mem.eql(u8, rest, "once")) {
                    self.addOnce(path);
                }
                return self.appendByte('\n');
            }
            if (std.mem.eql(u8, kw, "error")) {
                self.err(path, line_no, if (rest.len > 0) rest else "#error");
                return false;
            }
            self.err(path, line_no, "unknown preprocessor directive");
            return false;
        }
        if (!self.isActive()) return self.appendByte('\n');
        var dst = Buf{ .data = self.out, .len = self.out_len };
        if (!self.expandTo(line, &dst, 0)) return false;
        self.out_len = dst.len;
        return self.appendByte('\n');
    }

    fn handleInclude(self: *Pp, cur_path: []const u8, line_no: u32, rest_in: []const u8) bool {
        const ibuf = self.alloc.alloc(u8, rest_in.len * 4 + 256) catch return false;
        var idst = Buf{ .data = ibuf, .len = 0 };
        if (!self.expandTo(rest_in, &idst, 0)) return false;
        const rest = std.mem.trim(u8, ibuf[0..idst.len], " \t\r");
        if (rest.len < 2 or (rest[0] != '"' and rest[0] != '<')) {
            self.err(cur_path, line_no, "expected \"file\" or <file> after #include");
            return false;
        }
        const close: u8 = if (rest[0] == '"') '"' else '>';
        const q = std.mem.indexOfScalarPos(u8, rest, 1, close) orelse {
            self.err(cur_path, line_no, "unterminated include filename");
            return false;
        };
        const inc = rest[1..q];
        if (inc.len == 0) {
            self.err(cur_path, line_no, "empty include filename");
            return false;
        }
        var dir: []const u8 = "";
        var idx: usize = cur_path.len;
        while (idx > 0) {
            idx -= 1;
            if (cur_path[idx] == '/' or cur_path[idx] == '\\') {
                dir = cur_path[0..idx];
                break;
            }
        }
        const absolute = inc[0] == '/' or inc[0] == '\\' or (inc.len > 1 and inc[1] == ':');
        var resolved: []const u8 = inc;
        if (!absolute and dir.len > 0) {
            resolved = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ dir, inc }) catch {
                self.err(cur_path, line_no, "out of memory");
                return false;
            };
        }
        if (stdhdr.find(inc)) |htext| {
            const label = std.fmt.allocPrint(self.alloc, "<{s}>", .{inc}) catch return false;
            const src_text = self.stripAttributes(self.builtinText(htext)) orelse htext;
            return self.processText(src_text, label);
        }
        // The including file's own directory first, then every -I directory.
        if (self.processFileIfReadable(resolved)) |r| return r;
        if (!absolute) {
            for (self.incdirs) |search| {
                const cand = std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ search, inc }) catch {
                    self.err(cur_path, line_no, "out of memory");
                    return false;
                };
                if (self.processFileIfReadable(cand)) |r| return r;
            }
        }
        var buf: [240]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "cannot read file: {s}", .{inc}) catch "cannot read file";
        self.err(cur_path, line_no, msg);
        return false;
    }

    fn handleDefine(self: *Pp, path: []const u8, line_no: u32, line: []const u8, after_kw: usize) bool {
        var p = after_kw;
        while (p < line.len and (line[p] == ' ' or line[p] == '\t')) p += 1;
        const ns = p;
        while (p < line.len and isIdentChar(line[p])) p += 1;
        if (p == ns) {
            self.err(path, line_no, "expected macro name after #define");
            return false;
        }
        const name = line[ns..p];
        var m = Macro{ .name = name, .body = "" };
        if (p < line.len and line[p] == '(') {
            m.is_func = true;
            p += 1;
            while (p < line.len and (line[p] == ' ' or line[p] == '\t')) p += 1;
            if (p < line.len and line[p] == ')') {
                // zero-parameter macro
            } else {
                while (true) {
                    while (p < line.len and (line[p] == ' ' or line[p] == '\t')) p += 1;
                    if (p + 2 < line.len and line[p] == '.' and line[p + 1] == '.' and line[p + 2] == '.') {
                        m.variadic = true;
                        p += 3;
                        while (p < line.len and (line[p] == ' ' or line[p] == '\t')) p += 1;
                        break;
                    }
                    const ps = p;
                    while (p < line.len and isIdentChar(line[p])) p += 1;
                    if (p == ps) {
                        self.err(path, line_no, "expected parameter name in macro definition");
                        return false;
                    }
                    if (m.nparams >= MAX_PARAMS) {
                        self.err(path, line_no, "too many macro parameters");
                        return false;
                    }
                    const pn = line[ps..p];
                    var dup = false;
                    var k: u8 = 0;
                    while (k < m.nparams) : (k += 1) {
                        if (std.mem.eql(u8, m.params[k], pn)) dup = true;
                    }
                    if (dup) {
                        self.err(path, line_no, "duplicate macro parameter");
                        return false;
                    }
                    m.params[m.nparams] = pn;
                    m.nparams += 1;
                    while (p < line.len and (line[p] == ' ' or line[p] == '\t')) p += 1;
                    if (p < line.len and line[p] == ',') {
                        p += 1;
                        continue;
                    }
                    break;
                }
            }
            if (p >= line.len or line[p] != ')') {
                self.err(path, line_no, "expected ')' after macro parameter list");
                return false;
            }
            p += 1;
        }
        m.body = std.mem.trim(u8, line[p..], " \t\r");
        self.defineMacro(m);
        return true;
    }

    const ArgList = struct {
        args: [MAX_PARAMS + 1][]const u8 = undefined,
        nargs: usize = 0,
        next: usize = 0,
    };

    fn collectArgs(self: *Pp, src: []const u8, lparen: usize, m: *const Macro) ?ArgList {
        var res = ArgList{};
        var i = lparen + 1;
        var depth: usize = 1;
        var start = i;
        while (i < src.len) {
            const c = src[i];
            if (c == '"' or c == '\'') {
                const q = c;
                i += 1;
                while (i < src.len) {
                    if (src[i] == '\\' and i + 1 < src.len) {
                        i += 2;
                        continue;
                    }
                    if (src[i] == q) {
                        i += 1;
                        break;
                    }
                    i += 1;
                }
                continue;
            }
            if (c == '(') {
                depth += 1;
                i += 1;
                continue;
            }
            if (c == ')') {
                depth -= 1;
                if (depth == 0) {
                    const last = std.mem.trim(u8, src[start..i], " \t\r\n");
                    if (res.nargs > 0 or last.len > 0) {
                        if (res.nargs > MAX_PARAMS) return null;
                        res.args[res.nargs] = last;
                        res.nargs += 1;
                    }
                    res.next = i + 1;
                    if (m.variadic) {
                        if (res.nargs < m.nparams) return null;
                        if (res.nargs > m.nparams) {
                            var cap: usize = 0;
                            for (res.args[m.nparams..res.nargs]) |a| cap += a.len + 2;
                            const buf = self.alloc.alloc(u8, cap) catch return null;
                            var w: usize = 0;
                            for (res.args[m.nparams..res.nargs], 0..) |a, k| {
                                if (k > 0) {
                                    buf[w] = ',';
                                    buf[w + 1] = ' ';
                                    w += 2;
                                }
                                @memcpy(buf[w .. w + a.len], a);
                                w += a.len;
                            }
                            res.args[m.nparams] = buf[0..w];
                            res.nargs = m.nparams + 1;
                        }
                    } else if (res.nargs != m.nparams) {
                        return null;
                    }
                    return res;
                }
                i += 1;
                continue;
            }
            if (c == ',' and depth == 1) {
                if (res.nargs >= MAX_PARAMS) return null;
                res.args[res.nargs] = std.mem.trim(u8, src[start..i], " \t\r\n");
                res.nargs += 1;
                start = i + 1;
                i += 1;
                continue;
            }
            i += 1;
        }
        return null;
    }

    fn paramIndex(m: *const Macro, tok: []const u8) ?usize {
        if (m.variadic and std.mem.eql(u8, tok, "__VA_ARGS__")) return m.nparams;
        var i: u8 = 0;
        while (i < m.nparams) : (i += 1) {
            if (std.mem.eql(u8, m.params[i], tok)) return i;
        }
        return null;
    }

    fn stringize(self: *Pp, parts: []const Part) ?[]const u8 {
        var cap: usize = 2;
        for (parts) |p| cap += p.text.len * 2 + 1;
        const buf = self.alloc.alloc(u8, cap) catch return null;
        var w: usize = 0;
        buf[w] = '"';
        w += 1;
        for (parts, 0..) |p, idx| {
            if (idx > 0) {
                buf[w] = ' ';
                w += 1;
            }
            const is_lit = p.text.len > 0 and (p.text[0] == '"' or p.text[0] == '\'');
            for (p.text) |ch| {
                if (is_lit and (ch == '\\' or ch == '"')) {
                    buf[w] = '\\';
                    w += 1;
                }
                buf[w] = ch;
                w += 1;
            }
        }
        buf[w] = '"';
        w += 1;
        return buf[0..w];
    }

    fn expandFuncMacro(
        self: *Pp,
        name: []const u8,
        m: *const Macro,
        src: []const u8,
        lparen: usize,
        dst: *Buf,
        depth: u32,
    ) ?usize {
        const args = self.collectArgs(src, lparen, m) orelse {
            self.err(self.diag_path, self.diag_line, "invalid macro arguments");
            return null;
        };
        const body_parts = tokenizeParts(self, m.body, MAX_BODY_PARTS, true) orelse {
            self.err(self.diag_path, self.diag_line, "macro body too complex");
            return null;
        };
        var out = self.alloc.alloc(Part, MAX_PARTS) catch return null;
        var n: usize = 0;
        var i: usize = 0;
        while (i < body_parts.len) {
            const p = body_parts[i];
            if (!pool.ensure(Part, self.alloc, &out, n, n + 1)) {
                self.err(self.diag_path, self.diag_line, "out of memory for macro expansion");
                return null;
            }
            // #param -> stringize the raw (unexpanded) argument
            if (p.text.len == 1 and p.text[0] == '#' and !p.paste and i + 1 < body_parts.len) {
                if (paramIndex(m, body_parts[i + 1].text)) |pi| {
                    const rp = tokenizeParts(self, args.args[pi], MAX_BODY_PARTS, false) orelse return null;
                    const s = stringize(self, rp) orelse return null;
                    out[n] = .{ .text = s, .ws = p.ws };
                    n += 1;
                    i += 2;
                    continue;
                }
            }
            if (paramIndex(m, p.text)) |pi| {
                const raw = args.args[pi];
                const next_paste = i + 1 < body_parts.len and body_parts[i + 1].paste;
                if (p.paste or next_paste) {
                    const rp = tokenizeParts(self, raw, MAX_BODY_PARTS, false) orelse return null;
                    if (rp.len == 0) {
                        out[n] = .{ .text = "", .ws = p.ws, .paste = p.paste };
                        n += 1;
                    } else {
                        for (rp, 0..) |t, k| {
                            if (!pool.ensure(Part, self.alloc, &out, n, n + 1)) {
                                self.err(self.diag_path, self.diag_line, "out of memory for macro expansion");
                                return null;
                            }
                            out[n] = .{
                                .text = t.text,
                                .ws = if (k == 0) p.ws else t.ws,
                                .paste = if (k == 0) p.paste else false,
                            };
                            n += 1;
                        }
                    }
                } else {
                    // Expand the argument before substitution.
                    const abuf = self.alloc.alloc(u8, raw.len * 4 + 256) catch return null;
                    var adst = Buf{ .data = abuf, .len = 0 };
                    if (!self.expandTo(raw, &adst, depth + 1)) return null;
                    const ep = tokenizeParts(self, abuf[0..adst.len], MAX_BODY_PARTS, false) orelse return null;
                    for (ep, 0..) |t, k| {
                        if (!pool.ensure(Part, self.alloc, &out, n, n + 1)) {
                            self.err(self.diag_path, self.diag_line, "out of memory for macro expansion");
                            return null;
                        }
                        out[n] = .{ .text = t.text, .ws = if (k == 0) p.ws else t.ws };
                        n += 1;
                    }
                }
                i += 1;
                continue;
            }
            out[n] = p;
            n += 1;
            i += 1;
        }
        // Perform ## token pasting.
        var k: usize = 1;
        while (k < n) {
            if (out[k].paste) {
                const a = out[k - 1].text;
                const b = out[k].text;
                const fused = self.alloc.alloc(u8, a.len + b.len) catch return null;
                @memcpy(fused[0..a.len], a);
                @memcpy(fused[a.len..], b);
                out[k - 1].text = fused;
                out[k - 1].paste = false;
                std.mem.copyForwards(Part, out[k..n], out[k + 1 .. n]);
                n -= 1;
                continue;
            }
            k += 1;
        }
        var cap: usize = 1;
        for (out[0..n]) |p| cap += p.ws.len + p.text.len + 1;
        const rbuf = self.alloc.alloc(u8, cap) catch return null;
        var rdst = Buf{ .data = rbuf, .len = 0 };
        for (out[0..n], 0..) |p, idx| {
            if (idx > 0) {
                _ = rdst.put(if (p.ws.len > 0) p.ws else " ");
            } else {
                _ = rdst.put(p.ws);
            }
            _ = rdst.put(p.text);
        }
        if (!self.pushActive(name) or !self.expandTo(rbuf[0..rdst.len], dst, depth + 1)) {
            self.nactive -= 1;
            return null;
        }
        self.nactive -= 1;
        return args.next;
    }

    fn expandTo(self: *Pp, src: []const u8, dst: *Buf, depth: u32) bool {
        var i: usize = 0;
        while (i < src.len) {
            const c = src[i];
            if (c == '"' or c == '\'') {
                const q = c;
                if (!dst.putByte(c)) {
                    self.err(self.diag_path, self.diag_line, "preprocessed output too large");
                    return false;
                }
                i += 1;
                while (i < src.len) {
                    const ch = src[i];
                    if (!dst.putByte(ch)) {
                        self.err(self.diag_path, self.diag_line, "preprocessed output too large");
                        return false;
                    }
                    i += 1;
                    if (ch == '\\' and i < src.len) {
                        if (!dst.putByte(src[i])) {
                            self.err(self.diag_path, self.diag_line, "preprocessed output too large");
                            return false;
                        }
                        i += 1;
                        continue;
                    }
                    if (ch == q) break;
                    if (ch == '\n') break;
                }
                continue;
            }
            if (isIdentStart(c)) {
                var j = i + 1;
                while (j < src.len and isIdentChar(src[j])) j += 1;
                const id = src[i..j];
                if (self.findMacro(id)) |m| {
                    if (m.is_func) {
                        var p = j;
                        while (p < src.len and isSpace(src[p])) p += 1;
                        if (p >= src.len or src[p] != '(' or self.isActiveMacro(id)) {
                            if (!dst.put(id)) {
                                self.err(self.diag_path, self.diag_line, "preprocessed output too large");
                                return false;
                            }
                            i = j;
                            continue;
                        }
                        if (depth >= MAX_EXPAND_DEPTH) {
                            self.err(self.diag_path, self.diag_line, "macro expansion too deep");
                            return false;
                        }
                        const next = self.expandFuncMacro(id, m, src, p, dst, depth) orelse return false;
                        i = next;
                        continue;
                    }
                    if (depth >= MAX_EXPAND_DEPTH or self.isActiveMacro(id)) {
                        if (!dst.put(id)) {
                            self.err(self.diag_path, self.diag_line, "preprocessed output too large");
                            return false;
                        }
                        i = j;
                        continue;
                    }
                    if (!self.pushActive(id)) {
                        self.err(self.diag_path, self.diag_line, "macro expansion too deep");
                        return false;
                    }
                    const ok = self.expandTo(m.body, dst, depth + 1);
                    self.nactive -= 1;
                    if (!ok) return false;
                } else if (std.mem.eql(u8, id, "__STDC__")) {
                    if (!dst.put("1")) return false;
                } else if (std.mem.eql(u8, id, "__DATE__")) {
                    if (!dst.put("\"Dec 26 2026\"")) return false;
                } else if (std.mem.eql(u8, id, "__TIME__")) {
                    if (!dst.put("\"00:00:00\"")) return false;
                } else if (std.mem.eql(u8, id, "__LINE__")) {
                    var nb: [16]u8 = undefined;
                    const s = std.fmt.bufPrint(&nb, "{d}", .{self.diag_line}) catch "0";
                    if (!dst.put(s)) {
                        self.err(self.diag_path, self.diag_line, "preprocessed output too large");
                        return false;
                    }
                } else if (std.mem.eql(u8, id, "__FILE__")) {
                    const norm_p = self.alloc.alloc(u8, self.diag_path.len * 2) catch return false;
                    var npi: usize = 0;
                    const is_win = @import("builtin").os.tag == .windows;
                    for (self.diag_path) |ch_in| {
                        const ch: u8 = if (is_win and ch_in == '/') '\\' else ch_in;
                        if (ch == '\\') {
                            norm_p[npi] = '\\';
                            npi += 1;
                            norm_p[npi] = '\\';
                        } else if (ch == '"') {
                            norm_p[npi] = '\\';
                            npi += 1;
                            norm_p[npi] = '"';
                        } else {
                            norm_p[npi] = ch;
                        }
                        npi += 1;
                    }
                    const esc_p = norm_p[0..npi];
                    const lit = std.fmt.allocPrint(self.alloc, "\"{s}\"", .{esc_p}) catch return false;
                    if (!dst.put(lit)) {
                        self.err(self.diag_path, self.diag_line, "preprocessed output too large");
                        return false;
                    }
                } else {
                    if (!dst.put(id)) {
                        self.err(self.diag_path, self.diag_line, "preprocessed output too large");
                        return false;
                    }
                }
                i = j;
                continue;
            }
            if (!dst.putByte(c)) {
                self.err(self.diag_path, self.diag_line, "preprocessed output too large");
                return false;
            }
            i += 1;
        }
        return true;
    }

    fn isDefined(self: *Pp, name: []const u8) bool {
        if (self.findMacro(name) != null) return true;
        return std.mem.eql(u8, name, "__LINE__") or std.mem.eql(u8, name, "__FILE__") or
            std.mem.eql(u8, name, "__STDC__") or std.mem.eql(u8, name, "__DATE__") or std.mem.eql(u8, name, "__TIME__");
    }

    fn evalIf(self: *Pp, expr_in: []const u8) ?i64 {
        const expr = std.mem.trim(u8, expr_in, " \t\r");
        var tmp: [1024]u8 = undefined;
        var tw: usize = 0;
        var i: usize = 0;
        while (i < expr.len) {
            if (isIdentStart(expr[i])) {
                var j = i + 1;
                while (j < expr.len and isIdentChar(expr[j])) j += 1;
                const id = expr[i..j];
                if (std.mem.eql(u8, id, "defined")) {
                    var p = j;
                    while (p < expr.len and (expr[p] == ' ' or expr[p] == '\t')) p += 1;
                    var paren = false;
                    if (p < expr.len and expr[p] == '(') {
                        paren = true;
                        p += 1;
                        while (p < expr.len and (expr[p] == ' ' or expr[p] == '\t')) p += 1;
                    }
                    const ns = p;
                    while (p < expr.len and isIdentChar(expr[p])) p += 1;
                    if (p == ns) return null;
                    const nm = expr[ns..p];
                    if (paren) {
                        while (p < expr.len and (expr[p] == ' ' or expr[p] == '\t')) p += 1;
                        if (p >= expr.len or expr[p] != ')') return null;
                        p += 1;
                    }
                    if (tw >= tmp.len) return null;
                    tmp[tw] = if (self.isDefined(nm)) '1' else '0';
                    tw += 1;
                    i = p;
                    continue;
                }
                if (tw + (j - i) > tmp.len) return null;
                @memcpy(tmp[tw .. tw + (j - i)], expr[i..j]);
                tw += j - i;
                i = j;
                continue;
            }
            if (tw >= tmp.len) return null;
            tmp[tw] = expr[i];
            tw += 1;
            i += 1;
        }
        var buf2: [2048]u8 = undefined;
        var dst = Buf{ .data = &buf2, .len = 0 };
        if (!self.expandTo(tmp[0..tw], &dst, 0)) return null;
        var ev = IfEval{ .s = buf2[0..dst.len] };
        const v = ev.parseCond();
        ev.skip();
        if (ev.failed or ev.i < ev.s.len) return null;
        return v;
    }
};

fn parseIdent(s: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, s, " \t\r");
    if (t.len == 0 or !isIdentStart(t[0])) return null;
    var i: usize = 1;
    while (i < t.len and isIdentChar(t[i])) i += 1;
    if (i != t.len) return null;
    return t[0..i];
}

const IfEval = struct {
    s: []const u8,
    i: usize = 0,
    failed: bool = false,

    fn skip(self: *IfEval) void {
        while (self.i < self.s.len and (self.s[self.i] == ' ' or self.s[self.i] == '\t' or self.s[self.i] == '\r')) self.i += 1;
    }

    fn eat(self: *IfEval, tok: []const u8) bool {
        self.skip();
        if (self.i + tok.len <= self.s.len and std.mem.eql(u8, self.s[self.i .. self.i + tok.len], tok)) {
            self.i += tok.len;
            return true;
        }
        return false;
    }

    fn parseCond(self: *IfEval) i64 {
        const c = self.parseOr();
        if (self.eat("?")) {
            const t = self.parseCond();
            if (!self.eat(":")) {
                self.failed = true;
                return 0;
            }
            const f = self.parseCond();
            return if (c != 0) t else f;
        }
        return c;
    }

    fn parseOr(self: *IfEval) i64 {
        var v = self.parseAnd();
        while (self.eat("||")) {
            const r = self.parseAnd();
            v = @intFromBool(v != 0 or r != 0);
        }
        return v;
    }
    fn parseAnd(self: *IfEval) i64 {
        var v = self.parseEq();
        while (self.eat("&&")) {
            const r = self.parseEq();
            v = @intFromBool(v != 0 and r != 0);
        }
        return v;
    }
    fn parseEq(self: *IfEval) i64 {
        var v = self.parseRel();
        while (true) {
            if (self.eat("==")) {
                const r = self.parseRel();
                v = @intFromBool(v == r);
            } else if (self.eat("!=")) {
                const r = self.parseRel();
                v = @intFromBool(v != r);
            } else break;
        }
        return v;
    }
    fn parseRel(self: *IfEval) i64 {
        var v = self.parseAdd();
        while (true) {
            if (self.eat("<=")) {
                const r = self.parseAdd();
                v = @intFromBool(v <= r);
            } else if (self.eat(">=")) {
                const r = self.parseAdd();
                v = @intFromBool(v >= r);
            } else if (self.eat("<")) {
                const r = self.parseAdd();
                v = @intFromBool(v < r);
            } else if (self.eat(">")) {
                const r = self.parseAdd();
                v = @intFromBool(v > r);
            } else break;
        }
        return v;
    }
    fn parseAdd(self: *IfEval) i64 {
        var v = self.parseMul();
        while (true) {
            if (self.eat("+")) {
                const r = self.parseMul();
                v = v +% r;
            } else if (self.eat("-")) {
                const r = self.parseMul();
                v = v -% r;
            } else break;
        }
        return v;
    }
    fn parseMul(self: *IfEval) i64 {
        var v = self.parseUnary();
        while (true) {
            if (self.eat("*")) {
                const r = self.parseUnary();
                v = v *% r;
            } else if (self.eat("/")) {
                const r = self.parseUnary();
                if (r == 0) {
                    self.failed = true;
                    return 0;
                }
                v = @divTrunc(v, r);
            } else if (self.eat("%")) {
                const r = self.parseUnary();
                if (r == 0) {
                    self.failed = true;
                    return 0;
                }
                v = @rem(v, r);
            } else break;
        }
        return v;
    }
    fn parseUnary(self: *IfEval) i64 {
        if (self.eat("!")) return @intFromBool(self.parseUnary() == 0);
        if (self.eat("~")) return ~self.parseUnary();
        if (self.eat("-")) return 0 -% self.parseUnary();
        if (self.eat("+")) return self.parseUnary();
        return self.parsePrimary();
    }
    fn parsePrimary(self: *IfEval) i64 {
        self.skip();
        if (self.i >= self.s.len) {
            self.failed = true;
            return 0;
        }
        const c = self.s[self.i];
        if (c == '(') {
            self.i += 1;
            const v = self.parseCond();
            if (!self.eat(")")) self.failed = true;
            return v;
        }
        if (c >= '0' and c <= '9') {
            var v: u64 = 0;
            if (c == '0' and self.i + 1 < self.s.len and (self.s[self.i + 1] == 'x' or self.s[self.i + 1] == 'X')) {
                self.i += 2;
                var nd: u32 = 0;
                while (self.i < self.s.len) {
                    const h = self.s[self.i];
                    const d: u64 = if (h >= '0' and h <= '9') h - '0' else if (h >= 'a' and h <= 'f') h - 'a' + 10 else if (h >= 'A' and h <= 'F') h - 'A' + 10 else break;
                    v = v *% 16 +% d;
                    nd += 1;
                    self.i += 1;
                }
                if (nd == 0) {
                    self.failed = true;
                    return 0;
                }
            } else {
                const base: u64 = if (c == '0') 8 else 10;
                while (self.i < self.s.len and self.s[self.i] >= '0' and self.s[self.i] <= '9') {
                    const d = self.s[self.i];
                    if (base == 8 and d > '7') {
                        self.failed = true;
                        return 0;
                    }
                    v = v *% base +% (d - '0');
                    self.i += 1;
                }
            }
            while (self.i < self.s.len) {
                const h = self.s[self.i];
                if (h == 'u' or h == 'U' or h == 'l' or h == 'L') {
                    self.i += 1;
                } else break;
            }
            return @bitCast(v);
        }
        if (c == '\'') {
            self.i += 1;
            if (self.i >= self.s.len) {
                self.failed = true;
                return 0;
            }
            var cv: i64 = 0;
            if (self.s[self.i] == '\\') {
                self.i += 1;
                if (self.i >= self.s.len) {
                    self.failed = true;
                    return 0;
                }
                const ec = self.s[self.i];
                self.i += 1;
                cv = switch (ec) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    'a' => 7,
                    'b' => 8,
                    'f' => 12,
                    'v' => 11,
                    '0' => 0,
                    else => ec,
                };
            } else {
                cv = self.s[self.i];
                self.i += 1;
            }
            if (self.i >= self.s.len or self.s[self.i] != '\'') {
                self.failed = true;
                return 0;
            }
            self.i += 1;
            return cv;
        }
        if (isIdentStart(c)) {
            while (self.i < self.s.len and isIdentChar(self.s[self.i])) self.i += 1;
            return 0;
        }
        self.failed = true;
        return 0;
    }
};
