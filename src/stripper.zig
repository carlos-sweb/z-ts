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
const transform = @import("transform.zig");

const Tok = tokens_mod.Tok;
const TokenType = tokens_mod.TokenType;
const Cursor = type_skip.Cursor;

pub fn strip(allocator: Allocator, source: []const u8, options: zts.Options) zts.StripError![]u8 {
    const toks = try tokens_mod.tokenizeWithDiag(allocator, source, options.diagnostic);
    defer allocator.free(toks);

    const out = try allocator.dupe(u8, source);
    errdefer allocator.free(out);

    var s: Stripper = .{
        .allocator = allocator,
        .source = source,
        .out = out,
        .c = .{ .source = source, .tokens = toks, .pos = 0 },
        .options = options,
    };
    defer {
        for (s.patches.items) |p| allocator.free(p.text);
        s.patches.deinit(allocator);
        s.declared_top_names.deinit(allocator);
    }

    try s.run();

    const should_elide = options.elide_unused_imports orelse !options.erasable_only;
    if (should_elide and s.has_value_imports) {
        try elideUnusedImports(allocator, out, s.patches.items, options.diagnostic);
    }

    if (s.patches.items.len == 0) return out;
    const patched = try transform.applyPatches(allocator, out, s.patches.items);
    allocator.free(out);
    return patched;
}

const Stripper = struct {
    allocator: Allocator,
    source: []const u8,
    out: []u8,
    c: Cursor,
    options: zts.Options,
    patches: std.ArrayList(transform.Patch) = .empty,
    declared_top_names: std.StringHashMapUnmanaged(void) = .empty,
    has_value_imports: bool = false,
    top_level: bool = true,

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
            const before = self.c.pos;
            stmt_start = try self.step(stmt_start);
            if (self.c.pos == before) _ = self.c.advance();
        }
    }

    /// Processes a single construct or token and returns whether the next token
    /// is at a statement boundary.
    fn step(self: *Stripper, stmt_start: bool) zts.StripError!bool {
        const tok = self.c.cur();

        if (stmt_start) {
            if (try self.tryStripStatement()) {
                return true;
            }
        }

        // Variable declarations: `const`, `var`, `let`, `using`, `await using`
        if (tok.type == .keyword_const or tok.type == .keyword_var or
            (tok.isIdent(self.source, "let") and self.isLetDeclStart()) or
            (tok.isIdent(self.source, "using") and self.isUsingDeclStart()))
        {
            // Non-erasable `const enum` at statement start was already caught in tryStripStatement.
            try self.stripVarDeclaration();
            return self.c.prev().type == .punct_semi or self.c.cur().had_lt;
        }
        if (tok.isIdent(self.source, "await") and self.c.peek(1).isIdent(self.source, "using") and
            !self.c.peek(1).had_lt and self.c.peek(2).type == .identifier and !self.c.peek(2).had_lt)
        {
            _ = self.c.advance(); // 'await'
            try self.stripVarDeclaration();
            return self.c.prev().type == .punct_semi or self.c.cur().had_lt;
        }

        // Function declarations & expressions: `[async] function [*] [name] [<T>](params)[: Ret] { ... }`
        // (and overload signatures without `{` at statement start).
        if (tok.type == .keyword_function) {
            try self.stripFunction(tok.start, stmt_start);
            return stmt_start and (self.c.prev().type == .punct_semi or self.c.prev().type == .punct_rbrace);
        }
        if (tok.isIdent(self.source, "async") and self.c.peek(1).type == .keyword_function and !self.c.peek(1).had_lt) {
            const start = tok.start;
            _ = self.c.advance(); // 'async'
            try self.stripFunction(start, stmt_start);
            return stmt_start and (self.c.prev().type == .punct_semi or self.c.prev().type == .punct_rbrace);
        }
        // `async <T>(x: T): Promise<T> => ...`
        if (tok.isIdent(self.source, "async") and self.c.peek(1).type == .punct_lt and !self.c.peek(1).had_lt) {
            const saved = self.c.pos;
            _ = self.c.advance(); // 'async'
            if (try self.tryStripGenericArrowFunction()) {
                return false;
            }
            self.c.pos = saved;
        }

        // `catch (e: unknown)`
        if (tok.type == .keyword_catch and self.c.peek(1).type == .punct_lparen) {
            _ = self.c.advance(); // 'catch'
            _ = self.c.advance(); // '('
            try self.stripBindingPatternAndType(false);
            if (self.c.cur().type == .punct_rparen) _ = self.c.advance();
            return false;
        }

        // Arrow functions: `(a: T, b?: U): R => ...` or `async (a: T): R => ...`
        if (tok.type == .punct_lparen) {
            if (try self.tryStripArrowFunction()) {
                return false;
            }
        }

        // `abstract class ...` or `class ...` (declaration or expression)
        if (tok.type == .keyword_class) {
            try self.stripClass(tok.start);
            return stmt_start;
        }
        if (stmt_start and tok.isIdent(self.source, "abstract") and self.c.peek(1).type == .keyword_class and !self.c.peek(1).had_lt) {
            self.blank(tok.start, tok.end);
            _ = self.c.advance(); // 'abstract'
            try self.stripClass(tok.start);
            return true;
        }

        // `as Type` / `as const` / `satisfies Type` (including chains like `as const satisfies T`)
        if ((tok.isIdent(self.source, "as") or tok.isIdent(self.source, "satisfies")) and
            !tok.had_lt and self.c.pos > 0 and canEndExprAt(self.c.tokens, self.c.pos - 1))
        {
            while (!self.c.isEof() and !self.c.cur().had_lt and
                (self.c.isIdent("as") or self.c.isIdent("satisfies")))
            {
                const op_tok = self.c.advance();
                if (op_tok.isIdent(self.source, "as") and self.c.cur().type == .keyword_const) {
                    _ = self.c.advance();
                    self.blank(op_tok.start, self.c.prev().end);
                } else {
                    _ = type_skip.skipType(&self.c);
                    self.blank(op_tok.start, self.c.prev().end);
                }
            }
            return false;
        }

        // Postfix non-null assertion `expr!` (not prefix `!expr`, not `!=`/`!==`)
        if (tok.type == .punct_bang and !tok.had_lt and self.c.pos > 0 and canEndExprAt(self.c.tokens, self.c.pos - 1)) {
            _ = self.c.advance();
            self.blank(tok.start, tok.end);
            return false;
        }

        // Object literal `{ ... }` in expression position (for typed methods/getters/setters).
        // Note: at statement level, `{` after `:` is a block (`case x: {`, `default: {`, `lbl: {`),
        // not an object literal; object literals after `:` inside expressions are handled in `stripExprUntil`.
        if (tok.type == .punct_lbrace and !stmt_start and self.c.pos > 0 and isObjectLiteralContextStmt(self.c.prev().type)) {
            try self.stripObjectLiteral();
            return false;
        }

        // Generic arrow function `<T>(x: T): T => ...`,
        // generic call/new/tagged-template/instantiation `fn<T>(...)` / `box<T>;`,
        // or legacy angle-bracket type assertion `<Type>expr`.
        if (tok.type == .punct_lt) {
            if (try self.tryStripGenericArrowFunction()) {
                return false;
            }
            if (!tok.had_lt and self.c.pos > 0 and canPrecedeTypeArgsAt(self.c.tokens, self.c.pos - 1)) {
                if (self.tryStripCallTypeArgs()) {
                    return false;
                }
            } else if (self.c.pos == 0 or canPrecedeAngleAssertion(self.c.prev().type)) {
                if (self.tryStripAngleAssertion()) {
                    return false;
                }
            }
        }

        // Advance one token and update whether the next token begins a statement.
        _ = self.c.advance();
        return switch (tok.type) {
            .punct_semi, .punct_lbrace, .punct_rbrace => true,
            else => self.c.cur().had_lt and canEndStmtBeforeNewline(tok.type),
        };
    }

    /// True if `let` at cursor starts a variable declaration rather than being used
    /// as an identifier (`let = 1`, `obj.let`, `let()`).
    fn isLetDeclStart(self: *const Stripper) bool {
        if (self.c.pos > 0 and self.c.prev().type == .punct_dot) return false;
        const next = self.c.peek(1);
        if (next.had_lt) return false;
        return next.type == .identifier or next.type == .punct_lbrace or next.type == .punct_lbracket;
    }

    /// True if `using` at cursor starts an ES2025 `using x: T = ...` declaration.
    fn isUsingDeclStart(self: *const Stripper) bool {
        if (self.c.pos > 0 and self.c.prev().type == .punct_dot) return false;
        const next = self.c.peek(1);
        if (next.had_lt) return false;
        return next.type == .identifier;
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
            const start = tok.start;
            _ = self.c.advance(); // 'enum'
            const ename = self.c.cur().lexeme(self.source);
            const already = self.top_level and self.declared_top_names.contains(ename);
            if (self.top_level) try self.declared_top_names.put(self.allocator, ename, {});
            const js = try transform.emitEnum(self.allocator, &self.c, false, null, already);
            self.blank(start, self.c.prev().end);
            try self.patches.append(self.allocator, .{ .start = start, .end = self.c.prev().end, .text = js });
            return true;
        }
        if (tok.type == .keyword_const and self.c.peek(1).isIdent(self.source, "enum") and !self.c.peek(1).had_lt) {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, tok, "TypeScript 'const enum' is not erasable syntax");
            }
            const start = tok.start;
            _ = self.c.advance(); // 'const'
            _ = self.c.advance(); // 'enum'
            const ename = self.c.cur().lexeme(self.source);
            const already = self.top_level and self.declared_top_names.contains(ename);
            if (self.top_level) try self.declared_top_names.put(self.allocator, ename, {});
            const js = try transform.emitEnum(self.allocator, &self.c, false, null, already);
            self.blank(start, self.c.prev().end);
            try self.patches.append(self.allocator, .{ .start = start, .end = self.c.prev().end, .text = js });
            return true;
        }

        // `namespace Foo { ... }` / `module Foo { ... }`
        // Type-only / ambient-only namespaces are erasable even in `--strip-only` (Node parity).
        if ((tok.isIdent(self.source, "namespace") or tok.isIdent(self.source, "module")) and
            self.c.peek(1).type == .identifier and !self.c.peek(1).had_lt)
        {
            if (self.tryStripTypeOnlyNamespace(tok.start)) return true;
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, tok, "TypeScript 'namespace'/'module' is not erasable syntax");
            }
            const start = tok.start;
            _ = self.c.advance(); // 'namespace' / 'module'
            const nname = self.c.cur().lexeme(self.source);
            const already = self.top_level and self.declared_top_names.contains(nname);
            if (self.top_level) try self.declared_top_names.put(self.allocator, nname, {});
            const js = try transform.emitNamespace(self.allocator, &self.c, false, null, already);
            self.blank(start, self.c.prev().end);
            try self.patches.append(self.allocator, .{ .start = start, .end = self.c.prev().end, .text = js });
            return true;
        }

        return false;
    }

    // ===== Phase 2: Variables, Functions, Parameters, Arrows =====

    /// Strips type annotations and definite-assignment `!` from a `var`/`let`/`const`
    /// declaration list, while recursively stripping any expressions inside initializers.
    fn stripVarDeclaration(self: *Stripper) zts.StripError!void {
        _ = self.c.advance(); // 'const' / 'let' / 'var'

        while (!self.c.isEof()) {
            try self.stripBindingPatternAndType(true);

            // Optional initializer `= expr`
            if (self.c.cur().type == .punct_assign) {
                _ = self.c.advance(); // '='
                try self.stripExprUntil(&.{ .punct_comma, .punct_semi, .punct_rparen, .punct_rbrace });
            }

            if (self.c.cur().type == .punct_comma) {
                _ = self.c.advance();
                continue;
            }
            if (self.c.cur().type == .punct_semi) {
                _ = self.c.advance();
            }
            break;
        }
    }

    /// Consumes a binding pattern (`ident`, `{ ... }`, `[ ... ]`), recursively
    /// stripping any types inside default-value expressions (`= expr`), and blanks
    /// any trailing `!: Type` (when `allow_definite_bang`) or `: Type`.
    fn stripBindingPatternAndType(self: *Stripper, allow_definite_bang: bool) zts.StripError!void {
        try self.stripBindingPattern();

        // Definite assignment assertion `let x!: number;` (or bare `let x!;` / `let x! = 1;`)
        if (allow_definite_bang and self.c.cur().type == .punct_bang) {
            const bang_start = self.c.advance().start; // '!'
            if (self.c.cur().type == .punct_colon) {
                _ = self.c.advance(); // ':'
                _ = type_skip.skipTypeAnnotation(&self.c);
            }
            self.blank(bang_start, self.c.prev().end);
            return;
        }

        if (self.c.cur().type == .punct_colon) {
            const colon_start = self.c.advance().start; // ':'
            _ = type_skip.skipTypeAnnotation(&self.c);
            self.blank(colon_start, self.c.prev().end);
        }
    }

    /// Recursively walks a binding pattern (`ident`, `{ ... }`, `[ ... ]`),
    /// stripping TypeScript syntax inside default-value initializers (`= expr`)
    /// and computed property keys (`[expr]`).
    fn stripBindingPattern(self: *Stripper) zts.StripError!void {
        switch (self.c.cur().type) {
            .identifier => _ = self.c.advance(),
            .punct_lbrace => {
                _ = self.c.advance(); // '{'
                while (!self.c.isEof() and self.c.cur().type != .punct_rbrace) {
                    const before = self.c.pos;
                    if (self.c.cur().type == .punct_comma) {
                        _ = self.c.advance();
                        continue;
                    }
                    if (self.c.cur().type == .punct_ellipsis) {
                        _ = self.c.advance();
                        try self.stripBindingPattern();
                        if (self.c.pos == before) _ = self.c.advance();
                        continue;
                    }
                    // Property key (`ident`, `str`, `num`, `[computed]`, or keyword)
                    if (self.c.cur().type == .punct_lbracket) {
                        _ = self.c.advance();
                        try self.stripExprUntil(&.{.punct_rbracket});
                        if (self.c.cur().type == .punct_rbracket) _ = self.c.advance();
                    } else {
                        _ = self.c.advance();
                    }
                    // Renamed or nested binding: `key: subPattern`
                    if (self.c.cur().type == .punct_colon) {
                        _ = self.c.advance();
                        try self.stripBindingPattern();
                    }
                    // Default value: `= expr` (e.g. `coercer = (v: unknown) => v`)
                    if (self.c.cur().type == .punct_assign) {
                        _ = self.c.advance();
                        try self.stripExprUntil(&.{ .punct_comma, .punct_rbrace });
                    }
                    if (self.c.pos == before) _ = self.c.advance();
                }
                if (self.c.cur().type == .punct_rbrace) _ = self.c.advance();
            },
            .punct_lbracket => {
                _ = self.c.advance(); // '['
                while (!self.c.isEof() and self.c.cur().type != .punct_rbracket) {
                    const before = self.c.pos;
                    if (self.c.cur().type == .punct_comma) {
                        _ = self.c.advance();
                        continue;
                    }
                    if (self.c.cur().type == .punct_ellipsis) {
                        _ = self.c.advance();
                        try self.stripBindingPattern();
                        if (self.c.pos == before) _ = self.c.advance();
                        continue;
                    }
                    try self.stripBindingPattern();
                    if (self.c.cur().type == .punct_assign) {
                        _ = self.c.advance();
                        try self.stripExprUntil(&.{ .punct_comma, .punct_rbracket });
                    }
                    if (self.c.pos == before) _ = self.c.advance();
                }
                if (self.c.cur().type == .punct_rbracket) _ = self.c.advance();
            },
            else => return,
        }
    }

    /// Strips `<T>`, parameter types, return type, and (for statement-level overloads
    /// without a body `{`) blanks the entire overload signature.
    fn stripFunction(self: *Stripper, decl_start: usize, allow_overload: bool) zts.StripError!void {
        _ = self.c.advance(); // 'function'
        if (self.c.cur().type == .punct_star) _ = self.c.advance(); // generator `*`
        const fn_name: ?[]const u8 = if (self.c.cur().type == .identifier or self.c.cur().type == .keyword_yield)
            self.c.advance().lexeme(self.source)
        else
            null;

        // Optional generic type parameters `<T extends U>`
        if (self.c.cur().type == .punct_lt) {
            const lt_start = self.c.cur().start;
            if (type_skip.skipAngleList(&self.c)) {
                self.blank(lt_start, self.c.prev().end);
            }
        }

        // Parameter list `( ... )`
        if (self.c.cur().type == .punct_lparen) {
            try self.stripParamList();
        }

        // Optional return type `: ReturnType`
        if (self.c.cur().type == .punct_colon) {
            const colon_start = self.c.advance().start;
            _ = type_skip.skipType(&self.c);
            self.blank(colon_start, self.c.prev().end);
        }

        // Function overload signature (no `{` body): blank the entire signature!
        if (allow_overload and self.c.cur().type != .punct_lbrace) {
            self.skipOptionalSemi();
            self.blank(decl_start, self.c.prev().end);
            return;
        }
        if (allow_overload and self.top_level) {
            if (fn_name) |n| try self.declared_top_names.put(self.allocator, n, {});
        }
    }

    /// Strips type annotations inside a parameter list `( ... )` starting at `(`.
    /// Handles `this: Ctx`, `...rest: T[]`, `param?: T = default`, and destructuring
    /// `({ a, b = 1 }?: Opts = {})`.
    fn stripParamList(self: *Stripper) zts.StripError!void {
        if (self.c.cur().type != .punct_lparen) return;
        _ = self.c.advance(); // '('

        var param_index: usize = 0;
        while (!self.c.isEof() and self.c.cur().type != .punct_rparen) {
            // `this: ThisType` as the first parameter is purely a TS type annotation.
            if (param_index == 0 and self.c.cur().type == .keyword_this) {
                const this_start = self.c.advance().start;
                if (self.c.cur().type == .punct_colon) {
                    _ = self.c.advance();
                    _ = type_skip.skipTypeAnnotation(&self.c);
                }
                if (self.c.cur().type == .punct_comma) {
                    _ = self.c.advance();
                }
                self.blank(this_start, self.c.prev().end);
                param_index += 1;
                continue;
            }

            // Optional rest `...`
            if (self.c.cur().type == .punct_ellipsis) {
                _ = self.c.advance();
            }

            // Binding pattern (`ident`, `{ ... }`, `[ ... ]`)
            switch (self.c.cur().type) {
                .identifier, .punct_lbrace, .punct_lbracket => try self.stripBindingPattern(),
                else => {
                    _ = self.c.advance();
                    param_index += 1;
                    continue;
                },
            }

            // Optional `?` marker on parameter (`x?: number` or `x?`)
            if (self.c.cur().type == .punct_question) {
                const q = self.c.advance();
                self.blank(q.start, q.end);
            }

            // Optional `: Type`
            if (self.c.cur().type == .punct_colon) {
                const colon_start = self.c.advance().start;
                _ = type_skip.skipTypeAnnotation(&self.c);
                self.blank(colon_start, self.c.prev().end);
            }

            // Optional default value `= expr`
            if (self.c.cur().type == .punct_assign) {
                _ = self.c.advance();
                try self.stripExprUntil(&.{ .punct_comma, .punct_rparen });
            }

            if (self.c.cur().type == .punct_comma) {
                _ = self.c.advance();
            }
            param_index += 1;
        }

        if (self.c.cur().type == .punct_rparen) _ = self.c.advance();
    }

    /// Checks whether `(...)` at cursor is an arrow function `(params)[: Ret] =>`
    /// and if so, strips its parameter and return types. Otherwise leaves cursor unchanged.
    fn tryStripArrowFunction(self: *Stripper) zts.StripError!bool {
        const saved = self.c.pos;
        if (!type_skip.skipBalanced(&self.c, .punct_lparen, .punct_rparen)) {
            self.c.pos = saved;
            return false;
        }

        var ret_colon_start: ?usize = null;
        var ret_end: usize = 0;

        if (self.c.cur().type == .punct_colon) {
            ret_colon_start = self.c.advance().start;
            _ = type_skip.skipType(&self.c);
            ret_end = self.c.prev().end;
        }

        if (self.c.cur().type != .punct_arrow or self.c.cur().had_lt) {
            self.c.pos = saved;
            return false;
        }

        const after_arrow = self.c.pos + 1;
        if (ret_colon_start) |cs| {
            self.blank(cs, ret_end);
        }

        // Rewind to `(` to strip parameter types, then jump past `=>`.
        self.c.pos = saved;
        try self.stripParamList();
        self.c.pos = after_arrow;
        return true;
    }

    /// Checks whether `<T>(params)[: Ret] =>` at cursor is a generic arrow function.
    fn tryStripGenericArrowFunction(self: *Stripper) zts.StripError!bool {
        const saved = self.c.pos;
        const lt_start = self.c.cur().start;
        if (!type_skip.skipAngleList(&self.c)) {
            self.c.pos = saved;
            return false;
        }
        const lt_end = self.c.prev().end;

        if (self.c.cur().type != .punct_lparen) {
            self.c.pos = saved;
            return false;
        }

        if (try self.tryStripArrowFunction()) {
            self.blank(lt_start, lt_end);
            return true;
        }

        self.c.pos = saved;
        return false;
    }

    /// Checks whether `<T, U>` at cursor is a type-argument list on a call, `new`,
    /// tagged template (`fn<T>(...)`, `new Map<K, V>()`, `` tag<T>`...` ``, `fn<T>?.()`),
    /// or TypeScript 4.7+ instantiation expression (`const f = makeBox<number>;`).
    fn tryStripCallTypeArgs(self: *Stripper) bool {
        const saved = self.c.pos;
        const lt_start = self.c.cur().start;
        if (!type_skip.skipAngleListStrict(&self.c)) {
            self.c.pos = saved;
            return false;
        }
        const lt_end = self.c.prev().end;
        const after = self.c.cur();
        const is_type_args = after.type == .punct_lparen or
            after.type == .template_no_substitution or
            after.type == .template_head or
            (after.type == .punct_question_dot and self.c.peek(1).type == .punct_lparen) or
            // Instantiation expression terminators (`const f = fn<number>;`, `[fn<number>]`, `fn<number>.bind(...)`)
            after.type == .punct_semi or
            after.type == .punct_comma or
            after.type == .punct_rparen or
            after.type == .punct_rbracket or
            after.type == .punct_rbrace or
            after.type == .punct_dot or
            after.type == .eof or
            after.had_lt;
        if (is_type_args) {
            self.blank(lt_start, lt_end);
            return true;
        }
        self.c.pos = saved;
        return false;
    }

    /// Checks whether `<Type>expr` (including chained `<T1><T2>expr`) at cursor is a
    /// legacy angle-bracket type assertion.
    fn tryStripAngleAssertion(self: *Stripper) bool {
        const saved = self.c.pos;
        const first_lt_start = self.c.cur().start;
        var count: usize = 0;
        var last_gt_end: usize = first_lt_start;

        while (self.c.cur().type == .punct_lt) {
            if (!type_skip.skipAngleListStrict(&self.c)) break;
            last_gt_end = self.c.prev().end;
            count += 1;
            if (self.c.cur().had_lt) break;
        }

        if (count > 0 and !self.c.cur().had_lt and canStartUnaryExpr(self.c.cur().type)) {
            self.blank(first_lt_start, last_gt_end);
            return true;
        }
        self.c.pos = saved;
        return false;
    }

    /// Strips typed method/getter/setter signatures inside an object literal `{ ... }`.
    fn stripObjectLiteral(self: *Stripper) zts.StripError!void {
        if (self.c.cur().type != .punct_lbrace) return;
        _ = self.c.advance(); // '{'

        while (!self.c.isEof() and self.c.cur().type != .punct_rbrace) {
            if (self.c.cur().type == .punct_comma) {
                _ = self.c.advance();
                continue;
            }

            // Spread property `...expr`
            if (self.c.cur().type == .punct_ellipsis) {
                _ = self.c.advance();
                try self.stripExprUntil(&.{ .punct_comma, .punct_rbrace });
                continue;
            }

            // Optional `async` / `get` / `set` / `*` before a method name
            if (self.c.isIdent("async") and self.isFollowedByMemberName()) {
                _ = self.c.advance();
            }
            if ((self.c.isIdent("get") or self.c.isIdent("set")) and self.isFollowedByMemberName()) {
                _ = self.c.advance();
            }
            if (self.c.cur().type == .punct_star) {
                _ = self.c.advance();
            }

            // Property / method key
            switch (self.c.cur().type) {
                .identifier, .string_literal, .numeric_literal => _ = self.c.advance(),
                .punct_lbracket => {
                    _ = self.c.advance();
                    try self.stripExprUntil(&.{.punct_rbracket});
                    if (self.c.cur().type == .punct_rbracket) _ = self.c.advance();
                },
                else => {
                    // Keywords used as property names (`{ default: 1, return() {} }`)
                    _ = self.c.advance();
                },
            }

            // Method shorthand: optional `<T>`, then `(params)[: Ret] { body }`
            const maybe_lt_saved = self.c.pos;
            if (self.c.cur().type == .punct_lt) {
                const lt_start = self.c.cur().start;
                if (type_skip.skipAngleList(&self.c) and self.c.cur().type == .punct_lparen) {
                    self.blank(lt_start, self.c.prev().end);
                } else {
                    self.c.pos = maybe_lt_saved;
                }
            }

            if (self.c.cur().type == .punct_lparen) {
                try self.stripParamList();
                if (self.c.cur().type == .punct_colon) {
                    const colon_start = self.c.advance().start;
                    _ = type_skip.skipType(&self.c);
                    self.blank(colon_start, self.c.prev().end);
                }
                if (self.c.cur().type == .punct_lbrace) {
                    try self.stripBlock();
                }
                continue;
            }

            // Normal `key: value` property
            if (self.c.cur().type == .punct_colon) {
                _ = self.c.advance(); // ':'
                try self.stripExprUntil(&.{ .punct_comma, .punct_rbrace });
                continue;
            }

            // Shorthand property `{ a }` or `{ a = default }` (destructuring default)
            if (self.c.cur().type == .punct_assign) {
                _ = self.c.advance();
                try self.stripExprUntil(&.{ .punct_comma, .punct_rbrace });
            }
        }

        if (self.c.cur().type == .punct_rbrace) _ = self.c.advance();
    }

    // ===== Phase 3: Classes & Class Members =====

    fn stripClass(self: *Stripper, _: usize) zts.StripError!void {
        _ = self.c.advance(); // 'class'

        // Optional class name
        if (self.c.cur().type == .identifier and !self.c.isIdent("extends") and !self.c.isIdent("implements")) {
            const cname = self.c.advance().lexeme(self.source);
            if (self.top_level) try self.declared_top_names.put(self.allocator, cname, {});
        }

        // Optional class type params `<T extends U>`
        if (self.c.cur().type == .punct_lt) {
            const lt_start = self.c.cur().start;
            if (type_skip.skipAngleList(&self.c)) {
                self.blank(lt_start, self.c.prev().end);
            }
        }

        // Optional `extends BaseExpr<T>`
        if (self.c.cur().type == .keyword_extends) {
            _ = self.c.advance();
            while (!self.c.isEof() and self.c.cur().type != .punct_lbrace and !self.c.isIdent("implements")) {
                if (self.c.cur().type == .punct_lt and !self.c.cur().had_lt) {
                    const lt_start = self.c.cur().start;
                    const saved = self.c.pos;
                    if (type_skip.skipAngleList(&self.c) and
                        (self.c.cur().type == .punct_lbrace or self.c.isIdent("implements")))
                    {
                        self.blank(lt_start, self.c.prev().end);
                        continue;
                    }
                    self.c.pos = saved;
                }
                _ = try self.step(false);
            }
        }

        // Optional `implements A, B<T>`
        if (self.c.isIdent("implements")) {
            const impl_start = self.c.advance().start;
            while (!self.c.isEof() and self.c.cur().type != .punct_lbrace) {
                if (!type_skip.skipType(&self.c)) break;
                if (self.c.cur().type == .punct_comma) {
                    _ = self.c.advance();
                } else {
                    break;
                }
            }
            self.blank(impl_start, self.c.prev().end);
        }

        if (self.c.cur().type != .punct_lbrace) return;
        try self.stripClassBody();
    }

    fn stripClassBody(self: *Stripper) zts.StripError!void {
        _ = self.c.advance(); // '{'

        while (!self.c.isEof() and self.c.cur().type != .punct_rbrace) {
            if (self.c.cur().type == .punct_semi) {
                _ = self.c.advance();
                continue;
            }

            // Decorators `@dec` / `@dec(args)` before class member
            if (self.c.cur().type == .punct_at) {
                _ = self.c.advance();
                while (!self.c.isEof() and !self.c.cur().had_lt) {
                    if (self.c.cur().type == .punct_lparen) {
                        _ = self.c.advance();
                        try self.stripExprUntil(&.{.punct_rparen});
                        if (self.c.cur().type == .punct_rparen) _ = self.c.advance();
                        break;
                    }
                    if (self.c.cur().type == .identifier or self.c.cur().type == .punct_dot) {
                        _ = self.c.advance();
                    } else {
                        break;
                    }
                }
                continue;
            }

            // `static { ... }` static initialization block
            if (self.c.isIdent("static") and self.c.peek(1).type == .punct_lbrace) {
                _ = self.c.advance(); // 'static'
                try self.stripBlock();
                continue;
            }

            const member_start = self.c.cur().start;
            var is_ambient_or_abstract = false;

            // Strip TS member modifiers (`public`, `private`, `protected`, `readonly`,
            // `override`, `abstract`, `declare`) while keeping JS `static`/`async`/`accessor`.
            while (!self.c.isEof()) {
                const m = self.c.cur();
                if (m.isIdent(self.source, "static") or m.isIdent(self.source, "async") or m.isIdent(self.source, "accessor")) {
                    if (self.isFollowedByMemberName()) {
                        _ = self.c.advance();
                        continue;
                    }
                    break;
                }
                if (isTsMemberModifier(m, self.source) and self.isFollowedByMemberName()) {
                    if (m.isIdent(self.source, "abstract") or m.isIdent(self.source, "declare")) {
                        is_ambient_or_abstract = true;
                    }
                    self.blank(m.start, m.end);
                    _ = self.c.advance();
                    continue;
                }
                break;
            }

            // Index signature: `[key: string]: ValueType;`
            if (self.c.cur().type == .punct_lbracket) {
                const saved = self.c.pos;
                _ = type_skip.skipBalanced(&self.c, .punct_lbracket, .punct_rbracket);
                if (self.c.cur().type == .punct_colon) {
                    // Check if it's `[key: string]: Type;` vs computed property `[expr]: Type = val;`
                    // Inside `[...]`, an index signature has `ident :` as its first two inner tokens.
                    if (self.c.tokens[saved + 1].type == .identifier and self.c.tokens[saved + 2].type == .punct_colon) {
                        _ = self.c.advance(); // ':'
                        _ = type_skip.skipType(&self.c);
                        self.skipOptionalSemi();
                        self.blank(member_start, self.c.prev().end);
                        continue;
                    }
                }
                self.c.pos = saved;
            }

            // Optional `get` / `set` / `*`
            if ((self.c.isIdent("get") or self.c.isIdent("set")) and self.isFollowedByMemberName()) {
                _ = self.c.advance();
            }
            if (self.c.cur().type == .punct_star) {
                _ = self.c.advance();
            }

            // Member name: identifier, `#private`, string/number literal, or `[computed]`
            const is_constructor = self.c.isIdent("constructor");
            switch (self.c.cur().type) {
                .identifier, .private_identifier, .string_literal, .numeric_literal => _ = self.c.advance(),
                .punct_lbracket => {
                    _ = self.c.advance();
                    try self.stripExprUntil(&.{.punct_rbracket});
                    if (self.c.cur().type == .punct_rbracket) _ = self.c.advance();
                },
                else => {
                    if (self.c.cur().type != .punct_rbrace) _ = self.c.advance();
                    continue;
                },
            }

            // Optional `?` or definite `!` on member name (`foo?: number`, `bar!: string`, `meth?(): void`)
            if (self.c.cur().type == .punct_question or self.c.cur().type == .punct_bang) {
                const q = self.c.advance();
                self.blank(q.start, q.end);
            }

            // Method / constructor: optional `<T>`, then `(...)`
            if (self.c.cur().type == .punct_lt) {
                const lt_start = self.c.cur().start;
                if (type_skip.skipAngleList(&self.c)) {
                    self.blank(lt_start, self.c.prev().end);
                }
            }

            if (self.c.cur().type == .punct_lparen) {
                var param_props: std.ArrayList([]const u8) = .empty;
                defer param_props.deinit(self.allocator);

                if (is_constructor) {
                    try self.stripConstructorParamList(&param_props);
                } else {
                    try self.stripParamList();
                }
                if (self.c.cur().type == .punct_colon) {
                    const colon_start = self.c.advance().start;
                    _ = type_skip.skipType(&self.c);
                    self.blank(colon_start, self.c.prev().end);
                }
                if (self.c.cur().type == .punct_lbrace) {
                    if (param_props.items.len > 0) {
                        const ins = transform.findConstructorInsertPos(self.c.tokens, self.c.pos);
                        const assign_js = try transform.buildParamPropAssignments(self.allocator, param_props.items, ins.needs_semi);
                        try self.patches.append(self.allocator, .{
                            .start = ins.pos,
                            .end = ins.pos,
                            .text = assign_js,
                        });
                    }
                    try self.stripBlock();
                } else {
                    // Abstract method or method overload signature (no `{` body): blank entire member.
                    self.skipOptionalSemi();
                    self.blank(member_start, self.c.prev().end);
                }
                continue;
            }

            // Field: optional `: Type`, optional `= init`
            if (self.c.cur().type == .punct_colon) {
                const colon_start = self.c.advance().start;
                _ = type_skip.skipTypeAnnotation(&self.c);
                self.blank(colon_start, self.c.prev().end);
            }

            if (self.c.cur().type == .punct_assign) {
                _ = self.c.advance();
                try self.stripExprUntil(&.{ .punct_semi, .punct_rbrace });
            }

            self.skipOptionalSemi();
            if (is_ambient_or_abstract) {
                self.blank(member_start, self.c.prev().end);
            }
        }

        if (self.c.cur().type == .punct_rbrace) _ = self.c.advance();
    }

    /// Like `stripParamList`, but handles TypeScript parameter properties
    /// (`constructor(public x: number)`): rejects them in `erasable_only` mode,
    /// or strips the modifiers and records property names for `this.x = x;` injection.
    fn stripConstructorParamList(self: *Stripper, param_props: *std.ArrayList([]const u8)) zts.StripError!void {
        if (self.c.cur().type != .punct_lparen) return;
        const saved = self.c.pos;
        _ = self.c.advance(); // '('

        var depth: usize = 0;
        var seen_prop_mod = false;
        while (!self.c.isEof() and !(depth == 0 and self.c.cur().type == .punct_rparen)) {
            const t = self.c.cur();
            if (depth == 0 and isParamPropModifier(t, self.source)) {
                const next = self.c.peek(1);
                if (next.type == .identifier or next.type == .punct_lbrace or next.type == .punct_lbracket) {
                    if (self.options.erasable_only) {
                        return self.fail(error.UnsupportedSyntax, t, "TypeScript constructor parameter properties are not erasable syntax");
                    }
                    self.blank(t.start, t.end);
                    seen_prop_mod = true;
                    _ = self.c.advance();
                    continue;
                }
            }
            if (depth == 0 and seen_prop_mod) {
                if (t.type == .identifier) {
                    try param_props.append(self.allocator, t.lexeme(self.source));
                }
                seen_prop_mod = false;
            }
            if (t.type == .punct_lparen or t.type == .punct_lbracket or t.type == .punct_lbrace) {
                depth += 1;
            } else if (t.type == .punct_rparen or t.type == .punct_rbracket or t.type == .punct_rbrace) {
                if (depth > 0) depth -= 1;
            } else if (depth == 0 and t.type == .punct_comma) {
                seen_prop_mod = false;
            }
            _ = self.c.advance();
        }

        self.c.pos = saved;
        try self.stripParamList();
    }

    /// Recursively strips a `{ ... }` block statement / method body.
    fn stripBlock(self: *Stripper) zts.StripError!void {
        if (self.c.cur().type != .punct_lbrace) return;
        const prev_top = self.top_level;
        self.top_level = false;
        defer self.top_level = prev_top;
        _ = self.c.advance(); // '{'
        var stmt_start = true;
        while (!self.c.isEof() and self.c.cur().type != .punct_rbrace) {
            const before = self.c.pos;
            if (self.c.cur().type == .punct_lbrace) {
                try self.stripBlock();
                stmt_start = true;
                continue;
            }
            stmt_start = try self.step(stmt_start);
            if (self.c.pos == before) _ = self.c.advance();
        }
        if (self.c.cur().type == .punct_rbrace) _ = self.c.advance();
    }

    fn isFollowedByMemberName(self: *const Stripper) bool {
        const next = self.c.peek(1);
        if (next.had_lt) return false;
        return switch (next.type) {
            .identifier, .private_identifier, .string_literal, .numeric_literal, .punct_lbracket, .punct_star => true,
            else => false,
        };
    }

    /// Runs `step()` across an expression until hitting one of `stops` at nesting
    /// depth 0 (or ASI newline before a new statement when `stops` contains `.punct_semi`).
    fn stripExprUntil(self: *Stripper, stops: []const TokenType) zts.StripError!void {
        var paren_depth: usize = 0;
        var bracket_depth: usize = 0;
        var brace_depth: usize = 0;
        const allow_asi = std.mem.indexOfScalar(TokenType, stops, .punct_semi) != null;

        while (!self.c.isEof()) {
            const tt = self.c.cur().type;
            if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                for (stops) |s| {
                    if (tt == s) return;
                }
                if ((tt == .keyword_in or self.c.isIdent("of")) and
                    (self.c.pos == 0 or self.c.prev().type != .punct_dot) and
                    std.mem.indexOfScalar(TokenType, stops, .punct_semi) != null)
                {
                    return;
                }
                if (allow_asi and self.c.cur().had_lt and self.c.pos > 0 and
                    canEndStmtBeforeNewline(self.c.prev().type) and
                    !continuesExprAfterNewline(tt))
                {
                    return;
                }
            }

            if (tt == .punct_lparen) {
                if (try self.tryStripArrowFunction()) continue;
                paren_depth += 1;
                _ = self.c.advance();
                continue;
            }
            if (tt == .punct_rparen) {
                if (paren_depth == 0) return;
                paren_depth -= 1;
                _ = self.c.advance();
                continue;
            }
            if (tt == .punct_lbracket) {
                bracket_depth += 1;
                _ = self.c.advance();
                continue;
            }
            if (tt == .punct_rbracket) {
                if (bracket_depth == 0) return;
                bracket_depth -= 1;
                _ = self.c.advance();
                continue;
            }
            if (tt == .punct_lbrace) {
                if (self.c.pos > 0 and isObjectLiteralContext(self.c.prev().type)) {
                    try self.stripObjectLiteral();
                    continue;
                }
                brace_depth += 1;
                _ = self.c.advance();
                continue;
            }
            if (tt == .punct_rbrace) {
                if (brace_depth == 0) return;
                brace_depth -= 1;
                _ = self.c.advance();
                continue;
            }

            const before = self.c.pos;
            _ = try self.step(brace_depth > 0 and (self.c.prev().type == .punct_lbrace or self.c.prev().type == .punct_semi or self.c.prev().type == .punct_rbrace));
            if (self.c.pos == before) _ = self.c.advance();
        }
    }

    // ===== Phase 1: Export, Import, Interface, Type Alias, Declare =====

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

        // `export [default] [abstract] class ...`
        if (next.type == .keyword_class and !next.had_lt) {
            _ = self.c.advance(); // 'export'
            try self.stripClass(start);
            return true;
        }
        if (next.type == .keyword_default and self.c.peek(2).type == .keyword_class and !self.c.peek(2).had_lt) {
            _ = self.c.advance(); // 'export'
            _ = self.c.advance(); // 'default'
            try self.stripClass(start);
            return true;
        }
        if (next.isIdent(self.source, "abstract") and self.c.peek(2).type == .keyword_class and !self.c.peek(2).had_lt) {
            _ = self.c.advance(); // 'export'
            const abs_tok = self.c.advance(); // 'abstract'
            self.blank(abs_tok.start, abs_tok.end);
            try self.stripClass(abs_tok.start);
            return true;
        }
        if (next.type == .keyword_default and self.c.peek(2).isIdent(self.source, "abstract") and
            self.c.peek(3).type == .keyword_class and !self.c.peek(3).had_lt)
        {
            _ = self.c.advance(); // 'export'
            _ = self.c.advance(); // 'default'
            const abs_tok = self.c.advance(); // 'abstract'
            self.blank(abs_tok.start, abs_tok.end);
            try self.stripClass(abs_tok.start);
            return true;
        }

        // `export [async] function ...` (handle overload blanking including `export`)
        if (next.type == .keyword_function or
            (next.isIdent(self.source, "async") and self.c.peek(2).type == .keyword_function and !self.c.peek(2).had_lt))
        {
            _ = self.c.advance(); // 'export'
            if (self.c.isIdent("async")) _ = self.c.advance();
            try self.stripFunction(start, true);
            return true;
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
            _ = self.c.advance(); // 'export'
            _ = self.c.advance(); // 'enum'
            const ename = self.c.cur().lexeme(self.source);
            const already = self.top_level and self.declared_top_names.contains(ename);
            if (self.top_level) try self.declared_top_names.put(self.allocator, ename, {});
            const js = try transform.emitEnum(self.allocator, &self.c, true, null, already);
            self.blank(start, self.c.prev().end);
            try self.patches.append(self.allocator, .{ .start = start, .end = self.c.prev().end, .text = js });
            return true;
        }
        if (next.type == .keyword_const and self.c.peek(2).isIdent(self.source, "enum") and !self.c.peek(2).had_lt) {
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, next, "TypeScript 'const enum' is not erasable syntax");
            }
            _ = self.c.advance(); // 'export'
            _ = self.c.advance(); // 'const'
            _ = self.c.advance(); // 'enum'
            const ename = self.c.cur().lexeme(self.source);
            const already = self.top_level and self.declared_top_names.contains(ename);
            if (self.top_level) try self.declared_top_names.put(self.allocator, ename, {});
            const js = try transform.emitEnum(self.allocator, &self.c, true, null, already);
            self.blank(start, self.c.prev().end);
            try self.patches.append(self.allocator, .{ .start = start, .end = self.c.prev().end, .text = js });
            return true;
        }
        if ((next.isIdent(self.source, "namespace") or next.isIdent(self.source, "module")) and
            self.c.peek(2).type == .identifier and !self.c.peek(2).had_lt)
        {
            _ = self.c.advance(); // 'export'
            if (self.tryStripTypeOnlyNamespace(start)) return true;
            if (self.options.erasable_only) {
                return self.fail(error.UnsupportedSyntax, next, "TypeScript 'namespace' is not erasable syntax");
            }
            _ = self.c.advance(); // 'namespace' / 'module'
            const nname = self.c.cur().lexeme(self.source);
            const already = self.top_level and self.declared_top_names.contains(nname);
            if (self.top_level) try self.declared_top_names.put(self.allocator, nname, {});
            const js = try transform.emitNamespace(self.allocator, &self.c, true, null, already);
            self.blank(start, self.c.prev().end);
            try self.patches.append(self.allocator, .{ .start = start, .end = self.c.prev().end, .text = js });
            return true;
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
            const all_type = self.stripNamedSpecifierListInner();
            self.skipOptionalFromClause();
            self.skipOptionalSemi();
            if (all_type) {
                self.blank(start, self.c.prev().end);
            } else {
                self.has_value_imports = true;
            }
            return true;
        }

        // `import def, { type A, b } from '...'`
        if (next.type == .identifier and self.c.peek(2).type == .punct_comma and self.c.peek(3).type == .punct_lbrace) {
            _ = self.c.advance(); // 'import'
            _ = self.c.advance(); // default ident
            const comma_tok = self.c.advance(); // ','
            const all_type = self.stripNamedSpecifierListInner();
            if (all_type) {
                self.blank(comma_tok.start, self.c.prev().end);
            }
            self.skipOptionalFromClause();
            self.skipOptionalSemi();
            self.has_value_imports = true;
            return true;
        }

        // `import Def from '...'` or `import * as NS from '...'` (value imports eligible for elision)
        if (next.type == .identifier or next.type == .punct_star) {
            self.has_value_imports = true;
        }

        return false;
    }

    fn stripNamedSpecifierList(self: *Stripper, stmt_start: usize, keep_outer: bool) bool {
        const all_type = self.stripNamedSpecifierListInner();
        self.skipOptionalFromClause();
        self.skipOptionalSemi();
        if (all_type and !keep_outer) {
            self.blank(stmt_start, self.c.prev().end);
        }
        return true;
    }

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
                if (!self.c.isEof() and self.c.cur().type != .punct_rbrace) _ = self.c.advance();
                if (self.c.isIdent("as")) {
                    _ = self.c.advance();
                    if (!self.c.isEof() and self.c.cur().type != .punct_rbrace) _ = self.c.advance();
                }
                const spec_end = self.c.prev().end;
                var end_pos = spec_end;
                if (self.c.cur().type == .punct_comma) {
                    end_pos = self.c.advance().end;
                } else if (last_kept_comma) |comma| {
                    self.blank(comma.start, comma.end);
                    last_kept_comma = null;
                }
                self.blank(spec_start_tok.start, end_pos);
                total_specs += 1;
                type_specs += 1;
            } else {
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

    fn isInlineTypeSpecifier(self: *const Stripper) bool {
        if (!self.c.isIdent("type")) return false;
        const next = self.c.peek(1);
        if (next.type == .punct_comma or next.type == .punct_rbrace or next.type == .eof) return false;
        if (next.isIdent(self.source, "as")) {
            return self.c.peek(2).isIdent(self.source, "as");
        }
        return true;
    }

    /// If `namespace/module A[.B] { ... }` at cursor contains ONLY type/ambient
    /// declarations (interfaces, type aliases, `declare`, `import type`, empty or
    /// nested type-only namespaces), blanks the entire declaration and returns `true`.
    fn tryStripTypeOnlyNamespace(self: *Stripper, decl_start: usize) bool {
        const saved = self.c.pos;
        _ = self.c.advance(); // 'namespace' / 'module'
        if (self.c.cur().type != .identifier) {
            self.c.pos = saved;
            return false;
        }
        _ = self.c.advance();
        while (self.c.cur().type == .punct_dot) {
            _ = self.c.advance();
            if (self.c.cur().type != .identifier) {
                self.c.pos = saved;
                return false;
            }
            _ = self.c.advance();
        }
        if (self.c.cur().type != .punct_lbrace) {
            self.c.pos = saved;
            return false;
        }
        const lbrace_idx = self.c.pos;
        if (!type_skip.skipBalanced(&self.c, .punct_lbrace, .punct_rbrace)) {
            self.c.pos = saved;
            return false;
        }
        const rbrace_idx = self.c.pos - 1;
        if (!isTypeOnlyNamespaceBody(self.source, self.c.tokens, lbrace_idx + 1, rbrace_idx)) {
            self.c.pos = saved;
            return false;
        }
        self.skipOptionalSemi();
        self.blank(decl_start, self.c.prev().end);
        return true;
    }

    fn tryStripInterface(self: *Stripper, decl_start: usize) bool {
        const saved = self.c.pos;
        _ = self.c.advance(); // 'interface'

        if ((self.c.cur().type != .identifier and self.c.cur().type != .keyword_void) or self.c.cur().had_lt) {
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

        if ((self.c.cur().type != .identifier and self.c.cur().type != .keyword_void) or self.c.cur().had_lt) {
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

        if (next.isIdent(self.source, "interface")) {
            if (self.tryStripInterface(decl_start)) return true;
            self.c.pos = saved;
            return false;
        }

        if (next.isIdent(self.source, "type")) {
            if (self.tryStripTypeAlias(decl_start)) return true;
            self.c.pos = saved;
            return false;
        }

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

        if (next.type == .keyword_const or next.type == .keyword_var or next.isIdent(self.source, "let")) {
            _ = self.c.advance();
            while (!self.c.isEof()) {
                if (self.c.cur().type == .identifier) {
                    _ = self.c.advance();
                } else {
                    break;
                }
                if (self.c.cur().type == .punct_bang) _ = self.c.advance();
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

fn isTypeOnlyNamespaceBody(source: []const u8, tokens: []const Tok, start_idx: usize, end_idx: usize) bool {
    var c: Cursor = .{ .source = source, .tokens = tokens, .pos = start_idx };
    while (c.pos < end_idx and !c.isEof()) {
        if (c.cur().type == .punct_semi) {
            _ = c.advance();
            continue;
        }
        if (c.cur().type == .keyword_export) {
            _ = c.advance();
            if (c.pos >= end_idx) return false;
        }
        if (c.isIdent("interface")) {
            _ = c.advance();
            while (c.pos < end_idx and c.cur().type != .punct_lbrace) _ = c.advance();
            if (c.pos >= end_idx or !type_skip.skipBalanced(&c, .punct_lbrace, .punct_rbrace)) return false;
            continue;
        }
        if (c.isIdent("type") and c.peek(1).type == .identifier) {
            _ = c.advance(); // 'type'
            _ = c.advance(); // name
            if (c.cur().type == .punct_lt) _ = type_skip.skipAngleList(&c);
            if (c.cur().type != .punct_assign) return false;
            _ = c.advance(); // '='
            _ = type_skip.skipType(&c);
            if (c.cur().type == .punct_semi) _ = c.advance();
            continue;
        }
        if (c.isIdent("declare")) {
            _ = c.advance();
            // Skip ambient declaration inside namespace (`declare module/namespace/class/function/const/var/let/interface/type/enum`)
            var saw_brace = false;
            while (c.pos < end_idx and c.cur().type != .punct_semi) {
                if (c.cur().type == .punct_lbrace) {
                    if (!type_skip.skipBalanced(&c, .punct_lbrace, .punct_rbrace)) return false;
                    saw_brace = true;
                    break;
                }
                if (c.cur().had_lt and c.pos > start_idx + 1) break;
                _ = c.advance();
            }
            if (!saw_brace and c.cur().type == .punct_semi) _ = c.advance();
            continue;
        }
        if (c.cur().type == .keyword_import and c.peek(1).isIdent(source, "type")) {
            _ = c.advance();
            while (c.pos < end_idx and c.cur().type != .punct_semi and !c.cur().had_lt) _ = c.advance();
            if (c.cur().type == .punct_semi) _ = c.advance();
            continue;
        }
        if ((c.isIdent("namespace") or c.isIdent("module")) and c.peek(1).type == .identifier) {
            _ = c.advance();
            while (c.pos < end_idx and c.cur().type != .punct_lbrace) _ = c.advance();
            if (c.pos >= end_idx) return false;
            const sub_l = c.pos;
            if (!type_skip.skipBalanced(&c, .punct_lbrace, .punct_rbrace)) return false;
            if (!isTypeOnlyNamespaceBody(source, tokens, sub_l + 1, c.pos - 1)) return false;
            continue;
        }
        return false;
    }
    return true;
}

fn isTsMemberModifier(tok: Tok, source: []const u8) bool {
    return tok.isIdent(source, "public") or
        tok.isIdent(source, "private") or
        tok.isIdent(source, "protected") or
        tok.isIdent(source, "readonly") or
        tok.isIdent(source, "override") or
        tok.isIdent(source, "abstract") or
        tok.isIdent(source, "declare");
}

fn isParamPropModifier(tok: Tok, source: []const u8) bool {
    return tok.isIdent(source, "public") or
        tok.isIdent(source, "private") or
        tok.isIdent(source, "protected") or
        tok.isIdent(source, "readonly") or
        tok.isIdent(source, "override");
}

fn canEndExpr(tt: TokenType) bool {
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
        .punct_rparen,
        .punct_rbracket,
        .punct_rbrace,
        .punct_bang,
        => true,
        else => false,
    };
}

fn canEndExprAt(tokens: []const Tok, idx: usize) bool {
    if (canEndExpr(tokens[idx].type)) return true;
    // After `.`, any reserved keyword (e.g. `def.in`, `obj.default`, `obj.delete`) is a property name.
    if (idx > 0 and tokens[idx - 1].type == .punct_dot) return true;
    return false;
}

fn canPrecedeTypeArgsAt(tokens: []const Tok, idx: usize) bool {
    if (canPrecedeTypeArgs(tokens[idx].type)) return true;
    if (idx > 0 and tokens[idx - 1].type == .punct_dot) return true;
    return false;
}

fn isObjectLiteralContextStmt(prev: TokenType) bool {
    return switch (prev) {
        .punct_assign,
        .punct_lparen,
        .punct_lbracket,
        .punct_comma,
        .punct_question,
        .punct_ampamp,
        .punct_pipepipe,
        .punct_question_question,
        .keyword_return,
        .keyword_throw,
        .keyword_yield,
        .keyword_default,
        => true,
        else => false,
    };
}

fn isObjectLiteralContext(prev: TokenType) bool {
    return switch (prev) {
        .punct_assign,
        .punct_lparen,
        .punct_lbracket,
        .punct_comma,
        .punct_colon,
        .punct_question,
        .punct_ampamp,
        .punct_pipepipe,
        .punct_question_question,
        .keyword_return,
        .keyword_throw,
        .keyword_yield,
        .keyword_default,
        => true,
        else => false,
    };
}

fn canPrecedeAngleAssertion(prev: TokenType) bool {
    return switch (prev) {
        .punct_assign,
        .punct_plus_assign,
        .punct_minus_assign,
        .punct_lparen,
        .punct_lbracket,
        .punct_comma,
        .punct_colon,
        .punct_question,
        .punct_arrow,
        .punct_ampamp,
        .punct_pipepipe,
        .punct_question_question,
        .punct_plus,
        .punct_minus,
        .punct_bang,
        .punct_semi,
        .punct_lbrace,
        .keyword_return,
        .keyword_throw,
        .keyword_yield,
        .keyword_typeof,
        .keyword_void,
        .keyword_default,
        .template_head,
        .template_middle,
        => true,
        else => false,
    };
}

fn canStartUnaryExpr(tt: TokenType) bool {
    return switch (tt) {
        .identifier,
        .private_identifier,
        .numeric_literal,
        .bigint_literal,
        .string_literal,
        .template_no_substitution,
        .template_head,
        .keyword_true,
        .keyword_false,
        .keyword_null,
        .keyword_this,
        .keyword_super,
        .keyword_new,
        .keyword_typeof,
        .keyword_void,
        .punct_lparen,
        .punct_lbracket,
        .punct_lbrace,
        .punct_bang,
        .punct_tilde,
        .punct_plus,
        .punct_minus,
        => true,
        else => false,
    };
}

fn canPrecedeTypeArgs(tt: TokenType) bool {
    return switch (tt) {
        .identifier,
        .private_identifier,
        .punct_rparen,
        .punct_rbracket,
        .keyword_super,
        => true,
        else => false,
    };
}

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

fn continuesExprAfterNewline(tt: TokenType) bool {
    return switch (tt) {
        .punct_dot,
        .punct_question_dot,
        .punct_question,
        .punct_colon,
        .punct_ampamp,
        .punct_pipepipe,
        .punct_question_question,
        .punct_plus,
        .punct_minus,
        .punct_star,
        .punct_slash,
        .punct_percent,
        .punct_starstar,
        .punct_eq,
        .punct_ne,
        .punct_eqeqeq,
        .punct_noteqeq,
        .punct_lt,
        .punct_gt,
        .punct_le,
        .punct_ge,
        .punct_amp,
        .punct_pipe,
        .punct_caret,
        .punct_shl,
        .punct_shr,
        .punct_ushr,
        .keyword_instanceof,
        => true,
        else => false,
    };
}

/// Automatically elides `import` bindings that are never referenced as runtime
/// values anywhere in the stripped output `out` or transformed `patches`
/// (e.g. `import { MyInterface, myFn } from './mod'` without the `type` keyword).
/// Side-effect imports (`import './a'`) and empty imports (`import {} from './a'`)
/// are never elided.
fn elideUnusedImports(allocator: Allocator, out: []u8, patches: []const transform.Patch, diag: ?*zts.Diagnostic) zts.StripError!void {
    const toks = try tokens_mod.tokenizeWithDiag(allocator, out, diag);
    defer allocator.free(toks);

    const ImportSpan = struct { start_idx: usize, end_idx: usize };
    var imports: std.ArrayList(ImportSpan) = .empty;
    defer imports.deinit(allocator);

    var used: std.StringHashMapUnmanaged(void) = .empty;
    defer used.deinit(allocator);

    var brace_depth: usize = 0;
    var i: usize = 0;
    while (i < toks.len and toks[i].type != .eof) : (i += 1) {
        const t = toks[i];
        if (brace_depth == 0 and t.type == .keyword_import) {
            const nxt = toks[i + 1].type;
            if (nxt != .punct_lparen and nxt != .punct_dot and nxt != .string_literal) {
                const start_idx = i;
                // Advance to end of import declaration (`from '...' [with {...}] [;]`).
                i += 1;
                var in_brace = false;
                while (i < toks.len and toks[i].type != .eof) : (i += 1) {
                    if (toks[i].type == .punct_lbrace) {
                        in_brace = true;
                    } else if (toks[i].type == .punct_rbrace) {
                        in_brace = false;
                    } else if (!in_brace and toks[i].isIdent(out, "from")) {
                        i += 1;
                        if (i < toks.len and toks[i].type == .string_literal) i += 1;
                        if (i < toks.len and toks[i].type == .keyword_with and i + 1 < toks.len and toks[i + 1].type == .punct_lbrace) {
                            i += 1;
                            var wd: usize = 0;
                            while (i < toks.len and toks[i].type != .eof) : (i += 1) {
                                if (toks[i].type == .punct_lbrace) wd += 1 else if (toks[i].type == .punct_rbrace) {
                                    wd -= 1;
                                    if (wd == 0) {
                                        i += 1;
                                        break;
                                    }
                                }
                            }
                        }
                        if (i < toks.len and toks[i].type == .punct_semi) i += 1;
                        break;
                    }
                }
                try imports.append(allocator, .{ .start_idx = start_idx, .end_idx = i });
                if (i > 0) i -= 1; // compensate for loop `: (i += 1)`
                continue;
            }
        }

        if (t.type == .punct_lbrace) {
            brace_depth += 1;
        } else if (t.type == .punct_rbrace and brace_depth > 0) {
            brace_depth -= 1;
        } else if (t.type == .identifier) {
            const is_member_prop = (i > 0 and toks[i - 1].type == .punct_dot);
            if (!is_member_prop) {
                try used.put(allocator, t.lexeme(out), {});
            }
        }
    }

    // Also count identifier references inside transformed patches (enum/namespace/param props).
    for (patches) |p| {
        const ptoks = try tokens_mod.tokenize(allocator, p.text);
        defer allocator.free(ptoks);
        for (ptoks, 0..) |pt, pi| {
            if (pt.type == .identifier) {
                const is_member_prop = (pi > 0 and ptoks[pi - 1].type == .punct_dot);
                if (!is_member_prop) {
                    try used.put(allocator, pt.lexeme(p.text), {});
                }
            }
        }
    }

    for (imports.items) |imp| {
        const stmt_start = toks[imp.start_idx].start;
        const stmt_end = toks[imp.end_idx - 1].end;
        var pos = imp.start_idx + 1; // past 'import'
        if (pos >= imp.end_idx) continue;

        var default_tok: ?Tok = null;
        var default_comma: ?Tok = null;
        var default_used = false;

        if (toks[pos].type == .identifier) {
            default_tok = toks[pos];
            default_used = used.contains(toks[pos].lexeme(out));
            pos += 1;
            if (pos < imp.end_idx and toks[pos].type == .punct_comma) {
                default_comma = toks[pos];
                pos += 1;
            }
        }

        // `* as NS`
        if (pos < imp.end_idx and toks[pos].type == .punct_star) {
            const star_start = toks[pos].start;
            pos += 1; // '*'
            if (pos < imp.end_idx and toks[pos].isIdent(out, "as")) pos += 1;
            var ns_used = false;
            var ns_end = star_start;
            if (pos < imp.end_idx and toks[pos].type == .identifier) {
                ns_used = used.contains(toks[pos].lexeme(out));
                ns_end = toks[pos].end;
            }
            if (!ns_used and (default_tok == null or !default_used)) {
                zts.blankRange(out, stmt_start, stmt_end);
            } else if (!ns_used and default_comma != null) {
                zts.blankRange(out, default_comma.?.start, ns_end);
            } else if (ns_used and default_tok != null and !default_used and default_comma != null) {
                zts.blankRange(out, default_tok.?.start, default_comma.?.end);
            }
            continue;
        }

        // `{ A, B as C, ... }`
        if (pos < imp.end_idx and toks[pos].type == .punct_lbrace) {
            const lbrace_tok = toks[pos];
            pos += 1;
            var total_specs: usize = 0;
            var elided_specs: usize = 0;
            var last_kept_comma: ?Tok = null;

            while (pos < imp.end_idx and toks[pos].type != .punct_rbrace) {
                const spec_start = toks[pos].start;
                var local_name = toks[pos].lexeme(out);
                pos += 1;
                if (pos < imp.end_idx and toks[pos].isIdent(out, "as")) {
                    pos += 1;
                    if (pos < imp.end_idx and toks[pos].type != .punct_rbrace) {
                        local_name = toks[pos].lexeme(out);
                        pos += 1;
                    }
                }
                const spec_end = toks[pos - 1].end;
                total_specs += 1;

                if (!used.contains(local_name)) {
                    var end_pos = spec_end;
                    if (pos < imp.end_idx and toks[pos].type == .punct_comma) {
                        end_pos = toks[pos].end;
                        pos += 1;
                    } else if (last_kept_comma) |comma| {
                        zts.blankRange(out, comma.start, comma.end);
                        last_kept_comma = null;
                    }
                    zts.blankRange(out, spec_start, end_pos);
                    elided_specs += 1;
                } else {
                    if (pos < imp.end_idx and toks[pos].type == .punct_comma) {
                        last_kept_comma = toks[pos];
                        pos += 1;
                    } else {
                        last_kept_comma = null;
                    }
                }
            }
            const rbrace_end = if (pos < imp.end_idx and toks[pos].type == .punct_rbrace) toks[pos].end else lbrace_tok.end;
            const all_named_elided = (total_specs > 0 and elided_specs == total_specs);

            if (default_tok == null) {
                if (all_named_elided) {
                    zts.blankRange(out, stmt_start, stmt_end);
                }
            } else {
                if (!default_used and (total_specs == 0 or all_named_elided)) {
                    zts.blankRange(out, stmt_start, stmt_end);
                } else if (default_used and all_named_elided and default_comma != null) {
                    zts.blankRange(out, default_comma.?.start, rbrace_end);
                } else if (!default_used and default_comma != null) {
                    zts.blankRange(out, default_tok.?.start, default_comma.?.end);
                }
            }
            continue;
        }

        // Default-only import: `import Def from '...'`
        if (default_tok != null and !default_used) {
            zts.blankRange(out, stmt_start, stmt_end);
        }
    }
}
