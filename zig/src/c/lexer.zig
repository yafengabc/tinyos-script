//! Lexer for the prototype C subset.
//! Only tokens needed by the supported slice; each token carries its source slice.

const std = @import("std");

pub const Kind = enum {
    eof,
    ident,
    num,
    str,
    char_lit,
    kw_int,
    kw_void,
    kw_float,
    kw_double,
    kw_char,
    kw_short,
    kw_long,
    kw_unsigned,
    kw_signed,
    kw_sizeof,
    kw_struct,
    kw_union,
    kw_enum,
    kw_typedef,
    kw_const,
    kw_static,
    kw_static_assert,
    kw_extern,
    kw_inline,
    kw_volatile,
    kw_register,
    kw_auto,
    kw_goto,
    kw_return,
    kw_if,
    kw_else,
    kw_while,
    kw_for,
    kw_do,
    kw_break,
    kw_continue,
    kw_switch,
    kw_case,
    kw_default,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    semi,
    comma,
    colon,
    question,
    assign,
    pluseq,
    minuseq,
    stareq,
    slasheq,
    percenteq,
    ampeq,
    pipeeq,
    careteq,
    shleq,
    shreq,
    plus,
    minus,
    star,
    slash,
    percent,
    amp,
    pipe,
    caret,
    tilde,
    bang,
    plusplus,
    minusminus,
    lt,
    gt,
    le,
    ge,
    eqeq,
    ne,
    andand,
    oror,
    shl,
    shr,
    dot,
    arrow,
};

pub const Token = struct {
    kind: Kind,
    text: []const u8,
    line: u32,
};

pub const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    err_line: u32 = 0,

    pub fn init(src: []const u8) Lexer {
        return .{ .src = src };
    }

    fn peek(self: *const Lexer) u8 {
        if (self.pos >= self.src.len) return 0;
        return self.src[self.pos];
    }

    fn peekAt(self: *const Lexer, off: usize) u8 {
        if (self.pos + off >= self.src.len) return 0;
        return self.src[self.pos + off];
    }

    fn advance(self: *Lexer) void {
        if (self.pos < self.src.len) {
            if (self.src[self.pos] == '\n') self.line += 1;
            self.pos += 1;
        }
    }

    fn skipTrivia(self: *Lexer) void {
        while (self.pos < self.src.len) {
            const c = self.peek();
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.advance();
            } else if (c == '/' and self.peekAt(1) == '/') {
                while (self.pos < self.src.len and self.peek() != '\n') self.advance();
            } else if (c == '/' and self.peekAt(1) == '*') {
                self.advance();
                self.advance();
                while (self.pos < self.src.len) {
                    if (self.peek() == '*' and self.peekAt(1) == '/') {
                        self.advance();
                        self.advance();
                        break;
                    }
                    self.advance();
                }
            } else break;
        }
    }

    fn isIdentStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
    }

    fn isDigit(c: u8) bool {
        return c >= '0' and c <= '9';
    }

    fn isHexDigit(c: u8) bool {
        return isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F');
    }

    fn isIntSuffix(c: u8) bool {
        return c == 'u' or c == 'U' or c == 'l' or c == 'L';
    }

    fn keyword(text: []const u8) ?Kind {
        const K = struct { name: []const u8, kind: Kind };
        const table = [_]K{
            .{ .name = "int", .kind = .kw_int },
            .{ .name = "void", .kind = .kw_void },
            .{ .name = "float", .kind = .kw_float },
            .{ .name = "double", .kind = .kw_double },
            .{ .name = "char", .kind = .kw_char },
            .{ .name = "short", .kind = .kw_short },
            .{ .name = "long", .kind = .kw_long },
            .{ .name = "unsigned", .kind = .kw_unsigned },
            .{ .name = "signed", .kind = .kw_signed },
            .{ .name = "sizeof", .kind = .kw_sizeof },
            .{ .name = "struct", .kind = .kw_struct },
            .{ .name = "union", .kind = .kw_union },
            .{ .name = "enum", .kind = .kw_enum },
            .{ .name = "typedef", .kind = .kw_typedef },
            .{ .name = "const", .kind = .kw_const },
            .{ .name = "static", .kind = .kw_static },
            .{ .name = "_Static_assert", .kind = .kw_static_assert },
            .{ .name = "extern", .kind = .kw_extern },
            .{ .name = "inline", .kind = .kw_inline },
            .{ .name = "volatile", .kind = .kw_volatile },
            .{ .name = "register", .kind = .kw_register },
            .{ .name = "auto", .kind = .kw_auto },
            .{ .name = "goto", .kind = .kw_goto },
            .{ .name = "return", .kind = .kw_return },
            .{ .name = "if", .kind = .kw_if },
            .{ .name = "else", .kind = .kw_else },
            .{ .name = "while", .kind = .kw_while },
            .{ .name = "for", .kind = .kw_for },
            .{ .name = "do", .kind = .kw_do },
            .{ .name = "break", .kind = .kw_break },
            .{ .name = "continue", .kind = .kw_continue },
            .{ .name = "switch", .kind = .kw_switch },
            .{ .name = "case", .kind = .kw_case },
            .{ .name = "default", .kind = .kw_default },
        };
        for (table) |e| {
            if (std.mem.eql(u8, text, e.name)) return e.kind;
        }
        return null;
    }

    /// Returns the next token; on malformed input sets err_line and yields .eof.
    pub fn next(self: *Lexer) Token {
        self.skipTrivia();
        const start = self.pos;
        const line = self.line;
        const c = self.peek();
        if (c == 0) return .{ .kind = .eof, .text = "", .line = line };

        if (isIdentStart(c)) {
            while (self.pos < self.src.len and (isIdentStart(self.peek()) or isDigit(self.peek()))) self.advance();
            const text = self.src[start..self.pos];
            return .{ .kind = keyword(text) orelse .ident, .text = text, .line = line };
        }
        if (c == '"' or c == '\'') {
            const quote = c;
            self.advance();
            const body_start = self.pos;
            while (self.pos < self.src.len) {
                const ch = self.peek();
                if (ch == '\\') {
                    self.advance();
                    if (self.pos < self.src.len) self.advance();
                    continue;
                }
                if (ch == quote) break;
                if (ch == '\n') {
                    self.err_line = line;
                    return .{ .kind = .eof, .text = "", .line = line };
                }
                self.advance();
            }
            if (self.pos >= self.src.len) {
                self.err_line = line;
                return .{ .kind = .eof, .text = "", .line = line };
            }
            const body = self.src[body_start..self.pos];
            self.advance(); // closing quote
            return .{ .kind = if (quote == '"') .str else .char_lit, .text = body, .line = line };
        }
        if (isDigit(c) or (c == '.' and isDigit(self.peekAt(1)))) {
            if (c == '0' and (self.peekAt(1) == 'x' or self.peekAt(1) == 'X')) {
                self.advance();
                self.advance();
                while (self.pos < self.src.len and isHexDigit(self.peek())) self.advance();
                while (self.pos < self.src.len and isIntSuffix(self.peek())) self.advance();
            } else {
                var is_float = false;
                while (self.pos < self.src.len and isDigit(self.peek())) self.advance();
                if (self.pos < self.src.len and self.peek() == '.') {
                    is_float = true;
                    self.advance();
                    while (self.pos < self.src.len and isDigit(self.peek())) self.advance();
                }
                if (self.pos < self.src.len and (self.peek() == 'e' or self.peek() == 'E')) {
                    const n1 = self.peekAt(1);
                    const n2 = self.peekAt(2);
                    if (isDigit(n1) or ((n1 == '+' or n1 == '-') and isDigit(n2))) {
                        is_float = true;
                        self.advance();
                        if (self.peek() == '+' or self.peek() == '-') self.advance();
                        while (self.pos < self.src.len and isDigit(self.peek())) self.advance();
                    }
                }
                if (is_float and self.pos < self.src.len) {
                    const sfx = self.peek();
                    if (sfx == 'f' or sfx == 'F' or sfx == 'l' or sfx == 'L') self.advance();
                } else if (!is_float) {
                    while (self.pos < self.src.len and isIntSuffix(self.peek())) self.advance();
                }
            }
            return .{ .kind = .num, .text = self.src[start..self.pos], .line = line };
        }

        // Longest match first: 3 chars, then 2, then 1.
        const c1 = self.peekAt(1);
        const c2 = self.peekAt(2);
        if (c == '<' and c1 == '<' and c2 == '=') {
            self.advance();
            self.advance();
            self.advance();
            return .{ .kind = .shleq, .text = self.src[start..self.pos], .line = line };
        }
        if (c == '>' and c1 == '>' and c2 == '=') {
            self.advance();
            self.advance();
            self.advance();
            return .{ .kind = .shreq, .text = self.src[start..self.pos], .line = line };
        }

        const two: ?Kind = switch (c) {
            '+' => switch (c1) {
                '+' => .plusplus,
                '=' => .pluseq,
                else => null,
            },
            '-' => switch (c1) {
                '-' => .minusminus,
                '=' => .minuseq,
                '>' => .arrow,
                else => null,
            },
            '*' => if (c1 == '=') .stareq else null,
            '/' => if (c1 == '=') .slasheq else null,
            '%' => if (c1 == '=') .percenteq else null,
            '&' => switch (c1) {
                '&' => .andand,
                '=' => .ampeq,
                else => null,
            },
            '|' => switch (c1) {
                '|' => .oror,
                '=' => .pipeeq,
                else => null,
            },
            '^' => if (c1 == '=') .careteq else null,
            '<' => switch (c1) {
                '<' => .shl,
                '=' => .le,
                else => null,
            },
            '>' => switch (c1) {
                '>' => .shr,
                '=' => .ge,
                else => null,
            },
            '=' => if (c1 == '=') .eqeq else null,
            '!' => if (c1 == '=') .ne else null,
            else => null,
        };
        if (two) |k| {
            self.advance();
            self.advance();
            return .{ .kind = k, .text = self.src[start..self.pos], .line = line };
        }

        const one: ?Kind = switch (c) {
            '(' => .lparen,
            ')' => .rparen,
            '{' => .lbrace,
            '}' => .rbrace,
            '[' => .lbracket,
            ']' => .rbracket,
            ';' => .semi,
            ',' => .comma,
            ':' => .colon,
            '?' => .question,
            '=' => .assign,
            '+' => .plus,
            '-' => .minus,
            '*' => .star,
            '/' => .slash,
            '%' => .percent,
            '&' => .amp,
            '|' => .pipe,
            '^' => .caret,
            '~' => .tilde,
            '!' => .bang,
            '<' => .lt,
            '>' => .gt,
            '.' => .dot,
            else => null,
        };
        if (one) |k| {
            self.advance();
            return .{ .kind = k, .text = self.src[start..self.pos], .line = line };
        }

        self.err_line = line;
        return .{ .kind = .eof, .text = "", .line = line };
    }
};

pub fn tokenize(src: []const u8, out: []Token, err_line: *u32) usize {
    var lx = Lexer.init(src);
    var n: usize = 0;
    while (true) {
        const t = lx.next();
        if (n < out.len) out[n] = t;
        n += 1;
        if (t.kind == .eof or lx.err_line != 0) break;
    }
    err_line.* = lx.err_line;
    return if (n > out.len) out.len else n;
}
