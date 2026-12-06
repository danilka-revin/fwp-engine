//! fwp design tokens: graphite + ember.
//! Product: a live wallpaper runtime that stays out of the way on Windows.
//! Character: quiet, exact, a little warm.
//! World: instruments on a desk at dusk, a monitor's amber standby LED.
//! Moment: the live wallpaper preview card and the big FPS figure.
//! Signature: a 1px ember underline under the active row.
//!
//! Every spacing value sits on the 4px grid; radii follow the nested-radius rule
//! (inner = outer - padding).
const std = @import("std");

pub const Color = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1,

    pub fn hex(comptime s: []const u8) Color {
        // "rrggbb" or "rrggbbaa"
        const n = std.fmt.parseInt(u32, s[0..6], 16) catch 0;
        return .{
            .r = @as(f32, @floatFromInt((n >> 16) & 0xFF)) / 255.0,
            .g = @as(f32, @floatFromInt((n >> 8) & 0xFF)) / 255.0,
            .b = @as(f32, @floatFromInt(n & 0xFF)) / 255.0,
            .a = if (s.len >= 8) @as(f32, @floatFromInt(std.fmt.parseInt(u32, s[6..8], 16) catch 255)) / 255.0 else 1.0,
        };
    }

    pub fn opacity(self: Color, a: f32) Color {
        var c = self;
        c.a = self.a * a;
        return c;
    }

    pub fn mix(a: Color, b: Color, t: f32) Color {
        return .{
            .r = a.r + (b.r - a.r) * t,
            .g = a.g + (b.g - a.g) * t,
            .b = a.b + (b.b - a.b) * t,
            .a = a.a + (b.a - a.a) * t,
        };
    }
};

pub const dark = struct {
    /// Deepest surface: the app background under Mica.
    pub const bg_deep = Color.hex("0f0f10");
    /// Page background.
    pub const bg = Color.hex("141415");
    /// Card surface.
    pub const surface = Color.hex("19191b");
    /// Raised: active row, inputs.
    pub const raised = Color.hex("232325");
    /// Hover on a row.
    pub const hover = Color.hex("1f1f22");
    /// Text.
    pub const text = Color.hex("ededed");
    pub const text_secondary = Color.hex("a1a1a6");
    pub const text_muted = Color.hex("85858b");
    /// Hairline: text at 8%.
    pub const hairline = Color.hex("ededed14");
    pub const hairline_strong = Color.hex("ededed24");

    /// Accent: standby-LED amber. Used on <5% of the screen.
    pub const accent = Color.hex("f2a33c");
    pub const accent_hover = Color.hex("f7b45c");
    pub const accent_pressed = Color.hex("dd8f2a");
    /// Text on the accent.
    pub const on_accent = Color.hex("1a1205");

    pub const positive = Color.hex("4cc38a");
    pub const negative = Color.hex("e5484d");
    /// Warning: unsupported feature in a wallpaper.
    pub const warn = Color.hex("e0a33a");

    /// Selection tint behind a chosen list row.
    pub const selection = Color.hex("f2a33c1f");
};

pub const light = struct {
    pub const bg_deep = Color.hex("ececea");
    pub const bg = Color.hex("f7f4ee");
    pub const surface = Color.hex("fdfbf7");
    pub const raised = Color.hex("efe9df");
    pub const hover = Color.hex("f1ede4");
    pub const text = Color.hex("1f1b16");
    pub const text_secondary = Color.hex("5e554a");
    pub const text_muted = Color.hex("7b7266");
    pub const hairline = Color.hex("1f1b1614");
    pub const hairline_strong = Color.hex("1f1b1624");
    pub const accent = Color.hex("b4700f");
    pub const accent_hover = Color.hex("c67e18");
    pub const accent_pressed = Color.hex("9d620c");
    pub const on_accent = Color.hex("fffaf2");
    pub const positive = Color.hex("16a34a");
    pub const negative = Color.hex("dc2626");
    pub const warn = Color.hex("b45309");
    pub const selection = Color.hex("b4700f1f");
};

pub const Theme = enum { dark, light };

/// 4px grid.
pub const space = struct {
    pub const xs = 4.0;
    pub const s = 8.0;
    pub const m = 12.0;
    pub const l = 16.0;
    pub const xl = 20.0;
    pub const xxl = 24.0;
    pub const section = 32.0;
};

pub const radius = struct {
    pub const keycap = 5.0;
    pub const control = 8.0;
    pub const card = 14.0;
    pub const panel = 18.0;
};

pub const type_scale = struct {
    pub const label = 12.0;
    pub const caption = 13.0;
    pub const body = 14.0;
    pub const title = 26.0;
    pub const figure = 30.0;
};

pub const layout = struct {
    pub const sidebar = 224.0;
    pub const topbar = 52.0;
    pub const window_min_w = 860.0;
    pub const window_min_h = 560.0;
    pub const content_max = 1440.0;
};

pub const Palette = struct {
    bg_deep: Color,
    bg: Color,
    surface: Color,
    raised: Color,
    hover: Color,
    text: Color,
    text_secondary: Color,
    text_muted: Color,
    hairline: Color,
    hairline_strong: Color,
    accent: Color,
    accent_hover: Color,
    accent_pressed: Color,
    on_accent: Color,
    positive: Color,
    negative: Color,
    warn: Color,
    selection: Color,

    pub fn of(t: Theme) Palette {
        return switch (t) {
            .dark => .{
                .bg_deep = dark.bg_deep,
                .bg = dark.bg,
                .surface = dark.surface,
                .raised = dark.raised,
                .hover = dark.hover,
                .text = dark.text,
                .text_secondary = dark.text_secondary,
                .text_muted = dark.text_muted,
                .hairline = dark.hairline,
                .hairline_strong = dark.hairline_strong,
                .accent = dark.accent,
                .accent_hover = dark.accent_hover,
                .accent_pressed = dark.accent_pressed,
                .on_accent = dark.on_accent,
                .positive = dark.positive,
                .negative = dark.negative,
                .warn = dark.warn,
                .selection = dark.selection,
            },
            .light => .{
                .bg_deep = light.bg_deep,
                .bg = light.bg,
                .surface = light.surface,
                .raised = light.raised,
                .hover = light.hover,
                .text = light.text,
                .text_secondary = light.text_secondary,
                .text_muted = light.text_muted,
                .hairline = light.hairline,
                .hairline_strong = light.hairline_strong,
                .accent = light.accent,
                .accent_hover = light.accent_hover,
                .accent_pressed = light.accent_pressed,
                .on_accent = light.on_accent,
                .positive = light.positive,
                .negative = light.negative,
                .warn = light.warn,
                .selection = light.selection,
            },
        };
    }
};

test "accent contrast on dark surface is readable" {
    // WCAG relative luminance quick check: accent vs surface >= 3 for large UI fills.
    const ratio = contrast(dark.accent, dark.surface);
    try std.testing.expect(ratio > 4.4);
    _ = Palette.of(.light);
}

pub fn luminance(c: Color) f32 {
    const f = struct {
        fn lin(v: f32) f32 {
            return if (v <= 0.03928) v / 12.92 else std.math.pow(f32, (v + 0.055) / 1.055, 2.4);
        }
    }.lin;
    return 0.2126 * f(c.r) + 0.7152 * f(c.g) + 0.0722 * f(c.b);
}

pub fn contrast(a: Color, b: Color) f32 {
    const la = luminance(a);
    const lb = luminance(b);
    const hi = @max(la, lb);
    const lo = @min(la, lb);
    return (hi + 0.05) / (lo + 0.05);
}
