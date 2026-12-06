//! Wallpaper Engine `.pkg` container (scene.pkg / gifscene.pkg).
//!
//! Layout (little endian):
//!   magic   : 9 bytes ascii "PKGV0001" | "PKGV0002"
//!   count   : u32 number of entries
//!   entries : count * { name: sized string, offset: u32, length: u32 }
//!   base    : end of entry table; entry offsets are relative to it.
//!
//! The pkg is a virtual file system layered on top of the wallpaper folder:
//! a file that exists both on disk and in the pkg resolves to the pkg copy.
const std = @import("std");
const reader = @import("../core/reader.zig");
const Reader = reader.Reader;

pub const Entry = struct {
    name: []const u8,
    offset: u32,
    length: u32,
};

pub const Package = struct {
    data: []const u8,
    entries: []Entry,
    base: usize,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Package) void {
        self.arena.deinit();
    }

    pub fn open(allocator: std.mem.Allocator, data: []const u8) !Package {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        var r = Reader.init(data);
        const magic = try r.sizedString();
        if (!std.mem.startsWith(u8, magic, "PKGV0001") and !std.mem.startsWith(u8, magic, "PKGV0002")) {
            return error.BadMagic;
        }
        const count = try r.readU32();
        // Guard against corrupted headers demanding gigabytes.
        if (count > 0x100000) return error.BadFormat;

        const entries = try a.alloc(Entry, count);
        for (entries) |*e| {
            const raw = try r.sizedString();
            // Names are NUL-terminated in real packages; keep them as plain slices.
            const trimmed = if (raw.len > 0 and raw[raw.len - 1] == 0) raw[0 .. raw.len - 1] else raw;
            e.name = try a.dupe(u8, trimmed);
            e.offset = try r.readU32();
            e.length = try r.readU32();
        }
        return .{
            .data = data,
            .entries = entries,
            .base = r.pos,
            .arena = arena,
        };
    }

    /// Exact (case insensitive) lookup. Wallpaper Engine on Windows is case insensitive.
    pub fn find(self: *const Package, name: []const u8) ?Entry {
        for (self.entries) |e| {
            if (eqlIgnoreCase(e.name, name)) return e;
        }
        return null;
    }

    pub fn read(self: *const Package, e: Entry) ?[]const u8 {
        const start = self.base + e.offset;
        const end = start + e.length;
        if (end > self.data.len) return null;
        return self.data[start..end];
    }

    /// Returns the file contents or null.
    pub fn get(self: *const Package, name: []const u8) ?[]const u8 {
        const e = self.find(name) orelse return null;
        return self.read(e);
    }
};

pub fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

test "parse a synthetic package" {
    var buf = std.ArrayList(u8).init(std.testing.allocator);
    defer buf.deinit();
    const w = buf.writer();

    try w.writeInt(u32, 9, .little);
    try w.writeAll("PKGV0001\x00");
    try w.writeInt(u32, 2, .little);
    try w.writeInt(u32, "a.txt".len + 1, .little);
    try w.writeAll("a.txt\x00");
    try w.writeInt(u32, 0, .little);
    try w.writeInt(u32, 5, .little);
    try w.writeInt(u32, "dir/b.json".len + 1, .little);
    try w.writeAll("dir/b.json\x00");
    try w.writeInt(u32, 5, .little);
    try w.writeInt(u32, 2, .little);
    try w.writeAll("hello");
    try w.writeAll("{}");

    var pkg = try Package.open(std.testing.allocator, buf.items);
    defer pkg.deinit();

    try std.testing.expectEqual(@as(usize, 2), pkg.entries.len);
    try std.testing.expectEqualStrings("hello", pkg.get("a.txt").?);
    try std.testing.expectEqualStrings("{}", pkg.get("DIR/B.JSON").?);
    try std.testing.expect(pkg.get("missing") == null);
}

test "bad magic is rejected" {
    const data = [_]u8{ 9, 0, 0, 0 } ++ "PKGVXXXX".* ++ [_]u8{0} ++ ([_]u8{0} ** 8);
    try std.testing.expectError(error.BadMagic, Package.open(std.testing.allocator, &data));
}
