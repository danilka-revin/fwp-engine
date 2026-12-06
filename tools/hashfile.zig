//! Prints `<sha256>  <basename>` for the file given as argv[1]. Used by build.zig
//! to generate SHA256SUMS at build time, so the installer can never embed a stale
//! hash: the digest is produced from the exact binary being packaged.
const std = @import("std");

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const allocator = gpa.allocator();

    const argv = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, argv);
    if (argv.len < 2) {
        std.debug.print("usage: hashfile <path>\n", .{});
        std.process.exit(2);
    }
    const path = argv[1];

    var file = try std.fs.cwd().openFile(path, .{});
    defer file.close();

    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = try file.read(&buf);
        if (n == 0) break;
        h.update(buf[0..n]);
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);

    const base = std.fs.path.basename(path);
    const out = std.io.getStdOut().writer();
    try out.print("{s}  {s}\n", .{ std.fmt.fmtSliceHexLower(&digest), base });
}
