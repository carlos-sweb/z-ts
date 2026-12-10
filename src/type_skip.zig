//! Lightweight TypeScript type-expression skipper operating on a flat `[]Tok`.
//!
//! Does not allocate an AST — advances a token cursor `pos` past any valid
//! TypeScript type expression, type parameter list (`<T extends U = V>`), or
//! type argument list (`<string, Map<number, boolean>>`), handling nested
//! generics (including `>>` / `>>>` right-shift tokens split across closing
//! angle brackets), object/mapped/tuple/function/conditional/template types.
const std = @import("std");
const tokens_mod = @import("tokens.zig");
const Tok = tokens_mod.Tok;
const TokenType = tokens_mod.TokenType;

pub const Cursor = struct {
    source: []const u8,
    tokens: []const Tok,
    pos: usize = 0,

    pub fn cur(self: *const Cursor) Tok {
        return self.tokens[self.pos];
    }

    pub fn peek(self: *const Cursor, offset: usize) Tok {
        const idx = @min(self.pos + offset, self.tokens.len - 1);
        return self.tokens[idx];
    }

    pub fn advance(self: *Cursor) Tok {
        const t = self.tokens[self.pos];
        if (t.type != .eof) self.pos += 1;
        return t;
    }

    pub fn prev(self: *const Cursor) Tok {
        return self.tokens[if (self.pos > 0) self.pos - 1 else 0];
    }

    pub fn isEof(self: *const Cursor) bool {
        return self.cur().type == .eof;
    }

    pub fn isIdent(self: *const Cursor, name: []const u8) bool {
        return self.cur().isIdent(self.source, name);
    }

    pub fn lexeme(self: *const Cursor) []const u8 {
        return self.cur().lexeme(self.source);
    }
};

/// Skips a balanced delimited block (`{ ... }`, `( ... )`, `[ ... ]`).
/// Assumes `c.cur().type == open`. Returns false if EOF is reached prematurely.
pub fn skipBalanced(c: *Cursor, open: TokenType, close: TokenType) bool {
    if (c.cur().type != open) return false;
    var depth: usize = 0;
    while (!c.isEof()) {
        const tt = c.cur().type;
        _ = c.advance();
        if (tt == open) {
            depth += 1;
        } else if (tt == close) {
            depth -= 1;
            if (depth == 0) return true;
        }
    }
    return false;
}

/// Skips a balanced `< ... >` type parameter or type argument list.
/// Tracks `>>` (2 closes) and `>>>` (3 closes) as well as nested `()`, `[]`, `{}`.
/// Also skips `=>` inside function types without treating `>` as a closing angle bracket.
/// Returns `true` if a balanced `< ... >` was consumed; otherwise restores `c.pos` and returns `false`.
pub fn skipAngleList(c: *Cursor) bool {
    if (c.cur().type != .punct_lt) return false;
    const saved = c.pos;
    _ = c.advance(); // '<'

    var angle_depth: usize = 1;
    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;

    while (!c.isEof()) {
        const tt = c.cur().type;
        switch (tt) {
            .punct_lparen => {
                paren_depth += 1;
                _ = c.advance();
            },
            .punct_rparen => {
                if (paren_depth == 0) {
                    c.pos = saved;
                    return false;
                }
                paren_depth -= 1;
                _ = c.advance();
            },
            .punct_lbracket => {
                bracket_depth += 1;
                _ = c.advance();
            },
            .punct_rbracket => {
                if (bracket_depth == 0) {
                    c.pos = saved;
                    return false;
                }
                bracket_depth -= 1;
                _ = c.advance();
            },
            .punct_lbrace => {
                brace_depth += 1;
                _ = c.advance();
            },
            .punct_rbrace => {
                if (brace_depth == 0) {
                    c.pos = saved;
                    return false;
                }
                brace_depth -= 1;
                _ = c.advance();
            },
            .punct_lt => {
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                    angle_depth += 1;
                }
                _ = c.advance();
            },
            .punct_gt => {
                _ = c.advance();
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                    angle_depth -= 1;
                    if (angle_depth == 0) return true;
                }
            },
            .punct_shr => { // '>>' closes two angle brackets in nested generics like Map<K, Set<V>>
                _ = c.advance();
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                    if (angle_depth <= 2) return true;
                    angle_depth -= 2;
                }
            },
            .punct_ushr => { // '>>>' closes three angle brackets
                _ = c.advance();
                if (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0) {
                    if (angle_depth <= 3) return true;
                    angle_depth -= 3;
                }
            },
            .punct_semi => {
                // Semicolons only appear inside `{ ... }` object types within `<...>`.
                if (brace_depth == 0) {
                    c.pos = saved;
                    return false;
                }
                _ = c.advance();
            },
            .punct_arrow => {
                // `=>` inside a function type `(x: T) => U` is not a closing `>`.
                _ = c.advance();
            },
            else => {
                _ = c.advance();
            },
        }
    }

    c.pos = saved;
    return false;
}

/// Strict variant of `skipAngleList` for ambiguous expression contexts
/// (`<Type>expr` assertions, `fn<T>(...)` calls, and `const f = box<T>;`
/// instantiation expressions): rejects JS value-only operators (`&&`, `||`,
/// `==`, `!=`, `===`, `!==`, `<=`, `>=`, `*`, `/`, `%`, `**`, `^`, `++`, `--`,
/// `+=`, etc.) at top level inside `<...>`, and rejects empty `<>`.
pub fn skipAngleListStrict(c: *Cursor) bool {
    if (c.cur().type != .punct_lt) return false;
    const saved = c.pos;
    _ = c.advance(); // '<'

    // Reject empty `<>`
    if (c.cur().type == .punct_gt) {
        c.pos = saved;
        return false;
    }

    var angle_depth: usize = 1;
    var paren_depth: usize = 0;
    var bracket_depth: usize = 0;
    var brace_depth: usize = 0;

    while (!c.isEof()) {
        const tt = c.cur().type;
        const at_top = (paren_depth == 0 and bracket_depth == 0 and brace_depth == 0);
        switch (tt) {
            .punct_lparen => {
                paren_depth += 1;
                _ = c.advance();
            },
            .punct_rparen => {
                if (paren_depth == 0) {
                    c.pos = saved;
                    return false;
                }
                paren_depth -= 1;
                _ = c.advance();
            },
            .punct_lbracket => {
                bracket_depth += 1;
                _ = c.advance();
            },
            .punct_rbracket => {
                if (bracket_depth == 0) {
                    c.pos = saved;
                    return false;
                }
                bracket_depth -= 1;
                _ = c.advance();
            },
            .punct_lbrace => {
                brace_depth += 1;
                _ = c.advance();
            },
            .punct_rbrace => {
                if (brace_depth == 0) {
                    c.pos = saved;
                    return false;
                }
                brace_depth -= 1;
                _ = c.advance();
            },
            .punct_lt => {
                if (at_top) angle_depth += 1;
                _ = c.advance();
            },
            .punct_gt => {
                _ = c.advance();
                if (at_top) {
                    angle_depth -= 1;
                    if (angle_depth == 0) return true;
                }
            },
            .punct_shr => {
                _ = c.advance();
                if (at_top) {
                    if (angle_depth <= 2) return true;
                    angle_depth -= 2;
                }
            },
            .punct_ushr => {
                _ = c.advance();
                if (at_top) {
                    if (angle_depth <= 3) return true;
                    angle_depth -= 3;
                }
            },
            .punct_semi,
            .punct_ampamp,
            .punct_pipepipe,
            .punct_question_question,
            .punct_eq,
            .punct_ne,
            .punct_eqeqeq,
            .punct_noteqeq,
            .punct_le,
            .punct_ge,
            .punct_star,
            .punct_slash,
            .punct_percent,
            .punct_starstar,
            .punct_caret,
            .punct_plusplus,
            .punct_minusminus,
            .punct_shl,
            .punct_plus_assign,
            .punct_minus_assign,
            .punct_star_assign,
            .punct_slash_assign,
            .punct_percent_assign,
            .punct_starstar_assign,
            .punct_amp_assign,
            .punct_pipe_assign,
            .punct_caret_assign,
            .punct_ampamp_assign,
            .punct_pipepipe_assign,
            .punct_question_question_assign,
            => {
                if (at_top) {
                    c.pos = saved;
                    return false;
                }
                _ = c.advance();
            },
            .punct_plus, .punct_minus => {
                if (at_top) {
                    // Only allow +/- immediately before a numeric/bigint literal type (`-1`, `+1`).
                    const nxt = c.peek(1).type;
                    if (nxt != .numeric_literal and nxt != .bigint_literal) {
                        c.pos = saved;
                        return false;
                    }
                }
                _ = c.advance();
            },
            else => {
                _ = c.advance();
            },
        }
    }

    c.pos = saved;
    return false;
}

/// Skips a full TypeScript type expression:
/// - unions (`|`), intersections (`&`), leading `|` / `&`
/// - conditional types (`T extends U ? X : Y`)
/// - function & constructor types (`<T>(a: T) => U`, `new (a: T) => U`, `abstract new ...`)
/// - prefix type operators (`keyof`, `readonly`, `unique`, `typeof`, `infer`, `asserts`)
/// - type predicates (`x is T`, `asserts x is T`)
/// - postfix `[]`, `[K]`, `?` (tuple optional)
/// - primary types: qualified names `A.B<T>`, literals, `{ ... }`, `[ ... ]`, `( ... )`, template literal types
pub fn skipType(c: *Cursor) bool {
    return skipConditionalType(c);
}

/// Like `skipType`, but stops before `=` (useful in variable/parameter annotations
/// like `const x: number = 1` or `function f(a: number = 1)` where `=` starts the
/// JS initializer, not part of the type).
pub fn skipTypeAnnotation(c: *Cursor) bool {
    return skipType(c);
}

fn skipConditionalType(c: *Cursor) bool {
    if (!skipUnionOrIntersection(c)) return false;

    // `T extends U ? X : Y`
    if (c.cur().type == .keyword_extends and !c.cur().had_lt) {
        const saved = c.pos;
        _ = c.advance(); // 'extends'
        if (!skipUnionOrIntersection(c)) {
            c.pos = saved;
            return true;
        }
        if (c.cur().type == .punct_question) {
            _ = c.advance(); // '?'
            _ = skipConditionalType(c);
            if (c.cur().type == .punct_colon) {
                _ = c.advance(); // ':'
                _ = skipConditionalType(c);
            }
            return true;
        }
        c.pos = saved;
    }

    // Type predicate: `x is T`
    if (c.isIdent("is") and !c.cur().had_lt) {
        _ = c.advance();
        _ = skipType(c);
    }

    return true;
}

fn skipUnionOrIntersection(c: *Cursor) bool {
    // Leading `|` or `&` is valid in TypeScript (`type T = | A | B`).
    if (c.cur().type == .punct_pipe or c.cur().type == .punct_amp) {
        _ = c.advance();
    }

    if (!skipUnaryOrFunctionType(c)) return false;

    while (c.cur().type == .punct_pipe or c.cur().type == .punct_amp) {
        _ = c.advance();
        if (!skipUnaryOrFunctionType(c)) break;
    }
    return true;
}

fn skipUnaryOrFunctionType(c: *Cursor) bool {
    // Prefix type operators: `readonly`, `keyof`, `unique`, `infer`, `typeof`, `asserts`, `abstract`
    while (true) {
        if (c.cur().type == .keyword_typeof) {
            _ = c.advance();
            // `typeof import("...")` or `typeof a.b.c<T>`
            if (c.cur().type == .keyword_import) {
                _ = c.advance();
                _ = skipBalanced(c, .punct_lparen, .punct_rparen);
                skipTypeSuffixes(c);
                return true;
            }
            continue;
        }
        if (c.isIdent("infer") and c.peek(1).type == .identifier and !c.peek(1).had_lt) {
            _ = c.advance(); // 'infer'
            _ = c.advance(); // type parameter name
            // TS 4.7+: `infer T extends Constraint` (only consume `extends` if NOT followed by `?` conditional on outer level,
            // wait: `T extends U ? X : Y` vs `infer T extends Constraint ? X : Y` — parse constraint up to `?` or delimiter)
            if (c.cur().type == .keyword_extends and !c.cur().had_lt) {
                const saved = c.pos;
                _ = c.advance(); // 'extends'
                if (!skipUnionOrIntersection(c)) {
                    c.pos = saved;
                }
            }
            return true;
        }
        if (c.isIdent("readonly") or c.isIdent("keyof") or c.isIdent("unique")) {
            // Only treat as prefix operator if not followed by a delimiter that means it's a type name itself.
            const next_t = c.peek(1).type;
            if (next_t != .punct_comma and next_t != .punct_rparen and next_t != .punct_rbracket and
                next_t != .punct_rbrace and next_t != .punct_semi and next_t != .punct_assign and
                next_t != .punct_pipe and next_t != .punct_amp and next_t != .punct_gt and
                next_t != .punct_shr and next_t != .punct_ushr and next_t != .eof)
            {
                _ = c.advance();
                continue;
            }
        }
        if (c.isIdent("asserts")) {
            const next_t = c.peek(1).type;
            if (next_t == .identifier or next_t == .keyword_this) {
                _ = c.advance(); // 'asserts'
                _ = c.advance(); // param name or 'this'
                if (c.isIdent("is") and !c.cur().had_lt) {
                    _ = c.advance();
                    _ = skipType(c);
                }
                return true;
            }
        }
        if (c.isIdent("abstract") and c.peek(1).type == .keyword_new) {
            _ = c.advance(); // 'abstract'
            // falls through to `new` below
        }
        break;
    }

    // Constructor type: `new <T>(...) => R`
    if (c.cur().type == .keyword_new) {
        _ = c.advance();
        if (c.cur().type == .punct_lt) _ = skipAngleList(c);
        if (c.cur().type == .punct_lparen) {
            _ = skipBalanced(c, .punct_lparen, .punct_rparen);
            if (c.cur().type == .punct_arrow) {
                _ = c.advance();
                return skipType(c);
            }
        }
        return true;
    }

    // Generic function type: `<T>(...) => R`
    if (c.cur().type == .punct_lt) {
        const saved = c.pos;
        if (skipAngleList(c) and c.cur().type == .punct_lparen) {
            if (skipBalanced(c, .punct_lparen, .punct_rparen) and c.cur().type == .punct_arrow) {
                _ = c.advance();
                return skipType(c);
            }
        }
        c.pos = saved;
    }

    // Parenthesized type or function type: `(T)` or `(a: T) => U`
    if (c.cur().type == .punct_lparen) {
        if (!skipBalanced(c, .punct_lparen, .punct_rparen)) return false;
        if (c.cur().type == .punct_arrow) {
            _ = c.advance();
            return skipType(c);
        }
        skipTypeSuffixes(c);
        return true;
    }

    if (!skipPrimaryType(c)) return false;
    skipTypeSuffixes(c);
    return true;
}

fn skipPrimaryType(c: *Cursor) bool {
    switch (c.cur().type) {
        .punct_lbrace => return skipBalanced(c, .punct_lbrace, .punct_rbrace),
        .punct_lbracket => return skipBalanced(c, .punct_lbracket, .punct_rbracket),
        .string_literal,
        .numeric_literal,
        .bigint_literal,
        .template_no_substitution,
        .keyword_true,
        .keyword_false,
        .keyword_null,
        .keyword_void,
        .keyword_this,
        .keyword_yield,
        => {
            _ = c.advance();
            return true;
        },
        // Negative numeric/bigint literal type: `-1`, `-1n`
        .punct_minus, .punct_plus => {
            if (c.peek(1).type == .numeric_literal or c.peek(1).type == .bigint_literal) {
                _ = c.advance();
                _ = c.advance();
                return true;
            }
            return false;
        },
        // Template literal type: `` `foo_${T}_bar` ``
        .template_head => {
            _ = c.advance();
            var tmpl_depth: usize = 1;
            while (!c.isEof() and tmpl_depth > 0) {
                if (c.cur().type == .template_head) {
                    tmpl_depth += 1;
                    _ = c.advance();
                    continue;
                }
                if (c.cur().type == .template_middle) {
                    _ = c.advance();
                    continue;
                }
                if (c.cur().type == .template_tail) {
                    tmpl_depth -= 1;
                    _ = c.advance();
                    continue;
                }
                _ = c.advance();
            }
            return true;
        },
        // `import("mod").Type<T>`
        .keyword_import => {
            _ = c.advance();
            if (!skipBalanced(c, .punct_lparen, .punct_rparen)) return false;
            while (c.cur().type == .punct_dot) {
                _ = c.advance();
                if (!c.isEof()) _ = c.advance();
            }
            if (c.cur().type == .punct_lt) _ = skipAngleList(c);
            return true;
        },
        .identifier => {
            _ = c.advance();
            // Qualified type name: `Foo.Bar.Baz`
            while (c.cur().type == .punct_dot) {
                _ = c.advance();
                if (!c.isEof()) _ = c.advance();
            }
            // Generic type arguments: `Map<string, number>`
            if (c.cur().type == .punct_lt and !c.cur().had_lt) {
                _ = skipAngleList(c);
            }
            return true;
        },
        else => return false,
    }
}

/// Skips postfix type suffixes: `[]`, `[K]`, `.Prop`, `<Args>` after indexed/import types.
fn skipTypeSuffixes(c: *Cursor) void {
    while (!c.isEof()) {
        if (c.cur().type == .punct_lbracket and !c.cur().had_lt) {
            if (!skipBalanced(c, .punct_lbracket, .punct_rbracket)) break;
            continue;
        }
        if (c.cur().type == .punct_dot) {
            _ = c.advance();
            if (!c.isEof()) _ = c.advance();
            if (c.cur().type == .punct_lt and !c.cur().had_lt) {
                _ = skipAngleList(c);
            }
            continue;
        }
        break;
    }
}
