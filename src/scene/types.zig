//! Data model of a Wallpaper Engine scene, loaded from scene.json + project.json.
//! Everything here is allocated from one arena; `Scene.deinit` frees it all.
const std = @import("std");
const value = @import("../core/value.zig");
const math = @import("../core/math.zig");
const vfsmod = @import("../vfs.zig");

pub const Vec2 = value.Vec2;
pub const Vec3 = value.Vec3;
pub const Vec4 = value.Vec4;

pub const Ref = value.Ref;

pub const Condition = struct {
    name: []const u8,
    equals: []const u8,
};

/// A bindable value: either a literal, a reference to a project property, or a
/// reference with an (unsupported by us) inline script attached.
pub const Binding = struct {
    literal: ?Ref = null,
    /// Name of the project property this value is bound to.
    property: ?[]const u8 = null,
    condition: ?Condition = null,
    /// Non-null when scene.json embedded an inline script for this value.
    script: ?[]const u8 = null,
};

pub const UserTexture = struct {
    name: []const u8,
    /// Index in the texture list is derived from the position in the array.
    pass_index: u8 = 0,
};

pub const TextureRef = struct {
    slot: u8,
    name: []const u8,
};

pub const ShaderConstantKind = enum { float, vec2, vec3, vec4, int, bool, text };

pub const ShaderConstant = struct {
    name: []const u8,
    binding: Binding,
    kind: ShaderConstantKind = .float,
};

pub const Blend = value.Blend;

pub const Combo = struct { name: []const u8, value: i32 };

pub const MaterialPass = struct {
    /// Stable key of the primary texture (FNV-1a hash of its WE path).
    key: u32 = 0,
    blending: Blend = .normal,
    depth_test: bool = false,
    depth_write: bool = false,
    cull: bool = false,
    shader: []const u8 = "",
    textures: []const TextureRef = &.{},
    usertextures: []const TextureRef = &.{},
    combos: []const Combo = &.{},
    constants: []const ShaderConstant = &.{},
};

pub const Material = struct {
    path: []const u8,
    passes: []const MaterialPass,
};

pub const ModelKind = enum { image, solid, fullscreen };

pub const Model = struct {
    path: []const u8,
    material: Material,
    kind: ModelKind = .image,
    passthrough: bool = false,
    width: ?f32 = null,
    height: ?f32 = null,
};

pub const EffectBind = struct { index: u8, name: []const u8 };

pub const EffectPass = struct {
    /// `file`-based material pass, or a bind/copy/swap command.
    material: ?*Material = null,
    command: ?Command = null,
    binds: []const EffectBind = &.{},
    source: ?[]const u8 = null,
    target: ?[]const u8 = null,

    pub const Command = enum { copy, swap };
};

pub const Fbo = struct {
    name: []const u8,
    scale: f32 = 1,
    format: []const u8 = "rgba8888",
};

pub const Effect = struct {
    name: []const u8,
    passes: []const EffectPass,
    fbos: []const Fbo,
    /// Effect cannot be reproduced faithfully (e.g. audio-driven without capture).
    unsupported_reason: ?[]const u8 = null,
};

pub const PassOverride = struct {
    id: i32 = -1,
    combos: []const Combo = &.{},
    constants: []const ShaderConstant = &.{},
    textures: []const TextureRef = &.{},
    usertextures: []const TextureRef = &.{},
};

pub const EffectInstance = struct {
    id: i32 = -1,
    /// Reference to the parsed effect (may be shared between objects).
    effect: *Effect,
    visible: Binding,
    overrides: []const PassOverride = &.{},
};

pub const ObjectKind = enum { image, text, sound, particle, group, solid };

pub const ImageObject = struct {
    model: Model,
    scale: Binding,
    angles: Binding,
    alpha: Binding,
    color: Binding,
    brightness: Binding,
    size: Binding,
    parallax_depth: Binding,
    alignment_h: value.Align = .center,
    alignment_v: value.Align = .center,
    effects: []const EffectInstance = &.{},
};

pub const TextObject = struct {
    text: Binding,
    font: []const u8 = "",
    point_size: Binding,
    color: Binding,
    alpha: Binding,
    alignment_h: value.Align = .center,
    alignment_v: value.Align = .center,
};

pub const Object = struct {
    id: i32 = 0,
    name: []const u8 = "",
    parent: ?i32 = null,
    dependencies: []const i32 = &.{},
    origin: Binding,
    /// Group transform (used by non-typed objects and by groups).
    group_scale: Binding,
    group_angles: Binding,
    visible: Binding,
    kind: ObjectKind = .group,
    image: ?*ImageObject = null,
    text: ?*TextObject = null,
};

pub const Properties = struct {
    /// name -> default value. Values can be overridden by user config.
    defaults: std.StringHashMapUnmanaged(Ref) = .{},
    overrides: std.StringHashMapUnmanaged(Ref) = .{},

    pub fn get(self: *const Properties, name: []const u8) ?Ref {
        if (self.overrides.get(name)) |v| return v;
        return self.defaults.get(name);
    }
};

pub const ProjectType = enum { scene, video, web };

pub const Project = struct {
    type: ProjectType = .scene,
    title: []const u8 = "",
    workshop_id: []const u8 = "",
    preview: []const u8 = "",
    supports_audio_processing: bool = false,
    properties: Properties = .{},
    /// scene.json contents (pkg) or the video path for video wallpapers.
    scene_file: []const u8 = "",
};

pub const Camera = struct {
    eye: Vec3 = .{ .x = 0, .y = 0, .z = 10 },
    center: Vec3 = .{},
    up: Vec3 = .{ .x = 0, .y = 1, .z = 0 },
    near_z: f32 = 0,
    far_z: f32 = 1000,
    fade: bool = false,
    preview: bool = false,
    parallax_enabled: bool = false,
    parallax_amount: f32 = 1,
    parallax_delay: f32 = 0,
    parallax_mouse_influence: f32 = 1,
    shake_enabled: bool = false,
    bloom: bool = false,
    bloom_strength: f32 = 0,
    bloom_threshold: f32 = 0,
};

pub const Ortho = struct {
    auto: bool = false,
    width: f32 = 0,
    height: f32 = 0,
};

pub const AnimFrame = struct { u0: f32, v0: f32, u1: f32, v1: f32, frametime: f32 };
pub const Animation = struct { frames: []const AnimFrame, total_time: f32, texture_path: []const u8 };

/// Handles that the GPU renderer fills in. Kept as opaque pointers so the scene
/// layer stays free of D3D types and testable on any host.
pub const GpuHandles = struct {
    /// texture key -> gfx.d3d11.Texture (Texture*)
    textures: std.AutoHashMapUnmanaged(u32, *anyopaque) = .{},
    /// material pass key -> gfx.d3d11.Pass (Pass*)
    passes: std.AutoHashMapUnmanaged(u32, *anyopaque) = .{},
    /// texture key -> Animation (deep-copied into the scene arena)
    animations: std.AutoHashMapUnmanaged(u32, Animation) = .{},
};

pub const Scene = struct {
    arena: std.heap.ArenaAllocator,
    vfs: *vfsmod.Vfs,
    gpu: GpuHandles = .{},
    project: Project,
    ortho: Ortho,
    camera: Camera,
    clear_color: Vec3 = .{ .x = 1, .y = 1, .z = 1 },
    ambient: Vec3 = .{},
    skylight: Vec3 = .{},
    objects: []const *Object = &.{},
    /// Unique materials keyed by path (lowercased, '/'). Arena-owned pointers.
    materials: std.StringHashMapUnmanaged(*Material) = .{},
    /// Paths of everything the GPU layer must upload (textures the materials reference).
    texture_paths: std.ArrayListUnmanaged([]const u8) = .{},
    /// Combo name -> value, aggregated from all material passes.
    combos: std.ArrayListUnmanaged(Combo) = .{},
    /// All material passes in load order (the GPU layer compiles them).
    passes: std.ArrayListUnmanaged(*MaterialPass) = .{},
    /// Shader source files referenced by passes, resolved through the vfs by the
    /// GPU layer (vfs does the pkg/disk lookup and .vs/.ps splitting).
    shaders: std.ArrayListUnmanaged(*const MaterialPass) = .{},
    /// 16:9 authored size used for cover scaling.
    aspect_num: f32 = 16,
    aspect_den: f32 = 9,

    pub fn deinit(self: *Scene) void {
        self.arena.deinit();
    }

    /// Resolves a binding against project properties + user overrides.
    pub fn resolve(self: *const Scene, b: Binding) ?Ref {
        if (b.property) |p| {
            if (self.project.properties.get(p)) |v| {
                // Conditional picks a value only when the condition matches; we
                // keep it simple and use the property itself when it does.
                if (b.condition) |cond| {
                    const other = self.project.properties.get(cond.name) orelse Ref{ .bool = false };
                    if (strEquals(other, cond.equals)) return v;
                }
                return v;
            }
        }
        return b.literal;
    }

    pub fn resolveFloat(self: *const Scene, b: Binding, default: f32) f32 {
        const r = self.resolve(b) orelse return default;
        return r.asFloat();
    }

    pub fn resolveBool(self: *const Scene, b: Binding, default: bool) bool {
        const r = self.resolve(b) orelse return default;
        return r.asBool();
    }

    pub fn resolveVec2(self: *const Scene, b: Binding, default: Vec2) Vec2 {
        const r = self.resolve(b) orelse return default;
        return r.asVec2();
    }

    pub fn resolveVec3(self: *const Scene, b: Binding, default: Vec3) Vec3 {
        const r = self.resolve(b) orelse return default;
        return r.asVec3();
    }

    pub fn resolveColor(self: *const Scene, b: Binding, default: Vec4) Vec4 {
        const r = self.resolve(b) orelse return default;
        if (r == .text) return default;
        return r.asColor();
    }
};

fn strEquals(ref: Ref, s: []const u8) bool {
    return switch (ref) {
        .text => |t| std.mem.eql(u8, t, s),
        .bool => |b| std.mem.eql(u8, s, if (b) "true" else "false"),
        .number => |n| n != 0,
        else => false,
    };
}

/// World-space quad for one image, mirroring WallpaperEngine's screen-space layout.
/// Produces the same six vertices WE uses (two triangles), Y flipped to NDC.
pub const Quad = struct {
    /// Scene-space rectangle in WE pixel coordinates (origin top-left).
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    /// Texture coordinate rectangle (sub-rect of the atlas for sprites).
    u0: f32 = 0,
    v0: f32 = 0,
    u1: f32 = 1,
    v1: f32 = 1,

    /// Builds the model-view-projection-adjusted corners for a viewport.
    pub fn compute(
        origin: Vec3,
        size: Vec2,
        scale: Vec3,
        scene_w: f32,
        scene_h: f32,
        viewport_w: f32,
        viewport_h: f32,
        model: *const Model,
        texture_w: f32,
        texture_h: f32,
        align_h: value.Align,
        align_v: value.Align,
    ) Quad {
        var o = origin;
        var sz = size;
        if (sz.x == 0 or sz.y == 0) {
            if (model.width != null and model.height != null) {
                sz = .{ .x = model.width.?, .y = model.height.? };
            } else {
                sz = .{ .x = texture_w, .y = texture_h };
            }
        }
        if (model.kind == .fullscreen) {
            sz = .{ .x = scene_w, .y = scene_h };
            o = .{ .x = scene_w / 2, .y = scene_h / 2, .z = 0 };
        }

        const scaled = Vec2{ .x = sz.x * scale.x, .y = sz.y * scale.y };
        var x0 = o.x - scaled.x / 2;
        var x1 = o.x + scaled.x / 2;
        var top = o.y + scaled.y / 2;
        var bottom = o.y - scaled.y / 2;

        switch (align_v) {
            .top => {
                top -= scaled.y / 2;
                bottom -= scaled.y / 2;
            },
            .bottom => {
                top += scaled.y / 2;
                bottom += scaled.y / 2;
            },
            else => {},
        }
        switch (align_h) {
            .left => {
                x0 += scaled.x / 2;
                x1 += scaled.x / 2;
            },
            .right => {
                x0 -= scaled.x / 2;
                x1 -= scaled.x / 2;
            },
            else => {},
        }

        // Convert to scene space (WE: `x -= sceneW/2; y = sceneH/2 - y`). The viewport
        // aspect is handled by the projection matrix (cover fit), not here.
        _ = viewport_w;
        _ = viewport_h;
        return .{
            .x0 = x0 - scene_w / 2,
            .x1 = x1 - scene_w / 2,
            .y0 = scene_h / 2 - top,
            .y1 = scene_h / 2 - bottom,
        };
    }

    pub fn vertex(self: *const Quad, i: u8) [5]f32 {
        return switch (i) {
            0 => .{ self.x0, self.y0, 0, self.u0, self.v0 },
            1 => .{ self.x0, self.y1, 0, self.u0, self.v1 },
            2 => .{ self.x1, self.y0, 0, self.u1, self.v0 },
            3 => .{ self.x1, self.y0, 0, self.u1, self.v0 },
            4 => .{ self.x0, self.y1, 0, self.u0, self.v1 },
            else => .{ self.x1, self.y1, 0, self.u1, self.v1 },
        };
    }
};

test "quad centers an 800x600 texture at scene center" {
    const model = Model{ .path = "", .material = .{ .path = "", .passes = &.{} } };
    const q = Quad.compute(.{ .x = 960, .y = 540, .z = 0 }, .{ .x = 800, .y = 600 }, .{ .x = 1, .y = 1, .z = 1 }, 1920, 1080, 1920, 1080, &model, 800, 600, .center, .center);
    try std.testing.expectApproxEqAbs(@as(f32, -400), q.x0, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 400), q.x1, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, -300), q.y0, 0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 300), q.y1, 0.01);
}
