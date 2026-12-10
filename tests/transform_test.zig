//! Hito 2 transformation tests (`erasable_only = false`, Node `--experimental-transform-types` parity):
//! - `enum` (numeric auto-increment, negative init, reverse mapping, string, member references, export)
//! - constructor parameter properties (plain class + subclass with `super(...)`)
//! - `namespace` (simple, exported, nested dotted `A.B`, with inner types/functions/classes/enums)
const std = @import("std");
const testing = std.testing;
const zts = @import("zts");

fn transformTs(source: []const u8) ![]u8 {
    return zts.stripTypesWithOptions(testing.allocator, source, .{ .erasable_only = false });
}

test "Transform: numeric, string, and computed enum with reverse mapping" {
    const src =
        \\enum Status {
        \\  Pending,
        \\  Active = 5,
        \\  Next,
        \\  Flags = Pending | Active,
        \\  Done = "DONE",
        \\}
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "var Status; (function (Status)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Status[Status[\"Pending\"] = 0] = \"Pending\";") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Status[Status[\"Active\"] = 5] = \"Active\";") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Status[Status[\"Next\"] = 6] = \"Next\";") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Status[Status[\"Flags\"] = Status.Pending | Status.Active] = \"Flags\";") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Status[\"Done\"] = \"DONE\";") != null);
}

test "Transform: export enum and const enum" {
    const src =
        \\export enum Dir { Up = -1, Down }
        \\const enum Bit { A = 1, B = 2 }
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "export var Dir;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Dir[Dir[\"Up\"] = -1] = \"Up\";") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Dir[Dir[\"Down\"] = 0] = \"Down\";") != null);
    try testing.expect(std.mem.indexOf(u8, out, "var Bit;") != null);
}

test "Transform: constructor parameter properties in base class and subclass with super()" {
    const src =
        \\class Point {
        \\  constructor(public x: number, private readonly y: number = 0) {}
        \\}
        \\class Point3D extends Point {
        \\  constructor(x: number, y: number, public z: number) {
        \\    super(x, y);
        \\    this.z += 1;
        \\  }
        \\}
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "public") == null);
    try testing.expect(std.mem.indexOf(u8, out, "private") == null);
    try testing.expect(std.mem.indexOf(u8, out, "readonly") == null);
    try testing.expect(std.mem.indexOf(u8, out, "{ this.x = x; this.y = y;}") != null);
    // In subclass, `this.z = z;` MUST come AFTER `super(x, y);` and BEFORE `this.z += 1;`.
    const super_idx = std.mem.indexOf(u8, out, "super(x, y);").?;
    const z_assign_idx = std.mem.indexOf(u8, out, "this.z = z;").?;
    const z_inc_idx = std.mem.indexOf(u8, out, "this.z += 1;").?;
    try testing.expect(super_idx < z_assign_idx);
    try testing.expect(z_assign_idx < z_inc_idx);
}

test "Transform: namespace and dotted namespace A.B with exported members" {
    const src =
        \\export namespace MathUtils.Geo {
        \\  export const PI: number = 3.14;
        \\  export function area(r: number): number { return PI * r * r; }
        \\  export enum Kind { Circle, Square }
        \\}
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "export var MathUtils;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Geo = MathUtils.Geo || (MathUtils.Geo = {})") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Geo.PI = PI;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Geo.area = area;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Kind = Geo.Kind || (Geo.Kind = {})") != null);
}

test "Transform: erasable-only files produce identical 1:1 output even with erasable_only = false" {
    const src =
        \\interface Foo { a: number }
        \\const x: number = 42;
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expectEqual(src.len, out.len);
    try testing.expect(std.mem.indexOf(u8, out, "const x         = 42;") != null);
}

test "Transform: enum constant expression evaluator and auto-increment" {
    const src =
        \\enum Flags {
        \\  A = 1 << 2,
        \\  B = A | 1,
        \\  C,
        \\  D = (B + 1) * 2,
        \\  E,
        \\}
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "Flags[Flags[\"C\"] = 6] = \"C\";") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Flags[Flags[\"E\"] = 13] = \"E\";") != null);
}

test "Transform: declaration merging function/class + namespace omits duplicate var" {
    const src =
        \\function greet(name: string): string { return name; }
        \\namespace greet {
        \\  export const version: number = 2;
        \\}
        \\class Widget {}
        \\namespace Widget {
        \\  export const tag: string = "w";
        \\}
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "var greet") == null);
    try testing.expect(std.mem.indexOf(u8, out, "var Widget") == null);
    try testing.expect(std.mem.indexOf(u8, out, "(function (greet)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "(function (Widget)") != null);
}

test "Transform: enum and namespace preserve trailing line count" {
    const src =
        \\enum E {
        \\  A,
        \\  B,
        \\  C,
        \\}
        \\const line6 = 6;
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expectEqual(std.mem.count(u8, src, "\n"), std.mem.count(u8, out, "\n"));
    try testing.expect(std.mem.endsWith(u8, out, "\nconst line6 = 6;"));
}

test "Elision: unused type-only imports elided automatically without 'type' keyword" {
    const src =
        \\import { CfgType, loadConfig, Unused as Alias } from './config.ts';
        \\import OnlyType from './only_type.ts';
        \\import * as TypesNS from './types_ns.ts';
        \\import './side_effect.ts';
        \\import {} from './empty_effect.ts';
        \\const cfg: CfgType = loadConfig();
        \\const x: OnlyType = cfg as TypesNS.Foo;
        \\console.log(cfg, x);
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expectEqual(std.mem.count(u8, src, "\n"), std.mem.count(u8, out, "\n"));
    // `loadConfig` stays, `CfgType` and `Unused as Alias` are elided.
    try testing.expect(std.mem.indexOf(u8, out, "loadConfig") != null);
    try testing.expect(std.mem.indexOf(u8, out, "CfgType") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Unused") == null);
    // All-type default and namespace imports are completely elided.
    try testing.expect(std.mem.indexOf(u8, out, "./only_type.ts") == null);
    try testing.expect(std.mem.indexOf(u8, out, "./types_ns.ts") == null);
    // Side-effect imports are NEVER elided.
    try testing.expect(std.mem.indexOf(u8, out, "import './side_effect.ts';") != null);
    try testing.expect(std.mem.indexOf(u8, out, "import {} from './empty_effect.ts';") != null);
}

test "Elision: imports referenced inside transformed enum/namespace are preserved" {
    const src =
        \\import { BASE, Helper, OnlyType } from './base.ts';
        \\enum E { A = BASE }
        \\namespace N { export const x: OnlyType = Helper(); }
        \\console.log(E.A, N.x);
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    try testing.expect(std.mem.indexOf(u8, out, "BASE") != null);
    try testing.expect(std.mem.indexOf(u8, out, "Helper") != null);
    try testing.expect(std.mem.indexOf(u8, out, "OnlyType") == null);
}

test "Transform: ASI function overloads inside namespace and typed defaults inside destructuring" {
    const src =
        \\export namespace Result {
        \\  export function combine<T>(list: T[]): T
        \\  export function combine<T>(list: readonly T[]): T
        \\  export function combine<T>(list: readonly T[]): T {
        \\    const { fn = (v: unknown) => v, arr: [first = (x: number): number => x] = [] } = cfg;
        \\    return fn(first(list[0])) as T;
        \\  }
        \\}
    ;
    const out = try transformTs(src);
    defer testing.allocator.free(out);
    // No stray `export function` inside the namespace IIFE.
    try testing.expect(std.mem.indexOf(u8, out, "export function") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Result.combine = combine;") != null);
    // Typed arrow defaults inside destructuring were stripped cleanly.
    try testing.expect(std.mem.indexOf(u8, out, ": unknown") == null);
    try testing.expect(std.mem.indexOf(u8, out, ": number") == null);
    try testing.expect(std.mem.indexOf(u8, out, "as T") == null);
}
