//! Starlark lexer (Phase 1, §5).
//!
//! Tokenizes Starlark source into a flat token list, handling the Python-style
//! significant-indentation rules: NEWLINE terminates a logical line; INDENT /
//! DEDENT bracket a block; newlines and indentation are *ignored* inside
//! brackets (implicit line joining); a `\` at end of line joins lines; blank and
//! comment-only lines emit nothing.
//!
//! Numbers are integers only — dec/hex/oct, plus `0b` binary as an extension;
//! floats are disabled (our decision, §5). Digit *validity* (e.g. `0x1g`) is
//! left to the evaluator, which decodes the raw slice. Strings cover `'`/`"`,
//! triple-quoted, and raw (`r"..."`); byte strings (`b"..."`) are not supported.
//! Tabs in indentation are rejected (spec). `True`/`False`/`None` are lexed as
//! keywords (a dialect choice). Literal values are decoded later; tokens carry
//! the raw source slice (which must outlive the tokens).

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum {
    // structural
    newline,
    indent,
    dedent,
    eof,
    // literals & names
    ident,
    int,
    string,
    // keywords
    kw_and,
    kw_or,
    kw_not,
    kw_in,
    kw_if,
    kw_elif,
    kw_else,
    kw_for,
    kw_def,
    kw_return,
    kw_pass,
    kw_break,
    kw_continue,
    kw_load,
    kw_lambda,
    kw_none,
    kw_true,
    kw_false,
    // brackets
    lparen,
    rparen,
    lbracket,
    rbracket,
    lbrace,
    rbrace,
    // punctuation
    comma,
    colon,
    semicolon,
    dot,
    // operators
    eq, // =
    plus,
    minus,
    star,
    slash,
    dslash, // //
    percent,
    star_star, // **
    amp,
    pipe,
    caret,
    tilde,
    lshift, // <<
    rshift, // >>
    // comparisons
    eq_eq, // ==
    neq, // !=
    lt,
    gt,
    le,
    ge,
    // augmented assignment
    plus_eq,
    minus_eq,
    star_eq,
    slash_eq,
    dslash_eq,
    percent_eq,
    amp_eq,
    pipe_eq,
    caret_eq,
    lshift_eq,
    rshift_eq,
};

pub const Token = struct {
    kind: Kind,
    /// Raw source slice (empty for synthetic newline/indent/dedent/eof).
    text: []const u8,
    line: u32,
    col: u32,
};

pub const Error = error{
    InvalidCharacter,
    UnterminatedString,
    InconsistentDedent,
    /// Starlark forbids tabs in indentation (spec); we reject them.
    TabInIndent,
} || Allocator.Error;

fn keywordKind(name: []const u8) ?Kind {
    const map = .{
        .{ "and", .kw_and },           .{ "or", .kw_or },     .{ "not", .kw_not },
        .{ "in", .kw_in },             .{ "if", .kw_if },     .{ "elif", .kw_elif },
        .{ "else", .kw_else },         .{ "for", .kw_for },   .{ "def", .kw_def },
        .{ "return", .kw_return },     .{ "pass", .kw_pass }, .{ "break", .kw_break },
        .{ "continue", .kw_continue }, .{ "load", .kw_load }, .{ "lambda", .kw_lambda },
        .{ "None", .kw_none },         .{ "True", .kw_true }, .{ "False", .kw_false },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    return null;
}

const Lexer = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    col: u32 = 1,
    /// Open-bracket depth; while > 0, newlines/indentation are ignored.
    depth: u32 = 0,
    /// True at the start of a logical line (indentation must be measured).
    at_line_start: bool = true,
    indents: std.ArrayListUnmanaged(u32) = .empty,
    toks: std.ArrayListUnmanaged(Token) = .empty,
    gpa: Allocator,
    /// Whether the current logical line has emitted any real token (so we know
    /// whether to emit a terminating NEWLINE).
    line_has_token: bool = false,

    err_line: u32 = 0,
    err_col: u32 = 0,

    fn peek(self: *Lexer) u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else 0;
    }
    fn peek2(self: *Lexer) u8 {
        return if (self.pos + 1 < self.src.len) self.src[self.pos + 1] else 0;
    }
    fn advance(self: *Lexer) u8 {
        const c = self.src[self.pos];
        self.pos += 1;
        if (c == '\n') {
            self.line += 1;
            self.col = 1;
        } else {
            self.col += 1;
        }
        return c;
    }

    fn emit(self: *Lexer, kind: Kind, text: []const u8, line: u32, col: u32) !void {
        try self.toks.append(self.gpa, .{ .kind = kind, .text = text, .line = line, .col = col });
    }

    /// End the current logical line (outside brackets): emit NEWLINE if the line
    /// had tokens, and mark the next line's start.
    fn endLine(self: *Lexer) !void {
        if (self.depth != 0) return;
        if (self.line_has_token) {
            try self.emit(.newline, "", self.line, self.col);
            self.line_has_token = false;
        }
        self.at_line_start = true;
    }

    fn fail(self: *Lexer, comptime e: Error) Error {
        self.err_line = self.line;
        self.err_col = self.col;
        return e;
    }

    /// At the start of a logical line: consume leading spaces, reject tab
    /// indentation, and emit INDENT/DEDENT relative to the indent stack. A
    /// blank or comment-only line produces no event (the main loop consumes it).
    fn handleLineStart(self: *Lexer) !void {
        var width: u32 = 0;
        while (true) {
            switch (self.peek()) {
                ' ' => {
                    width += 1;
                    _ = self.advance();
                },
                '\t' => return self.fail(Error.TabInIndent),
                else => break,
            }
        }
        // Blank / comment-only / EOF line → no indentation event.
        switch (self.peek()) {
            '\n', '\r', '#', 0 => return,
            else => {},
        }

        const top = self.indents.items[self.indents.items.len - 1];
        if (width > top) {
            try self.indents.append(self.gpa, width);
            try self.emit(.indent, "", self.line, self.col);
        } else if (width < top) {
            while (self.indents.items[self.indents.items.len - 1] > width) {
                _ = self.indents.pop();
                try self.emit(.dedent, "", self.line, self.col);
            }
            if (self.indents.items[self.indents.items.len - 1] != width) return self.fail(Error.InconsistentDedent);
        }
        self.at_line_start = false;
        self.line_has_token = false;
    }

    fn lexString(self: *Lexer, raw: bool) !void {
        const start = self.pos - (if (raw) @as(usize, 1) else 0); // include r prefix in text
        const start_line = self.line;
        const start_col = self.col - @as(u32, if (raw) 1 else 0);
        const quote = self.advance(); // ' or "
        const triple = self.peek() == quote and self.peek2() == quote;
        if (triple) {
            _ = self.advance();
            _ = self.advance();
        }
        while (true) {
            if (self.pos >= self.src.len) return self.fail(Error.UnterminatedString);
            const c = self.peek();
            if (c == '\\' and !raw) {
                _ = self.advance();
                if (self.pos >= self.src.len) return self.fail(Error.UnterminatedString);
                _ = self.advance(); // skip escaped char
                continue;
            }
            if (c == '\\' and raw) {
                // In raw strings a backslash still escapes the following char for
                // the purpose of finding the closing quote, but is kept literally.
                _ = self.advance();
                if (self.pos < self.src.len) _ = self.advance();
                continue;
            }
            if (c == quote) {
                if (triple) {
                    if (self.peek2() == quote and self.pos + 2 < self.src.len and self.src[self.pos + 2] == quote) {
                        _ = self.advance();
                        _ = self.advance();
                        _ = self.advance();
                        break;
                    }
                    _ = self.advance(); // a lone quote inside a triple string
                    continue;
                }
                _ = self.advance();
                break;
            }
            if (c == '\n' and !triple) return self.fail(Error.UnterminatedString);
            _ = self.advance();
        }
        try self.emit(.string, self.src[start..self.pos], start_line, start_col);
        self.line_has_token = true;
    }

    fn lexNumber(self: *Lexer) !void {
        const start = self.pos;
        const line = self.line;
        const col = self.col;
        if (self.peek() == '0' and (self.peek2() == 'x' or self.peek2() == 'X' or
            self.peek2() == 'o' or self.peek2() == 'O' or self.peek2() == 'b' or self.peek2() == 'B'))
        {
            _ = self.advance();
            _ = self.advance();
            while (isAlnum(self.peek())) _ = self.advance();
        } else {
            while (isDigit(self.peek())) _ = self.advance();
        }
        try self.emit(.int, self.src[start..self.pos], line, col);
        self.line_has_token = true;
    }

    fn lexIdent(self: *Lexer) !void {
        const start = self.pos;
        const line = self.line;
        const col = self.col;
        // A string prefix: r"..." (raw).
        if ((self.peek() == 'r' or self.peek() == 'R') and (self.peek2() == '"' or self.peek2() == '\'')) {
            _ = self.advance(); // consume r
            return self.lexString(true);
        }
        while (isIdentChar(self.peek())) _ = self.advance();
        const text = self.src[start..self.pos];
        const kind = keywordKind(text) orelse .ident;
        try self.emit(kind, text, line, col);
        self.line_has_token = true;
    }

    /// Emit a one- or multi-char operator/punctuation token.
    fn lexOp(self: *Lexer) !void {
        const line = self.line;
        const col = self.col;
        const c = self.advance();
        const start = self.pos - 1;
        switch (c) {
            '(', '[', '{' => {
                self.depth += 1;
                try self.emit(switch (c) {
                    '(' => .lparen,
                    '[' => .lbracket,
                    else => .lbrace,
                }, self.src[start..self.pos], line, col);
            },
            ')', ']', '}' => {
                if (self.depth > 0) self.depth -= 1;
                try self.emit(switch (c) {
                    ')' => .rparen,
                    ']' => .rbracket,
                    else => .rbrace,
                }, self.src[start..self.pos], line, col);
            },
            ',' => try self.emit(.comma, self.src[start..self.pos], line, col),
            ':' => try self.emit(.colon, self.src[start..self.pos], line, col),
            ';' => try self.emit(.semicolon, self.src[start..self.pos], line, col),
            '.' => try self.emit(.dot, self.src[start..self.pos], line, col),
            '~' => try self.emit(.tilde, self.src[start..self.pos], line, col),
            '+' => try self.opEq(.plus, .plus_eq, line, col, start),
            '-' => try self.opEq(.minus, .minus_eq, line, col, start),
            '%' => try self.opEq(.percent, .percent_eq, line, col, start),
            '&' => try self.opEq(.amp, .amp_eq, line, col, start),
            '|' => try self.opEq(.pipe, .pipe_eq, line, col, start),
            '^' => try self.opEq(.caret, .caret_eq, line, col, start),
            '=' => try self.opEq(.eq, .eq_eq, line, col, start),
            '!' => {
                if (self.peek() == '=') {
                    _ = self.advance();
                    try self.emit(.neq, self.src[start..self.pos], line, col);
                } else return self.fail(Error.InvalidCharacter);
            },
            '*' => {
                if (self.peek() == '*') {
                    _ = self.advance();
                    try self.emit(.star_star, self.src[start..self.pos], line, col);
                } else try self.opEq(.star, .star_eq, line, col, start);
            },
            '/' => {
                if (self.peek() == '/') {
                    _ = self.advance();
                    try self.opEq(.dslash, .dslash_eq, line, col, start);
                } else try self.opEq(.slash, .slash_eq, line, col, start);
            },
            '<' => {
                if (self.peek() == '<') {
                    _ = self.advance();
                    try self.opEq(.lshift, .lshift_eq, line, col, start);
                } else try self.opEq(.lt, .le, line, col, start);
            },
            '>' => {
                if (self.peek() == '>') {
                    _ = self.advance();
                    try self.opEq(.rshift, .rshift_eq, line, col, start);
                } else try self.opEq(.gt, .ge, line, col, start);
            },
            else => return self.fail(Error.InvalidCharacter),
        }
        self.line_has_token = true;
    }

    /// Emit `base`, or `with_eq` if the next char is `=`.
    fn opEq(self: *Lexer, base: Kind, with_eq: Kind, line: u32, col: u32, start: usize) !void {
        if (self.peek() == '=') {
            _ = self.advance();
            try self.emit(with_eq, self.src[start..self.pos], line, col);
        } else {
            try self.emit(base, self.src[start..self.pos], line, col);
        }
    }

    fn run(self: *Lexer) !void {
        try self.indents.append(self.gpa, 0);
        while (self.pos < self.src.len) {
            if (self.at_line_start and self.depth == 0) {
                try self.handleLineStart();
                if (self.at_line_start) {
                    // Was a blank/comment line; consume its newline below.
                }
            }
            const c = self.peek();
            if (c == 0) break;
            switch (c) {
                ' ', '\t' => _ = self.advance(),
                '#' => while (self.pos < self.src.len and self.peek() != '\n' and self.peek() != '\r') {
                    _ = self.advance();
                },
                '\\' => {
                    // Line continuation: backslash then newline joins lines.
                    if (self.peek2() == '\n') {
                        _ = self.advance();
                        _ = self.advance();
                    } else if (self.peek2() == '\r') {
                        _ = self.advance();
                        _ = self.advance();
                        if (self.peek() == '\n') _ = self.advance();
                    } else return self.fail(Error.InvalidCharacter);
                },
                '\n' => {
                    _ = self.advance();
                    try self.endLine();
                },
                '\r' => {
                    // Lone \r or \r\n both terminate a line.
                    _ = self.advance();
                    if (self.peek() == '\n') _ = self.advance();
                    try self.endLine();
                },
                '\'', '"' => try self.lexString(false),
                else => {
                    if (isDigit(c)) {
                        try self.lexNumber();
                    } else if (isIdentStart(c)) {
                        try self.lexIdent();
                    } else {
                        try self.lexOp();
                    }
                },
            }
        }
        // End of input: a final NEWLINE if the last line had tokens, then close
        // all open indents, then EOF.
        if (self.line_has_token) try self.emit(.newline, "", self.line, self.col);
        while (self.indents.items.len > 1) {
            _ = self.indents.pop();
            try self.emit(.dedent, "", self.line, self.col);
        }
        try self.emit(.eof, "", self.line, self.col);
    }
};

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}
fn isAlnum(c: u8) bool {
    return isDigit(c) or (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}
fn isIdentStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}
fn isIdentChar(c: u8) bool {
    return isIdentStart(c) or isDigit(c);
}

pub const Result = struct {
    tokens: []Token = &.{},
    /// On error, the 1-based location of the failure.
    err_line: u32 = 0,
    err_col: u32 = 0,
};

/// Tokenize `src`. Caller owns the returned `tokens` slice. On a lexical error,
/// the error is returned and `out.err_line`/`err_col` (if `out` provided) are set.
pub fn tokenize(gpa: Allocator, src: []const u8, out: ?*Result) Error![]Token {
    if (out) |o| o.tokens = &.{}; // never leave .tokens undefined
    var lex = Lexer{ .src = src, .gpa = gpa };
    defer lex.indents.deinit(gpa);
    lex.run() catch |e| {
        lex.toks.deinit(gpa);
        if (out) |o| {
            o.err_line = lex.err_line;
            o.err_col = lex.err_col;
        }
        return e;
    };
    const toks = try lex.toks.toOwnedSlice(gpa);
    if (out) |o| o.tokens = toks;
    return toks;
}

// --- tests ---

const testing = std.testing;

fn kinds(gpa: Allocator, src: []const u8) ![]Kind {
    const toks = try tokenize(gpa, src, null);
    defer gpa.free(toks);
    const out = try gpa.alloc(Kind, toks.len);
    for (toks, 0..) |t, i| out[i] = t.kind;
    return out;
}

test "simple assignment line" {
    const ks = try kinds(testing.allocator, "x = 1\n");
    defer testing.allocator.free(ks);
    try testing.expectEqualSlices(Kind, &.{ .ident, .eq, .int, .newline, .eof }, ks);
}

test "keywords vs identifiers" {
    const ks = try kinds(testing.allocator, "if x and None\n");
    defer testing.allocator.free(ks);
    try testing.expectEqualSlices(Kind, &.{ .kw_if, .ident, .kw_and, .kw_none, .newline, .eof }, ks);
}

test "indentation: def block emits INDENT/DEDENT" {
    const src =
        \\def f():
        \\    return 1
        \\
    ;
    const ks = try kinds(testing.allocator, src);
    defer testing.allocator.free(ks);
    try testing.expectEqualSlices(Kind, &.{
        .kw_def, .ident,     .lparen, .rparen,  .colon,  .newline,
        .indent, .kw_return, .int,    .newline, .dedent, .eof,
    }, ks);
}

test "implicit line joining inside brackets" {
    const src =
        \\x = [
        \\    1,
        \\    2,
        \\]
        \\
    ;
    const ks = try kinds(testing.allocator, src);
    defer testing.allocator.free(ks);
    // No NEWLINE/INDENT inside the brackets.
    try testing.expectEqualSlices(Kind, &.{
        .ident, .eq, .lbracket, .int, .comma, .int, .comma, .rbracket, .newline, .eof,
    }, ks);
}

test "blank and comment lines emit nothing" {
    const src =
        \\# a comment
        \\
        \\x = 1   # trailing
        \\
    ;
    const ks = try kinds(testing.allocator, src);
    defer testing.allocator.free(ks);
    try testing.expectEqualSlices(Kind, &.{ .ident, .eq, .int, .newline, .eof }, ks);
}

test "operators and multi-char operators" {
    const ks = try kinds(testing.allocator, "a == b // c += d ** e\n");
    defer testing.allocator.free(ks);
    try testing.expectEqualSlices(Kind, &.{
        .ident, .eq_eq, .ident, .dslash, .ident, .plus_eq, .ident, .star_star, .ident, .newline, .eof,
    }, ks);
}

test "strings: plain, triple, and raw" {
    const toks = try tokenize(testing.allocator,
        \\a = "hi"
        \\b = '''multi
        \\line'''
        \\c = r"\d+"
        \\
    , null);
    defer testing.allocator.free(toks);
    var strings: usize = 0;
    for (toks) |t| if (t.kind == .string) {
        strings += 1;
    };
    try testing.expectEqual(@as(usize, 3), strings);
}

test "line continuation joins logical lines" {
    const ks = try kinds(testing.allocator, "x = 1 + \\\n    2\n");
    defer testing.allocator.free(ks);
    try testing.expectEqualSlices(Kind, &.{ .ident, .eq, .int, .plus, .int, .newline, .eof }, ks);
}

test "nested indentation" {
    const src =
        \\def f():
        \\    if x:
        \\        return 1
        \\    return 2
        \\
    ;
    const ks = try kinds(testing.allocator, src);
    defer testing.allocator.free(ks);
    try testing.expectEqualSlices(Kind, &.{
        .kw_def,    .ident,  .lparen,  .rparen, .colon,     .newline,
        .indent,    .kw_if,  .ident,   .colon,  .newline,   .indent,
        .kw_return, .int,    .newline, .dedent, .kw_return, .int,
        .newline,   .dedent, .eof,
    }, ks);
}

test "unterminated string errors with a location" {
    var out: Result = .{};
    try testing.expectError(error.UnterminatedString, tokenize(testing.allocator, "x = \"oops\n", &out));
}

test "tab indentation is rejected" {
    try testing.expectError(error.TabInIndent, tokenize(testing.allocator, "if x:\n\treturn 1\n", null));
}

test "file not ending in a newline still terminates and closes blocks" {
    const ks = try kinds(testing.allocator, "def f():\n    return 1");
    defer testing.allocator.free(ks);
    try testing.expectEqualSlices(Kind, &.{
        .kw_def, .ident,     .lparen, .rparen,  .colon,  .newline,
        .indent, .kw_return, .int,    .newline, .dedent, .eof,
    }, ks);
}

test "inconsistent dedent is an error" {
    // The dedent lands between two indent levels (8 then back to 4 which was never pushed).
    const src = "if x:\n        a\n    b\n";
    try testing.expectError(error.InconsistentDedent, tokenize(testing.allocator, src, null));
}

test "CRLF line endings work" {
    const ks = try kinds(testing.allocator, "x = 1\r\ny = 2\r\n");
    defer testing.allocator.free(ks);
    try testing.expectEqualSlices(Kind, &.{
        .ident, .eq, .int, .newline, .ident, .eq, .int, .newline, .eof,
    }, ks);
}
