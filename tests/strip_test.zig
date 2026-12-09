const std = @import("std");
const testing = std.testing;
const zts = @import("zts");

test "plain JS passes through unchanged" {
    const src = "const x = 1 + 2;\nconsole.log(x);\n";
    const out = try zts.stripTypes(testing.allocator, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(src, out);
}
