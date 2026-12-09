# z-ts

Fast TypeScript *type-stripping* pre-processor in Zig, built on [`z-lexer`](https://github.com/carlos-sweb/z-lexer).

Designed for [`z-run`](https://github.com/carlos-sweb/z-run): strips erasable TypeScript syntax by blanking type spans with ASCII spaces while preserving `\n` / `\r` 1:1, so runtime line and column numbers stay intact with zero source maps and zero changes to `z-interpreter`.

## Requirements

- **Zig 0.17.0** (`mise install` uses the included pin).

## Quick check

```bash
zig build test
```

## API

```zig
const zts = @import("zts");

const js = try zts.stripTypes(allocator, ts_source);
defer allocator.free(js);
```
