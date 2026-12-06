//! Wallpaper library: what is installed (Steam Workshop + local folders) and which
//! one is active. Scanning is separate from rendering so the UI only ever reads it.
const std = @import("std");
const steam = @import("../steam.zig");

pub const Source = enum { workshop, local };

/// Playback support estimate computed lazily when an item is selected.
pub const Support = enum { unknown, full, partial, none };

pub const Item = struct {
    id: []const u8,
    title: []const u8,
    /// Absolute directory with project.json / scene.pkg.
    path: []const u8,
    /// "video" / "scene" / "web" once project.json was read.
    project_type: []const u8,
    preview_path: ?[]const u8,
    source: Source,
    /// Cached preview bitmap handle (RGBA upload); null until decoded.
    has_preview: bool = false,

    pub fn subtitle(self: *const Item) []const u8 {
        return switch (self.source) {
            .workshop => self.id,
            .local => "локальная папка",
        };
    }
};

pub const Library = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayListUnmanaged(Item) = .{},
    /// Steam installation discovered at startup (owned).
    install: ?steam.Install = null,
    /// Error message shown in the UI when Steam is missing.
    status: []const u8 = "",

    pub fn init(allocator: std.mem.Allocator) Library {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Library) void {
        for (self.items.items) |it| {
            self.allocator.free(it.id);
            self.allocator.free(it.title);
            self.allocator.free(it.path);
            self.allocator.free(it.project_type);
            if (it.preview_path) |p| self.allocator.free(p);
        }
        self.items.deinit(self.allocator);
        if (self.install) |*inst| inst.deinit();
    }

    /// Finds Steam and lists every workshop wallpaper. Safe to call repeatedly.
    pub fn scan(self: *Library) void {
        self.clearItems();
        self.status = "";
        if (self.install == null) {
            self.install = self.discover();
        }
        if (self.install == null) {
            self.status = "Steam не найден — укажите папку с обоями вручную";
            return;
        }
        const inst = &self.install.?;
        if (inst.we_dir == null) {
            self.status = "Wallpaper Engine не установлен (нужен для общих шейдеров)";
        }
        var list = steam.listWorkshopItems(self.allocator, inst) catch return;
        defer list.deinit(self.allocator);

        // Titles from Steam's own cache when available; project.json as the fallback.
        var cache = steam.readLibraryCache(self.allocator, inst);
        defer if (cache) |*c| c.deinit(self.allocator);

        for (list.items) |wi| {
            var cached_title: ?[]const u8 = null;
            if (cache) |*c| cached_title = c.titleFor(wi.id);
            if (cached_title) |title| {
                self.addItemWithTitle(wi.path, wi.id, .workshop, title) catch {};
            } else {
                self.addItem(wi.path, wi.id, .workshop) catch {};
            }
            self.allocator.free(wi.id);
        }
    }

    fn discover(self: *Library) ?steam.Install {
        // Registry first (honours custom install locations), then the conventional paths.
        if (registrySteamPath(self.allocator)) |reg| {
            defer self.allocator.free(reg);
            if (steam.discoverAt(self.allocator, reg) catch null) |inst| return inst;
        }
        var roots = steam.candidateRoots(self.allocator) catch return null;
        defer {
            for (roots.items) |r| self.allocator.free(r);
            roots.deinit(self.allocator);
        }
        for (roots.items) |root| {
            if (steam.discoverAt(self.allocator, root) catch null) |inst| return inst;
        }
        return null;
    }

    fn clearItems(self: *Library) void {
        for (self.items.items) |it| {
            self.allocator.free(it.id);
            self.allocator.free(it.title);
            self.allocator.free(it.path);
            self.allocator.free(it.project_type);
            if (it.preview_path) |p| self.allocator.free(p);
        }
        self.items.clearRetainingCapacity();
    }

    /// Reads project.json (or infers from file names) and appends an item.
    pub fn addItem(self: *Library, dir: []const u8, id: []const u8, source: Source) !void {
        const proj = readProjectMeta(self.allocator, dir);
        defer proj.deinit(self.allocator);

        // A folder without an explicit id can still identify itself through project.json.
        const effective_id = if (id.len > 0) id else (proj.workshop_id orelse "");
        var title: []const u8 = undefined;
        var ptype: []const u8 = undefined;
        var preview: ?[]const u8 = null;

        if (proj.json != null) {
            title = try self.allocator.dupe(u8, proj.title orelse if (effective_id.len > 0) effective_id else std.fs.path.basename(dir));
            ptype = try self.allocator.dupe(u8, proj.ptype orelse "scene");
            if (proj.preview) |p| {
                preview = try std.fs.path.join(self.allocator, &.{ dir, p });
            }
        } else {
            title = try self.allocator.dupe(u8, if (effective_id.len > 0) effective_id else std.fs.path.basename(dir));
            ptype = try self.allocator.dupe(u8, "scene");
        }
        errdefer self.allocator.free(title);

        if (preview == null) {
            const guess = try std.fs.path.join(self.allocator, &.{ dir, "preview.jpg" });
            if (fileExists(guess)) {
                preview = guess;
            } else self.allocator.free(guess);
        }

        try self.items.append(self.allocator, .{
            .id = try self.allocator.dupe(u8, if (effective_id.len > 0) effective_id else std.fs.path.basename(dir)),
            .title = title,
            .path = try self.allocator.dupe(u8, dir),
            .project_type = ptype,
            .preview_path = preview,
            .source = source,
        });
    }

    /// Appends an item with a title supplied by Steam (skips project.json parsing so
    /// a big library opens instantly).
    fn addItemWithTitle(self: *Library, dir: []const u8, id: []const u8, source: Source, title: []const u8) !void {
        const guess = try std.fs.path.join(self.allocator, &.{ dir, "preview.jpg" });
        const has_guess = fileExists(guess);
        if (!has_guess) self.allocator.free(guess);
        try self.items.append(self.allocator, .{
            .id = try self.allocator.dupe(u8, id),
            .title = try self.allocator.dupe(u8, title),
            .path = try self.allocator.dupe(u8, dir),
            .project_type = try self.allocator.dupe(u8, "scene"),
            .preview_path = if (has_guess) guess else null,
            .source = source,
        });
    }

    pub fn find(self: *const Library, id: []const u8) ?usize {
        for (self.items.items, 0..) |it, idx| {
            if (std.mem.eql(u8, it.id, id)) return idx;
        }
        return null;
    }

    pub fn assetsDir(self: *const Library) ?[]const u8 {
        if (self.install) |inst| return inst.assets_dir;
        return null;
    }
};

/// Field copies owned by the caller's allocator (plus the raw JSON for diagnostics).
/// HKCU/HKLM SteamPath via win_com.c (Windows only; the host build has no registry).
fn registrySteamPath(allocator: std.mem.Allocator) ?[]u8 {
    if (@import("builtin").os.tag != .windows) return null;
    var buf: [1024]u8 = undefined;
    const d3 = @import("../gfx/d3d11.zig");
    if (d3.win.c.fwp_steam_path_from_registry(&buf, buf.len) == 0) return null;
    const len = std.mem.indexOfScalar(u8, &buf, 0) orelse buf.len;
    if (len == 0) return null;
    return allocator.dupe(u8, buf[0..len]) catch null;
}

const ProjectMeta = struct {
    json: ?[]const u8 = null,
    title: ?[]const u8 = null,
    ptype: ?[]const u8 = null,
    preview: ?[]const u8 = null,
    /// Wallpaper Engine writes the workshop id into project.json as a number or string.
    workshop_id: ?[]const u8 = null,

    fn deinit(self: ProjectMeta, allocator: std.mem.Allocator) void {
        if (self.json) |j| allocator.free(j);
        if (self.workshop_id) |w| allocator.free(w);
        if (self.title) |t| allocator.free(t);
        if (self.ptype) |t| allocator.free(t);
        if (self.preview) |t| allocator.free(t);
    }
};

fn fileExists(path: []const u8) bool {
    const f = std.fs.cwd().openFile(path, .{}) catch return false;
    f.close();
    return true;
}

/// Reads just the fields the library needs; strings point into `json` (owned).
fn readProjectMeta(allocator: std.mem.Allocator, dir: []const u8) ProjectMeta {
    const path = std.fs.path.join(allocator, &.{ dir, "project.json" }) catch return .{};
    defer allocator.free(path);
    const f = std.fs.cwd().openFile(path, .{}) catch return .{};
    defer f.close();
    const raw = f.readToEndAlloc(allocator, 4 * 1024 * 1024) catch return .{};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw, .{}) catch {
        allocator.free(raw);
        return .{};
    };
    if (parsed != .object) {
        allocator.free(raw);
        return .{};
    }
    var meta = ProjectMeta{ .json = raw };
    if (parsed.object.get("title")) |t| {
        if (t == .string) meta.title = allocator.dupe(u8, t.string) catch null;
    }
    if (parsed.object.get("type")) |t| {
        if (t == .string) meta.ptype = allocator.dupe(u8, t.string) catch null;
    }
    if (parsed.object.get("preview")) |p| {
        if (p == .string) meta.preview = allocator.dupe(u8, p.string) catch null;
    }
    if (parsed.object.get("workshopid")) |w| {
        meta.workshop_id = switch (w) {
            .string => |v| allocator.dupe(u8, v) catch null,
            .integer => |v| std.fmt.allocPrint(allocator, "{d}", .{v}) catch null,
            .float => |v| std.fmt.allocPrint(allocator, "{d}", .{@as(i64, @intFromFloat(v))}) catch null,
            else => null,
        };
    }
    return meta;
}

test "library lists a local wallpaper folder and reads its project fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(.{ .sub_path = "project.json", .data =
        \\{ "title": "Aurora", "type": "scene", "preview": "cover.png" }
    });
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmp.dir.realpath(".", &path_buf);

    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    try lib.addItem(dir, "local-1", .local);
    try std.testing.expectEqual(@as(usize, 1), lib.items.items.len);
    try std.testing.expectEqualStrings("Aurora", lib.items.items[0].title);
    try std.testing.expectEqualStrings("scene", lib.items.items[0].project_type);
    try std.testing.expect(lib.items.items[0].preview_path != null);
}

test "project.json with nested property groups yields defaults (real WE shape)" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(base);

    const dir = "local/fancy";
    const created = try std.fs.path.join(std.testing.allocator, &.{ base, dir });
    defer std.testing.allocator.free(created);
    try std.fs.cwd().makePath(created);
    const proj =
        \\{
        \\  "contentrating": "Everyone",
        \\  "description": "test wallpaper",
        \\  "file": "scene.json",
        \\  "general": {
        \\    "properties": {
        \\      "schemecolor": { "order": 0, "text": "Color", "type": "color", "value": "0.2 0.4 0.6" },
        \\      "group": {
        \\        "order": 1,
        \\        "type": "group",
        \\        "value": {
        \\          "slider": { "order": 0, "type": "slider", "value": 0.75, "min": 0, "max": 1 }
        \\        }
        \\      }
        \\    },
        \\    "supportsaudioprocessing": true
        \\  },
        \\  "preview": "preview.png",
        \\  "tags": ["Abstract"],
        \\  "title": "Fancy Wallpaper",
        \\  "type": "scene",
        \\  "version": 1,
        \\  "workshopid": 2099541427
        \\}
    ;
    try tmp.dir.writeFile(.{ .sub_path = "local/fancy/project.json", .data = proj });

    var lib = Library.init(std.testing.allocator);
    defer lib.deinit();
    const full = try std.fs.path.join(std.testing.allocator, &.{ base, dir });
    defer std.testing.allocator.free(full);
    try lib.addItem(full, "", .local);

    try std.testing.expectEqual(@as(usize, 1), lib.items.items.len);
    const item = lib.items.items[0];
    try std.testing.expectEqualStrings("Fancy Wallpaper", item.title);
    try std.testing.expectEqualStrings("scene", item.project_type);
    try std.testing.expectEqualStrings("2099541427", item.id);
}
