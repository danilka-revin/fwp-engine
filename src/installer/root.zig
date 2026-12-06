//! Host-side entry point for `zig build test`: pulls in the installer's pure logic
//! (argument parsing, digest parsing, payload verification) without Win32.
const std = @import("std");
const main = @import("main.zig");

test {
    _ = main;
}

test "expectedHash finds the fwp.exe record" {
    // sums_bin is provided by the build (`sums.txt` generated from the real exe).
    const hash = try main.expectedHash(std.testing.allocator);
    defer std.testing.allocator.free(hash);
    try std.testing.expectEqual(@as(usize, 64), hash.len);
    try std.testing.expect(std.ascii.isHex(hash[0]));
}

test "payload digest matches the embedded sums (no stale hash can ship)" {
    var got: [64]u8 = undefined;
    main.hashHex(main.payload, &got);
    const want = try main.expectedHash(std.testing.allocator);
    defer std.testing.allocator.free(want);
    try std.testing.expectEqualStrings(want, &got);
}

test "payload is a PE image, not an empty or truncated file" {
    try std.testing.expect(main.payload.len > 64 * 1024);
    try std.testing.expectEqual(@as(u8, 'M'), main.payload[0]);
    try std.testing.expectEqual(@as(u8, 'Z'), main.payload[1]);
}
