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

test "Phase 2: variable type annotations, definite assignment, destructuring, and for-loops" {
    const src =
        \\const port: number = 8080;
        \\let user: string | null = null, count: number = 0;
        \\let late!: Map<string, number[]>;
        \\const { a, b = 1 }: { a: string; b?: number } = obj;
        \\const [x, y]: [number, string] = pair;
        \\for (let i: number = 0; i < 10; i++) {}
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "const port         = 8080;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let user                = null, count         = 0;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "let late                        ;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const { a, b = 1 }                            = obj;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const [x, y]                   = pair;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "for (let i         = 0; i < 10; i++) {}") != null);
}

test "Phase 2: function params, optional ?, rest, this param, generics, return type, predicates" {
    const src =
        \\function greet<T extends string>(this: Ctx, name: T, excited?: boolean, ...tags: string[]): string {
        \\  return name;
        \\}
        \\function isStr(v: unknown): v is string { return typeof v === 'string'; }
        \\function assertOk(v: unknown): asserts v { if (!v) throw new Error(); }
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "extends") == null);
    try testing.expect(std.mem.indexOf(u8, out, "this: Ctx") == null);
    try testing.expect(std.mem.indexOf(u8, out, "excited?") == null);
    try testing.expect(std.mem.indexOf(u8, out, "v is string") == null);
    try testing.expect(std.mem.indexOf(u8, out, "asserts v") == null);
    try testing.expect(std.mem.indexOf(u8, out, "return typeof v === 'string';") != null);
}

test "Phase 2: function overloads stripped while keeping implementation" {
    const src =
        \\export function parseVal(v: string): number;
        \\export function parseVal(v: number): string;
        \\export function parseVal(v: string | number): string | number {
        \\  return v;
        \\}
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    // Only the implementation's `export function parseVal` survives.
    const needle = "export function parseVal";
    const first = std.mem.indexOf(u8, out, needle) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.indexOfPos(u8, out, first + needle.len, "parseVal") == null);
    try testing.expect(std.mem.indexOf(u8, out, "return v;") != null);
}

test "Phase 2: arrow functions, generic arrows, and ternaries disambiguated" {
    const src =
        \\const add = (a: number, b: number = 1): number => a + b;
        \\const id = <T extends object>(v: T): T => v;
        \\const tern = (cond) ? a : b;
        \\try {} catch (e: unknown) {}
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "const add = (a        , b         = 1)         => a + b;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const id =                   (v   )    => v;") != null);
    // Ternary MUST stay completely untouched!
    try testing.expect(std.mem.indexOf(u8, out, "const tern = (cond) ? a : b;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "try {} catch (e         ) {}") != null);
}

test "Phase 3: as, as const, satisfies, non-null assertion !, and prefix ! preserved" {
    const src =
        \\const raw = JSON.parse(text) as Config;
        \\const arr = [1, 2, 3] as const;
        \\const strict = { host: 'localhost' } satisfies Config;
        \\const len = user!.name!.length;
        \\const neg = !flag && a !== b && c != d;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "const raw = JSON.parse(text)          ;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const arr = [1, 2, 3]         ;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const strict = { host: 'localhost' }                 ;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const len = user .name .length;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const neg = !flag && a !== b && c != d;") != null);
}

test "Phase 3: generic call/new/tagged-template vs comparison operators" {
    const src =
        \\const x = first<number>([1, 2, 3]);
        \\const m = new Map<string, Array<number>>();
        \\const t = tag<string>`hello`;
        \\const cmp = a < b && c > d;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "const x = first        ([1, 2, 3]);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const m = new Map                       ();") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const t = tag        `hello`;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const cmp = a < b && c > d;") != null);
}

test "Phase 3: classes with abstract, generics, implements, member modifiers, fields, overloads, index sig" {
    const src =
        \\export abstract class Service<T> extends Base<T> implements Plugin, Disposable {
        \\  public readonly name: string;
        \\  private cache!: Map<string, T>;
        \\  protected count: number = 0;
        \\  [key: string]: unknown;
        \\  constructor(name: string) {
        \\    super();
        \\    this.name = name;
        \\  }
        \\  override toString(): string { return this.name; }
        \\  abstract run(input: T): void;
        \\  handle(x: string): void;
        \\  handle(x: string | number): void { console.log(x); }
        \\}
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "abstract") == null);
    try testing.expect(std.mem.indexOf(u8, out, "implements") == null);
    try testing.expect(std.mem.indexOf(u8, out, "public") == null);
    try testing.expect(std.mem.indexOf(u8, out, "readonly") == null);
    try testing.expect(std.mem.indexOf(u8, out, "private") == null);
    try testing.expect(std.mem.indexOf(u8, out, "protected") == null);
    try testing.expect(std.mem.indexOf(u8, out, "override") == null);
    try testing.expect(std.mem.indexOf(u8, out, "[key: string]") == null);
    try testing.expect(std.mem.indexOf(u8, out, "this.name = name;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "toString()         { return this.name; }") != null);
    try testing.expect(std.mem.indexOf(u8, out, "console.log(x);") != null);
}

test "Phase 3: constructor parameter properties rejected in erasable_only mode" {
    var diag: zts.Diagnostic = .{};
    const src =
        \\class Point {
        \\  constructor(public x: number) {}
        \\}
    ;
    try testing.expectError(
        error.UnsupportedSyntax,
        zts.stripTypesWithOptions(testing.allocator, src, .{ .diagnostic = &diag }),
    );
    try testing.expectEqual(@as(u32, 2), diag.line);
}
