//! The control window: wallpaper library, live preview, and the honest compatibility
//! report for the selected wallpaper. Graphite surfaces, one ember accent, Mica chrome.
const std = @import("std");
const d3 = @import("../gfx/d3d11.zig");
const sfc = @import("../platform/surface.zig");
const theme = @import("../theme.zig");
const kit = @import("../ui/kit.zig");
const library = @import("library.zig");
const player = @import("player.zig");
const wic = @import("../platform/wic.zig");
const desktop = @import("desktop.zig");
const settings_mod = @import("settings.zig");
const update = @import("update.zig");
const cli = @import("../cli.zig");

pub const win = d3.win;
const HWND = win.c.HWND;

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("fwp_main");

pub const Preview = struct { bmp: *sfc.ID2D1Bitmap1, w: f32, h: f32 };

/// Filled by the check worker, consumed by the UI once `check_done` is set.
pub const UpdateJob = struct {
    allocator: std.mem.Allocator,
    release: ?update.Release = null,
    err: ?anyerror = null,
};

/// Filled by the download worker.
pub const DownloadJob = struct {
    allocator: std.mem.Allocator,
    path: ?[]const u8 = null,
    err: ?anyerror = null,
};

pub const Page = enum { library, appearance, updates, about };

pub const MainWindow = struct {
    allocator: std.mem.Allocator,
    engine: *sfc.Engine,
    view: sfc.View,
    hwnd: HWND,
    lib: *library.Library,
    player: *player.Player,
    host: *desktop.DesktopHost,
    settings: settings_mod.Settings,

    page: Page = .library,
    selected: ?usize = null,
    /// Preview bitmaps per library item, uploaded lazily.
    previews: std.AutoHashMapUnmanaged(usize, Preview) = .{},
    /// Scroll offset of the wallpaper list.
    scroll: f32 = 0,
    status_text: []const u8 = "",
    status_until: f32 = 0,
    time: f32 = 0,
    /// Owned text of the last load error (freed on the next one).
    error_text: ?[]const u8 = null,

    paused: bool = false,
    fit: enum { cover, contain, stretch } = .cover,
    fps_target: u32 = 60,
    muted: bool = true,
    apply_to_desktop: bool = true,

    /// Input state accumulated by the window proc between frames.
    mouse: sfc.Point = .{ .x = -1, .y = -1 },
    mouse_down: bool = false,
    clicked: bool = false,
    released: bool = false,
    wheel: f32 = 0,
    mouse_inside: bool = false,
    /// True while the fps slider is being dragged (keeps the knob under the cursor).
    dragging_fps: bool = false,

    /// Background release check. `check_job` is filled by the worker and read by the
    /// UI only after `check_done` flips.
    check_thread: ?std.Thread = null,
    check_job: ?*UpdateJob = null,
    check_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Background download (progress lives in an atomic so the bar animates).
    download_thread: ?std.Thread = null,
    download_job: ?*DownloadJob = null,
    download_progress: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),
    download_done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    updates: update.State = .{},
    /// Restart requested: the loop exits so the swap script can replace the exe.
    restart_requested: bool = false,
    auto_check_done: bool = false,

    pub fn init(
        allocator: std.mem.Allocator,
        engine: *sfc.Engine,
        lib: *library.Library,
        pl: *player.Player,
        host: *desktop.DesktopHost,
    ) !*MainWindow {
        _ = win.c.fwp_register_window_class(class_name, mainProc);
        const dpi: f32 = 1.0;
        const width: i32 = @intFromFloat(1080 * dpi);
        const height: i32 = @intFromFloat(720 * dpi);
        const hwnd = win.c.fwp_create_window(class_name, std.unicode.utf8ToUtf16LeStringLiteral("fwp — живые обои"), win.c.WS_OVERLAPPEDWINDOW,
            win.c.WS_EX_APPWINDOW, win.c.CW_USEDEFAULT, win.c.CW_USEDEFAULT, width, height);
        if (hwnd == null) return error.WindowFailed;

        const rect: win.c.RECT = .{ .left = 0, .top = 0, .right = width, .bottom = height };
        _ = rect;

        const self = try allocator.create(MainWindow);
        errdefer allocator.destroy(self);

        const scale = sfc.dpiScale(hwnd);
        var view = try sfc.View.init(engine, hwnd, @intCast(width), @intCast(height), .dark);
        view.dpi_scale = scale;
        self.* = .{
            .allocator = allocator,
            .engine = engine,
            .view = view,
            .hwnd = hwnd,
            .lib = lib,
            .player = pl,
            .host = host,
            .settings = settings_mod.Settings.init(allocator),
        };
        self.settings.load();
        self.fps_target = self.settings.fps;
        self.muted = self.settings.muted;
        self.paused = self.settings.paused;
        self.apply_to_desktop = self.settings.apply_to_desktop;
        _ = win.c.fwp_dwm_mica(hwnd, 1);
        _ = win.c.fwp_dwm_dark_mode(hwnd, 1);
        win.c.fwp_set_hwnd_icon(hwnd, win.c.fwp_instance(), 1);
        win.c.fwp_show_window(hwnd);
        return self;
    }

    pub fn deinit(self: *MainWindow) void {
        // Workers may still be touching their jobs; join before anything is freed.
        if (self.check_thread) |t| t.join();
        if (self.download_thread) |t| t.join();
        if (self.check_job) |job| {
            if (job.release) |rel| {
                var r = rel;
                r.deinit();
            }
            self.allocator.destroy(job);
        }
        if (self.download_job) |job| {
            if (job.path) |p| self.allocator.free(p);
            self.allocator.destroy(job);
        }
        if (self.updates.release) |*rel| rel.deinit();
        self.settings.deinit();
        if (self.error_text) |t| self.allocator.free(t);
        self.releasePreviews();
        self.previews.deinit(self.allocator);
        self.view.deinit(self.engine.dwrite);
        _ = win.c.DestroyWindow(self.hwnd);
        self.allocator.destroy(self);
    }

    /// Selects a wallpaper: loads it into the player and shows it on the desktop.
    pub fn select(self: *MainWindow, idx: usize) void {
        if (idx >= self.lib.items.items.len) return;
        self.selected = idx;
        const item = self.lib.items.items[idx];
        self.player.load(item.path, self.lib.assetsDir()) catch |err| {
            self.flashErr(err);
            return;
        };
        self.host.invalidateBitmaps();
        self.host.setVisible(self.apply_to_desktop);
        if (self.settings.last_id.len > 0) self.allocator.free(self.settings.last_id);
        self.settings.last_id = self.allocator.dupe(u8, item.id) catch "";
        self.settings.save();
        self.flash(if (self.player.report.notes.items.len > 0) "Загружено с замечаниями" else "Обои запущены");
    }

    fn setPaused(self: *MainWindow, paused: bool) void {
        self.paused = paused;
        self.player.paused = paused;
        self.settings.paused = paused;
        self.settings.save();
    }

    /// Kicks off a release check on a worker thread (one at a time).
    pub fn checkForUpdates(self: *MainWindow) void {
        if (self.check_thread != null) return;
        self.updates.phase = .checking;
        self.updates.setMessage("Проверяю обновления…", .{});

        const job = self.allocator.create(UpdateJob) catch return;
        job.* = .{ .allocator = self.allocator };
        self.check_done.store(false, .release);
        self.check_job = job;
        self.check_thread = std.Thread.spawn(.{}, checkWorker, .{ job, &self.check_done }) catch {
            self.allocator.destroy(job);
            self.check_job = null;
            self.updates.phase = .failed;
            self.updates.setMessage("Не удалось запустить проверку", .{});
            return;
        };
    }

    fn checkWorker(job: *UpdateJob, done: *std.atomic.Value(bool)) void {
        job.release = update.fetchLatest(job.allocator) catch |err| blk: {
            job.err = err;
            break :blk null;
        };
        done.store(true, .release);
    }

    /// Called from the frame; adopts the worker result when it is ready. Never blocks.
    fn pollUpdateCheck(self: *MainWindow) void {
        if (self.check_thread == null) return;
        if (!self.check_done.load(.acquire)) return;
        self.check_thread.?.join();
        self.check_thread = null;
        const job = self.check_job orelse return;
        self.check_job = null;

        if (job.release) |rel| {
            if (self.updates.release) |*old| old.deinit();
            self.updates.release = rel;
            if (self.updates.hasUpdate()) {
                self.updates.phase = .available;
                self.updates.setMessage("Доступна версия {s}", .{rel.tag});
            } else {
                self.updates.phase = .up_to_date;
                self.updates.setMessage("Установлена последняя версия ({s})", .{rel.tag});
            }
        } else if (job.err) |err| {
            if (err == error.NoMoreReleases) {
                self.updates.phase = .up_to_date;
                self.updates.setMessage("Релизов пока нет — у вас актуальная сборка", .{});
            } else {
                self.updates.phase = .failed;
                self.updates.setMessage("Не удалось проверить: {s}", .{@errorName(err)});
            }
        }
        self.allocator.destroy(job);
    }

    /// Downloads the available release in the background; the UI polls progress.
    pub fn downloadUpdate(self: *MainWindow) void {
        if (self.updates.release == null) return;
        if (self.download_thread != null) return;
        self.updates.phase = .downloading;
        self.download_progress.store(0, .release);
        self.download_done.store(false, .release);
        self.updates.setMessage("Скачиваю {s}…", .{self.updates.release.?.tag});

        const job = self.allocator.create(DownloadJob) catch return;
        job.* = .{ .allocator = self.allocator };
        self.download_job = job;
        self.download_thread = std.Thread.spawn(.{}, downloadWorker, .{ job, &self.updates.release.?, &self.download_progress, &self.download_done }) catch {
            self.allocator.destroy(job);
            self.download_job = null;
            self.updates.phase = .failed;
            self.updates.setMessage("Не удалось начать загрузку", .{});
            return;
        };
    }

    fn downloadWorker(job: *DownloadJob, rel: *const update.Release, progress: *std.atomic.Value(u32), done: *std.atomic.Value(bool)) void {
        job.path = update.download(job.allocator, rel, progress) catch |err| blk: {
            job.err = err;
            break :blk null;
        };
        done.store(true, .release);
    }

    fn pollDownload(self: *MainWindow) void {
        if (self.download_thread == null) return;
        self.updates.progress = @bitCast(self.download_progress.load(.acquire));
        if (!self.download_done.load(.acquire)) return;
        self.download_thread.?.join();
        self.download_thread = null;
        const job = self.download_job orelse return;
        self.download_job = null;

        if (job.path) |path| {
            self.updates.downloaded_path = path;
            self.updates.phase = .ready;
            self.updates.progress = 1;
            self.updates.setMessage("{s} скачана — перезапустить", .{self.updates.release.?.tag});
        } else {
            self.updates.phase = .failed;
            self.updates.setMessage("Загрузка не удалась: {s}", .{@errorName(job.err orelse error.Unknown)});
        }
        self.allocator.destroy(job);
    }

    /// Installs the downloaded update: a setup asset runs silently (it knows how to
    /// update an installed copy), otherwise a swap script replaces the portable exe.
    pub fn applyUpdate(self: *MainWindow) void {
        const path = self.updates.downloaded_path orelse return;
        const is_installer = if (self.updates.release) |r| r.asset_is_installer else false;

        if (is_installer) {
            // The installer waits for this process to exit, then replaces files.
            update.runInstaller(self.allocator, path) catch |err| {
                self.updates.setMessage("Не удалось запустить установщик: {s}", .{@errorName(err)});
                return;
            };
        } else {
            const script = update.writeSwapScript(self.allocator, path) catch |err| {
                self.updates.setMessage("Не удалось подготовить замену: {s}", .{@errorName(err)});
                return;
            };
            defer self.allocator.free(script);
            update.spawnSwapScript(self.allocator, script) catch |err| {
                self.updates.setMessage("Не удалось запустить установку: {s}", .{@errorName(err)});
                return;
            };
        }
        self.restart_requested = true;
    }

    fn flash(self: *MainWindow, text: []const u8) void {
        self.status_text = text;
        self.status_until = self.time + 4.0;
    }

    /// Keeps a load error alive for the toast (one small allocation per failure).
    fn flashErr(self: *MainWindow, err: anyerror) void {
        const text = std.fmt.allocPrint(self.allocator, "Ошибка загрузки: {s}", .{@errorName(err)}) catch return;
        if (self.error_text) |old| self.allocator.free(old);
        self.error_text = text;
        self.status_text = text;
        self.status_until = self.time + 6.0;
    }

    pub fn resize(self: *MainWindow, w: u32, h: u32) void {
        self.view.resize(w, h);
    }

    // ---- frame ------------------------------------------------------------

    pub fn frame(self: *MainWindow, dt: f32) void {
        self.time += dt;
        if (self.time > 1.2 and !self.auto_check_done) {
            self.auto_check_done = true;
            self.checkForUpdates();
        }
        self.pollUpdateCheck();
        self.pollDownload();
        const lw = self.view.logicalSize();

        self.view.beginDraw();
        self.paint(lw.w, lw.h);
        _ = self.view.endDraw();

        self.clicked = false;
        self.released = false;
        self.wheel = 0;
    }

    fn input(self: *MainWindow) kit.Input {
        return .{
            .mouse = self.mouse,
            .mouse_down = self.mouse_down,
            .clicked = self.clicked,
            .released = self.released,
            .wheel = self.wheel,
        };
    }

    fn paint(self: *MainWindow, w: f32, h: f32) void {
        const p = self.view.palette;
        self.view.clear(p.bg);

        var k = kit.Kit.begin(&self.view, self.input());
        // Sidebar
        const side_w = theme.layout.sidebar;
        if (self.view.makeBrush(p.bg_deep)) |br| {
            self.view.fillRect(.{ .x = 0, .y = 0, .w = side_w, .h = h }, 0, br);
            d3.release(br);
        } else |_| {}
        self.view.hairline(side_w - 1, 0, 1);

        self.paintSidebar(&k, side_w, h);

        // Content area
        const cx = side_w + theme.space.section;
        const cw = w - side_w - theme.space.section * 2;
        switch (self.page) {
            .library => self.paintLibrary(&k, cx, theme.space.xxl, cw, h - theme.space.xxl * 2),
            .appearance => self.paintAppearance(&k, cx, theme.space.xxl, cw, h - theme.space.xxl * 2),
            .updates => self.paintUpdates(&k, cx, theme.space.xxl, cw, h - theme.space.xxl * 2),
            .about => self.paintAbout(&k, cx, theme.space.xxl, cw, h - theme.space.xxl * 2),
        }

        // Toast
        if (self.status_text.len > 0 and self.time < self.status_until) {
            self.paintToast(&k, w, h);
        }
        k.end();
    }

    fn paintSidebar(self: *MainWindow, k: *kit.Kit, side_w: f32, h: f32) void {
        const p = self.view.palette;
        const pad = theme.space.l;
        var y: f32 = theme.space.xl;

        // Wordmark: "fwp" in strong text with the ember dot as the signature.
        self.view.text("fwp", .{ .x = pad, .y = y, .w = 120, .h = 30 }, self.view.engine.fonts.title, self.view.brushes.text);
        if (self.view.makeBrush(p.accent)) |br| {
            self.view.fillRect(.{ .x = pad + 62, .y = y + 20, .w = 6, .h = 6 }, 3, br);
            d3.release(br);
        } else |_| {}
        y += 44;
        k.muted("живые обои", pad, y, side_w - pad * 2);
        y += 36;

        const rows = [_]struct { page: Page, text: []const u8, glyph: []const u8 }{
            .{ .page = .library, .text = "Библиотека", .glyph = "▤" },
            .{ .page = .appearance, .text = "Оформление", .glyph = "◐" },
            .{ .page = .updates, .text = "Обновления", .glyph = "↻" },
            .{ .page = .about, .text = "О программе", .glyph = "ⓘ" },
        };
        for (rows) |row| {
            const r = sfc.Rect{ .x = theme.space.s, .y = y, .w = side_w - theme.space.s * 2, .h = 40 };
            if (k.navRow(r, row.text, self.page == row.page, row.glyph)) {
                self.page = row.page;
            }
            y += 44;
        }

        // Bottom status: Steam / WE availability as a quiet dot line.
        const bot_y = h - 88;
        const inst = self.lib.install;
        const has_steam = inst != null;
        const has_we = if (inst) |i| i.we_dir != null else false;
        k.status(pad, bot_y, if (has_steam) p.positive else p.warn, if (has_steam) "Steam найден" else "Steam не найден");
        k.status(pad, bot_y + 22, if (has_we) p.positive else p.warn, if (has_we) "Wallpaper Engine есть" else "WE не установлен");
        if (inst) |i| {
            const count = self.lib.items.items.len;
            var buf: [64]u8 = undefined;
            const txt = std.fmt.bufPrint(&buf, "{d} обоев в мастерской", .{count}) catch "";
            k.muted(txt, pad, bot_y + 48, side_w - pad * 2);
            _ = i;
        }
        k.muted("fwp 0.1 · Zig + D3D11", pad, h - 28, side_w - pad * 2);
    }

    fn paintLibrary(self: *MainWindow, k: *kit.Kit, x: f32, y: f32, w: f32, h: f32) void {
        const p = self.view.palette;
        // Header
        self.view.text("Библиотека", .{ .x = x, .y = y, .w = w, .h = 34 }, self.view.engine.fonts.title, self.view.brushes.text);
        var sub: [128]u8 = undefined;
        const count = self.lib.items.items.len;
        const sub_text = if (count == 0)
            self.lib.status
        else
            std.fmt.bufPrint(&sub, "{d} обоев · выберите, чтобы запустить", .{count}) catch "";
        k.caption(sub_text, x, y + 36, w);

        // Two-column: list (left, 360) and preview/report (right).
        const list_w: f32 = @min(380, w * 0.42);
        const gap = theme.space.xxl;
        var ly = y + 76;

        // Toolbar buttons
        const btn_h: f32 = 32;
        if (k.button(.{ .x = x, .y = ly, .w = 132, .h = btn_h }, .{ .label = "Обновить", .role = .secondary })) {
            self.releasePreviews();
            self.previews.clearRetainingCapacity();
            self.lib.scan();
            if (self.selected) |sel| {
                if (sel >= self.lib.items.items.len) {
                    self.selected = null;
                }
            }
            self.flash("Библиотека обновлена");
        }
        if (k.button(.{ .x = x + 140, .y = ly, .w = 148, .h = btn_h }, .{ .label = if (self.paused) "Продолжить" else "Пауза", .role = .ghost })) {
            self.setPaused(!self.paused);
        }
        // The updater advertises itself right where the user looks first.
        if (self.updates.hasUpdate()) {
            var pill: [64]u8 = undefined;
            const label = std.fmt.bufPrint(&pill, "Обновить до {s}", .{self.updates.release.?.tag}) catch "Обновить";
            if (k.button(.{ .x = x + 296, .y = ly, .w = 176, .h = btn_h }, .{ .label = label, .role = .primary })) {
                self.page = .updates;
            }
        } else if (self.updates.phase == .up_to_date) {
            k.muted("обновлений нет", x + 296, ly + 7, 160);
        }
        ly += btn_h + theme.space.m;

        // List panel
        const list_h = h - (ly - y) - 8;
        const list_rect = sfc.Rect{ .x = x, .y = ly, .w = list_w, .h = list_h };
        k.panel(list_rect);
        self.view.pushClip(list_rect.inset(1));

        // Wheel over the list scrolls it; clamped to the content height.
        const row_h: f32 = 64;
        const content_h: f32 = @as(f32, @floatFromInt(self.lib.items.items.len)) * (row_h + 2) + theme.space.s * 2;
        const max_scroll = @max(content_h - list_h, 0);
        if (self.wheel != 0 and self.mouse.x >= list_rect.x and self.mouse.x <= list_rect.right() and
            self.mouse.y >= list_rect.y and self.mouse.y <= list_rect.bottom())
        {
            self.scroll -= self.wheel * 48;
        }
        self.scroll = @max(@min(self.scroll, max_scroll), 0);

        var iy = ly + theme.space.s - self.scroll;
        for (self.lib.items.items, 0..) |*item, idx| {
            if (iy + row_h < ly or iy > ly + list_h) {
                iy += row_h + 2;
                continue;
            }
            const r = sfc.Rect{ .x = x + theme.space.xs, .y = iy, .w = list_w - theme.space.s, .h = row_h };
            const badge = if (std.mem.eql(u8, item.project_type, "scene")) "сцена" else item.project_type;
            if (k.listTile(r, item.title, item.subtitle(), self.selected != null and self.selected.? == idx, badge, std.mem.eql(u8, item.project_type, "scene"))) {
                if (self.selected != idx) {
                    self.select(idx);
                }
            }
            iy += row_h + 2;
        }
        if (self.lib.items.items.len == 0) {
            k.caption("Мастерская пуста — подпишитесь на обои в Steam", x + theme.space.l, ly + theme.space.l, list_w - theme.space.l * 2);
            k.muted("и нажмите «Обновить».", x + theme.space.l, ly + theme.space.l + 22, list_w - theme.space.l * 2);
        }
        self.view.popClip();

        // Preview + report
        const px = x + list_w + gap;
        const pw = w - list_w - gap;
        if (self.selected) |sel| {
            const item = self.lib.items.items[sel];
            const preview_h = @min(h * 0.46, pw * 0.5625);
            const preview_rect = sfc.Rect{ .x = px, .y = ly, .w = pw, .h = preview_h };
            k.panel(preview_rect);
            self.view.pushClip(preview_rect);
            if (self.previewBitmap(sel)) |b| {
                self.view.drawBitmap(b.bmp, preview_rect.inset(1), .{ .x = 0, .y = 0, .w = b.w, .h = b.h }, 1);
            } else {
                self.view.fillRect(preview_rect.inset(1), theme.radius.panel - 1, self.view.brushes.bg_deep);
                k.caption("Превью не найдено", preview_rect.x + theme.space.l, preview_rect.y + preview_rect.h / 2 - 10, preview_rect.w - theme.space.l * 2);
            }
            // Title plate over the bottom of the preview (scrim keeps it readable).
            const plate_h: f32 = 64;
            const plate = sfc.Rect{ .x = preview_rect.x, .y = preview_rect.bottom() - plate_h, .w = preview_rect.w, .h = plate_h };
            self.view.fillRect(plate, 0, self.view.brushes.scrim);
            self.view.text(item.title, .{ .x = plate.x + theme.space.l, .y = plate.y + 10, .w = plate.w - theme.space.l * 2, .h = 24 }, self.view.engine.fonts.body_strong, self.view.brushes.on_image);
            k.muted(item.id, plate.x + theme.space.l, plate.y + 34, plate.w - theme.space.l * 2);
            self.view.popClip();

            // Report card
            const ry = ly + preview_h + theme.space.l;
            const report_rect = sfc.Rect{ .x = px, .y = ry, .w = pw, .h = h - (ry - y) - 8 };
            if (report_rect.h > 80) {
                k.panel(report_rect);
                self.paintReport(k, report_rect);
            }
        } else {
            const empty = sfc.Rect{ .x = px, .y = ly, .w = pw, .h = h - (ly - y) - 8 };
            k.panel(empty);
            self.view.text("Выберите обои слева", .{ .x = empty.x + theme.space.xxl, .y = empty.y + empty.h / 2 - 30, .w = empty.w - theme.space.xxl * 2, .h = 28 }, self.view.engine.fonts.title, self.view.brushes.secondary);
            k.caption("fwp запускает сцены из Мастерской и проверяет каждый шейдер,", empty.x + theme.space.xxl, empty.y + empty.h / 2 + 6, empty.w - theme.space.xxl * 2);
            k.caption("вместо того чтобы тихо ломаться.", empty.x + theme.space.xxl, empty.y + empty.h / 2 + 30, empty.w - theme.space.xxl * 2);
            _ = p;
        }
    }

    fn paintReport(self: *MainWindow, k: *kit.Kit, r: sfc.Rect) void {
        const p = self.view.palette;
        const rep = &self.player.report;
        const pad = theme.space.l;
        var y = r.y + pad;

        k.sectionTitle("СОВМЕСТИМОСТЬ", r.x + pad, y, r.w - pad * 2);
        y += 24;

        // Big figure with the compat percentage and a status dot.
        var buf: [64]u8 = undefined;
        const pct = std.fmt.bufPrint(&buf, "{d}%", .{@as(u32, @intFromFloat(rep.compat * 100))}) catch "—";
        const color = if (rep.compat >= 0.999) p.positive else if (rep.compat > 0.6) p.warn else p.negative;
        if (self.view.makeBrush(color)) |br| {
            self.view.text(pct, .{ .x = r.x + pad, .y = y, .w = 120, .h = 40 }, self.view.engine.fonts.figure, br);
            d3.release(br);
        } else |_| {}
        self.view.text(rep.headline, .{ .x = r.x + pad + 96, .y = y + 8, .w = r.w - pad * 2 - 96, .h = 24 }, self.view.engine.fonts.body_strong, self.view.brushes.text);
        y += 44;

        // Counters row
        var counters: [160]u8 = undefined;
        const counters_text = std.fmt.bufPrint(&counters, "объекты {d} · текстуры {d}/{d} · шейдеры {d}/{d}", .{
            rep.objects,
            rep.textures_ok,
            rep.textures_ok + rep.textures_failed,
            rep.passes_ok,
            rep.passes_ok + rep.passes_failed,
        }) catch "";
        k.muted(counters_text, r.x + pad, y, r.w - pad * 2);
        y += 26;
        self.view.hairline(r.x + pad, y, r.w - pad * 2);
        y += 12;

        // Notes (warnings first)
        for ([_]u8{ 1, 0, 2 }) |want| {
            for (rep.notes.items) |n| {
                const sev: u8 = @intFromEnum(n.severity);
                if (sev != want) continue;
                if (y > r.bottom() - pad - 18) break;
                const dot = switch (n.severity) {
                    .info => p.text_muted,
                    .warning => p.warn,
                    .unsupported => p.negative,
                };
                if (self.view.makeBrush(dot)) |br| {
                    self.view.fillRect(.{ .x = r.x + pad, .y = y + 7, .w = 6, .h = 6 }, 3, br);
                    d3.release(br);
                } else |_| {}
                self.view.text(n.text, .{ .x = r.x + pad + 14, .y = y, .w = r.w - pad * 2 - 14, .h = 20 }, self.view.engine.fonts.caption, self.view.brushes.secondary);
                y += 22;
            }
        }
        if (rep.notes.items.len == 0) {
            k.caption("Шейдеры скомпилировались без замечаний.", r.x + pad, y, r.w - pad * 2);
        }
    }

    fn paintAppearance(self: *MainWindow, k: *kit.Kit, x: f32, y: f32, w: f32, h: f32) void {
        const p = self.view.palette;
        self.view.text("Оформление", .{ .x = x, .y = y, .w = w, .h = 34 }, self.view.engine.fonts.title, self.view.brushes.text);
        var yy = y + 52;
        const card_w = @min(w, 640);
        const card = sfc.Rect{ .x = x, .y = yy, .w = card_w, .h = 236 };
        k.panel(card);
        const pad = theme.space.xl;
        var iy = card.y + pad;
        k.sectionTitle("ОБОИ", card.x + pad, iy, card.w - pad * 2);
        iy += 26;

        if (k.checkbox(.{ .x = card.x + pad, .y = iy, .w = 260, .h = 24 }, self.apply_to_desktop, "Показывать на рабочем столе")) {
            self.apply_to_desktop = !self.apply_to_desktop;
            self.host.setVisible(self.apply_to_desktop);
            self.settings.apply_to_desktop = self.apply_to_desktop;
            self.settings.save();
        }
        iy += 32;
        if (k.checkbox(.{ .x = card.x + pad, .y = iy, .w = 260, .h = 24 }, self.paused, "Пауза (экономия батареи)")) {
            self.setPaused(!self.paused);
        }
        iy += 32;
        if (k.checkbox(.{ .x = card.x + pad, .y = iy, .w = 260, .h = 24 }, self.muted, "Без звука")) {
            self.muted = !self.muted;
            self.settings.muted = self.muted;
            self.settings.save();
        }
        iy += 36;

        k.sectionTitle("КАЧЕСТВО", card.x + pad, iy, card.w - pad * 2);
        iy += 26;
        const fps_rect = sfc.Rect{ .x = card.x + pad, .y = iy, .w = card.w - pad * 2 - 56, .h = 20 };
        if (self.clicked and k.hit(fps_rect)) self.dragging_fps = true;
        if (!self.mouse_down) self.dragging_fps = false;
        const fps_val = k.slider(fps_rect, @floatFromInt(self.fps_target), self.dragging_fps, 30, 144);
        const new_fps: u32 = @intFromFloat(@round(fps_val));
        if (new_fps != self.fps_target) {
            self.fps_target = new_fps;
            self.settings.fps = new_fps;
            self.settings.save();
        }
        var buf: [16]u8 = undefined;
        k.muted(std.fmt.bufPrint(&buf, "{d} fps", .{self.fps_target}) catch "", card.right() - 56, iy + 2, 48);

        yy += 252;
        const note = sfc.Rect{ .x = x, .y = yy, .w = card_w, .h = 96 };
        k.panel(note);
        k.caption("Пауза и ограничение fps снижают нагрузку до уровня статичной обоины.", note.x + pad, note.y + pad, note.w - pad * 2);
        k.caption("Прозрачные акценты — единственный яркий элемент интерфейса.", note.x + pad, note.y + pad + 22, note.w - pad * 2);
        _ = h;
        _ = p;
    }

    fn paintUpdates(self: *MainWindow, k: *kit.Kit, x: f32, y: f32, w: f32, h: f32) void {
        const p = self.view.palette;
        const pad = theme.space.xl;
        self.view.text("Обновления", .{ .x = x, .y = y, .w = w, .h = 34 }, self.view.engine.fonts.title, self.view.brushes.text);
        var sub: [128]u8 = undefined;
        k.caption(std.fmt.bufPrint(&sub, "Текущая версия {s} · релизы GitHub", .{cli.version}) catch "", x, y + 36, w);

        var yy = y + 76;
        const card_w = @min(w, 720);

        // Release status card.
        const card = sfc.Rect{ .x = x, .y = yy, .w = card_w, .h = 168 };
        k.panel(card);
        var iy = card.y + pad;
        const dot_color = switch (self.updates.phase) {
            .available, .downloading, .ready => p.accent,
            .up_to_date => p.positive,
            .failed => p.warn,
            else => p.text_secondary,
        };
        if (self.view.makeBrush(dot_color)) |br| {
            self.view.fillRect(.{ .x = card.x + pad, .y = iy + 7, .w = 8, .h = 8 }, 4, br);
            d3.release(br);
        } else |_| {}
        k.label(self.updates.text(), card.x + pad + 18, iy, card.w - pad * 2 - 18, true);
        iy += 30;
        if (self.updates.release) |rel| {
            k.muted(rel.name, card.x + pad, iy, card.w - pad * 2);
            iy += 22;
            if (rel.published.len >= 10) {
                var datebuf: [64]u8 = undefined;
                k.caption(std.fmt.bufPrint(&datebuf, "Опубликовано {s}", .{rel.published[0..10]}) catch "", card.x + pad, iy, card.w - pad * 2);
                iy += 22;
            }
            if (rel.asset_name.len == 0) {
                k.caption("В релизе нет .exe. Скачайте установщик со страницы релиза.", card.x + pad, iy, card.w - pad * 2);
                iy += 22;
            } else if (rel.asset_is_installer) {
                k.caption("Обновление через установщик: он сам заменит файлы и перезапустит fwp.", card.x + pad, iy, card.w - pad * 2);
                iy += 22;
            }
        }

        // Actions.
        const btn_y = card.bottom() - 56;
        const can_download = self.updates.phase == .available and self.updates.release != null and self.updates.release.?.asset_url.len > 0;
        if (k.button(.{ .x = card.x + pad, .y = btn_y, .w = 200, .h = 34 }, .{ .label = "Проверить", .role = .secondary, .enabled = self.check_thread == null })) {
            self.checkForUpdates();
        }
        if (k.button(.{ .x = card.x + pad + 212, .y = btn_y, .w = 180, .h = 34 }, .{ .label = "Скачать", .role = .primary, .enabled = can_download })) {
            self.downloadUpdate();
        }
        if (k.button(.{ .x = card.x + pad + 404, .y = btn_y, .w = 196, .h = 34 }, .{ .label = "Перезапустить", .role = .primary, .enabled = self.updates.phase == .ready })) {
            self.applyUpdate();
        }
        if (self.updates.phase == .downloading) {
            const bar = sfc.Rect{ .x = card.x + pad, .y = btn_y - 18, .w = card.w - pad * 2, .h = 4 };
            self.view.fillRect(bar, 2, self.view.brushes.raised);
            self.view.fillRect(.{ .x = bar.x, .y = bar.y, .w = bar.w * std.math.clamp(self.updates.progress, 0, 1), .h = bar.h }, 2, self.view.brushes.accent);
        }

        // Changelog of the found release.
        yy = card.bottom() + theme.space.m;
        if (self.updates.release) |rel| {
            if (rel.notes.len > 0) {
                const notes_card = sfc.Rect{ .x = x, .y = yy, .w = card_w, .h = @min(@max(h - (yy - y), 120), 320) };
                k.panel(notes_card);
                k.sectionTitle("ЧТО НОВОГО", notes_card.x + pad, notes_card.y + pad, notes_card.w - pad * 2);
                self.view.text(rel.notes[0..@min(rel.notes.len, 4000)], .{
                    .x = notes_card.x + pad,
                    .y = notes_card.y + pad + 26,
                    .w = notes_card.w - pad * 2,
                    .h = notes_card.h - pad * 2 - 26,
                }, self.view.engine.fonts.caption, self.view.brushes.secondary);
            }
        }
    }

    fn paintAbout(self: *MainWindow, k: *kit.Kit, x: f32, y: f32, w: f32, h: f32) void {
        self.view.text("О программе", .{ .x = x, .y = y, .w = w, .h = 34 }, self.view.engine.fonts.title, self.view.brushes.text);
        const yy = y + 52;
        const card_w = @min(w, 640);
        const card = sfc.Rect{ .x = x, .y = yy, .w = card_w, .h = h - 52 - 40 };
        k.panel(card);
        const pad = theme.space.xl;
        var iy = card.y + pad;
        k.label("fwp 0.1", card.x + pad, iy, card.w - pad * 2, true);
        iy += 26;
        k.caption("Рантайм живых обоев для Windows на Zig + D3D11. Запускает сцены", card.x + pad, iy, card.w - pad * 2);
        iy += 20;
        k.caption("из Мастерской Wallpaper Engine, не поставляя его ассеты: нужна", card.x + pad, iy, card.w - pad * 2);
        iy += 20;
        k.caption("установленная лицензионная Wallpaper Engine и подписки на обои.", card.x + pad, iy, card.w - pad * 2);
        iy += 32;
        k.sectionTitle("ДВИЖОК", card.x + pad, iy, card.w - pad * 2);
        iy += 24;
        k.caption("D3D11 · D2D1/DWrite · Media Foundation · WIC · WorkerW", card.x + pad, iy, card.w - pad * 2);
        iy += 24;
        k.caption("GLSL-шейдеры WE транслируются в HLSL и компилируются на месте;", card.x + pad, iy, card.w - pad * 2);
        iy += 20;
        k.caption("несовместимые проходы честно показываются в отчёте.", card.x + pad, iy, card.w - pad * 2);
        iy += 32;
        k.muted("Дизайн-направление: graphite + ember, 4px сетка, один акцент.", card.x + pad, iy, card.w - pad * 2);
    }

    fn paintToast(self: *MainWindow, k: *kit.Kit, w: f32, h: f32) void {
        const p = self.view.palette;
        _ = p;
        var wide: [256]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&wide, self.status_text[0..@min(self.status_text.len, 200)]) catch return;
        const tw: f32 = @as(f32, @floatFromInt(@min(n, 200))) * 7.2 + 40;
        const r = sfc.Rect{ .x = w - tw - theme.space.xxl, .y = h - 64, .w = tw, .h = 40 };
        if (self.view.makeBrush(.{ .r = 0.09, .g = 0.09, .b = 0.1, .a = 0.96 })) |br| {
            self.view.fillRect(r, theme.radius.control, br);
            d3.release(br);
        } else |_| {}
        self.view.strokeRect(r, theme.radius.control, self.view.brushes.hairline_strong, 1);
        self.view.text(self.status_text, .{ .x = r.x + 16, .y = r.y, .w = r.w - 32, .h = r.h }, self.view.engine.fonts.caption, self.view.brushes.text);
        _ = k;
    }

    fn releasePreviews(self: *MainWindow) void {
        var it = self.previews.valueIterator();
        while (it.next()) |b| d3.release(b.bmp);
    }

    fn previewBitmap(self: *MainWindow, idx: usize) ?Preview {
        if (self.previews.get(idx)) |b| return b;
        const item = self.lib.items.items[idx];
        const path = item.preview_path orelse return null;
        const img = wic.loadFile(self.allocator, path, 960) catch return null;
        defer self.allocator.free(img.bgra);
        const bmp = self.view.createBitmap(img.width, img.height, img.bgra, img.width * 4) orelse return null;
        const entry = Preview{ .bmp = bmp, .w = @floatFromInt(img.width), .h = @floatFromInt(img.height) };
        self.previews.put(self.allocator, idx, entry) catch {};
        return entry;
    }
};

fn mainProc(hwnd: HWND, msg: u32, wparam: usize, lparam: isize) callconv(.c) isize {
    switch (msg) {
        win.c.WM_PAINT => {
            var ps: win.c.PAINTSTRUCT = undefined;
            _ = win.c.BeginPaint(hwnd, &ps);
            _ = win.c.EndPaint(hwnd, &ps);
            return 0;
        },
        win.c.WM_ERASEBKGND => return 1,
        win.c.WM_MOUSEMOVE, win.c.WM_LBUTTONDOWN, win.c.WM_LBUTTONUP, win.c.WM_MOUSEWHEEL, win.c.WM_MOUSELEAVE => {
            // Input is pulled from the OS each frame by the app loop; nothing to store here.
            return 0;
        },
        win.c.WM_CLOSE => {
            _ = win.c.DestroyWindow(hwnd);
            return 0;
        },
        win.c.WM_DESTROY => {
            win.c.PostQuitMessage(0);
            return 0;
        },
        else => {},
    }
    return win.c.fwp_def_window_proc(hwnd, msg, wparam, lparam);
}
