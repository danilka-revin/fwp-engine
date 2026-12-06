//! Wallpaper playback: owns the vfs + scene for one desktop, renders it into the
//! GPU scene texture, and reports honest compatibility results per wallpaper.
const std = @import("std");
const d3 = @import("../gfx/d3d11.zig");
const types = @import("../scene/types.zig");
const parse = @import("../scene/parse.zig");
const vfsmod = @import("../vfs.zig");
const media = @import("../platform/media.zig");

pub const PlaybackKind = enum { none, scene, video, unsupported };

pub const Note = struct {
    severity: enum { info, warning, unsupported },
    text: []const u8,
};

/// Result of preparing a wallpaper for the GPU: what worked, what didn't.
pub const Report = struct {
    kind: PlaybackKind = .none,
    title: []const u8 = "",
    /// Objects, textures and passes that made it to the GPU.
    objects: usize = 0,
    textures_ok: usize = 0,
    textures_failed: usize = 0,
    passes_ok: usize = 0,
    passes_failed: usize = 0,
    /// 0..1 heuristic: share of successfully compiled passes.
    compat: f32 = 1,
    notes: std.ArrayListUnmanaged(Note) = .{},
    /// Human-readable one-liner for the UI ("работает с упрощениями").
    headline: []const u8 = "",

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        for (self.notes.items) |n| allocator.free(n.text);
        self.notes.deinit(allocator);
    }

    pub fn addNote(self: *Report, allocator: std.mem.Allocator, sev: @TypeOf(@as(Note, undefined).severity), comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(allocator, fmt, args) catch return;
        self.notes.append(allocator, .{ .severity = sev, .text = text }) catch allocator.free(text);
    }
};

pub const LoadedScene = struct {
    loaded: parse.Loaded,

    pub fn deinit(self: *LoadedScene) void {
        self.loaded.scene.deinit();
    }
};

pub const Player = struct {
    allocator: std.mem.Allocator,
    gpu: *d3.Gpu,
    vfs: ?vfsmod.Vfs = null,
    scene: ?LoadedScene = null,
    video: ?media.Player = null,
    report: Report = .{},
    /// Time since the wallpaper started, in seconds.
    time: f32 = 0,
    /// Smoothed parallax offset.
    parallax: [2]f32 = .{ 0, 0 },
    paused: bool = false,
    /// Wallpaper path currently loaded (owned).
    path: ?[]const u8 = null,

    pub fn init(allocator: std.mem.Allocator, gpu: *d3.Gpu) Player {
        return .{ .allocator = allocator, .gpu = gpu };
    }

    pub fn deinit(self: *Player) void {
        self.unload();
        if (self.path) |p| self.allocator.free(p);
    }

    pub fn unload(self: *Player) void {
        self.report.deinit(self.allocator);
        self.report = .{};
        if (self.video) |*v| {
            v.deinit();
            self.video = null;
        }
        if (self.scene) |*s| {
            // GPU resources keyed in the scene's gpu maps must be released first.
            self.releaseSceneGpu(&s.loaded.scene);
            s.deinit();
            self.scene = null;
        }
        if (self.vfs) |*v| {
            v.deinit();
            self.vfs = null;
        }
        self.time = 0;
    }

    fn releaseSceneGpu(self: *Player, scene: *types.Scene) void {
        var tit = scene.gpu.textures.valueIterator();
        while (tit.next()) |t| {
            const tex: *d3.Texture = @ptrCast(@alignCast(t.*));
            tex.deinit();
            self.allocator.destroy(tex);
        }
        scene.gpu.textures.deinit(scene.arena.allocator());
        var pit = scene.gpu.passes.valueIterator();
        while (pit.next()) |p| {
            const pass: *d3.Pass = @ptrCast(@alignCast(p.*));
            pass.deinit();
            self.allocator.destroy(pass);
        }
        scene.gpu.passes.deinit(scene.arena.allocator());
        scene.gpu.animations.deinit(scene.arena.allocator());
        scene.gpu = .{};
    }

    /// Loads a wallpaper directory (workshop item or local project).
    pub fn load(self: *Player, wallpaper_dir: []const u8, assets_dir: ?[]const u8) !void {
        self.unload();
        if (self.path) |p| {
            self.allocator.free(p);
            self.path = null;
        }
        self.path = try self.allocator.dupe(u8, wallpaper_dir);

        self.vfs = try openWallpaper(self.allocator, wallpaper_dir, assets_dir);

        var loaded = parse.load(self.allocator, &self.vfs.?, null) catch |err| {
            self.report.kind = .unsupported;
            self.report.addNote(self.allocator, .unsupported, "проект не загрузился: {s}", .{@errorName(err)});
            self.report.headline = "не поддерживается";
            return;
        };

        switch (loaded.scene.project.type) {
            .scene => {
                const stats = self.gpu.prepareScene(&loaded.scene);
                self.report.kind = if (stats.passes_compiled + stats.passes_failed == 0) .unsupported else .scene;
                self.report.title = loaded.scene.project.title;
                self.report.objects = loaded.scene.objects.len;
                self.report.textures_ok = stats.textures_loaded;
                self.report.textures_failed = stats.textures_failed;
                self.report.passes_ok = stats.passes_compiled;
                self.report.passes_failed = stats.passes_failed;
                const total = stats.passes_compiled + stats.passes_failed;
                self.report.compat = if (total == 0) 0 else @as(f32, @floatFromInt(stats.passes_compiled)) / @as(f32, @floatFromInt(total));
                for (loaded.diagnostics) |d| {
                    self.report.addNote(self.allocator, switch (d.severity) {
                        .info => .info,
                        .warning => .warning,
                        .unsupported => .unsupported,
                    }, "{s}", .{d.message});
                }
                if (stats.passes_failed > 0) {
                    self.report.addNote(self.allocator, .warning, "{d} из {d} шейдеров не скомпилировались — эти эффекты пропущены", .{ stats.passes_failed, total });
                }
                self.report.headline = if (self.report.compat >= 0.999)
                    "полная совместимость"
                else if (self.report.compat > 0.6)
                    "работает с упрощениями"
                else
                    "частично поддерживается";
                self.scene = .{ .loaded = loaded };
            },
            .video => {
                // Video wallpapers: project file holds video.mp4 (or a path in `file`).
                const rel = if (loaded.scene.project.scene_file.len > 0) loaded.scene.project.scene_file else "video.mp4";
                const full = try std.fs.path.join(self.allocator, &.{ wallpaper_dir, rel });
                defer self.allocator.free(full);
                self.video = media.Player.open(self.allocator, full) catch null;
                self.report.kind = if (self.video != null) .video else .unsupported;
                self.report.title = loaded.scene.project.title;
                self.report.headline = if (self.video != null) "видео" else "видео не открылось";
                if (self.video == null) self.report.addNote(self.allocator, .unsupported, "Media Foundation не смог открыть {s}", .{rel});
                loaded.scene.deinit();
            },
            .web => {
                self.report.kind = .unsupported;
                self.report.title = loaded.scene.project.title;
                self.report.headline = "web-обои пока не поддерживаются";
                self.report.addNote(self.allocator, .unsupported, "Web-обои требуют WebView2 (в разработке)", .{});
                loaded.scene.deinit();
            },
        }
    }

    /// Loads a scene from an in-memory vfs (used by tests/preview).
    pub fn attachScene(self: *Player, loaded: parse.Loaded) void {
        const stats = self.gpu.prepareScene(&loaded.scene);
        self.report.kind = if (stats.passes_compiled + stats.passes_failed == 0) .unsupported else .scene;
        self.report.title = loaded.scene.project.title;
        self.report.objects = loaded.scene.objects.len;
        self.report.passes_ok = stats.passes_compiled;
        self.report.passes_failed = stats.passes_failed;
        self.scene = .{ .loaded = loaded };
    }

    /// Advances time and renders one frame into the GPU scene texture.
    pub fn tick(self: *Player, dt: f32, mouse: [2]f32) void {
        const clamped = @min(dt, 0.1);
        if (!self.paused) self.time += clamped;

        // Parallax easing (WE moves the camera a fraction of the pointer offset).
        const target = [2]f32{ (mouse[0] - 0.5) * 120, (mouse[1] - 0.5) * 120 };
        const ease = @min(1.0, clamped * 4.0);
        self.parallax[0] += (target[0] - self.parallax[0]) * ease;
        self.parallax[1] += (target[1] - self.parallax[1]) * ease;

        if (self.scene) |*s| {
            self.gpu.renderScene(&s.loaded.scene, .{
                .time = self.time,
                .mouse = mouse,
                .parallax = .{ -self.parallax[0], self.parallax[1] },
            });
            return;
        }
        if (self.video) |*v| {
            if (v.ensureTexture(self.gpu)) v.advance(self.gpu, clamped);
        }
    }

    /// Live GPU texture for the desktop window (scene or video), if any.
    pub fn sceneTexture(self: *Player) ?*d3.win.c.ID3D11Texture2D {
        if (self.scene != null) return self.gpu.sceneTexture();
        return null;
    }

    pub fn videoTexture(self: *Player) ?*d3.Texture {
        if (self.video) |*v| return v.texture;
        return null;
    }

    pub fn kind(self: *const Player) PlaybackKind {
        return self.report.kind;
    }
};

/// Opens a wallpaper folder: project.json on disk or scene.pkg archive.
pub fn openWallpaper(allocator: std.mem.Allocator, dir: []const u8, assets_dir: ?[]const u8) !vfsmod.Vfs {
    const pkgmod = @import("../format/pkg.zig");
    var vfs = vfsmod.Vfs.initFull(allocator, dir, assets_dir orelse "");
    if (!vfs.exists("project.json")) {
        const pkg_path = try std.fs.path.join(allocator, &.{ dir, "scene.pkg" });
        defer allocator.free(pkg_path);
        const f = std.fs.cwd().openFile(pkg_path, .{}) catch return vfs;
        defer f.close();
        const bytes = try f.readToEndAlloc(allocator, 512 * 1024 * 1024);
        if (pkgmod.Package.open(allocator, bytes) catch null) |pkg| {
            vfs.attachPkg(pkg, bytes);
        } else {
            allocator.free(bytes);
        }
    }
    return vfs;
}
