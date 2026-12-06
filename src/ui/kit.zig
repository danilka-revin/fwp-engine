//! Immediate-mode UI kit over the D2D surface: buttons, rows, toggles, sliders.
//! Layout is on the 4px grid; every widget reports hover/press so the frame loop
//! can drive one cursor and one active control (no retained state to desync).
const std = @import("std");
const sfc = @import("../platform/surface.zig");
const d3 = @import("../gfx/d3d11.zig");
const theme = @import("../theme.zig");

pub const Rect = sfc.Rect;
pub const Point = sfc.Point;

pub const Input = struct {
    mouse: Point = .{ .x = -1, .y = -1 },
    mouse_down: bool = false,
    /// True on the frame the mouse button went down.
    clicked: bool = false,
    /// True on the frame the mouse button went up after a press.
    released: bool = false,
    wheel: f32 = 0,
    /// Typed characters this frame (UTF-8).
    text: []const u8 = "",
    backspace: bool = false,
    enter: bool = false,
    escape: bool = false,
    ctrl: bool = false,
};

pub const Role = enum { primary, secondary, ghost, danger };

pub const Button = struct {
    label: []const u8,
    role: Role = .secondary,
    enabled: bool = true,
};

pub const Kit = struct {
    view: *sfc.View,
    input: Input,
    /// Last hovered widget rect (cursor + tooltip logic).
    hovered: ?Rect = null,
    cursor_hand: bool = false,

    pub fn begin(view: *sfc.View, input: Input) Kit {
        return .{ .view = view, .input = input };
    }

    pub fn pal(self: *Kit) *const theme.Palette {
        return &self.view.palette;
    }

    pub fn fonts(self: *Kit) *const sfc.Fonts {
        return &self.view.engine.fonts;
    }

    pub fn end(self: *Kit) void {
        const id: usize = if (self.cursor_hand) 32649 else 32512; // IDC_HAND / IDC_ARROW
        _ = d3.win.c.SetCursor(d3.win.c.LoadCursorW(null, @ptrFromInt(id)));
    }

    fn brush(self: *Kit, c: theme.Color) ?*sfc.ID2D1SolidColorBrush {
        return self.view.makeBrush(c) catch null;
    }

    fn brushRelease(br: ?*sfc.ID2D1SolidColorBrush) void {
        d3.release(br);
    }

    pub fn hit(self: *Kit, r: Rect) bool {
        const inside = r.contains(self.input.mouse);
        if (inside) self.hovered = r;
        return inside;
    }

    // ---- containers -------------------------------------------------------

    pub fn card(self: *Kit, r: Rect) void {
        self.view.strokeRect(r, theme.radius.card, self.view.brushes.hairline, 1);
        self.view.fillRect(.{ .x = r.x, .y = r.y + 1, .w = r.w, .h = r.h - 1 }, theme.radius.card, self.view.brushes.surface);
    }

    pub fn panel(self: *Kit, r: Rect) void {
        self.view.fillRect(r, theme.radius.panel, self.view.brushes.surface);
        self.view.strokeRect(r, theme.radius.panel, self.view.brushes.hairline, 1);
    }

    pub fn sectionTitle(self: *Kit, text: []const u8, x: f32, y: f32, w: f32) void {
        self.view.text(text, .{ .x = x, .y = y, .w = w, .h = 18 }, self.fonts().label, self.view.brushes.muted);
    }

    pub fn label(self: *Kit, text: []const u8, x: f32, y: f32, w: f32, strong: bool) void {
        self.view.text(text, .{ .x = x, .y = y, .w = w, .h = 22 }, if (strong) self.fonts().body_strong else self.fonts().body, self.view.brushes.text);
    }

    pub fn caption(self: *Kit, text: []const u8, x: f32, y: f32, w: f32) void {
        self.view.text(text, .{ .x = x, .y = y, .w = w, .h = 20 }, self.fonts().caption, self.view.brushes.secondary);
    }

    pub fn muted(self: *Kit, text: []const u8, x: f32, y: f32, w: f32) void {
        self.view.text(text, .{ .x = x, .y = y, .w = w, .h = 18 }, self.fonts().caption, self.view.brushes.muted);
    }

    pub fn figure(self: *Kit, text: []const u8, x: f32, y: f32, w: f32) void {
        self.view.text(text, .{ .x = x, .y = y, .w = w, .h = 40 }, self.fonts().figure, self.view.brushes.text);
    }

    // ---- widgets ----------------------------------------------------------

    /// Height 36 for primary/secondary, 32 for ghost. Returns true when activated.
    pub fn button(self: *Kit, r: Rect, b: Button) bool {
        const hovered = self.hit(r) and b.enabled;
        const pressed = hovered and self.input.mouse_down;
        const p = self.pal();

        var bg: ?theme.Color = null;
        var fg: ?*sfc.ID2D1SolidColorBrush = self.view.brushes.text;
        var border: ?*sfc.ID2D1SolidColorBrush = null;
        switch (b.role) {
            .primary => {
                bg = if (!b.enabled) p.raised else if (pressed) p.accent_pressed else if (hovered) p.accent_hover else p.accent;
                fg = if (b.enabled) self.view.brushes.on_accent else self.view.brushes.muted;
            },
            .secondary => {
                bg = if (pressed or hovered) p.raised else p.surface;
                border = self.view.brushes.hairline_strong;
                if (!b.enabled) fg = self.view.brushes.muted;
            },
            .ghost => {
                if (pressed) bg = p.raised else if (hovered) bg = p.hover;
                fg = if (hovered) self.view.brushes.text else self.view.brushes.secondary;
            },
            .danger => {
                if (hovered) bg = p.negative;
                fg = if (hovered) self.view.brushes.on_accent else self.view.brushes.negative;
            },
        }

        if (bg) |c| {
            const br = self.brush(c);
            if (br) |bb| self.view.fillRect(r, theme.radius.control, bb);
            brushRelease(br);
        }
        if (border) |bb| self.view.strokeRect(r, theme.radius.control, bb, 1);

        const pad: f32 = if (b.role == .primary) 18 else 14;
        sfc.View.setAlignment(self.fonts().body_strong, 1, 1);
        if (fg) |bb| self.view.text(b.label, .{ .x = r.x + pad, .y = r.y, .w = @max(r.w - pad * 2, 1), .h = r.h }, self.fonts().body_strong, bb);
        sfc.View.setAlignment(self.fonts().body_strong, 0, 0);

        if (hovered) self.cursor_hand = true;
        return hovered and self.input.released;
    }

    /// Row with an ember underline when active. Returns true when clicked.
    pub fn navRow(self: *Kit, r: Rect, text: []const u8, active: bool, glyph: ?[]const u8) bool {
        const hovered = self.hit(r);
        const p = self.pal();
        if (active) {
            self.view.fillRect(r, theme.radius.control, self.view.brushes.raised);
            const br = self.brush(p.accent);
            if (br) |bb| self.view.fillRect(.{ .x = r.x + 10, .y = r.bottom() - 2, .w = r.w - 20, .h = 2 }, 1, bb);
            brushRelease(br);
        } else if (hovered) {
            self.view.fillRect(r, theme.radius.control, self.view.brushes.hover);
        }
        const pad: f32 = if (glyph != null) 40 else 14;
        if (glyph) |g| self.view.text(g, .{ .x = r.x + 14, .y = r.y, .w = 20, .h = r.h }, self.fonts().body, if (active) self.view.brushes.accent else self.view.brushes.muted);
        self.view.text(text, .{ .x = r.x + pad, .y = r.y, .w = r.w - pad - 12, .h = r.h }, self.fonts().body, if (active or hovered) self.view.brushes.text else self.view.brushes.secondary);
        if (hovered) self.cursor_hand = true;
        return hovered and self.input.released;
    }

    /// Wallpaper list entry. Returns true when clicked.
    pub fn listTile(self: *Kit, r: Rect, title: []const u8, subtitle: []const u8, selected: bool, badge: ?[]const u8, badge_ok: bool) bool {
        const hovered = self.hit(r);
        const p = self.pal();
        if (selected) {
            self.view.fillRect(r, theme.radius.card, self.view.brushes.selection);
            const br = self.brush(p.accent);
            if (br) |bb| self.view.fillRect(.{ .x = r.x, .y = r.y + 10, .w = 2, .h = r.h - 20 }, 1, bb);
            brushRelease(br);
        } else if (hovered) {
            self.view.fillRect(r, theme.radius.card, self.view.brushes.hover);
        }
        self.view.text(title, .{ .x = r.x + 16, .y = r.y + 12, .w = r.w - 32, .h = 22 }, self.fonts().body_strong, self.view.brushes.text);
        self.view.text(subtitle, .{ .x = r.x + 16, .y = r.y + 34, .w = r.w - 32, .h = 20 }, self.fonts().caption, self.view.brushes.muted);
        if (badge) |btext| {
            const br = self.brush(if (badge_ok) p.positive else p.warn);
            if (br) |bb| {
                sfc.View.setAlignment(self.fonts().label, 2, 1);
                self.view.text(btext, .{ .x = r.x + r.w - 128, .y = r.y, .w = 112, .h = r.h }, self.fonts().label, bb);
                sfc.View.setAlignment(self.fonts().label, 0, 0);
            }
            brushRelease(br);
        }
        if (hovered) self.cursor_hand = true;
        return hovered and self.input.released;
    }

    /// Checkbox + label. Returns the new value.
    pub fn checkbox(self: *Kit, r: Rect, checked: bool, text: []const u8) bool {
        const hovered = self.hit(r);
        const p = self.pal();
        const box = Rect{ .x = r.x, .y = r.y + (r.h - 18) / 2, .w = 18, .h = 18 };
        if (checked) {
            const br = self.brush(p.accent);
            if (br) |bb| self.view.fillRect(box, 5, bb);
            brushRelease(br);
            const fg = self.brush(p.on_accent);
            if (fg) |bb| {
                self.view.fillRect(.{ .x = box.x + 4, .y = box.y + 9.5, .w = 5, .h = 2 }, 1, bb);
                self.view.fillRect(.{ .x = box.x + 8.5, .y = box.y + 5, .w = 2, .h = 7 }, 1, bb);
            }
            brushRelease(fg);
        } else {
            const bg = self.brush(p.raised);
            if (bg) |bb| self.view.fillRect(box, 5, bb);
            brushRelease(bg);
            self.view.strokeRect(box, 5, self.view.brushes.hairline_strong, 1);
        }
        self.view.text(text, .{ .x = r.x + 30, .y = r.y, .w = r.w - 30, .h = r.h }, self.fonts().body, if (hovered) self.view.brushes.text else self.view.brushes.secondary);
        if (hovered) self.cursor_hand = true;
        return if (hovered and self.input.released) !checked else checked;
    }

    /// Slider with an external value store; returns a new value when dragged.
    pub fn slider(self: *Kit, r: Rect, value: f32, active: bool, min: f32, max: f32) f32 {
        const hovered = self.hit(r);
        const p = self.pal();
        const track = Rect{ .x = r.x, .y = r.y + r.h / 2 - 2, .w = r.w, .h = 4 };
        self.view.fillRect(track, 2, self.view.brushes.raised);

        var v = std.math.clamp(value, min, max);
        if (active and self.input.mouse_down) {
            const t = std.math.clamp((self.input.mouse.x - track.x) / @max(track.w, 1), 0, 1);
            v = min + (max - min) * t;
        }
        const fill_w = track.w * ((v - min) / @max(max - min, 1e-6));
        const br = self.brush(p.accent);
        if (br) |bb| self.view.fillRect(.{ .x = track.x, .y = track.y, .w = fill_w, .h = track.h }, 2, bb);
        brushRelease(br);

        const knob = Rect{ .x = track.x + fill_w - 6, .y = r.y + r.h / 2 - 6, .w = 12, .h = 12 };
        const kb = self.brush(if (hovered or active) p.text else p.text_secondary);
        if (kb) |bb| self.view.fillRect(knob, 6, bb);
        brushRelease(kb);
        if (hovered) self.cursor_hand = true;
        return v;
    }

    /// Status dot + caption.
    pub fn status(self: *Kit, x: f32, y: f32, c: theme.Color, text: []const u8) void {
        const br = self.brush(c);
        if (br) |bb| self.view.fillRect(.{ .x = x, .y = y + 7, .w = 6, .h = 6 }, 3, bb);
        brushRelease(br);
        self.caption(text, x + 14, y, 400);
    }

    /// Input field frame; the caller draws the value text and caret.
    pub fn field(self: *Kit, r: Rect, active: bool) void {
        const p = self.pal();
        const bg = self.brush(p.bg_deep);
        if (bg) |bb| self.view.fillRect(r, theme.radius.control, bb);
        brushRelease(bg);
        self.view.strokeRect(r, theme.radius.control, if (active) self.view.brushes.accent else self.view.brushes.hairline_strong, 1);
        _ = self.hit(r);
    }
};
