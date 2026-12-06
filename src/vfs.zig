//! Virtual file system for one wallpaper: a `scene.pkg` archive layered on top of
//! the wallpaper folder. Lookups: pkg first, then disk. Case-insensitive, `/` separators.
const std = @import("std");
const pkgmod = @import("format/pkg.zig");

pub const File = struct {
    data: []const u8,
    /// True when the bytes come from the package mapping (no allocation), false on disk.
    from_pkg: bool,
};

pub const Vfs = struct {
    // Owns pkg + pkg_data; move it, never copy it by value (Player just assigns).
    allocator: std.mem.Allocator,
    /// Wallpaper root folder on disk (may be empty for pkg-only wallpapers).
    root: []const u8,
    /// Wallpaper Engine install `assets` folder (shaders live there).
    assets_root: []const u8 = "",
    pkg: ?pkgmod.Package = null,
    /// Backing bytes of `pkg`; owned by this Vfs. The package itself only keeps a
    /// slice, so freeing the file buffer early would leave dangling entry data.
    pkg_data: ?[]u8 = null,
    /// Files loaded from disk during the session; owned by arena.
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: std.mem.Allocator, root: []const u8) Vfs {
        return .{
            .allocator = allocator,
            .root = root,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn initFull(allocator: std.mem.Allocator, root: []const u8, assets_root: []const u8) Vfs {
        var v = init(allocator, root);
        v.assets_root = assets_root;
        return v;
    }

    pub fn deinit(self: *Vfs) void {
        if (self.pkg) |*p| p.deinit();
        if (self.pkg_data) |bytes| self.allocator.free(bytes);
        self.arena.deinit();
    }

    /// Attach a loaded scene.pkg. Takes ownership.
    pub fn attachPkg(self: *Vfs, p: pkgmod.Package, owned_bytes: ?[]u8) void {
        if (self.pkg) |*old| old.deinit();
        if (self.pkg_data) |old| self.allocator.free(old);
        self.pkg = p;
        self.pkg_data = owned_bytes;
    }

    fn normPath(path: []const u8, buf: []u8) ?[]const u8 {
        if (path.len == 0) return null;
        var out: usize = 0;
        for (path) |c0| {
            if (out >= buf.len - 1) return null;
            buf[out] = if (c0 == '\\') '/' else std.ascii.toLower(c0);
            out += 1;
        }
        // Strip leading "./" or "/" so pkg relative paths match.
        var start: usize = 0;
        while (start + 1 < out and buf[start] == '.' and buf[start + 1] == '/') start += 2;
        while (start < out and buf[start] == '/') start += 1;
        return buf[start..out];
    }

    /// Reads a file. The returned memory lives for the lifetime of the Vfs (or the pkg).
    pub fn read(self: *Vfs, path: []const u8) ?[]const u8 {
        var stack_buf: [512]u8 = undefined;
        const npath = normPath(path, &stack_buf) orelse return null;

        if (self.pkg) |*p| {
            if (p.get(npath)) |data| return data;
        }
        if (self.root.len == 0) return null;
        return self.readDisk(npath);
    }

    /// Case-insensitive disk lookup (Wallpaper Engine on Windows is case-insensitive;
    /// archives and workshop folders are authored on Windows, so mirror their behaviour).
    fn readDisk(self: *Vfs, npath: []const u8) ?[]const u8 {
        const a = self.arena.allocator();
        var dir = std.fs.cwd().openDir(self.root, .{ .iterate = true }) catch return null;
        defer dir.close();

        var it = std.mem.splitScalar(u8, npath, '/');
        var current_name: ?[]const u8 = it.next();
        while (current_name) |name| {
            const next = it.next();
            if (next == null) {
                const file = dir.openFile(name, .{}) catch blk: {
                    var entries = dir.iterate();
                    while (entries.next() catch null) |entry| {
                        if (entry.kind == .file and eqlIgnoreCase(entry.name, name)) {
                            break :blk dir.openFile(entry.name, .{}) catch return null;
                        }
                    }
                    return null;
                };
                defer file.close();
                return file.readToEndAlloc(a, 256 * 1024 * 1024) catch null;
            }
            const child = dir.openDir(name, .{ .iterate = true }) catch blk: {
                var entries = dir.iterate();
                while (entries.next() catch null) |entry| {
                    if (entry.kind == .directory and eqlIgnoreCase(entry.name, name)) {
                        break :blk dir.openDir(entry.name, .{ .iterate = true }) catch return null;
                    }
                }
                return null;
            };
            dir.close();
            dir = child;
            current_name = next;
        }
        return null;
    }

    pub const ShaderStage = enum { vertex, fragment };

    /// WE shaders live under `shaders/` in the WE install (assets dir), referenced from
    /// materials without extension; some are split into `<name>.vs`/`<name>.ps`, others
    /// are single files. `assets_root` points at Wallpaper Engine's `assets` folder.
    pub fn readShader(self: *Vfs, base: []const u8, stage: ShaderStage) ?[]const u8 {
        // Wallpaper Engine ships `.vert`/`.frag` pairs; some community shaders use
        // `.vs`/`.ps`, and a few are single files without an extension.
        const exts: []const []const u8 = switch (stage) {
            .vertex => &.{ ".vert", ".vs" },
            .fragment => &.{ ".frag", ".ps" },
        };
        var buf: [512]u8 = undefined;
        for (exts) |ext| {
            const with_ext = std.fmt.bufPrint(&buf, "shaders/{s}{s}", .{ base, ext }) catch continue;
            // Wallpaper-local overrides (workshop shader folders) win over WE assets.
            if (self.read(with_ext)) |data| return data;
            if (self.assets_root.len > 0) {
                if (self.readFromRoot(self.assets_root, with_ext)) |data| return data;
            }
        }
        if (self.read(base)) |data| return data;
        return null;
    }

    fn readFromRoot(self: *Vfs, root: []const u8, rel: []const u8) ?[]const u8 {
        const a = self.arena.allocator();
        var nb: [512]u8 = undefined;
        const npath = normPath(rel, &nb) orelse return null;
        var dir = std.fs.cwd().openDir(root, .{ .iterate = true }) catch return null;
        defer dir.close();

        var it = std.mem.splitScalar(u8, npath, '/');
        var current: ?[]const u8 = it.next();
        while (current) |name| {
            const next = it.next();
            if (next == null) {
                const f = dir.openFile(name, .{}) catch return null;
                defer f.close();
                return f.readToEndAlloc(a, 8 * 1024 * 1024) catch null;
            }
            const child = dir.openDir(name, .{ .iterate = true }) catch return null;
            dir.close();
            dir = child;
            current = next;
        }
        return null;
    }

    pub fn exists(self: *Vfs, path: []const u8) bool {
        var stack_buf: [512]u8 = undefined;
        const npath = normPath(path, &stack_buf) orelse return false;
        if (self.pkg) |*p| {
            if (p.find(npath) != null) return true;
        }
        if (self.root.len == 0) return false;
        return self.readDisk(npath) != null;
    }
};

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

test "vfs disk read and case folding" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.makePath("Materials");
    try tmp.dir.writeFile(.{ .sub_path = "Materials/Foo.json", .data = "{\"x\":1}" });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &path_buf);

    var vfs = Vfs.init(std.testing.allocator, root);
    defer vfs.deinit();

    try std.testing.expectEqualStrings("{\"x\":1}", vfs.read("materials/foo.json").?);
    try std.testing.expect(vfs.read("nope.json") == null);
    try std.testing.expect(vfs.exists("MATERIALS/foo.JSON"));
}
