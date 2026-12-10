# z-ts

Fast TypeScript *type-stripping* pre-processor in Zig, built on [`z-lexer`](https://github.com/carlos-sweb/z-lexer).

Designed for [`z-run`](https://github.com/carlos-sweb/z-run): blanks erasable TypeScript syntax with ASCII spaces while preserving `\n` and `\r` 1:1, so runtime line and column numbers match the original `.ts` file with zero source maps and zero changes to `z-interpreter`.

## Supported syntax (erasable TypeScript, Node 22+ semantics)

- Type annotations on `const`/`let`/`var` (including `!:` definite assignment, destructuring, `for`-loops), parameters (`?`, `...rest`, `this: Ctx`, defaults), return types, type predicates (`x is T`, `asserts x`), and `catch (e: unknown)`
- `interface`, `type` aliases (unions, intersections, generics, conditionals, mapped/tuple/function/template types), `declare` statements
- `import type` / `export type` and inline `type` specifiers (`import { type A, b }`, eliding all-type imports/exports)
- Function and method overload signatures
- Generic type parameters (`<T extends U = V>`) on functions, arrow functions, classes, and methods; generic type arguments on calls, `new`, and tagged templates
- `as Type`, `as const`, `satisfies Type`, postfix non-null assertion `!`
- Classes: `abstract`, `implements`, member modifiers (`public`/`private`/`protected`/`readonly`/`override`/`abstract`/`declare`), typed/optional/definite fields, index signatures
- Non-erasable syntax (`enum`, `namespace`, constructor parameter properties):
  - With `erasable_only = true` (default): returns `error.UnsupportedSyntax` with exact line/column `Diagnostic` (Node `--experimental-strip-types` semantics)
  - With `erasable_only = false`: transforms `enum` (numeric with reverse mapping, string, computed expressions), constructor parameter properties (`public`/`private`/`protected`/`readonly`/`override`, respecting `super(...)`), and `namespace` (including dotted `A.B` and exported members) — Node `--experimental-transform-types` / Bun / Deno parity. Files without non-erasable constructs still produce 1:1 line-preserving output with zero extra allocations.

## Requirements

- **Zig 0.17.0** (`mise install` uses the included pin).

## Quick check

```bash
zig build test
```

## Official TypeScript conformance

`z-ts` includes a conformance runner ([tools/conformance.mjs](tools/conformance.mjs) + `zig build cli`) verified against `microsoft/TypeScript`'s official `tests/cases/conformance/` suite (5,701 `.ts` files):

- **`--strip-only` (Node parity):** `2,831 / 2,844` (**99.54%**, `0` `z-ts` errors; remaining 13 are `esDecorators` / negative error-recovery tests).
- **`transform` (default in `z-run`):** `3,331 / 3,371` (**98.81%**, including `enum`, constructor parameter properties, and `namespace`).

```bash
zig build cli -Doptimize=ReleaseFast
node --experimental-vm-modules tools/conformance.mjs --strip-only
node --experimental-vm-modules tools/conformance.mjs
```

## API

```zig
const zts = @import("zts");

var diag: zts.Diagnostic = .{};
const js = try zts.stripTypesWithOptions(allocator, ts_source, .{
    .diagnostic = &diag,
});
defer allocator.free(js);
```
