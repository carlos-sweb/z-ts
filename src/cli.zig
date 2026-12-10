//! Batch CLI for `z-ts` conformance testing (`zig build cli`).
//!
//! Usage:
//!   zts-cli [--strip-only] <input.ts> <output.js>
//!   zts-cli --batch [--strip-only] <out_dir>
//!     Reads lines `<rel_id>\t<abs_input_path>` from stdin and prints
//!     `OK\t<rel_id>\t<out_path>` or `ERR\t<rel_id>\t<err>\t<line>\t<col>\t<msg>`
//!     to stdout. Processes thousands of TypeScript files in a single process.
const std = @import("std");
const zts = @import("zts");

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, gpa);
    defer args_it.deinit();
    _ = args_it.skip();

    var batch = false;
    var strip_only = false;
    var pos1: ?[]const u8 = null;
    var pos2: ?[]const u8 = null;

    while (args_it.next()) |a| {
        if (std.mem.eql(u8, a, "--batch")) {
            batch = true;
        } else if (std.mem.eql(u8, a, "--strip-only")) {
            strip_only = true;
        } else if (pos1 == null) {
            pos1 = a;
        } else if (pos2 == null) {
            pos2 = a;
        }
    }

    var stdout_buf: [16384]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &stdout_buf);
    const stdout = &stdout_w.interface;

    if (!batch) {
        const in_path = pos1 orelse return 2;
        const src = try std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, .limited(16 * 1024 * 1024));
        defer gpa.free(src);
        var diag: zts.Diagnostic = .{};
        const out = zts.stripTypesWithOptions(gpa, src, .{
            .erasable_only = strip_only,
            .diagnostic = &diag,
        }) catch |err| {
            try stdout.print("ERR\t{s}\t{d}\t{d}\t{s}\n", .{ @errorName(err), diag.line, diag.column, diag.message });
            try stdout.flush();
            return 1;
        };
        defer gpa.free(out);
        if (pos2) |out_path| {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = out });
        } else {
            try stdout.writeAll(out);
            try stdout.flush();
        }
        return 0;
    }

    const out_dir = pos1 orelse return 2;
    try std.Io.Dir.cwd().createDirPath(io, out_dir);

    var stdin_buf: [16384]u8 = undefined;
    var stdin_r = std.Io.File.stdin().reader(io, &stdin_buf);
    const stdin = &stdin_r.interface;

    var idx: usize = 0;
    while (true) {
        const raw = stdin.takeDelimiterInclusive('\n') catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        if (line.len == 0) continue;

        const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const rel = line[0..tab];
        const in_path = line[tab + 1 ..];

        const src = std.Io.Dir.cwd().readFileAlloc(io, in_path, gpa, .limited(16 * 1024 * 1024)) catch |err| {
            try stdout.print("ERR\t{s}\t{s}\t0\t0\tread failed\n", .{ rel, @errorName(err) });
            continue;
        };
        defer gpa.free(src);

        var diag: zts.Diagnostic = .{};
        const stripped = zts.stripTypesWithOptions(gpa, src, .{
            .erasable_only = strip_only,
            .diagnostic = &diag,
        }) catch |err| {
            try stdout.print("ERR\t{s}\t{s}\t{d}\t{d}\t{s}\n", .{ rel, @errorName(err), diag.line, diag.column, diag.message });
            continue;
        };
        defer gpa.free(stripped);

        const out_path = try std.fmt.allocPrint(gpa, "{s}/f_{d}.js", .{ out_dir, idx });
        defer gpa.free(out_path);
        idx += 1;

        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = stripped });
        try stdout.print("OK\t{s}\t{s}\n", .{ rel, out_path });
    }

    try stdout.flush();
    return 0;
}
