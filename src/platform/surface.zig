//! D2D1 + DWrite drawing on top of a single shared D3D11 device.
//!
//! `Engine` owns the device, the D2D factory/device and the text formats; every
//! window is a `View` with its own swap chain + D2D device context (D2D brushes are
//! per-context, formats are not). One device means the live scene texture can be
//! drawn into any view without a copy through system memory.
const std = @import("std");
const d3 = @import("../gfx/d3d11.zig");
const theme = @import("../theme.zig");

pub const win = d3.win;
pub const com = d3.com;
const HWND = win.c.HWND;

pub const IDWriteTextFormat = win.c.IDWriteTextFormat;
pub const ID2D1SolidColorBrush = win.c.ID2D1SolidColorBrush;
pub const ID2D1DeviceContext = win.c.ID2D1DeviceContext;
pub const ID2D1Bitmap1 = win.c.ID2D1Bitmap1;

/// A D2D1 rectangle in logical (96dpi) pixels.
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn right(self: Rect) f32 {
        return self.x + self.w;
    }
    pub fn bottom(self: Rect) f32 {
        return self.y + self.h;
    }
    pub fn center(self: Rect) Point {
        return .{ .x = self.x + self.w / 2, .y = self.y + self.h / 2 };
    }
    pub fn contains(self: Rect, p: Point) bool {
        return p.x >= self.x and p.x < self.x + self.w and p.y >= self.y and p.y < self.y + self.h;
    }
    pub fn inset(self: Rect, d: f32) Rect {
        return .{ .x = self.x + d, .y = self.y + d, .w = @max(0, self.w - 2 * d), .h = @max(0, self.h - 2 * d) };
    }
    pub fn offset(self: Rect, dx: f32, dy: f32) Rect {
        return .{ .x = self.x + dx, .y = self.y + dy, .w = self.w, .h = self.h };
    }
};

pub const Point = struct { x: f32, y: f32 };

pub const Fonts = struct {
    body: *IDWriteTextFormat,
    body_strong: *IDWriteTextFormat,
    caption: *IDWriteTextFormat,
    label: *IDWriteTextFormat,
    title: *IDWriteTextFormat,
    figure: *IDWriteTextFormat,
    mono: *IDWriteTextFormat,
};

pub const Brushes = struct {
    text: *ID2D1SolidColorBrush,
    secondary: *ID2D1SolidColorBrush,
    muted: *ID2D1SolidColorBrush,
    accent: *ID2D1SolidColorBrush,
    accent_hover: *ID2D1SolidColorBrush,
    on_accent: *ID2D1SolidColorBrush,
    positive: *ID2D1SolidColorBrush,
    negative: *ID2D1SolidColorBrush,
    warn: *ID2D1SolidColorBrush,
    hairline: *ID2D1SolidColorBrush,
    hairline_strong: *ID2D1SolidColorBrush,
    surface: *ID2D1SolidColorBrush,
    raised: *ID2D1SolidColorBrush,
    hover: *ID2D1SolidColorBrush,
    selection: *ID2D1SolidColorBrush,
    bg: *ID2D1SolidColorBrush,
    bg_deep: *ID2D1SolidColorBrush,
    scrim: *ID2D1SolidColorBrush,
    on_image: *ID2D1SolidColorBrush,
};

/// Shared GPU resources: one D3D11 device for the whole app.
pub const Engine = struct {
    allocator: std.mem.Allocator,
    device: *win.c.ID3D11Device,
    context: *win.c.ID3D11DeviceContext,
    dxgi_factory: *win.c.IDXGIFactory2,
    d2d_factory: *win.c.ID2D1Factory1,
    d2d_device: *win.c.ID2D1Device,
    dwrite: *win.c.IDWriteFactory,
    fonts: Fonts,

    pub fn init(allocator: std.mem.Allocator) !Engine {
        var dxgi: ?*win.c.IDXGIFactory2 = null;
        if (d3.failed(com.c.fwp_dxgi_create_factory(@ptrCast(&dxgi))) or dxgi == null) return error.DXGIFailed;

        var adapter: ?*win.c.IDXGIAdapter1 = null;
        _ = com.c.fwp_dxgi_factory_enum_adapters1(dxgi.?, 0, @ptrCast(&adapter));
        defer d3.release(adapter);

        var device: ?*win.c.ID3D11Device = null;
        var context: ?*win.c.ID3D11DeviceContext = null;
        if (d3.failed(com.c.fwp_d3d11_create_device(adapter, @ptrCast(&device), @ptrCast(&context))) or device == null or context == null) {
            return error.DeviceFailed;
        }

        var factory: ?*win.c.ID2D1Factory1 = null;
        if (d3.failed(com.c.fwp_d2d_create_factory(@ptrCast(&factory))) or factory == null) return error.D2DFailed;

        var d2d_device: ?*win.c.ID2D1Device = null;
        if (d3.failed(com.c.fwp_d2d_create_device(factory.?, device.?, @ptrCast(&d2d_device))) or d2d_device == null) {
            return error.D2DFailed;
        }

        var dw: ?*win.c.IDWriteFactory = null;
        if (d3.failed(com.c.fwp_dwrite_create_factory(@ptrCast(&dw))) or dw == null) return error.DWriteFailed;

        return .{
            .allocator = allocator,
            .device = device.?,
            .context = context.?,
            .dxgi_factory = dxgi.?,
            .d2d_factory = factory.?,
            .d2d_device = d2d_device.?,
            .dwrite = dw.?,
            .fonts = try createFonts(dw.?),
        };
    }

    pub fn deinit(self: *Engine) void {
        const f = self.fonts;
        d3.release(f.body);
        d3.release(f.body_strong);
        d3.release(f.caption);
        d3.release(f.label);
        d3.release(f.title);
        d3.release(f.figure);
        d3.release(f.mono);
        d3.release(self.dwrite);
        d3.release(self.d2d_device);
        d3.release(self.d2d_factory);
        d3.release(self.dxgi_factory);
        d3.release(self.context);
        d3.release(self.device);
    }

    /// Creates a D2D bitmap wrapping a D3D11 texture (live preview in any view).
    pub fn bitmapFromTexture(self: *Engine, view: *View, texture: *win.c.ID3D11Texture2D) ?*ID2D1Bitmap1 {
        _ = self;
        var out: ?*ID2D1Bitmap1 = null;
        if (d3.failed(com.c.fwp_d2d_create_bitmap_from_texture(view.context, texture, @ptrCast(&out)))) return null;
        return out;
    }
};

/// A window that presents through DXGI and draws through D2D.
pub const View = struct {
    engine: *Engine,
    hwnd: HWND,
    swap: *win.c.IDXGISwapChain1,
    context: *ID2D1DeviceContext,
    target: ?*ID2D1Bitmap1 = null,
    brushes: Brushes = undefined,
    palette: theme.Palette,
    theme_kind: theme.Theme,
    width: u32 = 0,
    height: u32 = 0,
    dpi_scale: f32 = 1.0,
    /// Last swap-chain frame drawn; lets the app skip redundant work.
    frame_drawn: u64 = 0,

    pub fn init(engine: *Engine, hwnd: HWND, width: u32, height: u32, kind: theme.Theme) !View {
        var ctx: ?*ID2D1DeviceContext = null;
        if (d3.failed(com.c.fwp_d2d_device_create_context(engine.d2d_device, @ptrCast(&ctx))) or ctx == null) {
            return error.D2DFailed;
        }

        var desc = std.mem.zeroes(win.c.DXGI_SWAP_CHAIN_DESC1);
        var swap: ?*win.c.IDXGISwapChain1 = null;
        const hr = com.c.fwp_dxgi_swapchain_create(engine.dxgi_factory, engine.device, hwnd, width, height, &desc, @ptrCast(&swap));
        if (d3.failed(hr) or swap == null) return error.SwapChainFailed;

        var view = View{
            .engine = engine,
            .hwnd = hwnd,
            .swap = swap.?,
            .context = ctx.?,
            .palette = theme.Palette.of(kind),
            .theme_kind = kind,
            .width = width,
            .height = height,
        };
        try view.createTarget();
        view.brushes = try view.createBrushes();
        return view;
    }

    pub fn deinit(self: *View, dwrite: *win.c.IDWriteFactory) void {
        _ = dwrite;
        self.destroyBrushes();
        d3.release(self.target);
        d3.release(self.context);
        d3.release(self.swap);
    }

    fn destroyBrushes(self: *View) void {
        inline for (std.meta.fields(Brushes)) |field| {
            d3.release(@field(self.brushes, field.name));
        }
    }

    fn createBrushes(self: *View) !Brushes {
        const p = self.palette;
        return .{
            .text = try self.makeBrush(p.text),
            .secondary = try self.makeBrush(p.text_secondary),
            .muted = try self.makeBrush(p.text_muted),
            .accent = try self.makeBrush(p.accent),
            .accent_hover = try self.makeBrush(p.accent_hover),
            .on_accent = try self.makeBrush(p.on_accent),
            .positive = try self.makeBrush(p.positive),
            .negative = try self.makeBrush(p.negative),
            .warn = try self.makeBrush(p.warn),
            .hairline = try self.makeBrush(p.hairline),
            .hairline_strong = try self.makeBrush(p.hairline_strong),
            .surface = try self.makeBrush(p.surface),
            .raised = try self.makeBrush(p.raised),
            .hover = try self.makeBrush(p.hover),
            .selection = try self.makeBrush(p.selection),
            .bg = try self.makeBrush(p.bg),
            .bg_deep = try self.makeBrush(p.bg_deep),
            .scrim = try self.makeBrush(.{ .r = 0, .g = 0, .b = 0, .a = 0.42 }),
            .on_image = try self.makeBrush(.{ .r = 0.97, .g = 0.96, .b = 0.94, .a = 1 }),
        };
    }

    pub fn makeBrush(self: *View, c: theme.Color) !*ID2D1SolidColorBrush {
        var out: ?*ID2D1SolidColorBrush = null;
        const color = win.c.D2D1_COLOR_F{ .r = c.r, .g = c.g, .b = c.b, .a = c.a };
        if (d3.failed(com.c.fwp_d2d_create_solid_brush(self.context, color, @ptrCast(&out))) or out == null) return error.BrushFailed;
        return out.?;
    }

    pub fn setTheme(self: *View, t: theme.Theme) void {
        self.theme_kind = t;
        self.palette = theme.Palette.of(t);
        const p = self.palette;
        recolor(self.brushes.text, p.text);
        recolor(self.brushes.secondary, p.text_secondary);
        recolor(self.brushes.muted, p.text_muted);
        recolor(self.brushes.accent, p.accent);
        recolor(self.brushes.accent_hover, p.accent_hover);
        recolor(self.brushes.on_accent, p.on_accent);
        recolor(self.brushes.positive, p.positive);
        recolor(self.brushes.negative, p.negative);
        recolor(self.brushes.warn, p.warn);
        recolor(self.brushes.hairline, p.hairline);
        recolor(self.brushes.hairline_strong, p.hairline_strong);
        recolor(self.brushes.surface, p.surface);
        recolor(self.brushes.raised, p.raised);
        recolor(self.brushes.hover, p.hover);
        recolor(self.brushes.selection, p.selection);
        recolor(self.brushes.bg, p.bg);
        recolor(self.brushes.bg_deep, p.bg_deep);
    }

    fn createTarget(self: *View) !void {
        var buffer: ?*win.c.IDXGISurface = null;
        if (d3.failed(com.c.fwp_dxgi_swapchain_buffer(self.swap, 0, &win.c.IID_IDXGISurface, @ptrCast(&buffer))) or buffer == null) {
            return error.TargetFailed;
        }
        defer d3.release(buffer);
        var target: ?*ID2D1Bitmap1 = null;
        if (d3.failed(com.c.fwp_d2d_create_bitmap_from_dxgi(self.context, buffer.?, @ptrCast(&target))) or target == null) {
            return error.TargetFailed;
        }
        self.target = target;
    }

    pub fn resize(self: *View, width: u32, height: u32) void {
        if (width == 0 or height == 0) return;
        if (width == self.width and height == self.height and self.target != null) return;
        if (self.target) |t| {
            d3.release(t);
            self.target = null;
        }
        _ = com.c.fwp_dxgi_swapchain_resize(self.swap, width, height);
        self.width = width;
        self.height = height;
        self.createTarget() catch {};
    }

    pub fn beginDraw(self: *View) void {
        if (self.target) |t| com.c.fwp_d2d_set_target(self.context, t);
        com.c.fwp_d2d_begin_draw(self.context);
        com.c.fwp_d2d_set_scale(self.context, self.dpi_scale);
    }

    pub fn endDraw(self: *View) bool {
        const hr = com.c.fwp_d2d_end_draw(self.context);
        _ = com.c.fwp_dxgi_swapchain_present(self.swap, 1);
        return d3.succeeded(hr);
    }

    pub fn clear(self: *View, c: theme.Color) void {
        com.c.fwp_d2d_clear(self.context, .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a });
    }

    pub fn logicalSize(self: *View) struct { w: f32, h: f32 } {
        return .{
            .w = @as(f32, @floatFromInt(self.width)) / self.dpi_scale,
            .h = @as(f32, @floatFromInt(self.height)) / self.dpi_scale,
        };
    }

    // ---- primitives (logical px) -----------------------------------------

    pub fn fillRect(self: *View, r: Rect, radius: f32, brush: *ID2D1SolidColorBrush) void {
        com.c.fwp_d2d_fill_rect(self.context, cRect(r), radius, brush);
    }

    pub fn strokeRect(self: *View, r: Rect, radius: f32, brush: *ID2D1SolidColorBrush, width_px: f32) void {
        com.c.fwp_d2d_draw_rect(self.context, cRect(r), radius, brush, width_px);
    }

    /// 1-device-pixel divider.
    pub fn hairline(self: *View, x: f32, y: f32, w: f32) void {
        const h = 1.0 / self.dpi_scale;
        com.c.fwp_d2d_fill_rect(self.context, cRect(.{ .x = x, .y = y, .w = w, .h = h }), 0, self.brushes.hairline);
    }

    pub fn text(self: *View, str: []const u8, r: Rect, fmt: *IDWriteTextFormat, brush: *ID2D1SolidColorBrush) void {
        if (str.len == 0) return;
        var wide_buf: [1024]u16 = undefined;
        const in = str[0..@min(str.len, wide_buf.len - 1)];
        const n = std.unicode.utf8ToUtf16Le(&wide_buf, in) catch return;
        com.c.fwp_d2d_draw_text(self.context, &wide_buf, @intCast(n), fmt, cRect(r), brush);
    }

    pub fn pushClip(self: *View, r: Rect) void {
        com.c.fwp_d2d_push_clip(self.context, cRect(r));
    }

    pub fn popClip(self: *View) void {
        com.c.fwp_d2d_pop_clip(self.context);
    }

    /// BGRA pixels -> D2D bitmap (cover art).
    pub fn createBitmap(self: *View, width: u32, height: u32, bgra: []const u8, stride: u32) ?*ID2D1Bitmap1 {
        var out: ?*ID2D1Bitmap1 = null;
        if (d3.failed(com.c.fwp_d2d_create_sample_bitmap(self.context, bgra.ptr, width, height, stride, @ptrCast(&out)))) return null;
        return out;
    }

    pub fn drawBitmap(self: *View, bmp: *ID2D1Bitmap1, dest: Rect, src: Rect, opacity: f32) void {
        com.c.fwp_d2d_draw_bitmap(self.context, bmp, cRect(dest), cRect(src), opacity);
    }

    /// Draws a live GPU texture stretched into `dest`.
    pub fn drawTexture(self: *View, bmp: *ID2D1Bitmap1, dest: Rect, opacity: f32) void {
        const w: f32 = @floatFromInt(@as(u32, @intFromFloat(@max(dest.w, 1))));
        _ = w;
        com.c.fwp_d2d_draw_bitmap(self.context, bmp, cRect(dest), cRect(dest), opacity);
    }

    pub fn setAlignment(fmt: *IDWriteTextFormat, text_alignment: i32, paragraph_alignment: i32) void {
        com.c.fwp_dwrite_set_alignment(fmt, text_alignment, paragraph_alignment);
    }
};

fn recolor(b: *ID2D1SolidColorBrush, c: theme.Color) void {
    com.c.fwp_d2d_brush_set_color(b, .{ .r = c.r, .g = c.g, .b = c.b, .a = c.a });
}

fn cRect(r: Rect) win.c.D2D1_RECT_F {
    return .{ .left = r.x, .top = r.y, .right = r.x + r.w, .bottom = r.y + r.h };
}

fn createFonts(dw: *win.c.IDWriteFactory) !Fonts {
    return .{
        .body = try format(dw, "Segoe UI Variable Text", 14, 400),
        .body_strong = try format(dw, "Segoe UI Variable Text", 14, 600),
        .caption = try format(dw, "Segoe UI Variable Text", 13, 400),
        .label = try format(dw, "Segoe UI Variable Text", 12, 600),
        .title = try format(dw, "Segoe UI Variable Display", 22, 600),
        .figure = try format(dw, "Segoe UI Variable Display", 28, 500),
        .mono = try format(dw, "Cascadia Mono", 12, 400),
    };
}

fn format(dw: *win.c.IDWriteFactory, family: []const u8, size: f32, weight: i32) !*IDWriteTextFormat {
    var wide: [64]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&wide, family) catch return error.FontFailed;
    wide[n] = 0;
    var out: ?*IDWriteTextFormat = null;
    if (d3.failed(com.c.fwp_dwrite_create_text_format(dw, &wide, size, weight, @ptrCast(&out))) or out == null) {
        return error.FontFailed;
    }
    return out.?;
}

/// DPI scale of a window (1.0 = 96dpi).
pub fn dpiScale(hwnd: HWND) f32 {
    const dpi = win.c.GetDpiForWindow(hwnd);
    if (dpi == 0) return 1.0;
    return @as(f32, @floatFromInt(dpi)) / 96.0;
}
