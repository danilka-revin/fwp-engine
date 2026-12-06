//! The desktop layer: a borderless window parented behind Explorer's icons (WorkerW)
//! that presents the live scene texture. One window per monitor.
const std = @import("std");
const d3 = @import("../gfx/d3d11.zig");
const sfc = @import("../platform/surface.zig");
const theme = @import("../theme.zig");
const player = @import("player.zig");

pub const win = d3.win;
const HWND = win.c.HWND;

pub const DesktopWindow = struct {
    hwnd: HWND,
    view: sfc.View,
    monitor: HMONITOR,
    /// True when the window sits behind the icons; false = plain fullscreen fallback.
    on_desktop: bool,
    owner: *DesktopHost,

    pub fn width(self: *const DesktopWindow) f32 {
        return @as(f32, @floatFromInt(self.view.width));
    }
    pub fn height(self: *const DesktopWindow) f32 {
        return @as(f32, @floatFromInt(self.view.height));
    }
};

const HMONITOR = win.c.HMONITOR;

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("fwp_desktop");

pub const DesktopHost = struct {
    allocator: std.mem.Allocator,
    engine: *sfc.Engine,
    windows: std.ArrayListUnmanaged(*DesktopWindow) = .{},
    /// Live wallpaper shown on every monitor.
    player: *player.Player,
    visible: bool = true,
    class_registered: bool = false,
    /// Where the frame counter is exposed for the UI.
    frames: u64 = 0,
    /// Cached D2D bitmaps per window (recreated after a scene resize).
    bitmap_cache: std.AutoHashMapUnmanaged(usize, *sfc.ID2D1Bitmap1) = .{},

    pub fn init(allocator: std.mem.Allocator, engine: *sfc.Engine, pl: *player.Player) DesktopHost {
        _ = fwpRegister();
        return .{ .allocator = allocator, .engine = engine, .player = pl };
    }

    pub fn deinit(self: *DesktopHost) void {
        for (self.windows.items) |w| {
            w.view.deinit(self.engine.dwrite);
            _ = win.c.DestroyWindow(w.hwnd);
            self.allocator.destroy(w);
        }
        self.windows.deinit(self.allocator);
    }

    fn fwpRegister() void {
        _ = win.c.fwp_register_window_class(class_name, desktopProc);
    }

    /// Creates (or recreates) one desktop window per monitor.
    pub fn syncMonitors(self: *DesktopHost) void {
        var monitors: [16]HMONITOR = undefined;
        const count: usize = @intCast(@max(win.c.fwp_enum_monitors(&monitors, 16), 0));

        var seen: [16]bool = .{false} ** 16;
        for (self.windows.items) |w| {
            var found = false;
            for (monitors[0..count]) |m| {
                if (m == w.monitor) found = true;
            }
            if (!found) {
                // Monitor disappeared: hide rather than destroy (resolution changes are noisy).
                _ = win.c.fwp_show_no_activate(w.hwnd, 0);
            }
        }
        for (monitors[0..count], 0..) |m, mi| {
            var m_rect: win.c.RECT = undefined;
            _ = win.c.fwp_monitor_rect(m, &m_rect);
            var exists = false;
            for (self.windows.items) |w| {
                if (w.monitor == m) {
                    exists = true;
                    seen[mi] = true;
                    _ = win.c.fwp_cover_monitor(w.hwnd, m);
                    const rect_w: u32 = @intCast(m_rect.right - m_rect.left);
                    w.view.resize(rect_w, @intCast(m_rect.bottom - m_rect.top));
                }
            }
            if (!exists) self.addMonitor(m) catch continue;
        }
    }

    fn addMonitor(self: *DesktopHost, monitor: HMONITOR) !void {
        var rect: win.c.RECT = undefined;
        if (win.c.fwp_monitor_rect(monitor, &rect) == 0) return;
        const w_win: i32 = rect.right - rect.left;
        const h_win: i32 = rect.bottom - rect.top;

        const hwnd = win.c.fwp_create_window(class_name, std.unicode.utf8ToUtf16LeStringLiteral("fwp wallpaper"),
            win.c.WS_POPUP, win.c.WS_EX_NOACTIVATE | win.c.WS_EX_TOOLWINDOW, rect.left, rect.top, w_win, h_win);
        if (hwnd == null) return error.WindowFailed;

        const dw = try self.allocator.create(DesktopWindow);
        errdefer self.allocator.destroy(dw);

        var view = try sfc.View.init(self.engine, hwnd, @intCast(w_win), @intCast(h_win), .dark);
        view.dpi_scale = sfc.dpiScale(hwnd);
        dw.* = .{
            .hwnd = hwnd,
            .view = view,
            .monitor = monitor,
            .on_desktop = win.c.fwp_attach_to_desktop(hwnd) != 0,
            .owner = self,
        };
        _ = win.c.fwp_cover_monitor(hwnd, monitor);
        // No-activate show keeps focus on whatever the user was doing.
        if (dw.on_desktop) {
            _ = win.c.fwp_show_no_activate(hwnd, if (self.visible) 1 else 0);
        } else {
            _ = win.c.fwp_show_no_activate(hwnd, 0);
        }
        try self.windows.append(self.allocator, dw);
    }

    pub fn setVisible(self: *DesktopHost, visible: bool) void {
        self.visible = visible;
        for (self.windows.items) |w| {
            _ = win.c.fwp_show_no_activate(w.hwnd, if (visible and w.on_desktop) 1 else 0);
        }
    }

    /// Renders the live wallpaper into the shared scene texture once per frame, then
    /// blits that texture into every desktop window.
    pub fn present(self: *DesktopHost, dt: f32, mouse: [2]f32) void {
        if (!self.visible or self.windows.items.len == 0) return;
        self.player.tick(dt, mouse);
        self.frames += 1;

        for (self.windows.items, 0..) |w, idx| {
            w.view.resize(w.view.width, w.view.height);
            w.view.beginDraw();
            w.view.clear(theme.dark.bg_deep);
            if (self.player.sceneTexture()) |tex| {
                // A dedicated D2D bitmap per view is created on demand and cached by
                // index; texture identity is stable until a resize/reload.
                if (self.bitmap(idx, tex)) |bmp| {
                    const lw = w.view.logicalSize();
                    const sz = self.player.gpu.sceneSize();
                    w.view.drawBitmap(bmp, .{ .x = 0, .y = 0, .w = lw.w, .h = lw.h }, .{ .x = 0, .y = 0, .w = @floatFromInt(sz.w), .h = @floatFromInt(sz.h) }, 1);
                }
            }
            _ = w.view.endDraw();
        }
    }

    fn bitmap(self: *DesktopHost, idx: usize, tex: *win.c.ID3D11Texture2D) ?*sfc.ID2D1Bitmap1 {
        if (self.bitmap_cache.get(idx)) |b| return b;
        const w = self.windows.items[idx];
        const bmp = self.engine.bitmapFromTexture(&w.view, tex) orelse return null;
        self.bitmap_cache.put(self.allocator, idx, bmp) catch return null;
        return bmp;
    }

    /// Drops cached D2D bitmaps (after the scene texture was recreated).
    pub fn invalidateBitmaps(self: *DesktopHost) void {
        var it = self.bitmap_cache.valueIterator();
        while (it.next()) |b| d3.release(b.*);
        self.bitmap_cache.clearRetainingCapacity();
    }
};

fn desktopProc(hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.c) isize {
    switch (msg) {
        win.c.WM_PAINT => {
            var ps: win.c.PAINTSTRUCT = undefined;
            _ = win.c.BeginPaint(hwnd, &ps);
            _ = win.c.EndPaint(hwnd, &ps);
            return 0;
        },
        win.c.WM_ERASEBKGND => return 1,
        else => {},
    }
    return win.c.fwp_def_window_proc(hwnd, msg, wparam, lparam);
}
