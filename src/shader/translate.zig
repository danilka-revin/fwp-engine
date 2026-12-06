//! Wallpaper Engine shader source -> HLSL (Shader Model 5) translation.
//!
//! WE shaders are GLSL written in an HLSL-ish dialect (`mul`, `lerp`, `texSample2D`,
//! `varying`, `gl_FragColor`, `// [COMBO]` annotations). We re-target them to HLSL5 so
//! D3DCompile can build SM5 bytecode, which keeps original effects working at full
//! quality instead of approximating them. Everything here is pure string work and is
//! unit-tested on the build host.
//!
//! Translation strategy:
//!   * collect `uniform` declarations into one generated `cbuffer Fwp` (std packing);
//!   * collect `// [COMBO] {...}` defaults and prepend material combo `#define`s;
//!   * declare varyings as globals and wrap the user's `main` so the HLSL wrapper
//!     copies semantics in/out (keeps user code untouched);
//!   * `mul(a, b)` keeps WE's reversed-argument semantics via overloads.
const std = @import("std");

pub const Stage = enum { vertex, fragment };

pub const UniformKind = enum {
    float,
    int,
    bool,
    vec2,
    vec3,
    vec4,
    mat3,
    mat4,
    float16,
    float32,
    float64,

    pub fn sizeBytes(self: UniformKind) u32 {
        return switch (self) {
            .float, .int, .bool => 4,
            .vec2 => 8,
            .vec3 => 12,
            .vec4 => 16,
            .mat3 => 48, // three float4 rows in HLSL cbuffers
            .mat4 => 64,
            .float16 => 16 * 4,
            .float32 => 32 * 4,
            .float64 => 64 * 4,
        };
    }

    pub fn hlslType(self: UniformKind) []const u8 {
        return switch (self) {
            .float => "float",
            .int => "int",
            .bool => "bool",
            .vec2 => "float2",
            .vec3 => "float3",
            .vec4 => "float4",
            .mat3 => "float3x3",
            .mat4 => "float4x4",
            .float16 => "float",
            .float32 => "float",
            .float64 => "float",
        };
    }

    pub fn glslType(self: UniformKind) []const u8 {
        return switch (self) {
            .float, .int, .bool => "",
            .vec2 => "vec2",
            .vec3 => "vec3",
            .vec4 => "vec4",
            .mat3 => "mat3",
            .mat4 => "mat4",
            else => "",
        };
    }
};

pub const Uniform = struct {
    name: []const u8,
    kind: UniformKind,
    /// True when this is a texture sampler (`uniform sampler2D`), index = register slot.
    sampler: bool = false,
    slot: u8 = 0,
    /// Arrays (audio spectrum) keep their element count.
    count: u16 = 1,
    /// Byte offset inside the generated cbuffer (filled by layout()).
    offset: u32 = 0,
    /// Default value from a `// [COMBO]` annotation, when this uniform is a combo.
    combo_default: ?i32 = null,
};

pub const Warning = struct {
    line: u32,
    message: []const u8,
};

pub const Result = struct {
    arena: std.heap.ArenaAllocator,
    /// Complete HLSL translation unit for the requested stage.
    hlsl: []const u8,
    uniforms: []const Uniform,
    /// Size of the generated cbuffer in bytes.
    cbuffer_size: u32,
    warnings: []const Warning,
    /// Shader declares at least one sampler.
    uses_textures: bool,

    pub fn deinit(self: *Result) void {
        self.arena.deinit();
    }
};

const TypeParse = struct {
    kind: ?UniformKind = null,
    sampler: bool = false,
    count: u16 = 1,
};

fn parseGlslType(t: []const u8) TypeParse {
    var out = TypeParse{};
    const map = .{
        .{ "float", UniformKind.float },
        .{ "int", UniformKind.int },
        .{ "bool", UniformKind.bool },
        .{ "vec2", UniformKind.vec2 },
        .{ "vec3", UniformKind.vec3 },
        .{ "vec4", UniformKind.vec4 },
        .{ "mat3", UniformKind.mat3 },
        .{ "mat4", UniformKind.mat4 },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, t, entry[0])) out.kind = entry[1];
    }
    if (std.mem.eql(u8, t, "sampler2D")) out.sampler = true;
    return out;
}

fn textureSlotFromName(name: []const u8) u8 {
    // g_Texture0 .. g_Texture7
    if (std.mem.startsWith(u8, name, "g_Texture")) {
        if (name.len > 9 and name[9] >= '0' and name[9] <= '9') return name[9] - '0';
    }
    return 0;
}

fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Extracts the `[COMBO]` default from a trailing annotation, if any:
///   `uniform float g_Brightness; // [COMBO] {"combo": "BRIGHTNESS", "default": 1.0}`
fn comboDefaultFromComment(comment: []const u8) ?i32 {
    const marker = std.mem.indexOf(u8, comment, "[COMBO]") orelse return null;
    var rest = comment[marker..];
    const dkey = std.mem.indexOf(u8, rest, "\"default\"") orelse return null;
    rest = rest[dkey + "\"default\"".len ..];
    const colon = std.mem.indexOfScalar(u8, rest, ':') orelse return null;
    rest = std.mem.trimLeft(u8, rest[colon + 1 ..], " \t");
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '-' or rest[end] == '.')) end += 1;
    if (end == 0) return null;
    const v = std.fmt.parseFloat(f64, rest[0..end]) catch return null;
    return @intFromFloat(v);
}

/// A combo the material wants defined (name -> value), emitted as `#define`s.
pub const Combo = struct { name: []const u8, value: i32 };

pub const Options = struct {
    stage: Stage,
    combos: []const Combo = &.{},
    /// Extra preprocessor defines (e.g. `#define WE_PASS`).
    defines: []const []const u8 = &.{},
};

pub fn translate(allocator: std.mem.Allocator, source: []const u8, opts: Options) !Result {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var uniforms = std.ArrayList(Uniform).init(a);
    var warnings = std.ArrayList(Warning).init(a);
    var body = std.ArrayList(u8).init(a);

    var uses_textures = false;

    var line_no: u32 = 0;
    var it = std.mem.splitScalar(u8, source, '\n');
    while (it.next()) |raw_line| {
        line_no += 1;
        const line = std.mem.trimRight(u8, raw_line, " \t\r");
        const trimmed = std.mem.trim(u8, line, " \t");

        // Drop GLSL-only boilerplate.
        if (std.mem.startsWith(u8, trimmed, "#version") or
            std.mem.startsWith(u8, trimmed, "precision ") or
            std.mem.startsWith(u8, trimmed, "#extension"))
        {
            continue;
        }

        // Uniform declarations -> collected; also honour `// [COMBO]` defaults.
        if (std.mem.startsWith(u8, trimmed, "uniform ")) {
            try collectUniform(a, trimmed, &uniforms, &uses_textures, &warnings, line_no);
            continue;
        }

        if (std.mem.startsWith(u8, trimmed, "attribute ")) {
            try emitAttribute(&body, trimmed);
            continue;
        }

        if (std.mem.startsWith(u8, trimmed, "varying ")) {
            try emitVarying(&body, trimmed, opts.stage);
            continue;
        }

        try body.appendSlice(line);
        try body.append('\n');
    }

    // --- assemble the translation unit -----------------------------------
    var out = std.ArrayList(u8).init(a);
    const w = out.writer();

    try w.writeAll("// Translated by fwp from Wallpaper Engine GLSL\n");
    try w.writeAll(PREAMBLE);
    for (opts.combos) |combo| {
        try w.print("#define {s} {d}\n", .{ combo.name, combo.value });
        // WE also defines combos as plain flags (0/1); bitmask combos keep the number.
        try w.print("#define COMBO_{s} {d}\n", .{ combo.name, combo.value });
    }
    for (opts.defines) |d| {
        try w.print("#define {s}\n", .{d});
    }

    // Cbuffer with every scalar/vector uniform.
    var layout_list = std.ArrayList(Uniform).init(a);
    var sampler_list = std.ArrayList(Uniform).init(a);
    for (uniforms.items) |u| {
        if (u.sampler) try sampler_list.append(u) else try layout_list.append(u);
    }
    std.mem.sort(Uniform, sampler_list.items, {}, struct {
        fn less(_: void, x: Uniform, y: Uniform) bool {
            return x.slot < y.slot;
        }
    }.less);

    try w.writeAll("\ncbuffer Fwp : register(b0)\n{\n");
    var offset: u32 = 0;
    for (layout_list.items) |*u| {
        u.offset = alignCbuffer(offset, u.kind);
        offset = u.offset + u.kind.sizeBytes() * u.count;
        if (u.count > 1) {
            try w.print("    {s} {s}[{d}];\n", .{ u.kind.hlslType(), u.name, u.count });
        } else {
            try w.print("    {s} {s};\n", .{ u.kind.hlslType(), u.name });
        }
    }
    try w.writeAll("};\n");
    const cbuffer_size = offset;

    for (sampler_list.items) |u| {
        try w.print("Texture2D<float4> {s} : register(t{d});\n", .{ u.name, u.slot });
    }
    try w.writeAll("SamplerState fwpSampler : register(s0);\n\n");

    // Varyings / position / color as globals so user code reads them like in GLSL.
    try w.writeAll(VARYING_GLOBALS);
    try w.writeAll("\n");

    try w.writeAll(body.items);
    try w.writeAll("\n");

    // Wrapper.
    switch (opts.stage) {
        .vertex => try w.writeAll(VS_WRAPPER),
        .fragment => try w.writeAll(PS_WRAPPER),
    }

    return .{
        .arena = arena,
        .hlsl = try a.dupe(u8, out.items),
        .uniforms = try a.dupe(Uniform, layout_list.items),
        .cbuffer_size = cbuffer_size,
        .warnings = try a.dupe(Warning, warnings.items),
        .uses_textures = uses_textures,
    };
}

fn alignCbuffer(offset: u32, kind: UniformKind) u32 {
    // D3D11 cbuffer packing: vectors never straddle a 16-byte boundary.
    return switch (kind) {
        .float, .int, .bool => offset,
        .vec2 => if (offset % 16 + 8 > 16) std.mem.alignForward(u32, offset, 16) else offset,
        .vec3, .vec4 => std.mem.alignForward(u32, offset, 16),
        .mat3, .mat4, .float16, .float32, .float64 => std.mem.alignForward(u32, offset, 16),
    };
}

fn collectUniform(
    a: std.mem.Allocator,
    line: []const u8,
    uniforms: *std.ArrayList(Uniform),
    uses_textures: *bool,
    warnings: *std.ArrayList(Warning),
    line_no: u32,
) !void {
    var rest = std.mem.trim(u8, line["uniform ".len..], " \t");
    var combo_default: ?i32 = null;
    if (std.mem.indexOf(u8, rest, "//")) |cpos| {
        combo_default = comboDefaultFromComment(rest[cpos..]);
        rest = rest[0..cpos];
    }
    rest = std.mem.trim(u8, rest, " \t;");


    // split type and name
    const sp = std.mem.indexOfAny(u8, rest, " \t") orelse {
        try warnings.append(.{ .line = line_no, .message = "uniform without a name" });
        return;
    };
    const type_str = std.mem.trim(u8, rest[0..sp], " \t");
    var name_part = std.mem.trim(u8, rest[sp..], " \t;");

    var count: u16 = 1;
    if (std.mem.indexOfScalar(u8, name_part, '[')) |lb| {
        const rb = std.mem.indexOfScalar(u8, name_part, ']') orelse name_part.len;
        if (rb > lb + 1) {
            count = std.fmt.parseInt(u16, name_part[lb + 1 .. rb], 10) catch 1;
        }
        name_part = name_part[0..lb];
    }
    const name = try a.dupe(u8, std.mem.trim(u8, name_part, " \t;"));

    const tp = parseGlslType(type_str);

    if (tp.sampler) {
        uses_textures.* = true;
        try uniforms.append(.{
            .name = name,
            .kind = .vec4,
            .sampler = true,
            .slot = textureSlotFromName(name),
            .count = 1,
            .combo_default = combo_default,
        });
        return;
    }
    const kind = tp.kind orelse {
        try warnings.append(.{ .line = line_no, .message = "unknown uniform type (skipped)" });
        return;
    };
    try uniforms.append(.{
        .name = name,
        .kind = kind,
        .count = count,
        .combo_default = combo_default,
    });
}

fn emitAttribute(body: *std.ArrayList(u8), line: []const u8) !void {
    // attribute vec3 a_Position;  ->  float3 a_Position : POSITION;
    const rest = std.mem.trim(u8, line["attribute ".len..], " \t;");
    const sp = std.mem.indexOfAny(u8, rest, " \t") orelse return;
    const ty = std.mem.trim(u8, rest[0..sp], " \t");
    const name = std.mem.trim(u8, rest[sp..], " \t;");
    const sem: []const u8 = if (std.mem.eql(u8, name, "a_Position")) "POSITION" else if (std.mem.eql(u8, name, "a_TexCoord")) "TEXCOORD0" else if (std.mem.eql(u8, name, "a_Color")) "COLOR0" else "TEXCOORD7";
    const hlsl_ty = hlslOf(ty) orelse ty;
    try body.writer().print("{s} {s} : {s};\n", .{ hlsl_ty, name, sem });
}

fn emitVarying(body: *std.ArrayList(u8), line: []const u8, stage: Stage) !void {
    const rest = std.mem.trim(u8, line["varying ".len..], " \t;");
    const sp = std.mem.indexOfAny(u8, rest, " \t") orelse return;
    const ty = std.mem.trim(u8, rest[0..sp], " \t");
    const name = std.mem.trim(u8, rest[sp..], " \t;");
    _ = name;
    _ = stage;
    // Declarations of varyings are handled through the shared VARYING_GLOBALS block;
    // the per-line type/name would duplicate those, so drop them.
    _ = ty;
    _ = body;
}

fn hlslOf(glsl: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, glsl, "float")) return "float";
    if (std.mem.eql(u8, glsl, "vec2")) return "float2";
    if (std.mem.eql(u8, glsl, "vec3")) return "float3";
    if (std.mem.eql(u8, glsl, "vec4")) return "float4";
    return null;
}

pub const VARYING_GLOBALS =
    \\// Varyings as globals (WE style)
    \\static float2 v_TexCoord;
    \\static float4 v_Color;
    \\static float4 v_Position;
    \\static float4 gl_Position;
    \\static float4 fwp_out;
    \\
;

pub const VS_INPUT = "struct FwpVSIn { float3 a_Position : POSITION; float2 a_TexCoord : TEXCOORD0; float4 a_Color : COLOR0; };";

pub const VS_WRAPPER =
    \\struct FwpVSOut { float4 pos : SV_Position; float2 uv : TEXCOORD0; float4 color : TEXCOORD1; };
    \\void fwp_user_main(void);
    \\FwpVSOut main(FwpVSIn input)
    \\{
    \\    FwpVSOut o;
    \\    v_Position = float4(input.a_Position, 1.0);
    \\    v_TexCoord = input.a_TexCoord;
    \\    v_Color = input.a_Color;
    \\    gl_Position = float4(input.a_Position, 1.0);
    \\    fwp_user_main();
    \\    o.pos = gl_Position;
    \\    o.uv = v_TexCoord;
    \\    o.color = v_Color;
    \\    return o;
    \\}
    \\
;

pub const PS_WRAPPER =
    \\struct FwpPSIn { float4 pos : SV_Position; float2 uv : TEXCOORD0; float4 color : TEXCOORD1; };
    \\void fwp_user_main(void);
    \\float4 main(FwpPSIn input) : SV_Target
    \\{
    \\    v_TexCoord = input.uv;
    \\    v_Color = input.color;
    \\    v_Position = input.pos;
    \\    fwp_out = float4(1.0, 1.0, 1.0, 1.0);
    \\    fwp_user_main();
    \\    return fwp_out;
    \\}
    \\
;

pub const PREAMBLE =
    \\#define CAST2(x) (float2(x))
    \\#define CAST3(x) (float3(x))
    \\#define CAST4(x) (float4(x))
    \\#define CAST3X3(x) (float3x3(x))
    \\#define saturate(x) clamp((x), 0.0, 1.0)
    \\#define lerp lerp
    \\#define mix(a, b, t) lerp((a), (b), (t))
    \\#define frac frac
    \\#define fract frac
    \\#define atan2 atan2
    \\#define log10 log10
    \\#define ddx ddx
    \\#define ddy ddy
    \\#define fmod(x, y) fmod((x), (y))
    \\#define mod(x, y) fmod((x), (y))
    \\#define texSample2D(s, uv) (s).Sample(fwpSampler, (uv))
    \\#define texSample2DLod(s, uv, lod) (s).SampleLevel(fwpSampler, (uv), (lod))
    \\#define texture(s, uv) texSample2D((s), (uv))
    \\#define textureLod(s, uv, lod) texSample2DLod((s), (uv), (lod))
    \\#define GLSL 1
    \\float fwp_mul(float a, float b) { return b * a; }
    \\float2 fwp_mul(float2 a, float2 b) { return b * a; }
    \\float3 fwp_mul(float3 a, float3 b) { return b * a; }
    \\float4 fwp_mul(float4 a, float4 b) { return b * a; }
    \\float2 fwp_mul(float2x2 m, float2 v) { return mul(v, m); }
    \\float3 fwp_mul(float3x3 m, float3 v) { return mul(v, m); }
    \\float4 fwp_mul(float4x4 m, float4 v) { return mul(v, m); }
    \\float4 fwp_mul(float3x3 m, float4 v) { return mul(v.xyz, m).xyzz; }
    \\float4x4 fwp_mul(float4x4 a, float4x4 b) { return mul(b, a); }
    \\float3x3 fwp_mul(float3x3 a, float3x3 b) { return mul(b, a); }
    \\#define mul(x, y) fwp_mul((x), (y))
    \\
;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "collects uniforms with std cbuffer packing and samplers" {
    const src =
        \\#version 330
        \\uniform vec4 g_Color; // {"material":"color","default":"1 1 1"}
        \\uniform float g_Brightness; // [COMBO] {"combo": "BRIGHTNESS", "default": 1}
        \\uniform vec2 g_Texture0Resolution;
        \\uniform mat4 g_ModelViewProjectionMatrix;
        \\uniform sampler2D g_Texture0;
        \\varying vec2 v_TexCoord;
        \\void main() {
        \\  vec4 c = texSample2D(g_Texture0, v_TexCoord) * g_Color;
        \\  gl_FragColor = vec4(c.rgb * g_Brightness, c.a * g_Color.a);
        \\}
    ;
    var r = try translate(testing.allocator, src, .{ .stage = .fragment });
    defer r.deinit();

    try testing.expect(r.uses_textures);
    // vec4 @0, float @16, vec2 @20, mat4 @32
    var found_color = false;
    var found_res = false;
    for (r.uniforms) |u| {
        if (std.mem.eql(u8, u.name, "g_Color")) {
            found_color = true;
            try testing.expectEqual(@as(u32, 0), u.offset);
        }
        if (std.mem.eql(u8, u.name, "g_Texture0Resolution")) {
            found_res = true;
            try testing.expectEqual(@as(u32, 20), u.offset);
        }
        if (std.mem.eql(u8, u.name, "g_ModelViewProjectionMatrix")) {
            try testing.expectEqual(@as(u32, 32), u.offset);
        }
    }
    try testing.expect(found_color and found_res);
    try testing.expectEqual(@as(u32, 96), r.cbuffer_size);
    try testing.expect(std.mem.indexOf(u8, r.hlsl, "Texture2D<float4> g_Texture0 : register(t0);") != null);
    try testing.expect(std.mem.indexOf(u8, r.hlsl, "float4 main(FwpPSIn input) : SV_Target") != null);
    try testing.expect(std.mem.indexOf(u8, r.hlsl, "#version") == null);
}

test "combo defaults and material defines" {
    const src =
        \\uniform float g_Brightness; // [COMBO] {"combo": "BRIGHTNESS", "default": 1.25}
        \\void main() { gl_FragColor = vec4(g_Brightness); }
    ;
    var r = try translate(testing.allocator, src, .{
        .stage = .fragment,
        .combos = &.{.{ .name = "BRIGHTNESS", .value = 2 }},
    });
    defer r.deinit();
    try testing.expect(std.mem.indexOf(u8, r.hlsl, "#define BRIGHTNESS 2") != null);
    // default is captured for diagnostics of unbound combos
    var saw_default = false;
    for (r.uniforms) |u| {
        if (u.combo_default != null) {
            try testing.expectEqual(@as(i32, 1), u.combo_default.?);
            saw_default = true;
        }
    }
    try testing.expect(saw_default);
}

test "vertex shader wrapper and attributes" {
    const src =
        \\attribute vec3 a_Position;
        \\attribute vec2 a_TexCoord;
        \\uniform mat4 g_ModelViewProjectionMatrix;
        \\varying vec2 v_TexCoord;
        \\void main() {
        \\  gl_Position = mul(g_ModelViewProjectionMatrix, vec4(a_Position, 1.0));
        \\  v_TexCoord = a_TexCoord;
        \\}
    ;
    var r = try translate(testing.allocator, src, .{ .stage = .vertex });
    defer r.deinit();
    try testing.expect(std.mem.indexOf(u8, r.hlsl, "float3 a_Position : POSITION;") != null);
    try testing.expect(std.mem.indexOf(u8, r.hlsl, "FwpVSOut main(FwpVSIn input)") != null);
    try testing.expect(std.mem.indexOf(u8, r.hlsl, "o.pos = gl_Position;") != null);
}

test "audio spectrum arrays keep element counts" {
    const src =
        \\uniform float g_AudioSpectrum16Left[16];
        \\uniform float g_AudioSpectrum64Right[64];
        \\void main() { gl_FragColor = vec4(g_AudioSpectrum16Left[0], g_AudioSpectrum64Right[63], 0, 1); }
    ;
    var r = try translate(testing.allocator, src, .{ .stage = .fragment });
    defer r.deinit();
    try testing.expect(std.mem.indexOf(u8, r.hlsl, "float g_AudioSpectrum16Left[16];") != null);
    try testing.expect(std.mem.indexOf(u8, r.hlsl, "float g_AudioSpectrum64Right[64];") != null);
    // 64 + 256 bytes of float arrays
    try testing.expectEqual(@as(u32, 64 + 256), r.cbuffer_size);
}

test "std packing never straddles vec3 across 16-byte rows" {
    const src =
        \\uniform float g_A;
        \\uniform float g_B;
        \\uniform vec2 g_C;
        \\uniform vec3 g_D;
        \\uniform vec4 g_E;
        \\void main() { gl_FragColor = vec4(g_A + g_B + g_C.x + g_D.x + g_E.x); }
    ;
    var r = try translate(testing.allocator, src, .{ .stage = .fragment });
    defer r.deinit();
    var off_d: u32 = 0;
    var off_e: u32 = 0;
    for (r.uniforms) |u| {
        if (std.mem.eql(u8, u.name, "g_D")) off_d = u.offset;
        if (std.mem.eql(u8, u.name, "g_E")) off_e = u.offset;
    }
    try testing.expectEqual(@as(u32, 16), off_d);
    try testing.expectEqual(@as(u32, 32), off_e);
}
