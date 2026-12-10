//! Pre-tokenization layer over `z-lexer`.
//!
//! Produces a compact flat slice of `Tok` (byte offsets into `source` + line/col
//! + ASI flag) with exact regex-vs-division context tracking and nested template
//! literal handling. All `z-lexer` decoded strings are freed immediately during
//! tokenization so downstream stripping passes can freely do O(1) arbitrary
//! lookahead with zero heap ownership hazards.
const std = @import("std");
const Allocator = std.mem.Allocator;
const zlexer = @import("zlexer");
pub const TokenType = zlexer.TokenType;

pub const Tok = struct {
    type: TokenType,
    start: usize,
    end: usize,
    line: u32,
    column: u32,
    had_lt: bool,

    pub fn lexeme(self: Tok, source: []const u8) []const u8 {
        return source[self.start..self.end];
    }

    pub fn isIdent(self: Tok, source: []const u8, name: []const u8) bool {
        return self.type == .identifier and std.mem.eql(u8, source[self.start..self.end], name);
    }
};

const ParenKind = enum {
    normal,
    control_cond, // if / while / for / with (...) -> regex allowed after ')'
};

const zts = @import("zts.zig");

pub fn tokenize(allocator: Allocator, source: []const u8) error{ OutOfMemory, LexError }![]Tok {
    return tokenizeWithDiag(allocator, source, null);
}

pub fn tokenizeWithDiag(allocator: Allocator, source: []const u8, diag: ?*zts.Diagnostic) error{ OutOfMemory, LexError }![]Tok {
    var list: std.ArrayList(Tok) = .empty;
    errdefer list.deinit(allocator);

    var paren_stack: std.ArrayList(ParenKind) = .empty;
    defer paren_stack.deinit(allocator);

    // Each entry tracks nested `{` depth inside an active `${ ... }` substitution.
    var tmpl_braces: std.ArrayList(u32) = .empty;
    defer tmpl_braces.deinit(allocator);

    var lexer = zlexer.Lexer.init(allocator, source);
    var ctx: zlexer.LexContext = .regex_allowed;
    var prev_type: TokenType = .eof;

    while (true) {
        var tok = lexer.nextToken(ctx) catch |err| {
            if (diag) |d| {
                d.* = .{ .line = lexer.line, .column = lexer.column, .message = @errorName(err) };
            }
            return error.LexError;
        };

        // If `}` closes an active template substitution, re-lex from `}` via continueTemplate.
        if (tok.type == .punct_rbrace and tmpl_braces.items.len > 0 and tmpl_braces.items[tmpl_braces.items.len - 1] == 0) {
            const rbrace_start = tok.start;
            const rbrace_line = tok.line;
            const rbrace_col = tok.column;
            tok.deinit(allocator);

            lexer.pos = rbrace_start;
            lexer.line = rbrace_line;
            lexer.column = rbrace_col;
            tok = lexer.continueTemplate() catch |err| {
                if (diag) |d| {
                    d.* = .{ .line = lexer.line, .column = lexer.column, .message = @errorName(err) };
                }
                return error.LexError;
            };

            if (tok.type == .template_tail) {
                _ = tmpl_braces.pop();
            }
        } else if (tok.type == .template_head) {
            try tmpl_braces.append(allocator, 0);
        } else if (tok.type == .punct_lbrace and tmpl_braces.items.len > 0) {
            tmpl_braces.items[tmpl_braces.items.len - 1] += 1;
        } else if (tok.type == .punct_rbrace and tmpl_braces.items.len > 0) {
            tmpl_braces.items[tmpl_braces.items.len - 1] -= 1;
        }

        const t: Tok = .{
            .type = tok.type,
            .start = tok.start,
            .end = tok.end,
            .line = tok.line,
            .column = tok.column,
            .had_lt = tok.had_line_terminator_before,
        };
        tok.deinit(allocator);
        try list.append(allocator, t);

        if (t.type == .eof) break;

        // Track paren kind for regex-after-rparen disambiguation.
        if (t.type == .punct_lparen) {
            const pk: ParenKind = switch (prev_type) {
                .keyword_if, .keyword_while, .keyword_for, .keyword_with => .control_cond,
                else => .normal,
            };
            try paren_stack.append(allocator, pk);
        } else if (t.type == .punct_rparen) {
            const closed = paren_stack.pop() orelse .normal;
            ctx = if (closed == .control_cond) .regex_allowed else .div_allowed;
            prev_type = t.type;
            continue;
        }

        ctx = nextLexContext(t.type, ctx);
        prev_type = t.type;
    }

    return list.toOwnedSlice(allocator);
}

fn nextLexContext(tt: TokenType, prev_ctx: zlexer.LexContext) zlexer.LexContext {
    return switch (tt) {
        .identifier,
        .private_identifier,
        .numeric_literal,
        .bigint_literal,
        .string_literal,
        .template_no_substitution,
        .template_tail,
        .regex_literal,
        .keyword_true,
        .keyword_false,
        .keyword_null,
        .keyword_this,
        .keyword_super,
        .punct_rbracket,
        => .div_allowed,

        // Postfix ++/-- keeps div_allowed; prefix ++/-- keeps regex_allowed.
        .punct_plusplus, .punct_minusminus => prev_ctx,

        else => .regex_allowed,
    };
}
