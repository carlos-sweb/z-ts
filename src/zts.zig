//! z-ts: fast TypeScript type-stripping pre-processor built on `z-lexer`.
//!
//! Replaces erasable TypeScript type syntax with ASCII spaces while preserving
//! all line terminators (`\n`, `\r`) 1:1 so runtime stack traces and diagnostics
//! keep the original line and column numbers without source maps.
const std = @import("std");
const Allocator = std.mem.Allocator;
const zlexer = @import("zlexer");
const stripper = @import("stripper.zig");

pub const version = "0.4.0";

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
    /// Automatically elide `import` bindings that are never referenced as runtime
    /// values (e.g. `import { MyInterface, myFn } from './mod'` without `type`),
    /// matching `tsc`/Bun/esbuild behavior. When `null` (default), enabled
    /// automatically when `erasable_only == false` and disabled in strict Node
    /// `erasable_only == true` mode. Side-effect imports (`import './a'`) and
    /// empty imports (`import {} from './a'`) are never elided.
    elide_unused_imports: ?bool = null,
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
    return stripper.strip(allocator, source, options);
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
