//! z-ts: fast TypeScript type-stripping pre-processor built on `z-lexer`.
//!
//! Replaces erasable TypeScript type syntax with ASCII spaces while preserving
//! all line terminators (`\n`, `\r`) 1:1 so runtime stack traces and diagnostics
//! keep the original line and column numbers without source maps.
const std = @import("std");
const Allocator = std.mem.Allocator;
const zlexer = @import("zlexer");

pub const version = "0.1.0";

pub const StripError = error{
    OutOfMemory,
    LexError,
    UnsupportedSyntax,
    UnexpectedToken,
};

pub const Diagnostic = struct {
    line: u32 = 0,
    column: u32 = 0,
    message: []const u8 = "",
};

pub const Options = struct {
    /// Reject non-erasable TypeScript syntax (`enum`, `namespace`, parameter
    /// properties) with `error.UnsupportedSyntax` (Node 22 `erasableSyntaxOnly`
    /// semantics).
    erasable_only: bool = true,
    /// Optional diagnostic populated when returning an error.
    diagnostic: ?*Diagnostic = null,
};

/// Returns true when `path` has a TypeScript extension (`.ts`, `.mts`, `.cts`).
/// Declaration files (`.d.ts`, `.d.mts`, `.d.cts`) also match and strip cleanly
/// to whitespace/empty modules.
pub fn isTypeScriptPath(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".ts") or
        std.mem.endsWith(u8, path, ".mts") or
        std.mem.endsWith(u8, path, ".cts");
}

/// Strips erasable TypeScript syntax from `source`, returning a newly allocated
/// JS source buffer of identical byte length (with line terminators preserved).
/// Caller owns the returned slice.
pub fn stripTypes(allocator: Allocator, source: []const u8) StripError![]u8 {
    return stripTypesWithOptions(allocator, source, .{});
}

/// Like `stripTypes`, with explicit `Options`.
pub fn stripTypesWithOptions(allocator: Allocator, source: []const u8, options: Options) StripError![]u8 {
    _ = options;
    // Validate lexical structure via z-lexer (scaffold; stripping passes arrive in Phase 1-3).
    var lexer = zlexer.Lexer.init(allocator, source);
    while (true) {
        var tok = lexer.nextToken(.regex_allowed) catch return error.LexError;
        defer tok.deinit(allocator);
        if (tok.type == .eof) break;
    }
    return try allocator.dupe(u8, source);
}

/// Helper: blanks `buf[start..end]` with ASCII spaces while preserving `\n` and `\r`.
pub fn blankRange(buf: []u8, start: usize, end: usize) void {
    const lo = @min(start, buf.len);
    const hi = @min(end, buf.len);
    for (buf[lo..hi]) |*b| {
        if (b.* != '\n' and b.* != '\r') b.* = ' ';
    }
}

test "isTypeScriptPath detects .ts/.mts/.cts only" {
    try std.testing.expect(isTypeScriptPath("app.ts"));
    try std.testing.expect(isTypeScriptPath("dir/mod.mts"));
    try std.testing.expect(isTypeScriptPath("cjs.cts"));
    try std.testing.expect(!isTypeScriptPath("app.js"));
    try std.testing.expect(!isTypeScriptPath("app.mjs"));
    try std.testing.expect(!isTypeScriptPath("notes.txt"));
}

test "blankRange preserves newlines" {
    var buf = "const x: number\n  = 1;".*;
    blankRange(&buf, 7, 17);
    try std.testing.expectEqualStrings("const x        \n  = 1;", &buf);
}
