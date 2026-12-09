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
