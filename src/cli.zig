//! One place for flags that also work on the host (no Win32 imports), so the
//! version parsing can be unit-tested.
const std = @import("std");

pub const version = "0.1.0";
/// Repository the self-updater reads releases from.
pub const repo = "danilka-revin/fwp-engine";

/// `0.1.0` -> {0,1,0}. Tolerates a leading `v` and a `-suffix`/`+suffix`.
pub fn parseVersion(text: []const u8) ?[3]u32 {
    var s = std.mem.trim(u8, text, " \t\r\n");
    if (s.len > 0 and (s[0] == 'v' or s[0] == 'V')) s = s[1..];
    if (std.mem.indexOfAny(u8, s, "-+")) |cut| s = s[0..cut];
    var out: [3]u32 = .{ 0, 0, 0 };
    var it = std.mem.splitScalar(u8, s, '.');
    var i: usize = 0;
    while (it.next()) |part| : (i += 1) {
        if (i >= 3) return null; // "1.2.3.4" is not a fwp version
        out[i] = std.fmt.parseInt(u32, part, 10) catch return null;
    }
    return if (i == 0) null else out;
}

/// True when `remote` is strictly newer than `local`.
pub fn isNewer(remote: []const u8, local: []const u8) bool {
    const a = parseVersion(remote) orelse return false;
    const b = parseVersion(local) orelse return false;
    return std.mem.order(u32, &a, &b) == .gt;
}

test "version parsing" {
    try std.testing.expectEqual([3]u32{ 0, 1, 0 }, parseVersion("0.1.0").?);
    try std.testing.expectEqual([3]u32{ 1, 2, 3 }, parseVersion("v1.2.3").?);
    try std.testing.expectEqual([3]u32{ 1, 2, 0 }, parseVersion("1.2").?);
    try std.testing.expectEqual([3]u32{ 1, 2, 3 }, parseVersion("1.2.3-beta.1").?);
    try std.testing.expectEqual([3]u32{ 1, 2, 3 }, parseVersion("1.2.3+abc").?);
    try std.testing.expect(parseVersion("") == null);
    try std.testing.expect(parseVersion("abc") == null);
    try std.testing.expect(parseVersion("1.2.3.4") == null);
}

test "newer comparison" {
    try std.testing.expect(isNewer("0.2.0", "0.1.9"));
    try std.testing.expect(isNewer("1.0", "0.99.99"));
    try std.testing.expect(!isNewer("0.1.0", "0.1.0"));
    try std.testing.expect(!isNewer("0.0.9", "0.1.0"));
    try std.testing.expect(!isNewer("garbage", "0.1.0"));
}
