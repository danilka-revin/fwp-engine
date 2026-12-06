const std = @import("std");
const reader = @import("../core/reader.zig");

test {
    // Make every scratch test below part of the `zig build test` run.
}
test "sizedString" {
    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();
    const w = buf.writer();
    try w.writeInt(u32, 8, .little);
    try w.writeAll("PKGV0001");
    try w.writeInt(u32, 2, .little);
    var r = reader.Reader.init(buf.items);
    const m = try r.sizedString();
    try std.testing.expectEqual(@as(usize, 8), m.len);
    try std.testing.expectEqualStrings("PKGV0001", m);
    const c = try r.readU32();
    try std.testing.expectEqual(@as(u32, 2), c);
}
