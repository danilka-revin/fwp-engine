//! fwp — live wallpapers for Windows. Starts the desktop layer behind Explorer's
//! icons, then opens the control window. Everything is one process, one D3D11 device.
const std = @import("std");
const d3 = @import("gfx/d3d11.zig");
const sfc = @import("platform/surface.zig");
const theme = @import("theme.zig");
const steam = @import("steam.zig");
const library = @import("app/library.zig");
const player = @import("app/player.zig");
const desktop = @import("app/desktop.zig");
const main_window = @import("app/main_window.zig");
const doctor = @import("app/doctor.zig");
const settings_mod = @import("app/settings.zig");

const win = d3.win;

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{ .safety = false }){};
    const allocator = gpa.allocator();

    // COM + Media Foundation are required by D2D/WIC and by video playback.
    _ = win.c.CoInitializeEx(null, 0x2 | 0x0); // COINIT_APARTMENTTHREADED (0x2)

    // Diagnostic modes attach to the console they were launched from; the GUI
    // hides any console there might be.
    const argv = try std.process.argsAlloc(allocator);
    defer std.process.argsFree(allocator, argv);
    if (argv.len > 1) {
        const cmd = argv[1];
        if (std.mem.eql(u8, cmd, "--check-updates")) {
            win.c.fwp_attach_console();
            const code = doctor.runUpdateCheck(allocator, true) catch 1;
            std.process.exit(code);
        }
        if (std.mem.eql(u8, cmd, "--doctor") or std.mem.eql(u8, cmd, "--scan") or std.mem.eql(u8, cmd, "--load")) {
            win.c.fwp_attach_console();
            const code = doctor.run(allocator, argv[1..]) catch |err| {
                std.debug.print("diagnostics failed: {s}\n", .{@errorName(err)});
                return;
            };
            std.process.exit(code);
        }
    }

    const console = win.c.GetConsoleWindow();
    if (console != null) _ = win.c.ShowWindow(console, win.c.SW_HIDE);

    var engine = sfc.Engine.init(allocator) catch |err| {
        fatal(&.{ "Не удалось создать D3D11-устройство: ", @errorName(err) });
        return;
    };
    defer engine.deinit();

    var lib = library.Library.init(allocator);
    defer lib.deinit();
    lib.scan();

    // GPU scene texture is authored at 1080p and cover-scaled to the monitor.
    var gpu = d3.Gpu.init(allocator, 1920, 1080) catch |err| {
        fatal(&.{ "Не удалось создать рендерер сцены: ", @errorName(err) });
        return;
    };
    defer gpu.deinit();

    var pl = player.Player.init(allocator, &gpu);
    defer pl.deinit();

    var host = desktop.DesktopHost.init(allocator, &engine, &pl);
    // Not deferred: on an update restart the loop tears the desktop layer down
    // *before* returning, so the new process can take over WorkerW.
    var host_live = true;
    defer if (host_live) host.deinit();
    host.syncMonitors();

    // Restore the last wallpaper by id; fall back to the first item. The window
    // (created below) re-reads the same file for its own selection.
    var settings = settings_mod.Settings.init(allocator);
    defer settings.deinit();
    settings.load();
    var restored: ?usize = null;
    if (lib.items.items.len > 0) {
        var idx: usize = 0;
        if (lib.find(settings.last_id)) |found| idx = found;
        const item = lib.items.items[idx];
        pl.load(item.path, lib.assetsDir()) catch {};
        restored = idx;
        host.setVisible(true);
    }

    var window = main_window.MainWindow.init(allocator, &engine, &lib, &pl, &host) catch |err| {
        fatal(&.{ "Не удалось открыть окно: ", @errorName(err) });
        return;
    };
    defer window.deinit();

    if (restored) |idx| window.selected = idx;
    if (lib.items.items.len == 0) {
        // Nothing installed yet: keep the desktop layer idle but the window usable.
        host.setVisible(false);
    }

    var last = std.time.nanoTimestamp();
    var frame_budget_ns: u64 = 16_000_000;
    var prev_down = false;
    var input_ready = false;

    while (true) {
        var msg: win.c.MSG = undefined;
        while (win.c.fwp_peek_message(&msg) != 0) {
            if (msg.message == win.c.WM_QUIT) return;
            if (msg.hwnd == window.hwnd) {
                switch (msg.message) {
                    win.c.WM_SIZE => {
                        const cw = win.c.fwp_loword(msg.lParam);
                        const ch = win.c.fwp_hiword(@bitCast(msg.lParam));
                        if (cw > 0 and ch > 0) window.resize(@intCast(cw), @intCast(ch));
                    },
                    win.c.WM_MOUSEWHEEL => {
                        const delta = win.c.fwp_hiword(msg.wParam);
                        window.wheel += @as(f32, @floatFromInt(delta)) / 120.0;
                    },
                    else => {},
                }
            }
            _ = win.c.fwp_translate_dispatch(&msg);
        }

        const now = std.time.nanoTimestamp();
        const dt_ns: u64 = @intCast(@max(now - last, 0));
        last = now;
        const dt: f32 = @as(f32, @floatFromInt(dt_ns)) / 1e9;

        // Input for the control window (kept out of the window proc on purpose:
        // one place owns state, no cross-thread surprises).
        const down = win.c.GetAsyncKeyState(win.c.VK_LBUTTON) < 0;
        if (input_ready) {
            window.clicked = down and !prev_down;
            window.released = !down and prev_down;
        }
        prev_down = down;
        window.mouse_down = down;
        input_ready = true;
        var pt: win.c.POINT = undefined;
        if (win.c.GetCursorPos(&pt) != 0) {
            var client_pt: win.c.POINT = .{ .x = pt.x, .y = pt.y };
            _ = win.c.ScreenToClient(window.hwnd, &client_pt);
            window.mouse = .{
                .x = @as(f32, @floatFromInt(client_pt.x)) / window.view.dpi_scale,
                .y = @as(f32, @floatFromInt(client_pt.y)) / window.view.dpi_scale,
            };
        }

        // Desktop wallpaper tick (renders the scene texture and blits it behind icons).
        var mpos: win.c.POINT = .{ .x = 0, .y = 0 };
        _ = win.c.GetCursorPos(&mpos);
        host.present(dt, .{
            @as(f32, @floatFromInt(mpos.x)) / @max(@as(f32, @floatFromInt(win.c.GetSystemMetrics(0))), 1),
            @as(f32, @floatFromInt(mpos.y)) / @max(@as(f32, @floatFromInt(win.c.GetSystemMetrics(1))), 1),
        });

        window.frame(dt);
        if (window.restart_requested) {
            // The new instance re-attaches to WorkerW cleanly only if we leave no
            // desktop windows of our own behind.
            host.deinit();
            host_live = false;
            return;
        }

        // Sleep for the rest of the frame budget unless the window is minimised.
        frame_budget_ns = 1_000_000_000 / @max(window.fps_target, 1);
        const elapsed = std.time.nanoTimestamp() - last;
        if (elapsed < frame_budget_ns) {
            const sleep_ns: u64 = @intCast(frame_budget_ns - elapsed);
            std.time.sleep(sleep_ns);
        }
    }
}

fn fatal(parts: []const []const u8) void {
    var buf: [512]u8 = undefined;
    var n: usize = 0;
    for (parts) |p| {
        const take = @min(p.len, buf.len - n - 1);
        @memcpy(buf[n..][0..take], p[0..take]);
        n += take;
    }
    buf[n] = 0;
    _ = win.c.MessageBoxA(null, &buf, "fwp", 0x10);
}
