const std = @import("std");
const testing = std.testing;
const zts = @import("zts");

fn expectStripped(source: []const u8, expected: []const u8) !void {
    const out = try zts.stripTypes(testing.allocator, source);
    defer testing.allocator.free(out);
    try testing.expectEqual(source.len, out.len);
    try testing.expectEqualStrings(expected, out);
}

fn countLines(s: []const u8) usize {
    return std.mem.count(u8, s, "\n");
}

test "plain JS passes through unchanged" {
    const src = "const x = 1 + 2;\nconsole.log(x);\n";
    try expectStripped(src, src);
}

test "Phase 1: interface declaration stripped preserving lines" {
    const src =
        \\interface User<T> extends Base, Auditable<T> {
        \\  readonly id: number;
        \\  name?: string;
        \\}
        \\const ok = true;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.endsWith(u8, out, "\nconst ok = true;"));
    try testing.expect(std.mem.indexOf(u8, out, "interface") == null);
}

test "Phase 1: export interface and export default interface" {
    const src =
        \\export interface A { x: number }
        \\export default interface B { y: string }
        \\export const z = 1;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "interface") == null);
    try testing.expect(std.mem.endsWith(u8, out, "\nexport const z = 1;"));
}

test "Phase 1: type alias with unions, generics, conditional, and ASI" {
    const src =
        \\type ID = string | number
        \\export type Result<T, E = Error> =
        \\  | { ok: true; value: T }
        \\  | { ok: false; error: E };
        \\type IsStr<T> = T extends string ? true : false;
        \\const r = 42;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "Result") == null);
    try testing.expect(std.mem.indexOf(u8, out, "IsStr") == null);
    try testing.expect(std.mem.endsWith(u8, out, "\nconst r = 42;"));
}

test "Phase 1: contextual keywords used as JS identifiers are NOT stripped" {
    const src =
        \\const type = 1;
        \\const interface = 2;
        \\const declare = 3;
        \\type
        \\  = 4;
    ;
    try expectStripped(src, src);
}

test "Phase 1: declare statements (const, function, class, module, global, enum)" {
    const src =
        \\declare const VERSION: string;
        \\declare function log(msg: string): void;
        \\declare abstract class Foo<T> { bar(): T; }
        \\declare module "virtual:mod" { export const x: number; }
        \\declare global { interface Window { z: number } }
        \\declare enum Ambient { A, B }
        \\console.log(1);
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "declare") == null);
    try testing.expect(std.mem.endsWith(u8, out, "\nconsole.log(1);"));
}

test "Phase 1: import type and export type" {
    const src =
        \\import type { Foo, Bar } from './types.ts';
        \\import type DefaultType from './def.ts';
        \\import type * as NS from './ns.ts';
        \\export type { Foo } from './types.ts';
        \\export type * as Types from './types.ts';
        \\export const live = 1;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "import") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Types") == null);
    try testing.expect(std.mem.endsWith(u8, out, "\nexport const live = 1;"));
}

test "Phase 1: import value named 'type' is preserved" {
    const src =
        \\import type from './a.js';
        \\import { type, type as t } from './b.js';
    ;
    try expectStripped(src, src);
}

test "Phase 1: inline type specifiers in import and export" {
    const src =
        \\import { type A, b, type C as D } from './m.ts';
        \\import { type OnlyType } from './only.ts';
        \\import def, { type OnlyNamed } from './def.ts';
        \\export { type X, y };
        \\export { type AllType };
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    // Mixed import preserves `b` and blanks `type A,` and `, type C as D`.
    try testing.expect(std.mem.indexOf(u8, out, "import {         b              } from './m.ts';") != null);
    // All-type import is completely blanked.
    try testing.expect(std.mem.indexOf(u8, out, "./only.ts") == null);
    // Default + all-type named keeps default import and blanks `, { type OnlyNamed }`.
    try testing.expect(std.mem.indexOf(u8, out, "import def                     from './def.ts';") != null);
    // Mixed export keeps `y`, all-type export is completely blanked.
    try testing.expect(std.mem.indexOf(u8, out, "export {         y };") != null);
    try testing.expect(std.mem.indexOf(u8, out, "AllType") == null);
}

test "Phase 1: non-erasable enum and namespace return UnsupportedSyntax with line/col" {
    var diag: zts.Diagnostic = .{};
    try testing.expectError(
        error.UnsupportedSyntax,
        zts.stripTypesWithOptions(testing.allocator, "const a = 1;\nenum Color { Red }\n", .{ .diagnostic = &diag }),
    );
    try testing.expectEqual(@as(u32, 2), diag.line);

    diag = .{};
    try testing.expectError(
        error.UnsupportedSyntax,
        zts.stripTypesWithOptions(testing.allocator, "export namespace Foo { export const x = 1; }\n", .{ .diagnostic = &diag }),
    );
    try testing.expectEqual(@as(u32, 1), diag.line);
}

test "Phase 1: regex and nested template literals stay intact" {
    const src =
        \\interface Unused { a: number }
        \\const re = /foo\/bar/g;
        \\const s = `a ${`b ${1 + 2}`} c`;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "const re = /foo\\/bar/g;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const s = `a ${`b ${1 + 2}`} c`;") != null);
}
