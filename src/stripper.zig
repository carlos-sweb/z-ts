//! Core TypeScript type-stripping engine.
//!
//! Operates on a pre-tokenized `[]Tok` stream (from `tokens.zig`) and blanks
//! erasable TypeScript ranges in-place on a mutable copy of `source`, preserving
//! all `\n` and `\r` characters 1:1.
const std = @import("std");
const Allocator = std.mem.Allocator;
const zts = @import("zts.zig");
const tokens_mod = @import("tokens.zig");
const type_skip = @import("type_skip.zig");

const Tok = tokens_mod.Tok;
const TokenType = tokens_mod.TokenType;
const Cursor = type_skip.Cursor;

pub fn strip(allocator: Allocator, source: []const u8, options: zts.Options) zts.StripError![]u8 {
    const toks = try tokens_mod.tokenize(allocator, source);
    defer allocator.free(toks);

    const out = try allocator.dupe(u8, source);
    errdefer allocator.free(out);

    var s: Stripper = .{
        .source = source,
        .out = out,
        .c = .{ .source = source, .tokens = toks, .pos = 0 },
        .options = options,
    };
    try s.run();
    return out;
}

const Stripper = struct {
    source: []const u8,
    out: []u8,
    c: Cursor,
    options: zts.Options,

    fn blank(self: *Stripper, start: usize, end: usize) void {
        zts.blankRange(self.out, start, end);
    }

    fn fail(self: *Stripper, err: zts.StripError, tok: Tok, msg: []const u8) zts.StripError {
        if (self.options.diagnostic) |d| {
            d.* = .{ .line = tok.line, .column = tok.column, .message = msg };
        }
        return err;
    }

    fn run(self: *Stripper) zts.StripError!void {
        var stmt_start = true;

        while (!self.c.isEof()) {
            const tok = self.c.cur();

            if (stmt_start) {
                if (try self.tryStripStatement()) {
                    stmt_start = true;
                    continue;
                }
            }

            // Advance one token and update whether the next token begins a statement.
            _ = self.c.advance();
            stmt_start = switch (tok.type) {
                .punct_semi, .punct_lbrace, .punct_rbrace => true,
                else => self.c.cur().had_lt and canEndStmtBeforeNewline(tok.type),
            };
        }
    }

    fn tryStripStatement(self: *Stripper) zts.StripError!bool {
        const tok = self.c.cur();

        // `export ...`
        if (tok.type == .keyword_export) {
            return self.tryStripExport();
        }

        // `import ...`
        if (tok.type == .keyword_import) {
            return self.tryStripImport();
        }

        // `interface Foo ... { ... }`
        if (tok.isIdent(self.source, "interface")) {
            return self.tryStripInterface(tok.start);
        }

        // `type Foo<T> = ...`
        if (tok.isIdent(self.source, "type")) {
            return self.tryStripTypeAlias(tok.start);
        }

        // `declare ...`
        if (tok.isIdent(self.source, "declare")) {
            return self.tryStripDeclare(tok.start);
        }

        // Non-erasable: `enum Foo { ... }` / `const enum Foo { ... }`
        if (tok.isIdent(self.source, "enum") and self.c.peek(1).type == .identifier and !self.c.peek(1).had_lt) {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, tok, "TypeScript 'enum' is not erasable syntax");
            }
        }
        if (tok.type == .keyword_const and self.c.peek(1).isIdent(self.source, "enum") and !self.c.peek(1).had_lt) {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, tok, "TypeScript 'const enum' is not erasable syntax");
            }
        }

        // Non-erasable: `namespace Foo { ... }` / `module Foo { ... }`
        if ((tok.isIdent(self.source, "namespace") or tok.isIdent(self.source, "module")) and
            self.c.peek(1).type == .identifier and !self.c.peek(1).had_lt)
        {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, tok, "TypeScript 'namespace'/'module' is not erasable syntax");
            }
        }

        return false;
    }

    fn tryStripExport(self: *Stripper) zts.StripError!bool {
        const start = self.c.cur().start;
        const saved = self.c.pos;
        const next = self.c.peek(1);

        // `export interface Foo { ... }`
        if (next.isIdent(self.source, "interface") and !next.had_lt) {
            _ = self.c.advance(); // 'export'
            if (self.tryStripInterface(start)) return true;
            self.c.pos = saved;
            return false;
        }

        // `export default interface Foo { ... }`
        if (next.type == .keyword_default and self.c.peek(2).isIdent(self.source, "interface") and !self.c.peek(2).had_lt) {
            _ = self.c.advance(); // 'export'
            _ = self.c.advance(); // 'default'
            if (self.tryStripInterface(start)) return true;
            self.c.pos = saved;
            return false;
        }

        // `export declare ...`
        if (next.isIdent(self.source, "declare") and !next.had_lt) {
            _ = self.c.advance(); // 'export'
            if (try self.tryStripDeclare(start)) return true;
            self.c.pos = saved;
            return false;
        }

        // `export type ...`
        if (next.isIdent(self.source, "type") and !next.had_lt) {
            const after = self.c.peek(2);
            // `export type { ... } [from '...']` or `export type * [as ns] from '...'`
            if (after.type == .punct_lbrace or after.type == .punct_star) {
                _ = self.c.advance(); // 'export'
                _ = self.c.advance(); // 'type'
                if (after.type == .punct_lbrace) {
                    _ = type_skip.skipBalanced(&self.c, .punct_lbrace, .punct_rbrace);
                } else {
                    _ = self.c.advance(); // '*'
                    if (self.c.isIdent("as")) {
                        _ = self.c.advance();
                        if (!self.c.isEof()) _ = self.c.advance();
                    }
                }
                self.skipOptionalFromClause();
                self.skipOptionalSemi();
                self.blank(start, self.c.prev().end);
                return true;
            }
            // `export type Foo<T> = ...`
            _ = self.c.advance(); // 'export'
            if (self.tryStripTypeAlias(start)) return true;
            self.c.pos = saved;
            return false;
        }

        // `export { type A, b, type C as D } [from '...']`
        if (next.type == .punct_lbrace) {
            _ = self.c.advance(); // 'export'
            return self.stripNamedSpecifierList(start, false);
        }

        // `export enum` / `export const enum` / `export namespace`
        if (next.isIdent(self.source, "enum") and self.c.peek(2).type == .identifier and !self.c.peek(2).had_lt) {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, next, "TypeScript 'enum' is not erasable syntax");
            }
        }
        if (next.type == .keyword_const and self.c.peek(2).isIdent(self.source, "enum") and !self.c.peek(2).had_lt) {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, next, "TypeScript 'const enum' is not erasable syntax");
            }
        }
        if (next.isIdent(self.source, "namespace") and self.c.peek(2).type == .identifier and !self.c.peek(2).had_lt) {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, next, "TypeScript 'namespace' is not erasable syntax");
            }
        }

        // `export = expr;` (CommonJS TS export assignment)
        if (next.type == .punct_assign) {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, next, "TypeScript 'export =' is not erasable syntax");
            }
        }

        // `export as namespace Foo;` (ambient UMD global declaration — erasable)
        if (next.isIdent(self.source, "as") and self.c.peek(2).isIdent(self.source, "namespace")) {
            _ = self.c.advance(); // 'export'
            _ = self.c.advance(); // 'as'
            _ = self.c.advance(); // 'namespace'
            if (!self.c.isEof()) _ = self.c.advance(); // ident
            self.skipOptionalSemi();
            self.blank(start, self.c.prev().end);
            return true;
        }

        return false;
    }

    fn tryStripImport(self: *Stripper) zts.StripError!bool {
        const start = self.c.cur().start;
        const next = self.c.peek(1);

        // Dynamic `import(...)` or `import.meta` — never a TS import decl.
        if (next.type == .punct_lparen or next.type == .punct_dot) return false;

        // `import type ...`
        // Disambiguate from `import type from './a'`, `import type, { x } from './a'`,
        // and `import type = require('./a')`.
        if (next.isIdent(self.source, "type") and !next.had_lt) {
            const after = self.c.peek(2);
            const is_value_default = after.isIdent(self.source, "from") or
                after.type == .punct_comma or
                after.type == .punct_assign;
            if (!is_value_default and (after.type == .punct_lbrace or after.type == .punct_star or after.type == .identifier)) {
                _ = self.c.advance(); // 'import'
                _ = self.c.advance(); // 'type'
                // Skip default / `* as ns` / `{ ... }`
                if (self.c.cur().type == .identifier) {
                    _ = self.c.advance();
                    if (self.c.cur().type == .punct_comma) _ = self.c.advance();
                }
                if (self.c.cur().type == .punct_star) {
                    _ = self.c.advance();
                    if (self.c.isIdent("as")) {
                        _ = self.c.advance();
                        if (!self.c.isEof()) _ = self.c.advance();
                    }
                } else if (self.c.cur().type == .punct_lbrace) {
                    _ = type_skip.skipBalanced(&self.c, .punct_lbrace, .punct_rbrace);
                }
                self.skipOptionalFromClause();
                self.skipOptionalSemi();
                self.blank(start, self.c.prev().end);
                return true;
            }
        }

        // `import Foo = require(...)` or `import Foo = Bar.Baz`
        if (next.type == .identifier and self.c.peek(2).type == .punct_assign) {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, self.c.peek(2), "TypeScript 'import =' is not erasable syntax");
            }
        }

        // `import { type A, b } from '...'`
        if (next.type == .punct_lbrace) {
            _ = self.c.advance(); // 'import'
            return self.stripNamedSpecifierList(start, false);
        }

        // `import def, { type A, b } from '...'`
        if (next.type == .identifier and self.c.peek(2).type == .punct_comma and self.c.peek(3).type == .punct_lbrace) {
            _ = self.c.advance(); // 'import'
            _ = self.c.advance(); // default ident
            const comma_tok = self.c.advance(); // ','
            const all_type = self.stripNamedSpecifierListInner();
            if (all_type) {
                // `import def, { type A } from '...'` -> `import def            from '...'`
                self.blank(comma_tok.start, self.c.prev().end);
            }
            self.skipOptionalFromClause();
            self.skipOptionalSemi();
            return true;
        }

        return false;
    }

    /// Handles `{ ... } [from '...']` for both `import { ... }` and `export { ... }`.
    /// When every specifier inside `{ ... }` is a `type` specifier, blanks the entire
    /// statement from `stmt_start`; otherwise blanks only the `type` specifiers and
    /// their separating commas.
    fn stripNamedSpecifierList(self: *Stripper, stmt_start: usize, keep_outer: bool) bool {
        const all_type = self.stripNamedSpecifierListInner();
        self.skipOptionalFromClause();
        self.skipOptionalSemi();
        if (all_type and !keep_outer) {
            self.blank(stmt_start, self.c.prev().end);
        }
        return true;
    }

    /// Scans `{ spec1, spec2, ... }` starting at `{`, blanking any `type X [as Y]`
    /// specifiers (plus their adjacent comma). Returns `true` if there was at least
    /// one specifier and ALL of them were `type` specifiers.
    fn stripNamedSpecifierListInner(self: *Stripper) bool {
        if (self.c.cur().type != .punct_lbrace) return false;
        _ = self.c.advance(); // '{'

        var total_specs: usize = 0;
        var type_specs: usize = 0;
        var last_kept_comma: ?Tok = null;

        while (!self.c.isEof() and self.c.cur().type != .punct_rbrace) {
            const spec_start_tok = self.c.cur();
            const is_type_spec = self.isInlineTypeSpecifier();

            if (is_type_spec) {
                _ = self.c.advance(); // 'type'
                // name (ident or string literal)
                if (!self.c.isEof() and self.c.cur().type != .punct_rbrace) _ = self.c.advance();
                // optional `as alias`
                if (self.c.isIdent("as")) {
                    _ = self.c.advance();
                    if (!self.c.isEof() and self.c.cur().type != .punct_rbrace) _ = self.c.advance();
                }
                const spec_end = self.c.prev().end;
                var end_pos = spec_end;
                if (self.c.cur().type == .punct_comma) {
                    end_pos = self.c.advance().end;
                } else if (last_kept_comma) |comma| {
                    // Trailing type specifier without a comma after it: also blank the comma before it.
                    self.blank(comma.start, comma.end);
                    last_kept_comma = null;
                }
                self.blank(spec_start_tok.start, end_pos);
                total_specs += 1;
                type_specs += 1;
            } else {
                // Value specifier: `foo` or `foo as bar` or `"a" as b`
                _ = self.c.advance();
                if (self.c.isIdent("as")) {
                    _ = self.c.advance();
                    if (!self.c.isEof() and self.c.cur().type != .punct_rbrace) _ = self.c.advance();
                }
                if (self.c.cur().type == .punct_comma) {
                    last_kept_comma = self.c.advance();
                } else {
                    last_kept_comma = null;
                }
                total_specs += 1;
            }
        }

        if (self.c.cur().type == .punct_rbrace) _ = self.c.advance();
        return total_specs > 0 and type_specs == total_specs;
    }

    /// True if cursor is on `type <name>` inside `{ ... }` (and NOT `{ type }` or `{ type as x }`).
    fn isInlineTypeSpecifier(self: *const Stripper) bool {
        if (!self.c.isIdent("type")) return false;
        const next = self.c.peek(1);
        if (next.type == .punct_comma or next.type == .punct_rbrace or next.type == .eof) return false;
        if (next.isIdent(self.source, "as")) {
            // `{ type as foo }` is renaming value `type` to `foo`, UNLESS followed by `as`:
            // `{ type as as foo }` means type specifier named `as` aliased to `foo`.
            return self.c.peek(2).isIdent(self.source, "as");
        }
        return true;
    }

    fn tryStripInterface(self: *Stripper, decl_start: usize) bool {
        const saved = self.c.pos;
        _ = self.c.advance(); // 'interface'

        // Must be followed by identifier on the same line (otherwise `interface\n...` is a JS ident).
        if (self.c.cur().type != .identifier or self.c.cur().had_lt) {
            self.c.pos = saved;
            return false;
        }
        _ = self.c.advance(); // name

        if (self.c.cur().type == .punct_lt) {
            _ = type_skip.skipAngleList(&self.c);
        }

        if (self.c.cur().type == .keyword_extends) {
            _ = self.c.advance();
            while (!self.c.isEof() and self.c.cur().type != .punct_lbrace) {
                if (!type_skip.skipType(&self.c)) break;
                if (self.c.cur().type == .punct_comma) {
                    _ = self.c.advance();
                } else {
                    break;
                }
            }
        }

        if (self.c.cur().type != .punct_lbrace) {
            self.c.pos = saved;
            return false;
        }
        _ = type_skip.skipBalanced(&self.c, .punct_lbrace, .punct_rbrace);
        self.skipOptionalSemi();
        self.blank(decl_start, self.c.prev().end);
        return true;
    }

    fn tryStripTypeAlias(self: *Stripper, decl_start: usize) bool {
        const saved = self.c.pos;
        _ = self.c.advance(); // 'type'

        if (self.c.cur().type != .identifier or self.c.cur().had_lt) {
            self.c.pos = saved;
            return false;
        }
        _ = self.c.advance(); // alias name

        if (self.c.cur().type == .punct_lt) {
            if (!type_skip.skipAngleList(&self.c)) {
                self.c.pos = saved;
                return false;
            }
        }

        if (self.c.cur().type != .punct_assign) {
            self.c.pos = saved;
            return false;
        }
        _ = self.c.advance(); // '='

        _ = type_skip.skipType(&self.c);
        self.skipOptionalSemi();
        self.blank(decl_start, self.c.prev().end);
        return true;
    }

    fn tryStripDeclare(self: *Stripper, decl_start: usize) zts.StripError!bool {
        const saved = self.c.pos;
        _ = self.c.advance(); // 'declare'

        const next = self.c.cur();
        if (next.had_lt or next.type == .eof) {
            self.c.pos = saved;
            return false;
        }

        // `declare interface ...`
        if (next.isIdent(self.source, "interface")) {
            if (self.tryStripInterface(decl_start)) return true;
            self.c.pos = saved;
            return false;
        }

        // `declare type ...`
        if (next.isIdent(self.source, "type")) {
            if (self.tryStripTypeAlias(decl_start)) return true;
            self.c.pos = saved;
            return false;
        }

        // `declare global { ... }`, `declare namespace Foo { ... }`, `declare module "x" { ... }` / `declare module "x";`
        if (next.isIdent(self.source, "global") or next.isIdent(self.source, "namespace") or next.isIdent(self.source, "module")) {
            _ = self.c.advance();
            while (!self.c.isEof() and self.c.cur().type != .punct_lbrace and self.c.cur().type != .punct_semi) {
                if (self.c.cur().had_lt) break;
                _ = self.c.advance();
            }
            if (self.c.cur().type == .punct_lbrace) {
                _ = type_skip.skipBalanced(&self.c, .punct_lbrace, .punct_rbrace);
            }
            self.skipOptionalSemi();
            self.blank(decl_start, self.c.prev().end);
            return true;
        }

        // `declare [abstract] class Foo ... { ... }`
        if (next.type == .keyword_class or (next.isIdent(self.source, "abstract") and self.c.peek(1).type == .keyword_class)) {
            while (!self.c.isEof() and self.c.cur().type != .punct_lbrace) {
                _ = self.c.advance();
            }
            if (self.c.cur().type == .punct_lbrace) {
                _ = type_skip.skipBalanced(&self.c, .punct_lbrace, .punct_rbrace);
            }
            self.skipOptionalSemi();
            self.blank(decl_start, self.c.prev().end);
            return true;
        }

        // `declare [const] enum Foo { ... }` (ambient enum — erasable!)
        if (next.isIdent(self.source, "enum") or (next.type == .keyword_const and self.c.peek(1).isIdent(self.source, "enum"))) {
            while (!self.c.isEof() and self.c.cur().type != .punct_lbrace) {
                _ = self.c.advance();
            }
            if (self.c.cur().type == .punct_lbrace) {
                _ = type_skip.skipBalanced(&self.c, .punct_lbrace, .punct_rbrace);
            }
            self.skipOptionalSemi();
            self.blank(decl_start, self.c.prev().end);
            return true;
        }

        // `declare [async] function foo<T>(...): Ret;`
        if (next.type == .keyword_function or (next.isIdent(self.source, "async") and self.c.peek(1).type == .keyword_function)) {
            if (next.isIdent(self.source, "async")) _ = self.c.advance();
            _ = self.c.advance(); // 'function'
            if (self.c.cur().type == .identifier) _ = self.c.advance();
            if (self.c.cur().type == .punct_lt) _ = type_skip.skipAngleList(&self.c);
            if (self.c.cur().type == .punct_lparen) _ = type_skip.skipBalanced(&self.c, .punct_lparen, .punct_rparen);
            if (self.c.cur().type == .punct_colon) {
                _ = self.c.advance();
                _ = type_skip.skipType(&self.c);
            }
            self.skipOptionalSemi();
            self.blank(decl_start, self.c.prev().end);
            return true;
        }

        // `declare const/let/var x: T, y: U;`
        if (next.type == .keyword_const or next.type == .keyword_var or next.isIdent(self.source, "let")) {
            _ = self.c.advance();
            while (!self.c.isEof()) {
                if (self.c.cur().type == .identifier) {
                    _ = self.c.advance();
                } else {
                    break;
                }
                if (self.c.cur().type == .punct_colon) {
                    _ = self.c.advance();
                    _ = type_skip.skipType(&self.c);
                }
                if (self.c.cur().type == .punct_comma) {
                    _ = self.c.advance();
                    continue;
                }
                break;
            }
            self.skipOptionalSemi();
            self.blank(decl_start, self.c.prev().end);
            return true;
        }

        self.c.pos = saved;
        return false;
    }

    fn skipOptionalFromClause(self: *Stripper) void {
        if (self.c.isIdent("from")) {
            _ = self.c.advance();
            if (self.c.cur().type == .string_literal) _ = self.c.advance();
            // Optional import attributes: `with { type: "json" }`
            if (self.c.cur().type == .keyword_with and self.c.peek(1).type == .punct_lbrace) {
                _ = self.c.advance();
                _ = type_skip.skipBalanced(&self.c, .punct_lbrace, .punct_rbrace);
            }
        }
    }

    fn skipOptionalSemi(self: *Stripper) void {
        if (self.c.cur().type == .punct_semi) _ = self.c.advance();
    }
};

fn canEndStmtBeforeNewline(tt: TokenType) bool {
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
        .keyword_break,
        .keyword_continue,
        .keyword_debugger,
        .keyword_return,
        .punct_rparen,
        .punct_rbracket,
        .punct_rbrace,
        .punct_plusplus,
        .punct_minusminus,
        => true,
        else => false,
    };
}
