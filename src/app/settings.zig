//! Tiny persisted settings: the last wallpaper id and a few toggles. JSON in
//! %APPDATA%\fwp\settings.json so the desktop layer can come back after a reboot
//! without the user re-picking anything.
const std = @import("std");

pub const Settings = struct {
    allocator: std.mem.Allocator,
    /// Workshop/local id of the wallpaper that should be running.
    last_id: []const u8 = "",
    fps: u32 = 60,
    muted: bool = true,
    paused: bool = false,
    apply_to_desktop: bool = true,

    pub fn init(allocator: std.mem.Allocator) Settings {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Settings) void {
        if (self.last_id.len > 0) self.allocator.free(self.last_id);
    }

    /// Reads the settings file; a missing or broken file yields defaults.
    pub fn load(self: *Settings) void {
        const path = self.filePath() orelse return;
        defer self.allocator.free(path);
        const data = std.fs.cwd().readFileAlloc(self.allocator, path, 64 * 1024) catch return;
        defer self.allocator.free(data);

        const parsed = std.json.parseFromSlice(struct {
            last_id: []const u8 = "",
            fps: u32 = 60,
            muted: bool = true,
            paused: bool = false,
            apply_to_desktop: bool = true,
        }, self.allocator, data, .{ .ignore_unknown_fields = true }) catch return;
        defer parsed.deinit();

        if (self.last_id.len > 0) self.allocator.free(self.last_id);
        self.last_id = self.allocator.dupe(u8, parsed.value.last_id) catch "";
        self.fps = std.math.clamp(parsed.value.fps, 10, 240);
        self.muted = parsed.value.muted;
        self.paused = parsed.value.paused;
        self.apply_to_desktop = parsed.value.apply_to_desktop;
    }

    pub fn save(self: *Settings) void {
        const path = self.filePath() orelse return;
        defer self.allocator.free(path);
        if (std.fs.path.dirname(path)) |dir| std.fs.cwd().makePath(dir) catch {};

        const body = std.fmt.allocPrint(self.allocator, "{f}", .{std.json.fmt(.{
            .last_id = self.last_id,
            .fps = self.fps,
            .muted = self.muted,
            .paused = self.paused,
            .apply_to_desktop = self.apply_to_desktop,
        }, .{ .whitespace = .indent_2 })}) catch return;
        defer self.allocator.free(body);
        std.fs.cwd().writeFile(.{ .sub_path = path, .data = body }) catch {};
    }

    fn filePath(self: *Settings) ?[]const u8 {
        const base = envDir(self.allocator, "APPDATA") orelse return null;
        defer self.allocator.free(base);
        return std.fs.path.join(self.allocator, &.{ base, "fwp", "settings.json" }) catch null;
    }
};

/// Reads an environment variable into an owned string (works on the host too).
pub fn envDir(allocator: std.mem.Allocator, name: []const u8) ?[]u8 {
    if (@import("builtin").os.tag == .windows and std.mem.eql(u8, name, "APPDATA")) {
        const d3 = @import("../gfx/d3d11.zig");
        var buf: [1024]u8 = undefined;
        if (d3.win.c.fwp_appdata_path(&buf, buf.len) == 0) return null;
        const len = std.mem.indexOfScalar(u8, &buf, 0) orelse buf.len;
        if (len == 0) return null;
        return allocator.dupe(u8, buf[0..len]) catch null;
    }
    const v = std.process.getEnvVarOwned(allocator, name) catch return null;
    return v;
}

test "settings round trip defaults on missing file" {
    var s = Settings.init(std.testing.allocator);
    // Host tests have no APPDATA path: load must not crash or allocate.
    s.load();
    defer s.deinit();
    try std.testing.expectEqual(@as(u32, 60), s.fps);
}
