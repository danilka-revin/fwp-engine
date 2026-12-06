//! scene.json / project.json / material.json / effect.json parsers.
//! Tolerant by design: unknown constructs are recorded in `diagnostics` instead of
//! aborting the load, so one exotic object never kills a wallpaper.
const std = @import("std");
const json = std.json;
const types = @import("types.zig");
const value = @import("../core/value.zig");
const vfsmod = @import("../vfs.zig");

const Scene = types.Scene;
const Object = types.Object;
const Binding = types.Binding;
const Ref = types.Ref;
const Vec3 = types.Vec3;

pub const LoadError = error{
    NoProject,
    MissingFile,
    ParseFailed,
    OutOfMemory,
};

pub const Severity = enum { info, warning, unsupported };

pub const Diagnostic = struct {
    severity: Severity,
    message: []const u8,
};

pub const Loaded = struct {
    scene: Scene,
    diagnostics: []Diagnostic,
    unsupported_count: usize,
};

const ObjectMap = json.ObjectMap;

/// Loads a wallpaper: `project.json`, then (for scenes) `scene.json` and everything it references.
pub fn load(
    allocator: std.mem.Allocator,
    vfs: *vfsmod.Vfs,
    overrides: ?std.StringHashMapUnmanaged(Ref),
) !Loaded {
    // The Scene owns one arena with everything long-lived. It is initialised in
    // place and only ever moved at return time, so allocator state stays coherent.
    var scene = Scene{
        .arena = std.heap.ArenaAllocator.init(allocator),
        .vfs = vfs,
        .project = .{},
        .ortho = .{},
        .camera = .{},
    };
    errdefer scene.arena.deinit();

    const project_raw = vfs.read("project.json") orelse return LoadError.NoProject;

    // Parser scratch (JSON DOMs etc.); dropped as soon as loading is done.
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();

    var parser = Parser{
        .arena = scene.arena.allocator(),
        .scratch = scratch.allocator(),
        .vfs = vfs,
        .diags = std.ArrayList(Diagnostic).init(scratch.allocator()),
        .materials = std.ArrayList(*types.Material).init(scratch.allocator()),
    };

    const project = try parser.parseProject(project_raw);
    scene.project = copyProject(scene.arena.allocator(), project.value) catch return error.OutOfMemory;

    if (overrides) |o| {
        var it = o.iterator();
        while (it.next()) |kv| {
            scene.project.properties.overrides.put(scene.arena.allocator(), kv.key_ptr.*, kv.value_ptr.*) catch {};
        }
    }

    switch (scene.project.type) {
        .scene => {
            const scene_raw = vfs.read(project.scene_file) orelse {
                parser.addDiag(.warning, "не найден файл сцены {s}", .{project.scene_file});
                return LoadError.MissingFile;
            };
            parser.parseSceneJson(scene_raw, &scene) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => parser.addDiag(.warning, "сцена загрузилась частично ({s})", .{@errorName(e)}),
            };
        },
        .video, .web => {},
    }

    dedupeTextures(&scene);

    return .{
        .scene = scene,
        .diagnostics = try scene.arena.allocator().dupe(Diagnostic, parser.diags.items),
        .unsupported_count = parser.unsupported,
    };
}

fn dedupeTextures(scene: *Scene) void {
    const a = scene.arena.allocator();
    var out = std.ArrayListUnmanaged([]const u8).initCapacity(a, scene.texture_paths.items.len) catch return;
    outer: for (scene.texture_paths.items) |p| {
        for (out.items) |q| {
            if (eqIgnoreCase(p, q)) continue :outer;
        }
        out.appendAssumeCapacity(p);
    }
    scene.texture_paths = out;
}

fn eqIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

/// Copies a Project parsed from the scratch arena into the scene arena.
fn copyProject(a: std.mem.Allocator, p: types.Project) !types.Project {
    var out = p;
    out.title = try a.dupe(u8, p.title);
    out.workshop_id = try a.dupe(u8, p.workshop_id);
    out.preview = try a.dupe(u8, p.preview);
    out.scene_file = try a.dupe(u8, p.scene_file);
    out.properties.defaults = .{};
    var it = p.properties.defaults.iterator();
    while (it.next()) |kv| {
        try out.properties.defaults.put(a, try a.dupe(u8, kv.key_ptr.*), kv.value_ptr.*);
    }
    return out;
}

const ProjectResult = struct {
    value: types.Project,
    scene_file: []const u8,
};

const Parser = struct {
    /// Long-lived allocations referenced by the returned Scene (scene arena).
    arena: std.mem.Allocator,
    /// Scratch allocations (JSON DOMs, temporary strings), freed after load.
    scratch: std.mem.Allocator,
    vfs: *vfsmod.Vfs,
    diags: std.ArrayList(Diagnostic),
    materials: std.ArrayList(*types.Material),
    unsupported: usize = 0,

    fn addDiag(self: *Parser, severity: Severity, comptime fmt: []const u8, args: anytype) void {
        const msg = std.fmt.allocPrint(self.scratch, fmt, args) catch return;
        self.diags.append(.{ .severity = severity, .message = msg }) catch {};
        if (severity != .info) self.unsupported += 1;
    }

    fn parseProject(self: *Parser, raw: []const u8) !ProjectResult {
        const parsed = json.parseFromSlice(json.Value, self.arena, raw, .{ .allocate = .alloc_always }) catch {
            self.addDiag(.warning, "project.json не разобрался как JSON", .{});
            return LoadError.ParseFailed;
        };
        const rootv = parsed.value;

        var p = types.Project{};
        p.title = str(rootv, "title") orelse "";
        if (obj(rootv)) |o| {
            if (o.get("type")) |t| {
                if (t == .string) {
                    const s = t.string;
                    p.type = if (std.mem.eql(u8, s, "video")) .video else if (std.mem.eql(u8, s, "web")) .web else .scene;
                }
            }
            if (o.get("workshopid")) |w| {
                switch (w) {
                    .string => |s| p.workshop_id = s,
                    .integer => |i| p.workshop_id = std.fmt.allocPrint(self.arena, "{d}", .{i}) catch "",
                    .float => |f| p.workshop_id = std.fmt.allocPrint(self.arena, "{d}", .{@as(i64, @intFromFloat(f))}) catch "",
                    else => {},
                }
            }
            if (o.get("preview")) |pv| {
                if (pv == .string) p.preview = pv.string;
            }
            if (o.get("general")) |g| {
                if (obj(g)) |go| {
                    if (go.get("supportsaudioprocessing")) |v| {
                        if (v == .bool) p.supports_audio_processing = v.bool;
                    }
                    if (go.get("properties")) |propsv| {
                        try self.parseProperties(propsv, &p.properties);
                    }
                }
            }
        }

        const scene_file = str(rootv, "file") orelse switch (p.type) {
            .scene => if (self.vfs.exists("scene.json")) "scene.json" else "gifscene.json",
            .video => "video.mp4",
            .web => "index.html",
        };
        if (p.preview.len == 0) p.preview = "preview.jpg";

        return .{ .value = p, .scene_file = scene_file };
    }

    fn parseProperties(self: *Parser, propsv: json.Value, props: *types.Properties) !void {
        const o = obj(propsv) orelse return;
        var it = o.iterator();
        while (it.next()) |entry| {
            const name = try self.arena.dupe(u8, entry.key_ptr.*);
            const v = entry.value_ptr.*;
            const vo = obj(v) orelse continue;
            const prop_type = str(v, "type") orelse "group";
            if (std.mem.eql(u8, prop_type, "group")) {
                if (vo.get("value")) |gv| try self.parseProperties(gv, props);
                continue;
            }
            if (vo.get("value")) |cv| {
                if (scalar(cv)) |r| try props.defaults.put(self.arena, name, r);
            }
        }
    }

    fn parseSceneJson(self: *Parser, raw: []const u8, scene: *Scene) !void {
        const parsed = json.parseFromSlice(json.Value, self.arena, raw, .{ .allocate = .alloc_always }) catch {
            self.addDiag(.warning, "scene.json не разобрался как JSON", .{});
            return LoadError.ParseFailed;
        };
        const rootv = parsed.value;
        const o = obj(rootv) orelse return LoadError.ParseFailed;

        if (o.get("general")) |g| {
            if (obj(g)) |go| {
                if (go.get("orthogonalprojection")) |proj| {
                    scene.ortho.auto = boolean(proj, "auto") orelse false;
                    scene.ortho.width = number(proj, "width") orelse 1920;
                    scene.ortho.height = number(proj, "height") orelse 1080;
                }
                scene.ambient = readVec3(go.get("ambientcolor")) orelse .{};
                scene.skylight = readVec3(go.get("skylightcolor")) orelse .{};
                scene.clear_color = readVec3(go.get("clearcolor")) orelse .{ .x = 1, .y = 1, .z = 1 };

                if (go.get("cameraparallax")) |v| scene.camera.parallax_enabled = booleanValue(v) orelse false;
                if (go.get("cameraparallaxamount")) |v| scene.camera.parallax_amount = numberValue(v) orelse 1;
                if (go.get("cameraparallaxdelay")) |v| scene.camera.parallax_delay = numberValue(v) orelse 0;
                if (go.get("cameraparallaxmouseinfluence")) |v| scene.camera.parallax_mouse_influence = numberValue(v) orelse 1;
                if (go.get("camerashake")) |v| scene.camera.shake_enabled = booleanValue(v) orelse false;
                if (go.get("bloom")) |v| scene.camera.bloom = booleanValue(v) orelse false;
                if (go.get("bloomstrength")) |v| scene.camera.bloom_strength = numberValue(v) orelse 0;
                if (go.get("bloomthreshold")) |v| scene.camera.bloom_threshold = numberValue(v) orelse 0;
                if (go.get("camerafade")) |v| scene.camera.fade = booleanValue(v) orelse false;
                if (go.get("camerapreview")) |v| scene.camera.preview = booleanValue(v) orelse false;
                if (obj(go.get("camera") orelse .null)) |co| {
                    if (co.get("nearz")) |v| scene.camera.near_z = numberValue(v) orelse 0;
                    if (co.get("farz")) |v| scene.camera.far_z = numberValue(v) orelse 1000;
                }
            }
        }
        if (obj(o.get("camera") orelse .null)) |co| {
            scene.camera.eye = readVec3(co.get("eye")) orelse scene.camera.eye;
            scene.camera.center = readVec3(co.get("center")) orelse scene.camera.center;
            scene.camera.up = readVec3(co.get("up")) orelse scene.camera.up;
        }
        if (o.get("objects")) |objects| {
            var list = std.ArrayList(*Object).init(self.arena);
            if (objects == .array) {
                for (objects.array.items) |item| {
                    if (try self.parseObject(item, 0, scene)) |o_| try list.append(o_);
                }
            }
            scene.objects = try list.toOwnedSlice();
        }
    }

    fn parseObject(self: *Parser, v: json.Value, depth: u8, scene: *Scene) !?*Object {
        if (depth > 16) {
            self.addDiag(.warning, "слишком глубокая вложенность объектов", .{});
            return null;
        }
        const o = obj(v) orelse return null;

        const object = try self.arena.create(Object);
        object.* = .{
            .id = int(v, "id") orelse 0,
            .name = str(v, "name") orelse "",
            .parent = int(v, "parent"),
            .origin = try self.bindingField(o, "origin"),
            .group_scale = try self.bindingField(o, "scale"),
            .group_angles = try self.bindingField(o, "angles"),
            .visible = try self.bindingField(o, "visible"),
        };
        if (o.get("dependencies")) |deps| {
            if (deps == .array) {
                var list = std.ArrayList(i32).init(self.arena);
                for (deps.array.items) |d| {
                    if (d == .integer) try list.append(@intCast(d.integer));
                }
                object.dependencies = try list.toOwnedSlice();
            }
        }

        if (o.get("image")) |img| {
            object.kind = .image;
            object.image = self.parseImage(o, img, scene) catch |e| blk: {
                self.addDiag(.warning, "объект {s}: изображение не загрузилось ({s})", .{ object.name, @errorName(e) });
                break :blk null;
            };
            if (object.image == null) object.kind = .group;
        } else if (o.get("text")) |_| {
            object.kind = .text;
            object.text = try self.parseText(o);
            self.addDiag(.info, "текстовые объекты рендерятся упрощённо", .{});
        } else if (o.get("particle")) |_| {
            object.kind = .particle;
            self.addDiag(.unsupported, "партиклы пока не поддерживаются ({s})", .{object.name});
        } else if (o.get("sound")) |_| {
            object.kind = .sound;
            self.addDiag(.unsupported, "звуковые объекты пока не поддерживаются ({s})", .{object.name});
        } else if (o.get("light")) |_| {
            object.kind = .group;
            self.addDiag(.unsupported, "свет пока не поддерживается ({s})", .{object.name});
        } else if (o.get("shape")) |_| {
            object.kind = .group;
            self.addDiag(.unsupported, "объёмный свет пока не поддерживается ({s})", .{object.name});
        } else if (booleanValue(o.get("solid") orelse .null) orelse false) {
            object.kind = .solid;
        } else {
            object.kind = .group;
        }
        return object;
    }

    fn parseText(self: *Parser, o: ObjectMap) !*types.TextObject {
        const text = try self.arena.create(types.TextObject);
        text.* = .{
            .text = try self.bindingField(o, "text"),
            .font = if (o.get("font")) |f| (if (f == .string) f.string else "") else "",
            .point_size = try self.bindingField(o, "pointsize"),
            .color = try self.bindingField(o, "color"),
            .alpha = try self.bindingField(o, "alpha"),
            .alignment_h = value.parseHorizontalAlign(strOf(o, "horizontalalign") orelse "center"),
            .alignment_v = value.parseVerticalAlign(strOf(o, "verticalalign") orelse "center"),
        };
        return text;
    }

    fn parseImage(self: *Parser, o: ObjectMap, img: json.Value, scene: *Scene) !*types.ImageObject {
        if (img != .string) return error.ParseFailed;
        const model_path = img.string;

        const model_json_path = try self.resolveModelPath(model_path);
        const model = self.parseModel(model_json_path, scene) catch |e| blk: {
            self.addDiag(.warning, "модель {s} не загрузилась ({s})", .{ model_path, @errorName(e) });
            break :blk null;
        };

        const image = try self.arena.create(types.ImageObject);
        image.* = .{
            .model = if (model) |m| m.* else types.Model{ .path = model_path, .material = .{ .path = "", .passes = &.{} } },
            .scale = try self.bindingField(o, "scale"),
            .angles = try self.bindingField(o, "angles"),
            .alpha = try self.bindingField(o, "alpha"),
            .color = try self.bindingField(o, "color"),
            .brightness = try self.bindingField(o, "brightness"),
            .size = try self.bindingField(o, "size"),
            .parallax_depth = try self.bindingField(o, "parallaxDepth"),
            .alignment_h = value.parseHorizontalAlign(strOf(o, "horizontalalign") orelse strOf(o, "alignment") orelse "center"),
            .alignment_v = value.parseVerticalAlign(strOf(o, "verticalalign") orelse "center"),
        };

        if (o.get("effects")) |effects| {
            if (effects == .array) {
                var list = std.ArrayList(types.EffectInstance).init(self.arena);
                for (effects.array.items) |ev| {
                    if (try self.parseEffectInstance(ev, scene)) |i| try list.append(i);
                }
                image.effects = try list.toOwnedSlice();
            }
        }
        if (o.get("animationlayers")) |al| {
            if (al == .array and al.array.items.len > 0) {
                self.addDiag(.unsupported, "анимационные слои спрайтов не поддерживаются", .{});
            }
        }
        return image;
    }

    fn parseEffectInstance(self: *Parser, v: json.Value, scene: *Scene) !?types.EffectInstance {
        const o = obj(v) orelse return null;
        const file = strOf(o, "file") orelse return null;
        const effect = self.parseEffect(file, scene) catch {
            self.addDiag(.unsupported, "эффект {s} не загрузился", .{file});
            return null;
        };
        return types.EffectInstance{
            .id = int(v, "id") orelse -1,
            .effect = effect,
            .visible = try self.bindingField(o, "visible"),
        };
    }

    fn parseEffect(self: *Parser, path: []const u8, scene: *Scene) !*types.Effect {
        const raw = self.vfs.read(path) orelse return error.MissingFile;
        const parsed = json.parseFromSlice(json.Value, self.arena, raw, .{ .allocate = .alloc_always }) catch return error.ParseFailed;

        const effect = try self.arena.create(types.Effect);
        effect.* = .{ .name = "", .passes = &.{}, .fbos = &.{} };

        const o = obj(parsed.value) orelse return effect;
        if (strOf(o, "name")) |n| effect.*.name = n;

        if (o.get("fbos")) |fbos| {
            if (fbos == .array) {
                var list = std.ArrayList(types.Fbo).init(self.arena);
                for (fbos.array.items) |fv| {
                    const fo = obj(fv) orelse continue;
                    try list.append(.{
                        .name = strOf(fo, "name") orelse "",
                        .scale = if (fo.get("scale")) |cs| (numberValue(cs) orelse 1) else 1,
                        .format = strOf(fo, "format") orelse "rgba8888",
                    });
                }
                effect.*.fbos = try list.toOwnedSlice();
            }
        }
        if (o.get("passes")) |passes| {
            if (passes == .array) {
                var list = std.ArrayList(types.EffectPass).init(self.arena);
                for (passes.array.items) |pv| {
                    const po = obj(pv) orelse continue;
                    var ep = types.EffectPass{};
                    if (po.get("material")) |m| {
                        if (m == .string) {
                            if (self.parseMaterial(m.string, scene)) |mat| {
                                ep.material = mat;
                            } else |_| {
                                self.addDiag(.warning, "материал эффекта {s} не загрузился", .{m.string});
                            }
                        }
                    }
                    if (po.get("command")) |cmd| {
                        if (cmd == .string) {
                            ep.command = if (std.mem.eql(u8, cmd.string, "copy")) .copy else .swap;
                        }
                    }
                    if (strOf(po, "source")) |s| ep.source = s;
                    if (strOf(po, "target")) |t| ep.target = t;
                    if (po.get("bind")) |bv| {
                        if (bv == .array) {
                            var bl = std.ArrayList(types.EffectBind).init(self.arena);
                            for (bv.array.items) |b| {
                                try bl.append(.{
                                    .index = @intCast(int(b, "index") orelse 0),
                                    .name = strOf(obj(b) orelse continue, "name") orelse "",
                                });
                            }
                            ep.binds = try bl.toOwnedSlice();
                        }
                    }
                    try list.append(ep);
                }
                effect.*.passes = try list.toOwnedSlice();
            }
        }
        return effect;
    }

    /// Resolves `image` in scene.json to a model json on disk/pkg.
    fn resolveModelPath(self: *Parser, p: []const u8) ![]const u8 {
        if (std.mem.endsWith(u8, p, ".json")) return p;
        if (self.vfs.exists(p)) return p;
        const with_json = try std.fmt.allocPrint(self.arena, "{s}.json", .{p});
        if (self.vfs.exists(with_json)) return with_json;
        return p;
    }

    fn parseModel(self: *Parser, path: []const u8, scene: *Scene) !*types.Model {
        const raw = self.vfs.read(path) orelse return error.MissingFile;
        const parsed = json.parseFromSlice(json.Value, self.arena, raw, .{ .allocate = .alloc_always }) catch return error.ParseFailed;
        const o = obj(parsed.value) orelse return error.ParseFailed;

        const mat_path = strOf(o, "material") orelse return error.ParseFailed;
        const material = try self.parseMaterial(mat_path, scene);

        const model = try self.arena.create(types.Model);
        model.* = .{
            .path = path,
            .material = material.*,
            .kind = fullscreenKind(if (o.get("fullscreen")) |fv| (booleanValue(fv) orelse false) else false),
            .passthrough = if (o.get("passthrough")) |pv| (booleanValue(pv) orelse false) else false,
            .width = if (o.get("width")) |wv| numberValue(wv) else null,
            .height = if (o.get("height")) |hv| numberValue(hv) else null,
        };
        return model;
    }

    fn parseMaterial(self: *Parser, path: []const u8, scene: *Scene) !*types.Material {
        var key_buf: [512]u8 = undefined;
        const key = normKey(path, &key_buf) orelse path;
        for (self.materials.items) |m| {
            if (std.mem.eql(u8, m.path, key)) return m;
        }

        const raw = self.vfs.read(path) orelse return error.MissingFile;
        const parsed = json.parseFromSlice(json.Value, self.arena, raw, .{ .allocate = .alloc_always }) catch return error.ParseFailed;
        const o = obj(parsed.value) orelse return error.ParseFailed;

        const material = try self.arena.create(types.Material);
        material.* = .{ .path = try self.arena.dupe(u8, key), .passes = &.{} };

        if (o.get("passes")) |passes| {
            if (passes == .array) {
                var list = std.ArrayList(types.MaterialPass).init(self.arena);
                for (passes.array.items) |pv| {
                    try list.append(try self.parseMaterialPass(pv, scene));
                }
                material.*.passes = try list.toOwnedSlice();
            }
        }
        try self.materials.append(material);
        return material;
    }

    fn parseMaterialPass(self: *Parser, v: json.Value, scene: *Scene) !types.MaterialPass {
        const o = obj(v) orelse return .{};
        var pass = types.MaterialPass{};
        pass.blending = value.parseBlendMode(strOf(o, "blending") orelse "normal");
        pass.cull = !std.mem.eql(u8, strOf(o, "cullmode") orelse "nocull", "nocull");
        pass.depth_test = std.mem.eql(u8, strOf(o, "depthtest") orelse "disabled", "enabled");
        pass.depth_write = std.mem.eql(u8, strOf(o, "depthwrite") orelse "disabled", "enabled");
        pass.shader = strOf(o, "shader") orelse "";
        if (o.get("textures")) |texs| {
            pass.textures = try self.parseTextureMap(texs);
            for (pass.textures) |t| {
                if (t.slot == 0) pass.key = fnv(t.name);
                if (t.name.len > 0 and !std.mem.startsWith(u8, t.name, "_rt_") and !std.mem.startsWith(u8, t.name, "_alias_")) {
                    try scene.texture_paths.append(self.arena, try self.arena.dupe(u8, t.name));
                }
            }
        }
        if (o.get("usertextures")) |texs| {
            pass.usertextures = try self.parseTextureMap(texs);
            for (pass.usertextures) |t| {
                if (t.name.len > 0 and !std.mem.startsWith(u8, t.name, "_rt_")) {
                    try scene.texture_paths.append(self.arena, try self.arena.dupe(u8, t.name));
                }
            }
        }
        if (o.get("usertextures")) |texs| pass.usertextures = try self.parseTextureMap(texs);
        if (o.get("constantshadervalues")) |cs| pass.constants = try self.parseConstants(cs);
        if (o.get("combos")) |combos| {
            if (obj(combos)) |co| {
                var list = std.ArrayList(types.Combo).init(self.arena);
                var it = co.iterator();
                while (it.next()) |kv| {
                    const combo = types.Combo{ .name = try self.arena.dupe(u8, kv.key_ptr.*), .value = comboInt(kv.value_ptr.*) };
                    try list.append(combo);
                    // First occurrence wins across the whole scene (WE behaviour for root combos).
                    var seen = false;
                    for (scene.combos.items) |existing| {
                        if (std.mem.eql(u8, existing.name, combo.name)) seen = true;
                    }
                    if (!seen) try scene.combos.append(self.arena, combo);
                }
                pass.combos = try list.toOwnedSlice();
            }
        }
        // Register the pass itself for GPU compilation.
        const pass_ptr = try self.arena.create(types.MaterialPass);
        pass_ptr.* = pass;
        try scene.passes.append(self.arena, pass_ptr);
        if (pass.shader.len > 0) try scene.shaders.append(self.arena, pass_ptr);
        return pass;
    }

    fn parseTextureMap(self: *Parser, v: json.Value) ![]const types.TextureRef {
        var list = std.ArrayList(types.TextureRef).init(self.arena);
        switch (v) {
            .array => |arr| {
                for (arr.items, 0..) |item, idx| {
                    switch (item) {
                        .string => |s| {
                            if (s.len != 0) try list.append(.{ .slot = @intCast(idx), .name = s });
                        },
                        .object => |objmap| {
                            if (objmap.get("name")) |n| {
                                if (n == .string and n.string.len != 0) {
                                    try list.append(.{ .slot = @intCast(idx), .name = n.string });
                                }
                            }
                        },
                        else => {},
                    }
                }
            },
            .object => |objmap| {
                var it = objmap.iterator();
                while (it.next()) |kv| {
                    const slot = std.fmt.parseInt(u8, kv.key_ptr.*, 10) catch continue;
                    if (kv.value_ptr.* == .string) {
                        try list.append(.{ .slot = slot, .name = kv.value_ptr.*.string });
                    }
                }
            },
            else => {},
        }
        return list.toOwnedSlice();
    }

    fn parseConstants(self: *Parser, v: json.Value) ![]const types.ShaderConstant {
        const o = obj(v) orelse return &.{};
        var list = std.ArrayList(types.ShaderConstant).init(self.arena);
        var it = o.iterator();
        while (it.next()) |kv| {
            const b = try self.binding(kv.value_ptr.*);
            try list.append(.{
                .name = try self.arena.dupe(u8, kv.key_ptr.*),
                .binding = b,
                .kind = inferKind(kv.value_ptr.*),
            });
        }
        return list.toOwnedSlice();
    }

    fn bindingField(self: *Parser, o: ObjectMap, name: []const u8) !Binding {
        const v = o.get(name) orelse return .{};
        return self.binding(v);
    }

    fn binding(self: *Parser, v: json.Value) !Binding {
        var b = Binding{};
        var value_v = v;

        if (v == .object) {
            const o = obj(v).?;
            if (o.get("value")) |val| value_v = val else value_v = .null;
            if (o.get("user")) |user| {
                switch (user) {
                    .string => |s| b.property = try self.arena.dupe(u8, s),
                    .object => |uo| {
                        if (uo.get("name")) |n| {
                            if (n == .string) b.property = n.string;
                        }
                        if (uo.get("condition")) |cond| {
                            if (cond == .string) {
                                b.condition = .{ .name = b.property orelse "", .equals = cond.string };
                            }
                        }
                    },
                    else => {},
                }
            }
            if (o.get("script")) |s| {
                if (s == .string) b.script = s.string;
            }
        }

        b.literal = literal(value_v);
        return b;
    }
};

// ---------------------------------------------------------------------------
// Value helpers
// ---------------------------------------------------------------------------

fn obj(v: json.Value) ?ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn strOf(o: ObjectMap, key: []const u8) ?[]const u8 {
    const it = o.get(key) orelse return null;
    return switch (it) {
        .string => |s| s,
        else => null,
    };
}

fn str(v: json.Value, key: []const u8) ?[]const u8 {
    const o = obj(v) orelse return null;
    return strOf(o, key);
}

fn number(v: json.Value, key: []const u8) ?f32 {
    const o = obj(v) orelse return null;
    const it = o.get(key) orelse return null;
    return numberValue(it);
}

fn numberValue(v: json.Value) ?f32 {
    return switch (v) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => null,
    };
}

fn boolean(v: json.Value, key: []const u8) ?bool {
    const o = obj(v) orelse return null;
    const it = o.get(key) orelse return null;
    return booleanValue(it);
}

fn booleanValue(v: json.Value) ?bool {
    return switch (v) {
        .bool => |b| b,
        .integer => |i| i != 0,
        .string => |s| std.mem.eql(u8, s, "true"),
        else => null,
    };
}

fn int(v: json.Value, key: []const u8) ?i32 {
    const o = obj(v) orelse return null;
    const it = o.get(key) orelse return null;
    return switch (it) {
        .integer => |i| @intCast(i),
        .float => |f| @intFromFloat(f),
        .string => |s| std.fmt.parseInt(i32, s, 10) catch null,
        else => null,
    };
}

fn comboInt(v: json.Value) i32 {
    return switch (v) {
        .integer => |i| @intCast(i),
        .float => |f| @intFromFloat(f),
        .bool => |b| @intFromBool(b),
        .string => |s| std.fmt.parseInt(i32, s, 10) catch 0,
        else => 0,
    };
}

/// Colors/positions can be `[r,g,b]` arrays or `"1.0 0.5 0.0"` strings, and may sit
/// behind a user binding object (`{"value": ...}`).
fn readVec3(v: ?json.Value) ?Vec3 {
    const val = v orelse return null;
    return switch (val) {
        .array => |arr| blk: {
            if (arr.items.len < 3) break :blk null;
            break :blk .{
                .x = numberValue(arr.items[0]) orelse 0,
                .y = numberValue(arr.items[1]) orelse 0,
                .z = numberValue(arr.items[2]) orelse 0,
            };
        },
        .string => |s| parseNumList3(s),
        .object => |o| readVec3(o.get("value")),
        else => null,
    };
}

fn parseNumList3(s: []const u8) ?Vec3 {
    var it = std.mem.tokenizeAny(u8, s, " \t,");
    const x = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    const y = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    const z = std.fmt.parseFloat(f32, it.next() orelse return null) catch return null;
    return .{ .x = x, .y = y, .z = z };
}

fn literal(v: json.Value) ?Ref {
    if (v == .null) return null;
    return scalar(v);
}

fn scalar(v: json.Value) ?Ref {
    return switch (v) {
        .float => |f| .{ .number = @floatCast(f) },
        .integer => |i| .{ .number = @floatFromInt(i) },
        .bool => |b| .{ .bool = b },
        .string => |s| parseStringScalar(s),
        .array => |arr| blk: {
            var nums: [4]f32 = .{ 0, 0, 0, 0 };
            var n: usize = 0;
            for (arr.items) |it| {
                if (numberValue(it)) |f| {
                    if (n < 4) nums[n] = f;
                    n += 1;
                } else if (it == .string) {
                    // color arrays may contain hex strings; keep raw text
                    if (n == 0) return .{ .text = it.string };
                }
            }
            break :blk switch (n) {
                1 => .{ .number = nums[0] },
                2 => .{ .vec2 = .{ .x = nums[0], .y = nums[1] } },
                3 => .{ .vec3 = .{ .x = nums[0], .y = nums[1], .z = nums[2] } },
                4 => .{ .vec4 = .{ .x = nums[0], .y = nums[1], .z = nums[2], .w = nums[3] } },
                else => null,
            };
        },
        else => null,
    };
}

fn parseStringScalar(s_raw: []const u8) ?Ref {
    const s = std.mem.trim(u8, s_raw, " \t\r\n");
    if (s.len == 0) return .{ .text = s_raw };
    if (std.mem.startsWith(u8, s, "#")) {
        // hex color like #ff8800 / #ff8800aa
        const hex = s[1..];
        const parse2 = struct {
            fn f(h: []const u8) ?f32 {
                const n = std.fmt.parseInt(u8, h, 16) catch return null;
                return @as(f32, @floatFromInt(n)) / 255.0;
            }
        }.f;
        if (hex.len == 6) {
            return .{ .vec3 = .{ .x = parse2(hex[0..2]) orelse return null, .y = parse2(hex[2..4]) orelse return null, .z = parse2(hex[4..6]) orelse return null } };
        }
        if (hex.len == 8) {
            return .{ .vec4 = .{
                .x = parse2(hex[0..2]) orelse return null,
                .y = parse2(hex[2..4]) orelse return null,
                .z = parse2(hex[4..6]) orelse return null,
                .w = parse2(hex[6..8]) orelse return null,
            } };
        }
    }

    var it = std.mem.tokenizeAny(u8, s, " \t,");
    var nums: [4]f32 = .{ 0, 0, 0, 0 };
    var n: usize = 0;
    while (it.next()) |tok| {
        const f = std.fmt.parseFloat(f32, tok) catch {
            if (n == 0) return .{ .text = s_raw };
            return null;
        };
        if (n < 4) nums[n] = f;
        n += 1;
    }
    return switch (n) {
        1 => .{ .number = nums[0] },
        2 => .{ .vec2 = .{ .x = nums[0], .y = nums[1] } },
        3 => .{ .vec3 = .{ .x = nums[0], .y = nums[1], .z = nums[2] } },
        4 => .{ .vec4 = .{ .x = nums[0], .y = nums[1], .z = nums[2], .w = nums[3] } },
        else => null,
    };
}

fn inferKind(v: json.Value) types.ShaderConstantKind {
    const val = if (v == .object) (obj(v).?.get("value") orelse return .float) else v;
    return switch (val) {
        .bool => .bool,
        .array => |arr| switch (arr.items.len) {
            2 => .vec2,
            3 => .vec3,
            4 => .vec4,
            else => .float,
        },
        .string => |s| blk: {
            var it = std.mem.tokenizeAny(u8, s, " \t,");
            const first = it.next() orelse break :blk .text;
            _ = std.fmt.parseFloat(f32, first) catch break :blk .text;
            var count: usize = 1;
            while (it.next()) |tok| {
                _ = std.fmt.parseFloat(f32, tok) catch break :blk .text;
                count += 1;
            }
            break :blk switch (count) {
                2 => .vec2,
                3 => .vec3,
                4 => .vec4,
                else => .float,
            };
        },
        else => .float,
    };
}

fn fullscreenKind(is_fullscreen: bool) types.ModelKind {
    return if (is_fullscreen) .fullscreen else .image;
}

/// FNV-1a over the lowercased path, so a texture referenced as `Background`
/// and `background` maps to one GPU texture.
pub fn fnv(name: []const u8) u32 {
    var h: u32 = 0x811C9DC5;
    for (name) |c0| {
        const c = if (c0 == '\\') '/' else std.ascii.toLower(c0);
        h = (h ^ c) *% 0x01000193;
    }
    return h;
}

fn normKey(path: []const u8, buf: []u8) ?[]const u8 {
    if (path.len >= buf.len) return null;
    for (path, 0..) |c, i| buf[i] = if (c == '\\') '/' else std.ascii.toLower(c);
    var s: usize = 0;
    while (s < path.len and buf[s] == '/') s += 1;
    return buf[s..path.len];
}

// ---------------------------------------------------------------------------
// Tests: load a tiny wallpaper fixture from disk
// ---------------------------------------------------------------------------

const testing = std.testing;

test "loads a minimal scene wallpaper" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.makePath("materials");
    try tmp.dir.writeFile(.{ .sub_path = "project.json", .data =
        \\{
        \\  "type": "scene",
        \\  "title": "Test Scene",
        \\  "file": "scene.json",
        \\  "general": { "properties": {
        \\     "speed": { "type": "slider", "value": 2.0 },
        \\     "tint": { "type": "color", "value": "1 0.5 0" }
        \\  }}
        \\}
    });
    try tmp.dir.writeFile(.{ .sub_path = "scene.json", .data =
        \\{
        \\  "camera": { "eye": [0,0,10], "center": [0,0,0], "up": [0,1,0] },
        \\  "general": {
        \\     "orthogonalprojection": { "width": 1920, "height": 1080 },
        \\     "clearcolor": { "value": "0.1 0.1 0.12" }
        \\  },
        \\  "objects": [
        \\     { "id": 1, "name": "bg", "image": "models/bg.json",
        \\       "origin": [960, 540, 0], "scale": [1,1,1],
        \\       "alpha": { "value": 1.0, "user": "speed" },
        \\       "effects": [ { "file": "effects/tint.json", "visible": { "value": true } } ] },
        \\     { "id": 2, "name": "group", "scale": [2,2,2],
        \\       "objects": [ { "id": 3, "name": "child" } ] }
        \\  ]
        \\}
    });
    try tmp.dir.makePath("models");
    try tmp.dir.writeFile(.{ .sub_path = "models/bg.json", .data =
        \\{ "material": "materials/bg.json", "width": 100, "height": 50 }
    });
    try tmp.dir.writeFile(.{ .sub_path = "materials/bg.json", .data =
        \\{ "passes": [ { "shader": "genericimage2", "textures": ["background"] } ] }
    });
    try tmp.dir.makePath("effects");
    try tmp.dir.writeFile(.{ .sub_path = "effects/tint.json", .data =
        \\{ "name": "tint", "passes": [ { "material": "materials/ef.json", "bind": [ { "index": 0, "name": "_rt_FullFrameBuffer" } ], "target": "_rt_tmp" } ] }
    });
    try tmp.dir.writeFile(.{ .sub_path = "materials/ef.json", .data =
        \\{ "passes": [ { "shader": "effects/tint", "constantshadervalues": { "strength": { "value": 0.5, "user": "speed" } } } ] }
    });

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &path_buf);

    var vfs = vfsmod.Vfs.init(testing.allocator, root);
    defer vfs.deinit();

    var loaded = try load(testing.allocator, &vfs, null);
    defer loaded.scene.deinit();

    try testing.expectEqualStrings("Test Scene", loaded.scene.project.title);
    try testing.expectEqual(@as(usize, 2), loaded.scene.objects.len);
    const bg = loaded.scene.objects[0];
    try testing.expect(bg.kind == .image);
    const img = bg.image.?;
    try testing.expectEqualStrings("materials/bg.json", img.model.material.path);
    try testing.expectEqual(@as(usize, 1), img.model.material.passes.len);
    try testing.expectEqualStrings("genericimage2", img.model.material.passes[0].shader);
    try testing.expectEqual(@as(usize, 1), img.effects.len);
    try testing.expectEqual(@as(usize, 1), img.effects[0].effect.passes.len);
    try testing.expect(img.effects[0].effect.passes[0].command == null);

    // property resolution: alpha bound to "speed" (2.0), clear color parsed from string
    try testing.expectApproxEqAbs(@as(f32, 2.0), loaded.scene.resolveFloat(img.alpha, 1), 0.001);
    try testing.expectApproxEqAbs(@as(f32, 0.1), loaded.scene.clear_color.x, 0.001);

    // the second object is a group, its nested child is not a separate top-level object
    try testing.expect(loaded.scene.objects[1].kind == .group);
}

test "missing project.json fails cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = try tmp.dir.realpath(".", &path_buf);
    var vfs = vfsmod.Vfs.init(testing.allocator, root);
    defer vfs.deinit();
    try testing.expectError(error.NoProject, load(testing.allocator, &vfs, null));
}
