//! Steam library discovery: finds installed Wallpaper Engine and its workshop wallpapers.
//! Pure data + filesystem logic, testable on any OS.
const std = @import("std");

pub const app_id: u32 = 431960;

/// A parsed KeyValues/VDF token stream, tolerant of the two shapes Valve uses.
pub const Vdf = struct {
    arena: std.heap.ArenaAllocator,
    root: std.StringHashMapUnmanaged(Value),

    pub const Value = union(enum) {
        string: []const u8,
        object: std.StringHashMapUnmanaged(Value),
    };

    pub fn deinit(self: *Vdf) void {
        self.arena.deinit();
    }

    pub fn open(allocator: std.mem.Allocator, text: []const u8) !Vdf {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        var p = Parser{ .arena = arena.allocator(), .text = text };
        const root = try p.parseObject(null);
        return .{ .arena = arena, .root = root };
    }

    pub fn get(self: *const Vdf, key: []const u8) ?Value {
        return self.root.get(key);
    }

    pub fn getPath(self: *const Vdf, key: []const u8) ?[]const u8 {
        const v = self.get(key) orelse return null;
        return switch (v) {
            .string => |s| s,
            .object => null,
        };
    }
};

const Parser = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    pos: usize = 0,

    fn skipWs(self: *Parser) void {
        while (self.pos < self.text.len) {
            const c = self.text[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.text.len and self.text[self.pos + 1] == '/') {
                while (self.pos < self.text.len and self.text[self.pos] != '\n') self.pos += 1;
            } else break;
        }
    }

    fn parseString(self: *Parser) ![]const u8 {
        self.skipWs();
        if (self.pos >= self.text.len) return error.BadVdf;
        if (self.text[self.pos] != '"') return error.BadVdf;
        self.pos += 1;
        const start = self.pos;
        var escapes: ?std.ArrayList(u8) = null;
        defer if (escapes) |*e| e.deinit();
        while (self.pos < self.text.len) {
            const c = self.text[self.pos];
            if (c == '\\' and self.pos + 1 < self.text.len) {
                if (escapes == null) {
                    escapes = std.ArrayList(u8).init(self.arena);
                    try escapes.?.appendSlice(self.text[start..self.pos]);
                }
                const n = self.text[self.pos + 1];
                try escapes.?.append(switch (n) {
                    'n' => '\n',
                    't' => '\t',
                    else => n,
                });
                self.pos += 2;
            } else if (c == '"') {
                const out = if (escapes) |*e| try e.toOwnedSlice() else try self.arena.dupe(u8, self.text[start..self.pos]);
                self.pos += 1;
                return out;
            } else {
                if (escapes) |*e| try e.append(c);
                self.pos += 1;
            }
        }
        return error.BadVdf;
    }

    fn parseObject(self: *Parser, until: ?u8) !std.StringHashMapUnmanaged(Vdf.Value) {
        var map: std.StringHashMapUnmanaged(Vdf.Value) = .{};
        drop: while (true) {
            self.skipWs();
            if (self.pos >= self.text.len) {
                if (until != null) return error.BadVdf;
                break;
            }
            if (until) |u| {
                if (self.text[self.pos] == u) {
                    self.pos += 1;
                    break;
                }
            }
            const key = self.parseString() catch break :drop;
            self.skipWs();
            if (self.pos < self.text.len and self.text[self.pos] == '{') {
                self.pos += 1;
                const child = try self.parseObject('}');
                try map.put(self.arena, key, .{ .object = child });
            } else {
                const val = try self.parseString();
                try map.put(self.arena, key, .{ .string = val });
            }
        }
        return map;
    }
};

/// Parses libraryfolders.vdf content into the list of library root paths.
/// The arena owns the returned slices.
pub fn parseLibraryFolders(allocator: std.mem.Allocator, text: []const u8) !std.ArrayList([]const u8) {
    var out = std.ArrayList([]const u8).init(allocator);
    errdefer out.deinit();

    // We only care about "path" values and the legacy direct "N" "path" pairs.
    var vdf = try Vdf.open(allocator, text);
    // Caller keeps vdf alive? We duplicate out of it immediately, so drop here.
    defer vdf.deinit();

    const lf_value = vdf.get("libraryfolders") orelse vdf.get("LibraryFolders");
    if (lf_value) |lf| {
        switch (lf) {
            .object => |obj| {
                const Pair = struct { key: []const u8, path: []const u8 };
                var pairs = std.ArrayList(Pair).init(allocator);
                defer pairs.deinit();
                var it = obj.iterator();
                while (it.next()) |kv| {
                    switch (kv.value_ptr.*) {
                        .object => |o| {
                            if (o.get("path")) |p| switch (p) {
                                .string => |sp| {
                                    if (sp.len != 0) try pairs.append(.{ .key = kv.key_ptr.*, .path = sp });
                                },
                                else => {},
                            };
                        },
                        // Legacy format: "1" "D:\SteamLibrary" directly on LibraryFolders.
                        .string => |sp| {
                            if (std.mem.startsWith(u8, kv.key_ptr.*, "path") or isDigits(kv.key_ptr.*)) {
                                if (sp.len != 0) try pairs.append(.{ .key = kv.key_ptr.*, .path = sp });
                            }
                        },
                    }
                }
                std.mem.sort(Pair, pairs.items, {}, struct {
                    fn lessThan(_: void, a: Pair, b: Pair) bool {
                        return std.mem.lessThan(u8, a.key, b.key);
                    }
                }.lessThan);
                for (pairs.items) |pr| try out.append(pr.path);
            },
            .string => |_| {},
        }
    }
    // Keep paths as owned copies so the arena can be freed early.
    var owned = std.ArrayList([]const u8).init(allocator);
    errdefer owned.deinit();
    for (out.items) |p| try owned.append(try allocator.dupe(u8, p));
    out.deinit();
    return owned;
}

fn isDigits(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// Parses an appmanifest acf and returns the install dir name (`installdir`).
pub fn parseInstalldir(allocator: std.mem.Allocator, text: []const u8) !?[]const u8 {
    var vdf = try Vdf.open(allocator, text);
    defer vdf.deinit();
    const appstate = vdf.get("AppState") orelse return null;
    switch (appstate) {
        .object => |o| if (o.get("installdir")) |v| switch (v) {
            .string => |s| return try allocator.dupe(u8, s),
            .object => return null,
        },
        .string => return null,
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "modern libraryfolders.vdf" {
    const text =
        \\"libraryfolders"
        \\{
        \\   "contentstatsid"   "12345"
        \\   "0"
        \\   {
        \\   "path"   "C:\\Program Files (x86)\\Steam"
        \\   "label"   ""
        \\   "apps"
        \\       {
        \\      "431960"   "123456"
        \\       }
        \\   }
        \\   "1"
        \\   {
        \\   "path"   "D:\\SteamLibrary"
        \\   }
        \\}
    ;
    var libs = try parseLibraryFolders(testing.allocator, text);
    defer {
        for (libs.items) |p| testing.allocator.free(p);
        libs.deinit();
    }
    try testing.expectEqual(@as(usize, 2), libs.items.len);
    try testing.expectEqualStrings("C:\\Program Files (x86)\\Steam", libs.items[0]);
    try testing.expectEqualStrings("D:\\SteamLibrary", libs.items[1]);
}

test "legacy libraryfolders.vdf" {
    const text =
        \\"LibraryFolders"
        \\{
        \\   "TimeNextStatsReport"   "1234"
        \\   "1"   "D:\\Games\\Steam"
        \\   "2"   "E:\\SteamLibrary"
        \\}
    ;
    var libs = try parseLibraryFolders(testing.allocator, text);
    defer {
        for (libs.items) |p| testing.allocator.free(p);
        libs.deinit();
    }
    try testing.expectEqual(@as(usize, 2), libs.items.len);
    try testing.expectEqualStrings("D:\\Games\\Steam", libs.items[0]);
    try testing.expectEqualStrings("E:\\SteamLibrary", libs.items[1]);
}

test "appmanifest installdir" {
    const text =
        \\"AppState"
        \\{
        \\   "appid"   "431960"
        \\   "name"   "Wallpaper Engine"
        \\   "installdir"   "wallpaper_engine"
        \\}
    ;
    const dir = try parseInstalldir(testing.allocator, text);
    defer if (dir) |d| testing.allocator.free(d);
    try testing.expectEqualStrings("wallpaper_engine", dir.?);
}

// ---------------------------------------------------------------------------
// Installation discovery (filesystem; runs on any OS so it is testable)
// ---------------------------------------------------------------------------

pub const WorkshopItem = struct {
    /// Numeric workshop id (folder name).
    id: []const u8,
    /// Absolute directory of the item (contains project.json / scene.pkg).
    path: []const u8,
};

pub const Install = struct {
    allocator: std.mem.Allocator,
    /// Steam root that holds steamapps/.
    steam_root: []const u8,
    /// All library roots from libraryfolders.vdf (steam_root included).
    libraries: std.ArrayListUnmanaged([]const u8) = .{},
    /// `steamapps/common/wallpaper_engine` when the user owns WE.
    we_dir: ?[]const u8 = null,
    /// `steamapps/workshop/content/431960` for every library that has it.
    workshop_dirs: std.ArrayListUnmanaged([]const u8) = .{},
    /// Wallpaper Engine's own assets folder (shaders, materials, effects).
    assets_dir: ?[]const u8 = null,

    pub fn deinit(self: *Install) void {
        const a = self.allocator;
        for (self.libraries.items) |p| a.free(p);
        self.libraries.deinit(a);
        for (self.workshop_dirs.items) |p| a.free(p);
        self.workshop_dirs.deinit(a);
        if (self.we_dir) |p| a.free(p);
        if (self.assets_dir) |p| a.free(p);
        a.free(self.steam_root);
    }
};

/// Normalizes a Windows path from the VDF (`D:\\SteamLibrary`) to `/` separators.
fn normalizePath(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const out = try allocator.dupe(u8, raw);
    for (out) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return out;
}

fn joinPath(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var list = std.ArrayList(u8).init(allocator);
    errdefer list.deinit();
    for (parts) |p| {
        if (p.len == 0) continue;
        const needs_sep = list.items.len > 0 and list.items[list.items.len - 1] != '/';
        if (needs_sep) try list.append('/');
        try list.appendSlice(p);
    }
    return list.toOwnedSlice();
}

fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8, max: usize) ?[]u8 {
    const f = std.fs.cwd().openFile(path, .{}) catch return null;
    defer f.close();
    return f.readToEndAlloc(allocator, max) catch null;
}

fn dirExists(path: []const u8) bool {
    var d = std.fs.cwd().openDir(path, .{}) catch return false;
    d.close();
    return true;
}

/// Candidate Steam roots, most reliable first. The registry key is handled by the
/// Windows layer; these are the conventional locations.
pub fn candidateRoots(allocator: std.mem.Allocator) !std.ArrayListUnmanaged([]const u8) {
    var out: std.ArrayListUnmanaged([]const u8) = .{};
    const env_names = [_][]const u8{ "ProgramFiles(x86)", "ProgramFiles" };
    for (env_names) |name| {
        const base = std.process.getEnvVarOwned(allocator, name) catch continue;
        defer allocator.free(base);
        const joined = std.fmt.allocPrint(allocator, "{s}/Steam", .{base}) catch continue;
        try out.append(allocator, joined);
    }
    // Conventional installs that environment variables miss (custom drives, old
    // installers). Checked in order, only added when present.
    const known = [_][]const u8{
        "C:/Program Files (x86)/Steam",
        "C:/Steam",
        "D:/Steam",
        "D:/SteamLibrary",
        "E:/Steam",
        "E:/SteamLibrary",
        "F:/Steam",
        "F:/SteamLibrary",
    };
    for (known) |candidate| {
        var have = false;
        for (out.items) |p| {
            if (std.ascii.eqlIgnoreCase(p, candidate)) {
                have = true;
                break;
            }
        }
        if (!have and dirExists(candidate)) try out.append(allocator, try allocator.dupe(u8, candidate));
    }
    return out;
}

/// Scans a Steam root: libraries, WE install, workshop folders. Returns null when the
/// root does not look like a Steam installation at all.
pub fn discoverAt(allocator: std.mem.Allocator, steam_root_raw: []const u8) !?Install {
    const root = try normalizePath(allocator, steam_root_raw);
    if (!dirExists(root)) {
        allocator.free(root);
        return null;
    }

    // A directory without steamapps/ is not a Steam root.
    const steamapps = try joinPath(allocator, &.{ root, "steamapps" });
    defer allocator.free(steamapps);
    if (!dirExists(steamapps)) {
        allocator.free(root);
        return null;
    }

    var install = Install{ .allocator = allocator, .steam_root = root };

    // Library roots: libraryfolders.vdf, with the root itself always first.
    try install.libraries.append(allocator, try allocator.dupe(u8, root));
    const lf_path = try joinPath(allocator, &.{ root, "steamapps", "libraryfolders.vdf" });
    defer allocator.free(lf_path);
    if (readFileAlloc(allocator, lf_path, 4 * 1024 * 1024)) |text| {
        defer allocator.free(text);
        var libs = parseLibraryFolders(allocator, text) catch std.ArrayList([]const u8).init(allocator);
        defer {
            for (libs.items) |p| allocator.free(p);
            libs.deinit();
        }
        for (libs.items) |raw| {
            const norm = normalizePath(allocator, raw) catch continue;
            var dup = false;
            for (install.libraries.items) |existing| {
                if (std.ascii.eqlIgnoreCase(existing, norm)) {
                    dup = true;
                    break;
                }
            }
            if (dup) {
                allocator.free(norm);
                continue;
            }
            try install.libraries.append(allocator, norm);
        }
    }

    for (install.libraries.items) |lib| {
        // Wallpaper Engine itself.
        if (install.we_dir == null) {
            const manifest = joinPath(allocator, &.{ lib, "steamapps", "appmanifest_431960.acf" }) catch continue;
            defer allocator.free(manifest);
            if (readFileAlloc(allocator, manifest, 1024 * 1024)) |text| {
                defer allocator.free(text);
                if (parseInstalldir(allocator, text) catch null) |dir_name| {
                    defer allocator.free(dir_name);
                    const we = joinPath(allocator, &.{ lib, "steamapps", "common", dir_name }) catch continue;
                    if (dirExists(we)) {
                        install.we_dir = we;
                    } else allocator.free(we);
                }
            }
        }
        // Workshop content for app 431960.
        const ws = joinPath(allocator, &.{ lib, "steamapps", "workshop", "content", "431960" }) catch continue;
        if (dirExists(ws)) {
            try install.workshop_dirs.append(allocator, ws);
        } else allocator.free(ws);
    }

    // WE assets: the shared shaders/materials that every scene references.
    if (install.we_dir) |we| {
        const assets = std.fmt.allocPrint(allocator, "{s}/assets", .{we}) catch null;
        if (assets) |ap| {
            if (dirExists(ap)) {
                install.assets_dir = ap;
            } else allocator.free(ap);
        }
    }
    return install;
}

/// Enumerates wallpaper folders inside every workshop dir. Skips folders without a
/// project.json (incomplete downloads) unless they carry scene.pkg only.
pub fn listWorkshopItems(allocator: std.mem.Allocator, install: *const Install) !std.ArrayListUnmanaged(WorkshopItem) {
    var out: std.ArrayListUnmanaged(WorkshopItem) = .{};
    errdefer {
        for (out.items) |it| {
            allocator.free(it.id);
            allocator.free(it.path);
        }
        out.deinit(allocator);
    }
    for (install.workshop_dirs.items) |dir_path| {
        var dir = std.fs.cwd().openDir(dir_path, .{ .iterate = true }) catch continue;
        defer dir.close();
        var it = dir.iterate();
        while (it.next() catch null) |entry| {
            if (entry.kind != .directory) continue;
            if (!isDigits(entry.name)) continue;
            const full = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir_path, entry.name }) catch continue;
            errdefer allocator.free(full);
            const has_project = blk: {
                var sub = std.fs.cwd().openDir(full, .{}) catch break :blk false;
                defer sub.close();
                if (sub.openFile("project.json", .{})) |f| {
                    f.close();
                    break :blk true;
                } else |_| {}
                if (sub.openFile("scene.pkg", .{})) |f| {
                    f.close();
                    break :blk true;
                } else |_| {}
                break :blk false;
            };
            if (!has_project) {
                allocator.free(full);
                continue;
            }
            try out.append(allocator, .{ .id = try allocator.dupe(u8, entry.name), .path = full });
        }
    }
    return out;
}

/// Steam keeps wallpaper titles in `appworkshop_431960.acf` under the workshop dir.
pub const LibraryCache = struct {
    allocator: std.mem.Allocator,
    /// workshop id -> title
    titles: std.StringHashMapUnmanaged([]const u8) = .{},

    pub fn deinit(self: *LibraryCache, allocator: std.mem.Allocator) void {
        var it = self.titles.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            allocator.free(kv.value_ptr.*);
        }
        self.titles.deinit(allocator);
    }

    pub fn titleFor(self: *const LibraryCache, id: []const u8) ?[]const u8 {
        return self.titles.get(id);
    }
};

/// Reads `appworkshop_431960.acf` from the first workshop dir that has it.
pub fn readLibraryCache(allocator: std.mem.Allocator, install: *const Install) ?LibraryCache {
    for (install.workshop_dirs.items) |ws| {
        const path = std.fmt.allocPrint(allocator, "{s}/appworkshop_431960.acf", .{ws}) catch continue;
        defer allocator.free(path);
        const text = readFileAlloc(allocator, path, 32 * 1024 * 1024) orelse continue;

        var cache = LibraryCache{ .allocator = allocator };
        defer allocator.free(text);
        // The ACF nests ids under "workshopitems_installed" { "123" "456..." }.
        // A VDF walk would be heavier than needed: ids are the keys, values are junk;
        // titles are the *values* of the "title" fields of each app entry, so parse
        // the object structure properly instead.
        var parsed = Vdf.open(allocator, text) catch {
            cache.deinit(allocator);
            continue;
        };
        defer parsed.deinit();
        const root = parsed.get("AppWorkshop") orelse {
            cache.deinit(allocator);
            continue;
        };
        switch (root) {
            .object => |o| {
                if (o.get("WorkshopItemsInstalled")) |items| switch (items) {
                    .object => |items_obj| {
                        var it = items_obj.iterator();
                        while (it.next()) |kv| {
                            switch (kv.value_ptr.*) {
                                .object => |entry| {
                                    if (entry.get("title")) |t| switch (t) {
                                        .string => |title| {
                                            const key = allocator.dupe(u8, kv.key_ptr.*) catch continue;
                                            const val = allocator.dupe(u8, title) catch {
                                                allocator.free(key);
                                                continue;
                                            };
                                            cache.titles.put(allocator, key, val) catch {
                                                allocator.free(key);
                                                allocator.free(val);
                                            };
                                        },
                                        else => {},
                                    };
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                };
            },
            .string => {},
        }
        if (cache.titles.count() == 0) {
            cache.deinit(allocator);
            continue;
        }
        return cache;
    }
    return null;
}

/// Opens a workshop item directory as a Vfs (project.json on disk or inside scene.pkg).
pub fn openItemVfs(allocator: std.mem.Allocator, item: *const WorkshopItem, assets_dir: ?[]const u8) !@import("vfs.zig").Vfs {
    const vfsmod = @import("vfs.zig");
    const pkgmod = @import("format/pkg.zig");
    var vfs = vfsmod.Vfs.initFull(allocator, item.path, assets_dir orelse "");
    if (!vfs.exists("project.json")) {
        const pkg_path = std.fmt.allocPrint(allocator, "{s}/scene.pkg", .{item.path}) catch return error.OutOfMemory;
        defer allocator.free(pkg_path);
        if (readFileAlloc(allocator, pkg_path, 512 * 1024 * 1024)) |bytes| {
            if (pkgmod.Package.open(allocator, bytes) catch null) |pkg| {
                vfs.attachPkg(pkg, bytes);
            } else {
                allocator.free(bytes);
            }
        }
    }
    return vfs;
}

// ---------------------------------------------------------------------------
// Discovery tests (synthetic Steam tree; no Windows needed)
// ---------------------------------------------------------------------------

fn makeTree(root: []const u8, dirs: []const []const u8, files: []const []const u8) !void {
    try std.fs.cwd().makePath(root);
    for (dirs) |p| {
        const full = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ root, p });
        defer testing.allocator.free(full);
        try std.fs.cwd().makePath(full);
    }
    for (files) |p| {
        const full = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ root, p });
        defer testing.allocator.free(full);
        if (std.fs.path.dirname(full)) |d| try std.fs.cwd().makePath(d);
        const f = try std.fs.cwd().createFile(full, .{});
        f.close();
    }
}

test "discover workshop items from a synthetic steam library" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(base);

    try makeTree(base, &.{
        "steamapps/workshop/content/431960/111111",
        "steamapps/workshop/content/431960/222222",
        "steamapps/workshop/content/431960/333333",
        "steamapps/common/wallpaper_engine/assets/shaders",
    }, &.{
        "steamapps/libraryfolders.vdf",
        "steamapps/workshop/content/431960/111111/project.json",
        "steamapps/workshop/content/431960/111111/scene.pkg",
        "steamapps/workshop/content/431960/222222/scene.pkg",
        // 333333 has neither: an interrupted download, must be skipped.
        "steamapps/appmanifest_431960.acf",
        "steamapps/common/wallpaper_engine/assets/shaders/genericimage.vert",
    });
    const lf =
        \\"libraryfolders"
        \\{
        \\  "0" { "path" "C:/Games/Steam" }
        \\}
    ;
    try tmp.dir.writeFile(.{ .sub_path = "steamapps/libraryfolders.vdf", .data = lf });
    const acf =
        \\"AppState"
        \\{ "appid" "431960" "installdir" "wallpaper_engine" }
    ;
    try tmp.dir.writeFile(.{ .sub_path = "steamapps/appmanifest_431960.acf", .data = acf });

    var install = (try discoverAt(testing.allocator, base)).?;
    defer install.deinit();
    try testing.expect(install.we_dir != null);
    try testing.expect(install.assets_dir != null);
    try testing.expectEqual(@as(usize, 1), install.workshop_dirs.items.len);

    var items = try listWorkshopItems(testing.allocator, &install);
    defer {
        for (items.items) |it| {
            testing.allocator.free(it.id);
            testing.allocator.free(it.path);
        }
        items.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 2), items.items.len);
    try testing.expectEqualStrings("111111", items.items[0].id);
    try testing.expectEqualStrings("222222", items.items[1].id);
}

test "discoverAt returns null for a non-Steam directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(base);
    try testing.expect((try discoverAt(testing.allocator, base)) == null);
}

test "end to end: workshop item opens through vfs and loads as a scene" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(base);

    const item_dir = "steamapps/workshop/content/431960/900001";
    try makeTree(base, &.{
        item_dir,
        "steamapps/common/wallpaper_engine/assets/shaders",
    }, &.{
        "steamapps/appmanifest_431960.acf",
    });
    const acf = "\"AppState\"\n{ \"appid\" \"431960\" \"installdir\" \"wallpaper_engine\" }\n";
    try tmp.dir.writeFile(.{ .sub_path = "steamapps/appmanifest_431960.acf", .data = acf });

    // A wallpaper shaped like a real workshop scene (pkg-less, files on disk).
    try tmp.dir.writeFile(.{ .sub_path = item_dir ++ "/project.json", .data =
        \\{ "type": "scene", "title": "Neon Alley", "file": "scene.json",
        \\  "preview": "preview.jpg", "workshopid": "900001" }
    });
    try tmp.dir.writeFile(.{ .sub_path = item_dir ++ "/scene.json", .data =
        \\{ "camera": { "eye": [0,0,10] },
        \\  "general": { "orthogonalprojection": { "width": 1920, "height": 1080 } },
        \\  "objects": [ { "id": 1, "name": "bg", "image": "models/bg.json", "origin": [960,540,0] } ] }
    });
    try tmp.dir.makePath(item_dir ++ "/models");
    try tmp.dir.writeFile(.{ .sub_path = item_dir ++ "/models/bg.json", .data =
        \\{ "material": "materials/bg.json" }
    });
    try tmp.dir.makePath(item_dir ++ "/materials");
    try tmp.dir.writeFile(.{ .sub_path = item_dir ++ "/materials/bg.json", .data =
        \\{ "passes": [ { "shader": "genericimage2", "textures": ["bg"] } ] }
    });
    try tmp.dir.makePath(item_dir ++ "/shaders");
    try tmp.dir.writeFile(.{ .sub_path = item_dir ++ "/shaders/genericimage2.vert", .data =
        \\uniform mat4 g_ModelViewProjectionMatrix;
        \\attribute vec3 a_Position;
        \\attribute vec2 a_TexCoord;
        \\varying vec2 v_TexCoord;
        \\void main() {
        \\  gl_Position = g_ModelViewProjectionMatrix * vec4(a_Position, 1.0);
        \\  v_TexCoord = a_TexCoord;
        \\}
    });

    var install = (try discoverAt(testing.allocator, base)).?;
    defer install.deinit();
    var items = try listWorkshopItems(testing.allocator, &install);
    defer {
        for (items.items) |it| {
            testing.allocator.free(it.id);
            testing.allocator.free(it.path);
        }
        items.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 1), items.items.len);
    try testing.expectEqualStrings("900001", items.items[0].id);

    // Open exactly like the app does: vfs rooted at the item + WE assets for shaders.
    var item_vfs = try openItemVfs(testing.allocator, &items.items[0], install.assets_dir);
    defer item_vfs.deinit();

    var loaded = try @import("scene/parse.zig").load(testing.allocator, &item_vfs, null);
    defer loaded.scene.deinit();
    try testing.expectEqualStrings("Neon Alley", loaded.scene.project.title);
    try testing.expectEqualStrings("900001", loaded.scene.project.workshop_id);
    try testing.expectEqual(@as(usize, 1), loaded.scene.objects.len);
    // The wallpaper-local shader overrides the WE asset, so it resolves from the item.
    const vs = item_vfs.readShader("genericimage2", .vertex);
    try testing.expect(vs != null);
    try testing.expect(std.mem.indexOf(u8, vs.?, "g_ModelViewProjectionMatrix") != null);
    // And the asset folder is wired for shaders the wallpaper does not ship.
    try testing.expect(item_vfs.assets_root.len > 0);
}

test "library cache titles come from appworkshop acf" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(base);
    try makeTree(base, &.{
        "steamapps/workshop/content/431960",
        "steamapps/workshop/content/431960/123456",
    }, &.{
        "steamapps/workshop/content/431960/appworkshop_431960.acf",
        "steamapps/workshop/content/431960/123456/project.json",
    });
    const acf =
        \\"AppWorkshop"
        \\{
        \\  "appid" "431960"
        \\  "WorkshopItemsInstalled"
        \\  {
        \\    "123456"
        \\    {
        \\      "size" "12345678"
        \\      "timeupdated" "1700000000"
        \\      "title" "Moonlit Lake"
        \\    }
        \\  }
        \\}
    ;
    try tmp.dir.writeFile(.{ .sub_path = "steamapps/workshop/content/431960/appworkshop_431960.acf", .data = acf });

    var install = (try discoverAt(testing.allocator, base)).?;
    defer install.deinit();
    var cache = readLibraryCache(testing.allocator, &install).?;
    defer cache.deinit(testing.allocator);
    try testing.expectEqualStrings("Moonlit Lake", cache.titleFor("123456").?);
    try testing.expect(cache.titleFor("999") == null);
}

/// Test helper: builds a minimal TEXV0005/TEXB0001 RGBA texture (2x2, solid colour).
fn buildTestTex(buf: *std.ArrayList(u8), width: u32, height: u32) !void {
    const w = buf.writer();
    try w.writeAll("TEXV0005\x00");
    try w.writeAll("TEXI0001\x00");
    try w.writeInt(u32, 0, .little); // format 0 = RGBA8888
    try w.writeInt(u32, 0, .little); // flags
    try w.writeInt(u32, width, .little);
    try w.writeInt(u32, height, .little);
    try w.writeInt(u32, width, .little);
    try w.writeInt(u32, height, .little);
    try w.writeInt(u32, 0, .little);
    try w.writeAll("TEXB0001\x00");
    try w.writeInt(u32, 1, .little); // one image
    try w.writeInt(u32, 1, .little); // one mip
    try w.writeInt(u32, width, .little);
    try w.writeInt(u32, height, .little);
    try w.writeInt(i32, @intCast(width * height * 4), .little);
    var i: u32 = 0;
    while (i < width * height * 4) : (i += 1) try w.writeByte(0x60);
}

/// Test helper: builds a PKGV0001 archive with the given files.
fn buildPkg(buf: *std.ArrayList(u8), files: []const struct { name: []const u8, data: []const u8 }) !void {
    // Layout mirrors format/pkg.zig: sizedStrings for the magic and every name.
    const w = buf.writer();
    try w.writeInt(u32, 9, .little);
    try w.writeAll("PKGV0001\x00");
    try w.writeInt(u32, @intCast(files.len), .little);
    var offset: u32 = 0;
    for (files) |f| {
        try w.writeInt(u32, @intCast(f.name.len + 1), .little);
        try w.writeAll(f.name);
        try w.writeByte(0);
        try w.writeInt(u32, offset, .little);
        try w.writeInt(u32, @intCast(f.data.len), .little);
        offset += @intCast(f.data.len);
    }
    for (files) |f| try w.writeAll(f.data);
}

test "end to end: wallpaper packed into scene.pkg (project, scene, tex) loads" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realpathAlloc(testing.allocator, ".");
    defer testing.allocator.free(base);

    const item_dir = "steamapps/workshop/content/431960/777001";
    try makeTree(base, &.{item_dir}, &.{});
    try tmp.dir.writeFile(.{ .sub_path = "steamapps/appmanifest_431960.acf", .data =
        "\"AppState\"\n{ \"appid\" \"431960\" \"installdir\" \"wallpaper_engine\" }\n" });

    var tex = std.ArrayList(u8).init(testing.allocator);
    defer tex.deinit();
    try buildTestTex(&tex, 2, 2);

    const project =
        \\{ "type": "scene", "title": "Packed Scene", "file": "scene.json", "workshopid": "777001" }
    ;
    const scene_json =
        \\{ "general": { "orthogonalprojection": { "width": 1920, "height": 1080 } },
        \\  "objects": [ { "id": 1, "name": "bg", "image": "models/bg.json", "origin": [960,540,0] } ] }
    ;
    const model = "{ \"material\": \"materials/bg.json\" }";
    // Texture names in WE materials are project-relative paths without the .tex suffix.
    const material = "{ \"passes\": [ { \"shader\": \"genericimage2\", \"textures\": [\"images/bg\"] } ] }";

    var pkg = std.ArrayList(u8).init(testing.allocator);
    defer pkg.deinit();
    try buildPkg(&pkg, &.{
        .{ .name = "project.json", .data = project },
        .{ .name = "scene.json", .data = scene_json },
        .{ .name = "models/bg.json", .data = model },
        .{ .name = "materials/bg.json", .data = material },
        .{ .name = "images/bg.tex", .data = tex.items },
    });
    const pkg_path = try std.fmt.allocPrint(testing.allocator, "{s}/{s}/scene.pkg", .{ base, item_dir });
    defer testing.allocator.free(pkg_path);
    try std.fs.cwd().writeFile(.{ .sub_path = pkg_path, .data = pkg.items });

    // The item has no project.json on disk: discovery must still list it (scene.pkg).
    var install = (try discoverAt(testing.allocator, base)).?;
    defer install.deinit();
    var items = try listWorkshopItems(testing.allocator, &install);
    defer {
        for (items.items) |it| {
            testing.allocator.free(it.id);
            testing.allocator.free(it.path);
        }
        items.deinit(testing.allocator);
    }
    try testing.expectEqual(@as(usize, 1), items.items.len);

    var vfs = try openItemVfs(testing.allocator, &items.items[0], null);
    defer vfs.deinit();
    try testing.expect(vfs.pkg != null);

    var loaded = try @import("scene/parse.zig").load(testing.allocator, &vfs, null);
    defer loaded.scene.deinit();
    try testing.expectEqualStrings("Packed Scene", loaded.scene.project.title);
    try testing.expectEqual(@as(usize, 1), loaded.scene.objects.len);

    // Texture path the material registered resolves inside the archive and parses.
    // Materials name textures without the extension; the loader appends `.tex`.
    try testing.expect(loaded.scene.texture_paths.items.len >= 1);
    const tex_path = try std.fmt.allocPrint(testing.allocator, "{s}.tex", .{loaded.scene.texture_paths.items[0]});
    defer testing.allocator.free(tex_path);
    const bytes = vfs.read(tex_path);
    try testing.expect(bytes != null);
    var parsed = try @import("format/tex.zig").parse(testing.allocator, bytes.?);
    defer parsed.deinit();
    try testing.expectEqual(@as(u32, 2), parsed.width);
}

test "libraryfolders.vdf: modern nested apps, escaped windows paths, ordering" {
    // Shape written by current Steam clients: one object per library with a
    // backslash-escaped "path" and an "apps" table we must ignore.
    const text =
        \\"libraryfolders"
        \\{
        \\    "0"
        \\    {
        \\        "path"        "C:\\Program Files (x86)\\Steam"
        \\        "label"        ""
        \\        "contentid"        "1234567890123456789"
        \\        "totalsize"        "0"
        \\        "update_clean_bytes_tally"        "0"
        \\        "time_last_update_corruption"        "0"
        \\        "apps"
        \\        {
        \\            "228980"        "567891234"
        \\            "431960"        "891234567"
        \\        }
        \\    }
        \\    "1"
        \\    {
        \\        "path"        "D:\\SteamLibrary"
        \\        "apps"
        \\        {
        \\            "431960"        "123456789"
        \\        }
        \\    }
        \\}
    ;
    var libs = try parseLibraryFolders(testing.allocator, text);
    defer {
        for (libs.items) |p| testing.allocator.free(p);
        libs.deinit();
    }
    try testing.expectEqual(@as(usize, 2), libs.items.len);
    // Sorting is by key, so "0" comes before "1" and the main install is first.
    try testing.expectEqualStrings("C:\\Program Files (x86)\\Steam", libs.items[0]);
    try testing.expectEqualStrings("D:\\SteamLibrary", libs.items[1]);
}

test "libraryfolders.vdf: legacy flat format" {
    const text =
        \\"LibraryFolders"
        \\{
        \\    "TimeNextStatsReport"        "1234567890"
        \\    "ContentStatsID"        "-1234567890"
        \\    "1"        "E:\\Games\\Steam"
        \\}
    ;
    var libs = try parseLibraryFolders(testing.allocator, text);
    defer {
        for (libs.items) |p| testing.allocator.free(p);
        libs.deinit();
    }
    try testing.expectEqual(@as(usize, 1), libs.items.len);
    try testing.expectEqualStrings("E:\\Games\\Steam", libs.items[0]);
}
