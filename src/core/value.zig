//! Core value types shared by the parsers.
const std = @import("std");

pub const Vec2 = struct {
    x: f32 = 0,
    y: f32 = 0,

    pub fn eql(a: Vec2, b: Vec2) bool {
        return a.x == b.x and a.y == b.y;
    }
};

pub const Vec3 = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,

    pub fn eql(a: Vec3, b: Vec3) bool {
        return a.x == b.x and a.y == b.y and a.z == b.z;
    }
};

pub const Vec4 = struct {
    x: f32 = 0,
    y: f32 = 0,
    z: f32 = 0,
    w: f32 = 0,

    pub const white = Vec4{ .x = 1, .y = 1, .z = 1, .w = 1 };

    pub fn eql(a: Vec4, b: Vec4) bool {
        return a.x == b.x and a.y == b.y and a.z == b.z and a.w == b.w;
    }
};

/// A number that a wallpaper can bind to a user setting (project.json `general.properties`).
pub const Ref = union(enum) {
    number: f32,
    bool: bool,
    vec2: Vec2,
    vec3: Vec3,
    vec4: Vec4,
    text: []const u8,

    pub fn asFloat(self: Ref) f32 {
        return switch (self) {
            .number => |v| v,
            .bool => |v| if (v) 1 else 0,
            .vec2 => |v| v.x,
            .vec3 => |v| v.x,
            .vec4 => |v| v.x,
            .text => 0,
        };
    }

    pub fn asBool(self: Ref) bool {
        return switch (self) {
            .number => |v| v != 0,
            .bool => |v| v,
            .vec2 => |v| v.x != 0 or v.y != 0,
            .vec3 => |v| v.x != 0 or v.y != 0 or v.z != 0,
            .vec4 => |v| v.x != 0 or v.y != 0 or v.z != 0 or v.w != 0,
            .text => |v| v.len != 0,
        };
    }

    pub fn asVec2(self: Ref) Vec2 {
        return switch (self) {
            .vec2 => |v| v,
            .number => |v| .{ .x = v, .y = v },
            .vec3 => |v| .{ .x = v.x, .y = v.y },
            .vec4 => |v| .{ .x = v.x, .y = v.y },
            else => .{},
        };
    }

    pub fn asVec3(self: Ref) Vec3 {
        return switch (self) {
            .vec3 => |v| v,
            .number => |v| .{ .x = v, .y = v, .z = v },
            .vec2 => |v| .{ .x = v.x, .y = v.y },
            .vec4 => |v| .{ .x = v.x, .y = v.y, .z = v.z },
            else => .{},
        };
    }

    pub fn asVec4(self: Ref) Vec4 {
        return switch (self) {
            .vec4 => |v| v,
            .vec3 => |v| .{ .x = v.x, .y = v.y, .z = v.z, .w = 1 },
            .vec2 => |v| .{ .x = v.x, .y = v.y, .z = 0, .w = 1 },
            .number => |v| .{ .x = v, .y = v, .z = v, .w = v },
            else => .{},
        };
    }

    /// Color values in scene.json are vec3/vec4 where components are 0..1 or 0..255.
    pub fn asColor(self: Ref) Vec4 {
        var v = self.asVec4();
        const max = @max(@max(v.x, v.y), @max(v.z, v.w));
        if (max > 1.5) {
            v.x /= 255;
            v.y /= 255;
            v.z /= 255;
            if (v.w > 1.5) v.w /= 255;
        }
        return v;
    }
};

/// Aspect ratio helpers, mirroring Wallpaper Engine's horizontal alignment math.
pub const Align = enum { left, center, right, top, bottom, stretch };

pub fn parseHorizontalAlign(name: []const u8) Align {
    if (std.mem.eql(u8, name, "left")) return .left;
    if (std.mem.eql(u8, name, "right")) return .right;
    if (std.mem.eql(u8, name, "stretch")) return .stretch;
    return .center;
}

pub fn parseVerticalAlign(name: []const u8) Align {
    if (std.mem.eql(u8, name, "top")) return .top;
    if (std.mem.eql(u8, name, "bottom")) return .bottom;
    if (std.mem.eql(u8, name, "stretch")) return .stretch;
    return .center;
}

pub fn parseBlendMode(name: []const u8) Blend {
    if (std.mem.eql(u8, name, "translucent")) return .translucent;
    if (std.mem.eql(u8, name, "additive")) return .additive;
    return .normal;
}

pub const Blend = enum { normal, translucent, additive };

/// Aspect ratio used by Wallpaper Engine for stretching a 16:9 wallpaper onto another screen.
pub fn coverScale(viewport_w: f32, viewport_h: f32, aspect_num: f32, aspect_den: f32) struct { w: f32, h: f32 } {
    const target = aspect_num / aspect_den;
    const actual = viewport_w / viewport_h;
    if (actual > target) {
        return .{ .w = viewport_w, .h = viewport_w / target };
    }
    return .{ .w = viewport_h * target, .h = viewport_h };
}

test "cover fills wider screens" {
    const s = coverScale(2560, 1080, 16, 9);
    try std.testing.expectApproxEqAbs(@as(f32, 2560), s.w, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 1440), s.h, 0.01);
}

test "cover fills taller screens" {
    const s = coverScale(1080, 1920, 16, 9);
    try std.testing.expectApproxEqAbs(@as(f32, 3413.33), s.w, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 1920), s.h, 0.01);
}

test "color from 255 range normalizes" {
    const c = (Ref{ .vec4 = .{ .x = 255, .y = 128, .z = 0, .w = 255 } }).asColor();
    try std.testing.expectApproxEqAbs(@as(f32, 1), c.x, 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 128.0 / 255.0), c.y, 0.001);
}
