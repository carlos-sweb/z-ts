//! Non-erasable TypeScript syntax transformations (Hito 2, Node `--experimental-transform-types` parity):
//! - `enum` (numeric with auto-increment & reverse mapping, string, computed expressions)
//! - Constructor parameter properties (`constructor(public x: number, private readonly y = 0)`)
//! - `namespace` (simple, exported, and dotted `namespace A.B { ... }`)
//!
//! Only invoked when `Options.erasable_only == false`. When a file uses no
//! non-erasable constructs, zero patches are recorded and the 1:1 blanked buffer
//! is returned directly with zero extra allocation.
const std = @import("std");
const Allocator = std.mem.Allocator;
const tokens_mod = @import("tokens.zig");
const type_skip = @import("type_skip.zig");
const zts = @import("zts.zig");

const Tok = tokens_mod.Tok;
const TokenType = tokens_mod.TokenType;
const Cursor = type_skip.Cursor;

pub const Patch = struct {
    start: usize,
    end: usize,
    text: []u8,
};

/// Applies a set of non-overlapping patches (sorted by `start`) onto `base`,
/// returning a newly allocated buffer. Caller owns the returned slice.
pub fn applyPatches(allocator: Allocator, base: []const u8, patches: []Patch) Allocator.Error![]u8 {
    std.mem.sort(Patch, patches, {}, struct {
        fn lessThan(_: void, a: Patch, b: Patch) bool {
            return a.start < b.start;
        }
    }.lessThan);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var cursor: usize = 0;
    for (patches) |p| {
        if (p.start > cursor) {
            try out.appendSlice(allocator, base[cursor..p.start]);
        }
        try out.appendSlice(allocator, p.text);
        cursor = @max(cursor, p.end);
    }
    if (cursor < base.len) {
        try out.appendSlice(allocator, base[cursor..]);
    }
    return out.toOwnedSlice(allocator);
}

/// Emits JavaScript IIFE code for `[export] [const] enum Name { ... }`.
/// Assumes `c.cur()` is at the enum name identifier (after `enum`).
/// Advances `c` past the closing `}` (and optional `;`).
pub fn emitEnum(
    allocator: Allocator,
    c: *Cursor,
    is_export: bool,
    outer_ns: ?[]const u8,
) zts.StripError![]u8 {
    if (c.cur().type != .identifier) return error.UnexpectedToken;
    const enum_name = c.advance().lexeme(c.source);

    if (c.cur().type != .punct_lbrace) return error.UnexpectedToken;
    _ = c.advance(); // '{'

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var seen_members: std.ArrayList([]const u8) = .empty;
    defer seen_members.deinit(allocator);

    if (outer_ns == null) {
        if (is_export) {
            try out.appendSlice(allocator, "export var ");
        } else {
            try out.appendSlice(allocator, "var ");
        }
        try out.appendSlice(allocator, enum_name);
        try out.appendSlice(allocator, "; (function (");
        try out.appendSlice(allocator, enum_name);
        try out.appendSlice(allocator, ") { ");
    } else {
        try out.appendSlice(allocator, "var ");
        try out.appendSlice(allocator, enum_name);
        try out.appendSlice(allocator, "; (function (");
        try out.appendSlice(allocator, enum_name);
        try out.appendSlice(allocator, ") { ");
    }

    var next_num: i64 = 0;
    var has_next_num = true;

    while (!c.isEof() and c.cur().type != .punct_rbrace) {
        if (c.cur().type == .punct_comma) {
            _ = c.advance();
            continue;
        }

        const key_tok = c.advance();
        const raw_key = key_tok.lexeme(c.source);
        const is_string_key = key_tok.type == .string_literal;
        const member_ident: ?[]const u8 = if (key_tok.type == .identifier) raw_key else null;

        if (c.cur().type == .punct_assign) {
            _ = c.advance(); // '='
            const expr_start_tok = c.cur();
            var paren_depth: usize = 0;
            var bracket_depth: usize = 0;
            var brace_depth: usize = 0;
            const expr_tok_start = c.pos;

            while (!c.isEof()) {
                const tt = c.cur().type;
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                    if (tt == .punct_comma or tt == .punct_rbrace) break;
                }
                if (tt == .punct_lparen) paren_depth += 1 else if (tt == .punct_rparen and paren_depth > 0) paren_depth -= 1 else if (tt == .punct_lbracket) bracket_depth += 1 else if (tt == .punct_rbracket and bracket_depth > 0) bracket_depth -= 1 else if (tt == .punct_lbrace) brace_depth += 1 else if (tt == .punct_rbrace and brace_depth > 0) brace_depth -= 1;
                _ = c.advance();
            }
            const expr_tok_end = c.pos;
            const expr_slice = if (expr_tok_end > expr_tok_start)
                c.source[expr_start_tok.start..c.prev().end]
            else
                "0";

            const is_str_val = (expr_tok_end == expr_tok_start + 1) and
                (expr_start_tok.type == .string_literal or expr_start_tok.type == .template_no_substitution);

            if (is_str_val) {
                has_next_num = false;
                try appendMemberProp(allocator, &out, enum_name, raw_key, is_string_key);
                try out.appendSlice(allocator, " = ");
                try out.appendSlice(allocator, expr_slice);
                try out.appendSlice(allocator, "; ");
            } else {
                // Check if simple integer literal (optional leading `-` / `+`) for auto-increment.
                if (parseSimpleInt(c.source, c.tokens[expr_tok_start..expr_tok_end])) |int_val| {
                    next_num = int_val + 1;
                    has_next_num = true;
                } else {
                    has_next_num = false;
                }

                // Emit with reverse mapping, qualifying references to previously declared enum members.
                try out.appendSlice(allocator, enum_name);
                try out.appendSlice(allocator, "[");
                try appendMemberProp(allocator, &out, enum_name, raw_key, is_string_key);
                try out.appendSlice(allocator, " = ");
                try appendQualifiedEnumExpr(allocator, &out, c.source, c.tokens[expr_tok_start..expr_tok_end], enum_name, seen_members.items);
                try out.appendSlice(allocator, "] = ");
                try appendQuotedKey(allocator, &out, raw_key, is_string_key);
                try out.appendSlice(allocator, "; ");
            }
        } else {
            if (!has_next_num) return error.UnexpectedToken;
            var num_buf: [32]u8 = undefined;
            const num_str = std.fmt.bufPrint(&num_buf, "{d}", .{next_num}) catch unreachable;
            next_num += 1;

            try out.appendSlice(allocator, enum_name);
            try out.appendSlice(allocator, "[");
            try appendMemberProp(allocator, &out, enum_name, raw_key, is_string_key);
            try out.appendSlice(allocator, " = ");
            try out.appendSlice(allocator, num_str);
            try out.appendSlice(allocator, "] = ");
            try appendQuotedKey(allocator, &out, raw_key, is_string_key);
            try out.appendSlice(allocator, "; ");
        }

        if (member_ident) |mi| try seen_members.append(allocator, mi);
        if (c.cur().type == .punct_comma) _ = c.advance();
    }

    if (c.cur().type == .punct_rbrace) _ = c.advance();
    if (c.cur().type == .punct_semi) _ = c.advance();

    if (outer_ns) |ons| {
        if (is_export) {
            try out.appendSlice(allocator, "})(");
            try out.appendSlice(allocator, enum_name);
            try out.appendSlice(allocator, " = ");
            try out.appendSlice(allocator, ons);
            try out.appendSlice(allocator, ".");
            try out.appendSlice(allocator, enum_name);
            try out.appendSlice(allocator, " || (");
            try out.appendSlice(allocator, ons);
            try out.appendSlice(allocator, ".");
            try out.appendSlice(allocator, enum_name);
            try out.appendSlice(allocator, " = {}));");
        } else {
            try out.appendSlice(allocator, "})(");
            try out.appendSlice(allocator, enum_name);
            try out.appendSlice(allocator, " || (");
            try out.appendSlice(allocator, enum_name);
            try out.appendSlice(allocator, " = {}));");
        }
    } else {
        try out.appendSlice(allocator, "})(");
        try out.appendSlice(allocator, enum_name);
        try out.appendSlice(allocator, " || (");
        try out.appendSlice(allocator, enum_name);
        try out.appendSlice(allocator, " = {}));");
    }

    return out.toOwnedSlice(allocator);
}

/// Emits JavaScript IIFE code for `[export] namespace A[.B.C] { ... }`.
/// Assumes `c.cur()` is at the first namespace identifier (after `namespace`/`module`).
/// Advances `c` past the closing `}` (and optional `;`).
pub fn emitNamespace(
    allocator: Allocator,
    c: *Cursor,
    is_export: bool,
    outer_ns: ?[]const u8,
) zts.StripError![]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(allocator);

    if (c.cur().type != .identifier) return error.UnexpectedToken;
    try names.append(allocator, c.advance().lexeme(c.source));
    while (c.cur().type == .punct_dot) {
        _ = c.advance();
        if (c.cur().type != .identifier) return error.UnexpectedToken;
        try names.append(allocator, c.advance().lexeme(c.source));
    }

    if (c.cur().type != .punct_lbrace) return error.UnexpectedToken;
    const body_lbrace = c.cur();
    if (!type_skip.skipBalanced(c, .punct_lbrace, .punct_rbrace)) return error.UnexpectedToken;
    const body_rbrace = c.prev();
    if (c.cur().type == .punct_semi) _ = c.advance();

    const inner_raw = c.source[body_lbrace.end..body_rbrace.start];
    const leaf_name = names.items[names.items.len - 1];

    // Transform inner body: strip types & rewrite `export` bindings onto `leaf_name`.
    const inner_js = try transformNamespaceBody(allocator, inner_raw, leaf_name);
    defer allocator.free(inner_js);

    // Wrap from innermost name out to outermost.
    var current = inner_js;
    var owned_current: ?[]u8 = null;
    defer if (owned_current) |buf| allocator.free(buf);

    var idx: usize = names.items.len;
    while (idx > 0) {
        idx -= 1;
        const ns_name = names.items[idx];
        const is_outermost = (idx == 0);
        const parent_ns: ?[]const u8 = if (idx > 0) names.items[idx - 1] else outer_ns;

        var wrapped: std.ArrayList(u8) = .empty;
        errdefer wrapped.deinit(allocator);

        if (is_outermost and parent_ns == null) {
            if (is_export) {
                try wrapped.appendSlice(allocator, "export var ");
            } else {
                try wrapped.appendSlice(allocator, "var ");
            }
        } else {
            try wrapped.appendSlice(allocator, "var ");
        }
        try wrapped.appendSlice(allocator, ns_name);
        try wrapped.appendSlice(allocator, "; (function (");
        try wrapped.appendSlice(allocator, ns_name);
        try wrapped.appendSlice(allocator, ") {");
        try wrapped.appendSlice(allocator, current);
        try wrapped.appendSlice(allocator, "})(");
        if (parent_ns) |pns| {
            if (!is_outermost or is_export) {
                try wrapped.appendSlice(allocator, ns_name);
                try wrapped.appendSlice(allocator, " = ");
                try wrapped.appendSlice(allocator, pns);
                try wrapped.appendSlice(allocator, ".");
                try wrapped.appendSlice(allocator, ns_name);
                try wrapped.appendSlice(allocator, " || (");
                try wrapped.appendSlice(allocator, pns);
                try wrapped.appendSlice(allocator, ".");
                try wrapped.appendSlice(allocator, ns_name);
                try wrapped.appendSlice(allocator, " = {}));");
            } else {
                try wrapped.appendSlice(allocator, ns_name);
                try wrapped.appendSlice(allocator, " || (");
                try wrapped.appendSlice(allocator, ns_name);
                try wrapped.appendSlice(allocator, " = {}));");
            }
        } else {
            try wrapped.appendSlice(allocator, ns_name);
            try wrapped.appendSlice(allocator, " || (");
            try wrapped.appendSlice(allocator, ns_name);
            try wrapped.appendSlice(allocator, " = {}));");
        }

        const next_buf = try wrapped.toOwnedSlice(allocator);
        if (owned_current) |old| allocator.free(old);
        owned_current = next_buf;
        current = next_buf;
    }

    const final_buf = owned_current.?;
    owned_current = null;
    return final_buf;
}

/// Strips types inside a `namespace` body and converts top-level `export` declarations
/// (`export const/let/var x = ...`, `export function f() {}`, `export class C {}`,
/// `export enum E {}`, `export namespace N {}`) into assignments on `ns_name`.
fn transformNamespaceBody(allocator: Allocator, raw_body: []const u8, ns_name: []const u8) zts.StripError![]u8 {
    // First run normal strip with erasable_only = false so nested types/classes/etc. are handled.
    const toks = try tokens_mod.tokenize(allocator, raw_body);
    defer allocator.free(toks);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var c: Cursor = .{ .source = raw_body, .tokens = toks, .pos = 0 };
    var seg_start: usize = 0;
    var brace_depth: usize = 0;

    while (!c.isEof()) {
        const tok = c.cur();
        if (tok.type == .punct_lbrace) {
            brace_depth += 1;
            _ = c.advance();
            continue;
        }
        if (tok.type == .punct_rbrace) {
            if (brace_depth > 0) brace_depth -= 1;
            _ = c.advance();
            continue;
        }

        if (brace_depth == 0 and tok.type == .keyword_export) {
            const next = c.peek(1);
            // Skip `export interface` / `export type` / `export declare` — let recursive strip blank them.
            if (next.isIdent(raw_body, "interface") or next.isIdent(raw_body, "type") or next.isIdent(raw_body, "declare")) {
                _ = c.advance();
                continue;
            }

            // Flush preceding segment through stripTypesWithOptions.
            if (tok.start > seg_start) {
                const seg = try zts.stripTypesWithOptions(allocator, raw_body[seg_start..tok.start], .{ .erasable_only = false });
                defer allocator.free(seg);
                try out.appendSlice(allocator, seg);
            }

            _ = c.advance(); // consume 'export'

            // `export enum Foo { ... }`
            if (c.isIdent("enum") or (c.cur().type == .keyword_const and c.peek(1).isIdent(raw_body, "enum"))) {
                if (c.cur().type == .keyword_const) _ = c.advance();
                _ = c.advance(); // 'enum'
                const enum_js = try emitEnum(allocator, &c, true, ns_name);
                defer allocator.free(enum_js);
                try out.appendSlice(allocator, enum_js);
                seg_start = if (c.pos > 0) c.prev().end else raw_body.len;
                continue;
            }

            // `export namespace Sub { ... }`
            if (c.isIdent("namespace") or c.isIdent("module")) {
                _ = c.advance();
                const ns_js = try emitNamespace(allocator, &c, true, ns_name);
                defer allocator.free(ns_js);
                try out.appendSlice(allocator, ns_js);
                seg_start = if (c.pos > 0) c.prev().end else raw_body.len;
                continue;
            }

            // `export [async] function name(...) { ... }`
            if (c.cur().type == .keyword_function or (c.isIdent("async") and c.peek(1).type == .keyword_function)) {
                const decl_start = c.cur().start;
                if (c.isIdent("async")) _ = c.advance();
                _ = c.advance(); // 'function'
                if (c.cur().type == .punct_star) _ = c.advance();
                const fn_name = if (c.cur().type == .identifier) c.advance().lexeme(raw_body) else "";
                while (!c.isEof() and c.cur().type != .punct_lbrace and c.cur().type != .punct_semi) _ = c.advance();
                if (c.cur().type == .punct_lbrace) {
                    _ = type_skip.skipBalanced(&c, .punct_lbrace, .punct_rbrace);
                } else if (c.cur().type == .punct_semi) {
                    _ = c.advance();
                }
                const decl_end = c.prev().end;
                const stripped_decl = try zts.stripTypesWithOptions(allocator, raw_body[decl_start..decl_end], .{ .erasable_only = false });
                defer allocator.free(stripped_decl);
                try out.appendSlice(allocator, stripped_decl);
                if (fn_name.len > 0) {
                    try out.appendSlice(allocator, " ");
                    try out.appendSlice(allocator, ns_name);
                    try out.appendSlice(allocator, ".");
                    try out.appendSlice(allocator, fn_name);
                    try out.appendSlice(allocator, " = ");
                    try out.appendSlice(allocator, fn_name);
                    try out.appendSlice(allocator, ";");
                }
                seg_start = decl_end;
                continue;
            }

            // `export [abstract] class Name { ... }`
            if (c.cur().type == .keyword_class or (c.isIdent("abstract") and c.peek(1).type == .keyword_class)) {
                const decl_start = c.cur().start;
                if (c.isIdent("abstract")) _ = c.advance();
                _ = c.advance(); // 'class'
                const cls_name = if (c.cur().type == .identifier) c.advance().lexeme(raw_body) else "";
                while (!c.isEof() and c.cur().type != .punct_lbrace) _ = c.advance();
                if (c.cur().type == .punct_lbrace) {
                    _ = type_skip.skipBalanced(&c, .punct_lbrace, .punct_rbrace);
                }
                const decl_end = c.prev().end;
                const stripped_decl = try zts.stripTypesWithOptions(allocator, raw_body[decl_start..decl_end], .{ .erasable_only = false });
                defer allocator.free(stripped_decl);
                try out.appendSlice(allocator, stripped_decl);
                if (cls_name.len > 0) {
                    try out.appendSlice(allocator, " ");
                    try out.appendSlice(allocator, ns_name);
                    try out.appendSlice(allocator, ".");
                    try out.appendSlice(allocator, cls_name);
                    try out.appendSlice(allocator, " = ");
                    try out.appendSlice(allocator, cls_name);
                    try out.appendSlice(allocator, ";");
                }
                seg_start = decl_end;
                continue;
            }

            // `export const/let/var x: T = expr;`
            if (c.cur().type == .keyword_const or c.cur().type == .keyword_var or c.isIdent("let")) {
                const decl_start = c.cur().start;
                _ = c.advance(); // const/let/var
                const var_name = if (c.cur().type == .identifier) c.cur().lexeme(raw_body) else "";
                var pdepth: usize = 0;
                var bdepth: usize = 0;
                var kdepth: usize = 0;
                while (!c.isEof()) {
                    const tt = c.cur().type;
                    if (pdepth == 0 and bdepth == 0 and kdepth == 0) {
                        if (tt == .punct_semi) {
                            _ = c.advance();
                            break;
                        }
                        if (c.cur().had_lt and c.pos > 0 and c.prev().type != .punct_assign and c.prev().type != .punct_colon) {
                            break;
                        }
                    }
                    if (tt == .punct_lparen) pdepth += 1 else if (tt == .punct_rparen and pdepth > 0) pdepth -= 1 else if (tt == .punct_lbracket) bdepth += 1 else if (tt == .punct_rbracket and bdepth > 0) bdepth -= 1 else if (tt == .punct_lbrace) kdepth += 1 else if (tt == .punct_rbrace and kdepth > 0) kdepth -= 1;
                    _ = c.advance();
                }
                const decl_end = c.prev().end;
                const stripped_decl = try zts.stripTypesWithOptions(allocator, raw_body[decl_start..decl_end], .{ .erasable_only = false });
                defer allocator.free(stripped_decl);
                try out.appendSlice(allocator, stripped_decl);
                if (var_name.len > 0) {
                    try out.appendSlice(allocator, "; ");
                    try out.appendSlice(allocator, ns_name);
                    try out.appendSlice(allocator, ".");
                    try out.appendSlice(allocator, var_name);
                    try out.appendSlice(allocator, " = ");
                    try out.appendSlice(allocator, var_name);
                    try out.appendSlice(allocator, ";");
                }
                seg_start = decl_end;
                continue;
            }
        }

        _ = c.advance();
    }

    if (seg_start < raw_body.len) {
        const tail = try zts.stripTypesWithOptions(allocator, raw_body[seg_start..], .{ .erasable_only = false });
        defer allocator.free(tail);
        try out.appendSlice(allocator, tail);
    }

    return out.toOwnedSlice(allocator);
}

/// Builds the `this.x = x; this.y = y;` assignment snippet for constructor parameter properties.
pub fn buildParamPropAssignments(allocator: Allocator, prop_names: []const []const u8) Allocator.Error![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    for (prop_names) |name| {
        try buf.appendSlice(allocator, " this.");
        try buf.appendSlice(allocator, name);
        try buf.appendSlice(allocator, " = ");
        try buf.appendSlice(allocator, name);
        try buf.appendSlice(allocator, ";");
    }
    return buf.toOwnedSlice(allocator);
}

/// Finds the byte offset inside a constructor body `{ ... }` where parameter-property
/// assignments should be inserted: immediately after `super(...);` if present at top
/// level of the constructor body, otherwise immediately after `{`.
pub fn findConstructorInsertPos(tokens: []const Tok, body_lbrace_idx: usize) usize {
    const lbrace_end = tokens[body_lbrace_idx].end;
    var i = body_lbrace_idx + 1;
    var brace_depth: usize = 0;

    while (i < tokens.len and tokens[i].type != .eof) : (i += 1) {
        const tt = tokens[i].type;
        if (tt == .punct_rbrace and brace_depth == 0) break;
        if (tt == .punct_lbrace) {
            brace_depth += 1;
            continue;
        }
        if (tt == .punct_rbrace) {
            brace_depth -= 1;
            continue;
        }
        if (brace_depth == 0 and tt == .keyword_super and i + 1 < tokens.len and tokens[i + 1].type == .punct_lparen) {
            // Skip balanced `super(...)`
            var pdepth: usize = 0;
            var j = i + 1;
            while (j < tokens.len and tokens[j].type != .eof) : (j += 1) {
                if (tokens[j].type == .punct_lparen) {
                    pdepth += 1;
                } else if (tokens[j].type == .punct_rparen) {
                    pdepth -= 1;
                    if (pdepth == 0) {
                        if (j + 1 < tokens.len and tokens[j + 1].type == .punct_semi) {
                            return tokens[j + 1].end;
                        }
                        return tokens[j].end;
                    }
                }
            }
        }
    }

    return lbrace_end;
}

fn appendMemberProp(allocator: Allocator, out: *std.ArrayList(u8), enum_name: []const u8, raw_key: []const u8, is_string_key: bool) Allocator.Error!void {
    try out.appendSlice(allocator, enum_name);
    try out.appendSlice(allocator, "[");
    try appendQuotedKey(allocator, out, raw_key, is_string_key);
    try out.appendSlice(allocator, "]");
}

fn appendQuotedKey(allocator: Allocator, out: *std.ArrayList(u8), raw_key: []const u8, is_string_key: bool) Allocator.Error!void {
    if (is_string_key) {
        try out.appendSlice(allocator, raw_key);
    } else {
        try out.append(allocator, '"');
        try out.appendSlice(allocator, raw_key);
        try out.append(allocator, '"');
    }
}

fn parseSimpleInt(source: []const u8, expr_toks: []const Tok) ?i64 {
    if (expr_toks.len == 1 and expr_toks[0].type == .numeric_literal) {
        return std.fmt.parseInt(i64, expr_toks[0].lexeme(source), 0) catch null;
    }
    if (expr_toks.len == 2 and (expr_toks[0].type == .punct_minus or expr_toks[0].type == .punct_plus) and expr_toks[1].type == .numeric_literal) {
        const v = std.fmt.parseInt(i64, expr_toks[1].lexeme(source), 0) catch return null;
        return if (expr_toks[0].type == .punct_minus) -v else v;
    }
    return null;
}

fn appendQualifiedEnumExpr(
    allocator: Allocator,
    out: *std.ArrayList(u8),
    source: []const u8,
    expr_toks: []const Tok,
    enum_name: []const u8,
    seen_members: []const []const u8,
) Allocator.Error!void {
    if (expr_toks.len == 0) {
        try out.appendSlice(allocator, "0");
        return;
    }
    var cursor = expr_toks[0].start;
    for (expr_toks, 0..) |t, i| {
        if (t.start > cursor) try out.appendSlice(allocator, source[cursor..t.start]);
        const lex = t.lexeme(source);
        const is_member_ref = t.type == .identifier and
            (i == 0 or expr_toks[i - 1].type != .punct_dot) and
            containsName(seen_members, lex);
        if (is_member_ref) {
            try out.appendSlice(allocator, enum_name);
            try out.appendSlice(allocator, ".");
        }
        try out.appendSlice(allocator, lex);
        cursor = t.end;
    }
}

fn containsName(list: []const []const u8, target: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, target)) return true;
    }
    return false;
}
