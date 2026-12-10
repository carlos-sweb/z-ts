const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zlexer_dep = b.dependency("zlexer", .{ .target = target, .optimize = optimize });
    const zlexer_module = zlexer_dep.module("zlexer");

    const zts_module = b.addModule("zts", .{
        .root_source_file = b.path("src/zts.zig"),
        .target = target,
        .optimize = optimize,
    });
    zts_module.addImport("zlexer", zlexer_module);

    const cli_exe = b.addExecutable(.{
        .name = "zts-cli",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    cli_exe.root_module.addImport("zts", zts_module);
    const install_cli = b.addInstallArtifact(cli_exe, .{});
    const cli_step = b.step("cli", "Build the zts-cli conformance helper");
    cli_step.dependOn(&install_cli.step);

    const docs_library = b.addLibrary(.{
        .name = "zts",
        .root_module = zts_module,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = docs_library.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Generate API documentation in zig-out/docs");
    docs_step.dependOn(&install_docs.step);

    const test_step = b.step("test", "Run all tests");

    const src_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zts.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    src_tests.root_module.addImport("zlexer", zlexer_module);
    test_step.dependOn(&b.addRunArtifact(src_tests).step);

    const test_files = [_][]const u8{
        "tests/strip_test.zig",
        "tests/node_parity_test.zig",
        "tests/transform_test.zig",
    };

    inline for (test_files) |test_file| {
        const unit_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(test_file),
                .target = target,
                .optimize = optimize,
            }),
        });
        unit_tests.root_module.addImport("zts", zts_module);
        unit_tests.root_module.addImport("zlexer", zlexer_module);
        test_step.dependOn(&b.addRunArtifact(unit_tests).step);
    }

    b.default_step = test_step;
}
