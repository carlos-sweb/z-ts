//! Node.js `--experimental-strip-types` (default mode) parity test suite.
//!
//! Covers every erasable TypeScript construct supported by Node 22.18+/23.6+/24:
//! - typed object literal methods, getters, setters, computed keys, async/generator
//! - legacy angle-bracket type assertions `<Type>expr`
//! - ES2025 `using` / `await using` with type annotations
//! - Stage 3 `accessor` class fields with type annotations
//! - TS 4.7+ instantiation expressions (`const f = box<number>;`)
//! - `async` generic arrow functions (`async <T>(x: T): Promise<T> => ...`)
//! - import attributes on `import type`, side-effect imports preserved
//! - complex nested types, line-number preservation 1:1, and negative non-erasable cases
const std = @import("std");
const testing = std.testing;
const zts = @import("zts");

fn countLines(s: []const u8) usize {
    return std.mem.count(u8, s, "\n");
}

test "Node parity: typed object literal methods, getters, setters, async, generator, computed" {
    const src =
        \\const obj = {
        \\  value: 10,
        \\  add<T extends number>(a: T, b?: number): number {
        \\    return a + (b ?? this.value);
        \\  },
        \\  async fetch(url: string): Promise<string> {
        \\    return url;
        \\  },
        \\  *gen(n: number): Generator<number> {
        \\    yield n;
        \\  },
        \\  get current(): number { return this.value; },
        \\  set current(v: number) { this.value = v; },
        \\  ['comp']<U>(x: U): U { return x; },
        \\};
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "value: 10,") != null);
    try testing.expect(std.mem.indexOf(u8, out, "extends number") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Promise<string>") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Generator<number>") == null);
    try testing.expect(std.mem.indexOf(u8, out, "get current()         { return this.value; },") != null);
    try testing.expect(std.mem.indexOf(u8, out, "set current(v        ) { this.value = v; },") != null);
    try testing.expect(std.mem.indexOf(u8, out, "['comp']   (x   )    { return x; },") != null);
}

test "Node parity: legacy angle-bracket type assertions <Type>expr vs comparisons" {
    const src =
        \\const a = <number>raw;
        \\const b = <Record<string, number>>{ x: 1 };
        \\const c = <const>[1, 2, 3];
        \\const d = (<string>val).toUpperCase();
        \\const cmp1 = x < y && z > w;
        \\const cmp2 = x < y + 1;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "const a =         raw;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const b =                         { x: 1 };") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const c =        [1, 2, 3];") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const d = (        val).toUpperCase();") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const cmp1 = x < y && z > w;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const cmp2 = x < y + 1;") != null);
}

test "Node parity: ES2025 using and await using with type annotations" {
    const src =
        \\{
        \\  using handle: Disposable = open();
        \\  await using asyncHandle: AsyncDisposable = openAsync();
        \\  const using = 1;
        \\}
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "using handle             = open();") != null);
    try testing.expect(std.mem.indexOf(u8, out, "await using asyncHandle                  = openAsync();") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const using = 1;") != null);
}

test "Node parity: Stage 3 class accessor fields preserve accessor keyword" {
    const src =
        \\class Counter {
        \\  public accessor count: number = 0;
        \\  static accessor label?: string;
        \\}
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "accessor count         = 0;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "static accessor label         ;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "public") == null);
}

test "Node parity: TS 4.7 instantiation expressions" {
    const src =
        \\const strBox = makeBox<string>;
        \\const mapCtor = Map<string, number>;
        \\const bound = identity<number>.bind(null);
        \\const arr = [identity<string>, identity<number>];
        \\const notGeneric = a < b && c > d;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "const strBox = makeBox        ;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const mapCtor = Map                ;") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const bound = identity        .bind(null);") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const arr = [identity        , identity        ];") != null);
    try testing.expect(std.mem.indexOf(u8, out, "const notGeneric = a < b && c > d;") != null);
}

test "Node parity: async generic arrow functions and callbacks" {
    const src =
        \\const load = async <T extends object>(id: string): Promise<T> => fetch(id) as Promise<T>;
        \\const res = items.map(async (x: number): Promise<number> => x * 2);
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "extends object") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Promise<T>") == null);
    try testing.expect(std.mem.indexOf(u8, out, "Promise<number>") == null);
    try testing.expect(std.mem.indexOf(u8, out, "=> fetch(id)") != null);
    try testing.expect(std.mem.indexOf(u8, out, "=> x * 2)") != null);
}

test "Node parity: import attributes on import type and side-effect imports preserved" {
    const src =
        \\import './polyfill.ts';
        \\import {} from './side-effect.ts';
        \\import type pkg from './package.json' with { type: 'json' };
        \\import { type A, real } from './mod.ts' with { type: 'js' };
        \\export const ok = real;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "import './polyfill.ts';") != null);
    try testing.expect(std.mem.indexOf(u8, out, "import {} from './side-effect.ts';") != null);
    try testing.expect(std.mem.indexOf(u8, out, "package.json") == null);
    try testing.expect(std.mem.indexOf(u8, out, "import {         real } from './mod.ts' with { type: 'js' };") != null);
}

test "Node parity: line numbers preserved 1:1 across multiline TS constructs" {
    const src =
        \\interface Multi {
        \\  a: string;
        \\  b: number;
        \\}
        \\type Alias =
        \\  | { kind: 'a'; value: number }
        \\  | { kind: 'b'; value: string };
        \\const line8 = 8;
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(src.len, out.len);
    try testing.expectEqual(@as(usize, 7), countLines(out));
    // Verify `const line8 = 8;` starts at the exact same byte offset as in `src`.
    const orig_idx = std.mem.indexOf(u8, src, "const line8 = 8;").?;
    const out_idx = std.mem.indexOf(u8, out, "const line8 = 8;").?;
    try testing.expectEqual(orig_idx, out_idx);
}

test "Node parity: non-erasable constructs rejected with accurate line numbers" {
    const cases = [_]struct { src: []const u8, line: u32 }{
        .{ .src = "enum E { A }\n", .line = 1 },
        .{ .src = "\nconst enum CE { A = 1 }\n", .line = 2 },
        .{ .src = "\n\nnamespace N { export const x = 1; }\n", .line = 3 },
        .{ .src = "import x = require('./a');\n", .line = 1 },
        .{ .src = "export = 42;\n", .line = 1 },
        .{ .src = "class C {\n  constructor(private readonly x: number) {}\n}\n", .line = 2 },
    };
    for (cases) |c| {
        var diag: zts.Diagnostic = .{};
        try testing.expectError(
            error.UnsupportedSyntax,
            zts.stripTypesWithOptions(testing.allocator, c.src, .{ .diagnostic = &diag }),
        );
        try testing.expectEqual(c.line, diag.line);
    }
}

test "Zod v4 real-world cases: export class + interface, switch blocks, keyword prop + as, infer extends in template type" {
    const src =
        \\export class Foo { constructor() {} }
        \\interface AfterClass { x: number }
        \\export type AliasAfterClass<T> = T extends `${infer U extends string}` ? U : never;
        \\function sw(kind: string) {
        \\  switch (kind) {
        \\    case "a": {
        \\      let s: string = "ok";
        \\      return { out: def.in as any, s };
        \\    }
        \\    default: {
        \\      kind satisfies never;
        \\      return null;
        \\    }
        \\  }
        \\}
    ;
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqual(countLines(src), countLines(out));
    try testing.expect(std.mem.indexOf(u8, out, "AfterClass") == null);
    try testing.expect(std.mem.indexOf(u8, out, "infer") == null);
    try testing.expect(std.mem.indexOf(u8, out, ": string") == null);
    try testing.expect(std.mem.indexOf(u8, out, "as any") == null);
    try testing.expect(std.mem.indexOf(u8, out, "satisfies") == null);
    try testing.expect(std.mem.indexOf(u8, out, "return { out: def.in       , s };") != null);
}
