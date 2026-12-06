//! D3D11 renderer: renders scene wallpapers into an offscreen BGRA texture that the
//! composition layer (compositor.zig) puts behind the desktop icons.
//!
//! Pipeline mirrors Wallpaper Engine's scene renderer:
//!   clear -> image objects (sorted by object id) through their material passes ->
//!   per-object effect chain -> final scene texture handed to the compositor.
const std = @import("std");
const types = @import("../scene/types.zig");
const value = @import("../core/value.zig");
const math = @import("../core/math.zig");
const shader = @import("../shader/translate.zig");
const texmod = @import("../format/tex.zig");
const parse = @import("../scene/parse.zig");

/// One C import for the whole graphics stack: mixing two imports makes Zig treat
/// ID3D11Device from each as different types, so win_com.h is folded in here and
/// every consumer shares these declarations.
pub const win = struct {
    pub const c = @cImport({
        @cDefine("WIN32_LEAN_AND_MEAN", "1");
        @cInclude("win_com.h");
    });
};

pub const com = win;

pub const HRESULT = win.c.HRESULT;

pub fn failed(hr: HRESULT) bool {
    return hr < 0;
}

pub fn succeeded(hr: HRESULT) bool {
    return hr >= 0;
}

/// Releases a COM object (any optional/typed/type-erased pointer).
pub fn release(ptr: anytype) void {
    switch (@typeInfo(@TypeOf(ptr))) {
        .optional => if (ptr) |p| release(p),
        else => com.c.fwp_release(@ptrCast(@alignCast(@constCast(ptr)))),
    }
}

pub const Vertex = extern struct {
    pos: [3]f32,
    uv: [2]f32,
};

pub const BlendMode = enum(usize) { normal = 0, translucent = 1, additive = 2 };

pub const GpuError = error{
    DeviceLost,
    ResourceFailed,
    OutOfMemory,
};

pub const Texture = struct {
    srv: *win.c.ID3D11ShaderResourceView,
    /// Frame size for sprites (may be smaller than the sheet).
    width: u32,
    height: u32,
    /// Raw texture size (for sprite sheets authored larger than one frame).
    tex_width: u32,
    tex_height: u32,
    /// Non-null for video textures created with USAGE_DEFAULT.
    dynamic_tex: ?*anyopaque = null,
    /// True when part of a TEXS sprite sheet (uv rects come from the animation).
    sprite: bool = false,

    pub fn deinit(self: *Texture) void {
        release(self.srv);
        release(self.dynamic_tex);
    }
};

/// A compiled WE material pass (VS+PS+layout+constant buffer).
pub const Pass = struct {
    vs: ?*win.c.ID3D11VertexShader = null,
    ps: ?*win.c.ID3D11PixelShader = null,
    layout: ?*win.c.ID3D11InputLayout = null,
    cbuffer: ?*win.c.ID3D11Buffer = null,
    uniform_meta: []shader.Uniform = &.{},
    cbuffer_size: u32 = 0,
    blend: BlendMode = .normal,
    cull: bool = false,
    /// Diagnostics for the compatibility report (translate + D3DCompile warnings).
    warnings: []const []const u8 = &.{},
    arena: std.heap.ArenaAllocator,
    failed: bool = false,

    pub fn deinit(self: *Pass) void {
        release(self.vs);
        release(self.ps);
        release(self.layout);
        release(self.cbuffer);
        self.arena.deinit();
    }
};

/// GPU resources that stay valid for the lifetime of a wallpaper.
pub const Resources = struct {
    textures: std.AutoHashMapUnmanaged(u32, *Texture) = .{},
    passes: std.AutoHashMapUnmanaged(u32, *Pass) = .{},

    pub fn deinit(self: *Resources, allocator: std.mem.Allocator) void {
        var tit = self.textures.valueIterator();
        while (tit.next()) |t| {
            t.*.deinit();
            allocator.destroy(t.*);
        }
        self.textures.deinit(allocator);
        var pit = self.passes.valueIterator();
        while (pit.next()) |p| {
            p.*.deinit();
            allocator.destroy(p.*);
        }
        self.passes.deinit(allocator);
    }
};

pub const Gpu = struct {
    allocator: std.mem.Allocator,
    device: *win.c.ID3D11Device,
    context: *win.c.ID3D11DeviceContext,
    vb: *win.c.ID3D11Buffer,
    sampler_linear: *win.c.ID3D11SamplerState,
    sampler_point: *win.c.ID3D11SamplerState,
    blend_states: [3]?*win.c.ID3D11BlendState = .{ null, null, null },
    raster_nocull: ?*win.c.ID3D11RasterizerState = null,
    raster_cull: ?*win.c.ID3D11RasterizerState = null,

    // Scene render target
    width: u32 = 0,
    height: u32 = 0,
    scene_tex: ?*win.c.ID3D11Texture2D = null,
    scene_rtv: ?*win.c.ID3D11RenderTargetView = null,
    scene_srv: ?*win.c.ID3D11ShaderResourceView = null,

    pub fn init(allocator: std.mem.Allocator, width: u32, height: u32) !Gpu {
        var factory: ?*win.c.IDXGIFactory2 = null;
        if (failed(com.c.fwp_dxgi_create_factory(@ptrCast(&factory))) or factory == null) return GpuError.DeviceLost;
        defer release(factory);

        var adapter: ?*win.c.IDXGIAdapter1 = null;
        _ = com.c.fwp_dxgi_factory_enum_adapters1(factory.?, 0, @ptrCast(&adapter));
        defer release(adapter);

        var device: ?*win.c.ID3D11Device = null;
        var context: ?*win.c.ID3D11DeviceContext = null;
        if (failed(com.c.fwp_d3d11_create_device(adapter, @ptrCast(&device), @ptrCast(&context))) or device == null or context == null) {
            return GpuError.DeviceLost;
        }

        var gpu = Gpu{
            .allocator = allocator,
            .device = device.?,
            .context = context.?,
            .vb = undefined,
            .sampler_linear = undefined,
            .sampler_point = undefined,
        };
        errdefer gpu.deinit();
        try gpu.createVertexBuffer();
        try gpu.createSamplers();
        try gpu.createStates();
        try gpu.resize(width, height);
        return gpu;
    }

    pub fn deinit(self: *Gpu) void {
        self.releaseScene();
        release(self.vb);
        release(self.sampler_linear);
        release(self.sampler_point);
        for (self.blend_states) |bs| release(bs);
        release(self.raster_nocull);
        release(self.raster_cull);
        release(self.context);
        release(self.device);
    }

    fn createVertexBuffer(self: *Gpu) !void {
        var desc = std.mem.zeroes(win.c.D3D11_BUFFER_DESC);
        desc.ByteWidth = @sizeOf(Vertex) * 6;
        desc.Usage = win.c.D3D11_USAGE_DYNAMIC;
        desc.BindFlags = win.c.D3D11_BIND_VERTEX_BUFFER;
        desc.CPUAccessFlags = win.c.D3D11_CPU_ACCESS_WRITE;
        try self.makeBuffer(&desc, null, @ptrCast(&self.vb));
    }

    fn makeBuffer(self: *Gpu, desc: *win.c.D3D11_BUFFER_DESC, initial: ?*const win.c.D3D11_SUBRESOURCE_DATA, out: *?*win.c.ID3D11Buffer) !void {
        const hr = com.c.fwp_d3d11_create_buffer(self.device, desc, if (initial) |i| i else null, @ptrCast(out));
        if (failed(hr)) return GpuError.ResourceFailed;
    }

    fn createSamplers(self: *Gpu) !void {
        var desc = std.mem.zeroes(win.c.D3D11_SAMPLER_DESC);
        desc.Filter = win.c.D3D11_FILTER_MIN_MAG_MIP_LINEAR;
        desc.AddressU = win.c.D3D11_TEXTURE_ADDRESS_CLAMP;
        desc.AddressV = win.c.D3D11_TEXTURE_ADDRESS_CLAMP;
        desc.AddressW = win.c.D3D11_TEXTURE_ADDRESS_CLAMP;
        desc.MaxLOD = win.c.D3D11_FLOAT32_MAX;
        desc.ComparisonFunc = win.c.D3D11_COMPARISON_NEVER;
        if (failed(com.c.fwp_d3d11_create_sampler_state(self.device, &desc, @ptrCast(&self.sampler_linear)))) return GpuError.ResourceFailed;
        desc.Filter = win.c.D3D11_FILTER_MIN_MAG_MIP_POINT;
        if (failed(com.c.fwp_d3d11_create_sampler_state(self.device, &desc, @ptrCast(&self.sampler_point)))) return GpuError.ResourceFailed;
    }

    fn createStates(self: *Gpu) !void {
        var bd = std.mem.zeroes(win.c.D3D11_BLEND_DESC);
        bd.RenderTarget[0].BlendEnable = 1;
        bd.RenderTarget[0].SrcBlend = win.c.D3D11_BLEND_SRC_ALPHA;
        bd.RenderTarget[0].DestBlend = win.c.D3D11_BLEND_INV_SRC_ALPHA;
        bd.RenderTarget[0].BlendOp = win.c.D3D11_BLEND_OP_ADD;
        bd.RenderTarget[0].SrcBlendAlpha = win.c.D3D11_BLEND_ONE;
        bd.RenderTarget[0].DestBlendAlpha = win.c.D3D11_BLEND_INV_SRC_ALPHA;
        bd.RenderTarget[0].BlendOpAlpha = win.c.D3D11_BLEND_OP_ADD;
        bd.RenderTarget[0].RenderTargetWriteMask = win.c.D3D11_COLOR_WRITE_ENABLE_ALL;

        if (failed(com.c.fwp_d3d11_create_blend_state(self.device, &bd, @ptrCast(&self.blend_states[0])))) return GpuError.ResourceFailed;
        // "translucent" in WE premultiplies; use PMA so glows don't fringe.
        bd.RenderTarget[0].SrcBlend = win.c.D3D11_BLEND_ONE;
        if (failed(com.c.fwp_d3d11_create_blend_state(self.device, &bd, @ptrCast(&self.blend_states[1])))) return GpuError.ResourceFailed;
        // additive
        bd.RenderTarget[0].SrcBlend = win.c.D3D11_BLEND_SRC_ALPHA;
        bd.RenderTarget[0].DestBlend = win.c.D3D11_BLEND_ONE;
        if (failed(com.c.fwp_d3d11_create_blend_state(self.device, &bd, @ptrCast(&self.blend_states[2])))) return GpuError.ResourceFailed;

        var rd = std.mem.zeroes(win.c.D3D11_RASTERIZER_DESC);
        rd.FillMode = win.c.D3D11_FILL_SOLID;
        rd.CullMode = win.c.D3D11_CULL_NONE;
        rd.DepthClipEnable = 1;
        if (failed(com.c.fwp_d3d11_create_rasterizer_state(self.device, &rd, @ptrCast(&self.raster_nocull)))) return GpuError.ResourceFailed;
        rd.CullMode = win.c.D3D11_CULL_BACK;
        if (failed(com.c.fwp_d3d11_create_rasterizer_state(self.device, &rd, @ptrCast(&self.raster_cull)))) return GpuError.ResourceFailed;
    }

    fn releaseScene(self: *Gpu) void {
        release(self.scene_srv);
        release(self.scene_rtv);
        release(self.scene_tex);
        self.scene_srv = null;
        self.scene_rtv = null;
        self.scene_tex = null;
    }

    pub fn resize(self: *Gpu, width: u32, height: u32) !void {
        if (width == 0 or height == 0) return;
        self.releaseScene();
        var desc = std.mem.zeroes(win.c.D3D11_TEXTURE2D_DESC);
        desc.Width = width;
        desc.Height = height;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = win.c.DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.Usage = win.c.D3D11_USAGE_DEFAULT;
        desc.BindFlags = win.c.D3D11_BIND_RENDER_TARGET | win.c.D3D11_BIND_SHADER_RESOURCE;
        var tex: ?*win.c.ID3D11Texture2D = null;
        if (failed(com.c.fwp_d3d11_create_texture2d(self.device, &desc, null, @ptrCast(&tex)))) return GpuError.ResourceFailed;
        if (failed(com.c.fwp_d3d11_create_render_target_view(self.device, @ptrCast(tex), null, @ptrCast(&self.scene_rtv)))) return GpuError.ResourceFailed;
        if (failed(com.c.fwp_d3d11_create_shader_resource_view(self.device, @ptrCast(tex), null, @ptrCast(&self.scene_srv)))) return GpuError.ResourceFailed;
        self.scene_tex = tex;
        self.width = width;
        self.height = height;
    }

    pub fn sceneTexture(self: *Gpu) ?*win.c.ID3D11Texture2D {
        return self.scene_tex;
    }

    pub fn sceneSize(self: *Gpu) struct { w: u32, h: u32 } {
        return .{ .w = self.width, .h = self.height };
    }

    // ------------------------------------------------------------------
    // Texture upload
    // ------------------------------------------------------------------

    /// Uploads tightly packed RGBA rows, swapping R/B on the CPU so the shader can
    /// sample RGBA textures through a BGRA-typed render target without a swizzle.
    pub fn createTextureFromRgba(self: *Gpu, width: u32, height: u32, rgba: []const u8, stride: u32) !*Texture {
        var desc = std.mem.zeroes(win.c.D3D11_TEXTURE2D_DESC);
        desc.Width = width;
        desc.Height = height;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = win.c.DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.Usage = win.c.D3D11_USAGE_IMMUTABLE;
        desc.BindFlags = win.c.D3D11_BIND_SHADER_RESOURCE;

        const tmp = try self.allocator.alloc(u8, @as(usize, width) * height * 4);
        defer self.allocator.free(tmp);
        var y: u32 = 0;
        while (y < height) : (y += 1) {
            const src_row = rgba[y * stride ..][0 .. width * 4];
            const dst_row = tmp[y * width * 4 ..][0 .. width * 4];
            var x: u32 = 0;
            while (x < width) : (x += 1) {
                dst_row[x * 4 + 0] = src_row[x * 4 + 2];
                dst_row[x * 4 + 1] = src_row[x * 4 + 1];
                dst_row[x * 4 + 2] = src_row[x * 4 + 0];
                dst_row[x * 4 + 3] = src_row[x * 4 + 3];
            }
        }
        var initial = std.mem.zeroes(win.c.D3D11_SUBRESOURCE_DATA);
        initial.pSysMem = tmp.ptr;
        initial.SysMemPitch = width * 4;

        var tex: ?*win.c.ID3D11Texture2D = null;
        if (failed(com.c.fwp_d3d11_create_texture2d(self.device, &desc, &initial, @ptrCast(&tex)))) return GpuError.ResourceFailed;
        defer release(tex);

        const t = try self.allocator.create(Texture);
        t.* = .{ .srv = undefined, .width = width, .height = height, .tex_width = width, .tex_height = height };
        if (failed(com.c.fwp_d3d11_create_shader_resource_view(self.device, @ptrCast(tex), null, @ptrCast(&t.srv)))) return GpuError.ResourceFailed;
        return t;
    }

    /// Uploads BC1/BC2/BC3/BC7 blocks directly (DXT stays compressed on the GPU).
    pub fn createTextureBlockCompressed(self: *Gpu, width: u32, height: u32, blocks: []const u8, format: win.c.DXGI_FORMAT) !*Texture {
        var desc = std.mem.zeroes(win.c.D3D11_TEXTURE2D_DESC);
        desc.Width = width;
        desc.Height = height;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = format;
        desc.SampleDesc.Count = 1;
        desc.Usage = win.c.D3D11_USAGE_IMMUTABLE;
        desc.BindFlags = win.c.D3D11_BIND_SHADER_RESOURCE;

        var initial = std.mem.zeroes(win.c.D3D11_SUBRESOURCE_DATA);
        initial.pSysMem = blocks.ptr;
        const bw = (width + 3) / 4;
        const block_bytes: u32 = if (format == win.c.DXGI_FORMAT_BC1_UNORM) 8 else 16;
        initial.SysMemPitch = bw * block_bytes;

        var tex: ?*win.c.ID3D11Texture2D = null;
        if (failed(com.c.fwp_d3d11_create_texture2d(self.device, &desc, &initial, @ptrCast(&tex)))) return GpuError.ResourceFailed;
        defer release(tex);
        const t = try self.allocator.create(Texture);
        t.* = .{ .srv = undefined, .width = width, .height = height, .tex_width = width, .tex_height = height };
        if (failed(com.c.fwp_d3d11_create_shader_resource_view(self.device, @ptrCast(tex), null, @ptrCast(&t.srv)))) return GpuError.ResourceFailed;
        return t;
    }

    /// Dynamic BGRA texture for video playback (updated every frame).
    pub fn createDynamicTexture(self: *Gpu, width: u32, height: u32) !*Texture {
        var desc = std.mem.zeroes(win.c.D3D11_TEXTURE2D_DESC);
        desc.Width = width;
        desc.Height = height;
        desc.MipLevels = 1;
        desc.ArraySize = 1;
        desc.Format = win.c.DXGI_FORMAT_B8G8R8A8_UNORM;
        desc.SampleDesc.Count = 1;
        desc.Usage = win.c.D3D11_USAGE_DEFAULT;
        desc.BindFlags = win.c.D3D11_BIND_SHADER_RESOURCE;
        var tex: ?*win.c.ID3D11Texture2D = null;
        if (failed(com.c.fwp_d3d11_create_texture2d(self.device, &desc, null, @ptrCast(&tex)))) return GpuError.ResourceFailed;
        const t = try self.allocator.create(Texture);
        t.* = .{ .srv = undefined, .width = width, .height = height, .tex_width = width, .tex_height = height };
        if (failed(com.c.fwp_d3d11_create_shader_resource_view(self.device, @ptrCast(tex), null, @ptrCast(&t.srv)))) return GpuError.ResourceFailed;
        t.dynamic_tex = tex;
        return t;
    }

    /// Uploads a decoded movie frame (RGB32/BGRA) every frame.
    pub fn updateDynamicTexture(self: *Gpu, tex: *Texture, pixels: []const u8, stride: u32) bool {
        const dyn_tex = tex.dynamic_tex orelse return false;
        const dst: *win.c.ID3D11Texture2D = @ptrCast(@alignCast(dyn_tex));
        var box = std.mem.zeroes(win.c.D3D11_BOX);
        box.left = 0;
        box.top = 0;
        box.front = 0;
        box.right = tex.width;
        box.bottom = tex.height;
        box.back = 1;
        com.c.fwp_d3d11_update_subresource(self.context, @ptrCast(dst), 0, &box, pixels.ptr, stride, 0);
        return true;
    }

    // ------------------------------------------------------------------
    // Shader compilation
    // ------------------------------------------------------------------

    pub fn createPass(self: *Gpu, vs_src: []const u8, ps_src: []const u8, combos: []const types.Combo, blend: BlendMode, cull: bool) !*Pass {
        const pass = try self.allocator.create(Pass);
        pass.* = .{ .arena = std.heap.ArenaAllocator.init(self.allocator), .blend = blend, .cull = cull };
        errdefer {
            pass.deinit();
            self.allocator.destroy(pass);
        }

        var combo_defs = std.ArrayList(shader.Combo).init(self.allocator);
        defer combo_defs.deinit();
        for (combos) |c| try combo_defs.append(.{ .name = c.name, .value = c.value });

        var vs = shader.translate(self.allocator, vs_src, .{ .stage = .vertex, .combos = combo_defs.items }) catch {
            pass.failed = true;
            return pass;
        };
        defer vs.deinit();
        var ps = shader.translate(self.allocator, ps_src, .{ .stage = .fragment, .combos = combo_defs.items }) catch {
            pass.failed = true;
            return pass;
        };
        defer ps.deinit();

        pass.cbuffer_size = @max(vs.cbuffer_size, ps.cbuffer_size);
        pass.uniform_meta = try pass.arena.allocator().dupe(shader.Uniform, if (vs.uniforms.len >= ps.uniforms.len) vs.uniforms else ps.uniforms);

        const vs_code = (try self.compileToBytecode(vs.hlsl, "vs_5_0")) orelse {
            pass.failed = true;
            return pass;
        };
        defer self.allocator.free(vs_code);
        const ps_code = (try self.compileToBytecode(ps.hlsl, "ps_5_0")) orelse {
            pass.failed = true;
            return pass;
        };
        defer self.allocator.free(ps_code);

        if (failed(com.c.fwp_d3d11_create_vertex_shader(self.device, vs_code.ptr, vs_code.len, @ptrCast(&pass.vs))) or
            failed(com.c.fwp_d3d11_create_pixel_shader(self.device, ps_code.ptr, ps_code.len, @ptrCast(&pass.ps))))
        {
            pass.failed = true;
            return pass;
        }

        var elems = [_]win.c.D3D11_INPUT_ELEMENT_DESC{
            .{ .SemanticName = "POSITION", .SemanticIndex = 0, .Format = win.c.DXGI_FORMAT_R32G32B32_FLOAT, .InputSlot = 0, .AlignedByteOffset = 0, .InputSlotClass = win.c.D3D11_INPUT_PER_VERTEX_DATA, .InstanceDataStepRate = 0 },
            .{ .SemanticName = "TEXCOORD", .SemanticIndex = 0, .Format = win.c.DXGI_FORMAT_R32G32_FLOAT, .InputSlot = 0, .AlignedByteOffset = 12, .InputSlotClass = win.c.D3D11_INPUT_PER_VERTEX_DATA, .InstanceDataStepRate = 0 },
        };
        if (failed(com.c.fwp_d3d11_create_input_layout(self.device, &elems, 2, vs_code.ptr, vs_code.len, @ptrCast(&pass.layout)))) {
            pass.failed = true;
            return pass;
        }

        if (pass.cbuffer_size > 0) {
            var desc = std.mem.zeroes(win.c.D3D11_BUFFER_DESC);
            desc.ByteWidth = std.mem.alignForward(u32, pass.cbuffer_size, 16);
            desc.Usage = win.c.D3D11_USAGE_DYNAMIC;
            desc.BindFlags = win.c.D3D11_BIND_CONSTANT_BUFFER;
            desc.CPUAccessFlags = win.c.D3D11_CPU_ACCESS_WRITE;
            if (failed(com.c.fwp_d3d11_create_buffer(self.device, &desc, null, @ptrCast(&pass.cbuffer)))) {
                pass.failed = true;
                return pass;
            }
        }
        return pass;
    }

    fn compileToBytecode(self: *Gpu, src: []const u8, target: [:0]const u8) !?[]u8 {
        // D3DCompile only reads the source during the call, so a temporary
        // NUL-terminated copy is enough.
        const src_z = try self.allocator.dupeZ(u8, src);
        defer self.allocator.free(src_z);
        var errors: ?*win.c.ID3D10Blob = null;
        var blob: ?*win.c.ID3D10Blob = null;
        const hr = com.c.fwp_d3d_compile(src_z.ptr, src_z.len, "fwp", null, null, "main", target.ptr, 0, 0, @ptrCast(&blob), @ptrCast(&errors));
        if (errors) |e| {
            var buf: [1024]u8 = undefined;
            com.c.fwp_d3d_blob_error_text(e, &buf, buf.len);
            std.log.warn("shader {s}: {s}", .{ target, std.mem.sliceTo(&buf, 0) });
            release(e);
        }
        if (failed(hr) or blob == null) return null;
        const b = blob.?;
        var data: ?*const anyopaque = null;
        var size: usize = 0;
        com.c.fwp_d3d_blob_bytes(b, @ptrCast(&data), &size);
        if (data == null or size == 0) {
            release(b);
            return null;
        }
        const out = try self.allocator.alloc(u8, size);
        @memcpy(out, @as([*]const u8, @ptrCast(data.?))[0..size]);
        release(b);
        return out;
    }

    // ------------------------------------------------------------------
    // Frame rendering
    // ------------------------------------------------------------------

    pub const Frame = struct {
        time: f32 = 0,
        /// Normalized mouse position in [0,1] on the desktop.
        mouse: [2]f32 = .{ 0.5, 0.5 },
        /// Parallax offset in scene units (already smoothed by the caller).
        parallax: [2]f32 = .{ 0, 0 },
    };

    pub fn beginFrame(self: *Gpu, scene: *types.Scene) void {
        const c = scene.clear_color;
        const clear = [_]f32{ c.x, c.y, c.z, 1 };
        com.c.fwp_d3d11_set_rtv(self.context, self.scene_rtv, null);
        com.c.fwp_d3d11_clear_rtv(self.context, self.scene_rtv, &clear);
        com.c.fwp_d3d11_set_viewport(self.context, @floatFromInt(self.width), @floatFromInt(self.height));
        com.c.fwp_d3d11_rs_set_state(self.context, self.raster_nocull);
    }

    pub fn endFrame(self: *Gpu) void {
        com.c.fwp_d3d11_flush(self.context);
    }

    /// Renders every visible image object of the scene. Effects that failed to compile
    /// are skipped per-object (the base image still draws).
    pub fn renderScene(self: *Gpu, scene: *types.Scene, frame: Frame) void {
        self.beginFrame(scene);

        const scene_w = if (scene.ortho.width > 0) scene.ortho.width else 1920;
        const scene_h = if (scene.ortho.height > 0) scene.ortho.height else 1080;
        const vw: f32 = @floatFromInt(self.width);
        const vh: f32 = @floatFromInt(self.height);
        // Cover-fit: scale the ortho box so the shorter axis fills the screen.
        const fit = value.coverScale(vw, vh, scene_w, scene_h);
        const k = fit.w / scene_w;

        var proj = math.Mat4.ortho(-scene_w / 2, scene_w / 2, -scene_h / 2, scene_h / 2, -1, 1000);
        proj.m[0] *= k;
        proj.m[5] *= k;

        for (scene.objects) |obj| {
            const img = obj.image orelse continue;
            self.renderObject(scene, obj, img, proj, scene_w, scene_h, frame) catch {};
        }
        self.endFrame();
    }

    fn renderObject(
        self: *Gpu,
        scene: *types.Scene,
        obj: *types.Object,
        img: *types.ImageObject,
        mvp: math.Mat4,
        scene_w: f32,
        scene_h: f32,
        frame: Frame,
    ) !void {
        if (!scene.resolveBool(obj.visible, true)) return;
        if (img.model.kind == .solid) return; // colour layers are baked into the clear

        const origin = scene.resolveVec3(obj.origin, .{});
        const obj_scale = scene.resolveVec3(obj.group_scale, .{ .x = 1, .y = 1, .z = 1 });
        const obj_angles = scene.resolveVec3(obj.group_angles, .{});
        const alpha = scene.resolveFloat(obj_scale_alpha_or(img), 1);
        if (alpha <= 0.001) return;

        const color = scene.resolveColor(img.color, .{ .x = 1, .y = 1, .z = 1, .w = 1 });
        const brightness = scene.resolveFloat(img.brightness, 1);
        const size = scene.resolveVec2(img.size, .{ .x = 0, .y = 0 });
        const img_scale = scene.resolveVec3(img.scale, .{ .x = 1, .y = 1, .z = 1 });
        const img_angles = scene.resolveVec3(img.angles, .{});
        const depth = scene.resolveFloat(img.parallax_depth, 0);
        _ = depth;

        const scale = value.Vec3{
            .x = img_scale.x * obj_scale.x,
            .y = img_scale.y * obj_scale.y,
            .z = img_scale.z * obj_scale.z,
        };
        // TODO(rotation): Quad.compute has no rotation yet; WE rotates around the
        // object origin. Until then angles are ignored rather than misplaced.
        _ = img_angles;
        _ = obj_angles;

        // Sprite animation frame (TEXS sheets).
        const base_key = img.model.material.passes[0].key;
        const sprite_uv: [4]f32 = if (scene.gpu.animations.get(base_key)) |anim| animRect(anim, frame.time) else .{ 0, 0, 1, 1 };

        // Texture size fallback for models without an authored size.
        var tex_w: f32 = 0;
        var tex_h: f32 = 0;
        if (self.textureFor(scene, base_key)) |t| {
            tex_w = @floatFromInt(t.width);
            tex_h = @floatFromInt(t.height);
        }

        const quad = types.Quad.compute(
            origin,
            size,
            scale,
            scene_w,
            scene_h,
            @floatFromInt(self.width),
            @floatFromInt(self.height),
            &img.model,
            tex_w,
            tex_h,
            img.alignment_h,
            img.alignment_v,
        );

        try self.renderWithEffects(scene, img, obj, origin, scale, quad, sprite_uv, color, alpha, brightness, frame, mvp, scene_w, scene_h);
    }

    fn obj_scale_alpha_or(img: *types.ImageObject) types.Binding {
        return img.alpha;
    }

    /// Simplified WE effect chain: the object plus its visible effects are drawn as a
    /// stack of quads, each effect's material pass reading the previous result through
    /// `_rt_` binds. FBO-precise chains need the full pass graph; the stack covers the
    /// common "tint/blur/gradient" effects and never fails hard.
    fn renderWithEffects(
        self: *Gpu,
        scene: *types.Scene,
        img: *types.ImageObject,
        obj: *types.Object,
        origin: value.Vec3,
        scale: value.Vec3,
        uv: types.Quad,
        sprite_uv: [4]f32,
        color: value.Vec4,
        alpha: f32,
        brightness: f32,
        frame: Frame,
        mvp: math.Mat4,
        scene_w: f32,
        scene_h: f32,
    ) !void {
        _ = scale;
        _ = scene_w;
        _ = scene_h;
        _ = obj;
        for (img.model.material.passes) |base_pass| {
            const base_tex = self.textureFor(scene, base_pass.key) orelse continue;
            const base_gpu = self.passFor(scene, base_pass.key) orelse continue;
            self.drawFromQuad(base_gpu, base_tex, &uv, sprite_uv, mvp, color, alpha, brightness, scene, frame, origin);
        }

        for (img.effects) |eff| {
            if (!scene.resolveBool(eff.visible, true)) continue;
            for (eff.effect.passes) |ep| {
                const mat = ep.material orelse continue;
                for (mat.passes) |ep_pass| {
                    // effect materials usually sample the scene FBO; reuse the base texture
                    const key = if (ep_pass.key != 0) ep_pass.key else img.model.material.passes[0].key;
                    const tex = self.textureFor(scene, key) orelse continue;
                    const gpu_pass = self.passFor(scene, key) orelse continue;
                    self.drawFromQuad(gpu_pass, tex, &uv, sprite_uv, mvp, color, alpha, brightness, scene, frame, origin);
                }
            }
        }
    }

    fn textureFor(self: *Gpu, scene: *types.Scene, key: u32) ?*Texture {
        _ = self;
        const raw = scene.gpu.textures.get(key) orelse return null;
        return @ptrCast(@alignCast(raw));
    }

    fn passFor(self: *Gpu, scene: *types.Scene, key: u32) ?*Pass {
        _ = self;
        const raw = scene.gpu.passes.get(key) orelse return null;
        const pass: *Pass = @ptrCast(@alignCast(raw));
        if (pass.failed) return null;
        return pass;
    }

    // ------------------------------------------------------------------
    // Scene preparation: decode textures, compile shaders, build effects
    // ------------------------------------------------------------------

    pub const PrepareStats = struct {
        textures_loaded: usize = 0,
        textures_failed: usize = 0,
        passes_compiled: usize = 0,
        passes_failed: usize = 0,
    };

    pub fn prepareScene(self: *Gpu, scene: *types.Scene) PrepareStats {
        var stats = PrepareStats{};
        const a = scene.arena.allocator();

        // 1. Textures referenced by materials (plus the project preview).
        for (scene.texture_paths.items) |path| {
            const key = parse.fnv(path);
            if (scene.gpu.textures.contains(key)) continue;
            const tex = self.loadWeTexture(scene, path) orelse {
                stats.textures_failed += 1;
                continue;
            };
            scene.gpu.textures.put(a, key, @ptrCast(tex)) catch continue;
            stats.textures_loaded += 1;
        }

        // 2. Shader programs, one per material pass.
        for (scene.shaders.items) |pass| {
            const shader_base = pass.shader;
            const vs_src = scene.vfs.readShader(shader_base, .vertex) orelse {
                stats.passes_failed += 1;
                continue;
            };
            const ps_src = scene.vfs.readShader(shader_base, .fragment) orelse {
                stats.passes_failed += 1;
                continue;
            };
            const blend: BlendMode = switch (pass.blending) {
                .normal => .normal,
                .translucent => .translucent,
                .additive => .additive,
            };
            const gpu_pass = self.createPass(vs_src, ps_src, pass.combos, blend, pass.cull) catch {
                stats.passes_failed += 1;
                continue;
            };
            if (gpu_pass.failed) {
                stats.passes_failed += 1;
                gpu_pass.deinit();
                self.allocator.destroy(gpu_pass);
                continue;
            }
            scene.gpu.passes.put(a, pass.key, @ptrCast(gpu_pass)) catch continue;
            stats.passes_compiled += 1;
        }
        return stats;
    }

    /// Loads a WE texture from the vfs (pkg or disk), decodes mip 0 into a GPU texture.
    pub fn loadWeTexture(self: *Gpu, scene: *types.Scene, path: []const u8) ?*Texture {
        const a = scene.arena.allocator();

        const with_ext = std.fmt.allocPrint(a, "{s}.tex", .{path}) catch null;
        const candidates = [_][]const u8{ path, with_ext orelse path };
        var data: ?[]const u8 = null;
        for (candidates) |c| {
            data = scene.vfs.read(c);
            if (data != null) break;
        }
        const bytes = data orelse return null;

        var parsed = texmod.parse(self.allocator, bytes) catch return null;
        defer parsed.deinit();
        const mip = parsed.firstMip() orelse return null;

        const tex = self.uploadMipToTexture(parsed.format, mip) catch return null;
        if (parsed.frames.len > 0 and parsed.isSpriteSheet()) {
            const frames = parsed.frames;
            const sheet_w: f32 = @floatFromInt(mip.width);
            const sheet_h: f32 = @floatFromInt(mip.height);
            var list = std.ArrayList(types.AnimFrame).init(a);
            var total: f32 = 0;
            const fw = if (frames[0].width2 > 0) frames[0].width2 else frames[0].width1;
            const fh = if (frames[0].height2 > 0) frames[0].height2 else frames[0].height1;
            tex.width = @intFromFloat(@max(fw, 1));
            tex.height = @intFromFloat(@max(fh, 1));
            tex.sprite = true;
            var i: usize = 0;
            while (i < frames.len) : (i += 1) {
                const f = frames[i];
                const w = if (f.width2 > 0) f.width2 else f.width1;
                const h = if (f.height2 > 0) f.height2 else f.height1;
                if (w <= 0 or h <= 0) continue;
                list.append(.{
                    .u0 = f.x / sheet_w,
                    .v0 = f.y / sheet_h,
                    .u1 = (f.x + w) / sheet_w,
                    .v1 = (f.y + h) / sheet_h,
                    .frametime = @max(f.frametime, 0.001),
                }) catch break;
                total += @max(f.frametime, 0.001);
            }
            if (list.items.len > 0) {
                scene.gpu.animations.put(a, parse.fnv(path), .{
                    .frames = list.toOwnedSlice() catch &.{},
                    .total_time = total,
                    .texture_path = path,
                }) catch {};
            }
        }
        return tex;
    }

    fn uploadMipToTexture(self: *Gpu, format: texmod.Format, mip: *const texmod.Mipmap) !*Texture {
        switch (format) {
            .dxt1 => return self.createTextureBlockCompressed(mip.width, mip.height, mip.data, win.c.DXGI_FORMAT_BC1_UNORM),
            .dxt3 => return self.createTextureBlockCompressed(mip.width, mip.height, mip.data, win.c.DXGI_FORMAT_BC2_UNORM),
            .dxt5 => return self.createTextureBlockCompressed(mip.width, mip.height, mip.data, win.c.DXGI_FORMAT_BC3_UNORM),
            .bc7 => return self.createTextureBlockCompressed(mip.width, mip.height, mip.data, win.c.DXGI_FORMAT_BC7_UNORM),
            .argb8888 => return self.createTextureFromRgba(mip.width, mip.height, mip.data, mip.width * 4),
            .rgb888 => {
                const a = self.allocator;
                const rgba = try a.alloc(u8, @as(usize, mip.width) * mip.height * 4);
                defer a.free(rgba);
                var i: usize = 0;
                while (i < @as(usize, mip.width) * mip.height) : (i += 1) {
                    rgba[i * 4 + 0] = mip.data[i * 3 + 0];
                    rgba[i * 4 + 1] = mip.data[i * 3 + 1];
                    rgba[i * 4 + 2] = mip.data[i * 3 + 2];
                    rgba[i * 4 + 3] = 255;
                }
                return self.createTextureFromRgba(mip.width, mip.height, rgba, mip.width * 4);
            },
            .r8 => {
                const a = self.allocator;
                const rgba = try a.alloc(u8, @as(usize, mip.width) * mip.height * 4);
                defer a.free(rgba);
                var i: usize = 0;
                while (i < @as(usize, mip.width) * mip.height) : (i += 1) {
                    const v = mip.data[i];
                    rgba[i * 4 + 0] = v;
                    rgba[i * 4 + 1] = v;
                    rgba[i * 4 + 2] = v;
                    rgba[i * 4 + 3] = 255;
                }
                return self.createTextureFromRgba(mip.width, mip.height, rgba, mip.width * 4);
            },
            else => return GpuError.ResourceFailed,
        }
    }

    fn drawFromQuad(
        self: *Gpu,
        pass: *Pass,
        tex: *Texture,
        quad: *const types.Quad,
        sprite_uv: [4]f32,
        mvp: math.Mat4,
        color: value.Vec4,
        alpha: f32,
        brightness: f32,
        scene: *types.Scene,
        frame: Frame,
        origin: value.Vec3,
    ) void {
        var verts: [6]Vertex = undefined;
        for (0..6) |i| {
            const v = quad.vertex(@intCast(i));
            const p = mvp.transformPoint2(.{ v[0], v[1] });
            verts[i] = .{
                .pos = .{ p[0], p[1], 0 },
                .uv = .{
                    sprite_uv[0] + v[3] * (sprite_uv[2] - sprite_uv[0]),
                    sprite_uv[1] + v[4] * (sprite_uv[3] - sprite_uv[1]),
                },
            };
        }
        self.drawQuad(pass, tex, &verts, color, alpha, brightness, scene, frame, origin);
    }

    /// Binds one pass and draws the six vertices already transformed by `mvp`.
    fn drawQuad(
        self: *Gpu,
        pass: *Pass,
        tex: *Texture,
        verts: *const [6]Vertex,
        color: value.Vec4,
        alpha: f32,
        brightness: f32,
        scene: *types.Scene,
        frame: Frame,
        origin: value.Vec3,
    ) void {
        const cb = pass.cbuffer orelse return;
        const vs = pass.vs orelse return;
        const ps = pass.ps orelse return;

        // Geometry first: dynamic vertex buffer with write-discard.
        var mapped = std.mem.zeroes(win.c.D3D11_MAPPED_SUBRESOURCE);
        if (failed(com.c.fwp_d3d11_map(self.context, @ptrCast(self.vb), 0, win.c.D3D11_MAP_WRITE_DISCARD, 0, &mapped))) return;
        @memcpy(@as([*]u8, @ptrCast(mapped.pData))[0..@sizeOf([6]Vertex)], std.mem.asBytes(verts));
        com.c.fwp_d3d11_unmap(self.context, @ptrCast(self.vb), 0);

        // Constants: map the pass' own dynamic cbuffer and fill the declared slots.
        if (pass.cbuffer_size > 0) {
            if (failed(com.c.fwp_d3d11_map(self.context, @ptrCast(cb), 0, win.c.D3D11_MAP_WRITE_DISCARD, 0, &mapped))) return;
            const bytes: [*]u8 = @ptrCast(mapped.pData);
            @memset(bytes[0..pass.cbuffer_size], 0);
            self.fillUniforms(pass, bytes, pass.cbuffer_size, tex, color, alpha, brightness, scene, frame, origin);
            com.c.fwp_d3d11_unmap(self.context, @ptrCast(cb), 0);
        }

        var stride: u32 = @sizeOf(Vertex);
        var offset: u32 = 0;
        var vb: [1]?*win.c.ID3D11Buffer = .{self.vb};
        com.c.fwp_d3d11_ia_set_vertex_buffers(self.context, 1, @ptrCast(&vb), &stride, &offset);
        com.c.fwp_d3d11_ia_set_topology(self.context, win.c.D3D11_PRIMITIVE_TOPOLOGY_TRIANGLELIST);
        if (pass.layout) |layout| com.c.fwp_d3d11_set_input_layout(self.context, layout);
        com.c.fwp_d3d11_set_vs(self.context, vs);
        com.c.fwp_d3d11_set_ps(self.context, ps);

        const blend_idx: usize = @intFromEnum(pass.blend);
        if (self.blend_states[blend_idx]) |bs| {
            const factor = [_]f32{ 0, 0, 0, 0 };
            com.c.fwp_d3d11_om_set_blend_state(self.context, bs, &factor, 0xFFFFFFFF, 1);
        }
        com.c.fwp_d3d11_rs_set_state(self.context, if (pass.cull) self.raster_cull else self.raster_nocull);

        if (pass.cbuffer_size > 0) {
            var cbs: [1]?*win.c.ID3D11Buffer = .{cb};
            com.c.fwp_d3d11_vs_set_constant_buffers(self.context, 0, 1, @ptrCast(&cbs));
            com.c.fwp_d3d11_ps_set_constant_buffers(self.context, 0, 1, @ptrCast(&cbs));
        }

        var srv: [1]?*win.c.ID3D11ShaderResourceView = .{tex.srv};
        com.c.fwp_d3d11_ps_set_shader_resources(self.context, 0, 1, @ptrCast(&srv));
        var smp: [1]?*win.c.ID3D11SamplerState = .{self.sampler_linear};
        com.c.fwp_d3d11_ps_set_samplers(self.context, 0, 1, @ptrCast(&smp));

        com.c.fwp_d3d11_draw(self.context, 6, 0);
    }

    fn fillUniforms(
        self: *Gpu,
        pass: *Pass,
        bytes: [*]u8,
        total: u32,
        tex: *Texture,
        color: value.Vec4,
        alpha: f32,
        brightness: f32,
        scene: *types.Scene,
        frame: Frame,
        origin: value.Vec3,
    ) void {
        _ = total;
        const vw: f32 = @floatFromInt(self.width);
        const vh: f32 = @floatFromInt(self.height);
        for (pass.uniform_meta) |u| {
            const name = u.name;
            const off = u.offset;
            if (eql(name, "g_Time") or eql(name, "g_Daytime")) {
                writeF32(bytes, off, frame.time);
            } else if (eql(name, "g_Color") or eql(name, "g_CompositeColor") or eql(name, "g_TintColor")) {
                writeVec4(bytes, off, color.x, color.y, color.z, color.w * alpha);
            } else if (eql(name, "g_Alpha") or eql(name, "g_UserAlpha")) {
                writeF32(bytes, off, alpha);
            } else if (eql(name, "g_Brightness")) {
                writeF32(bytes, off, brightness);
            } else if (std.mem.startsWith(u8, name, "g_Texture") and std.mem.endsWith(u8, name, "Resolution")) {
                if (texSlot(name)) |slot| {
                    if (slot == 0) writeVec2(bytes, off, @floatFromInt(tex.width), @floatFromInt(tex.height));
                }
            } else if (eql(name, "g_TextureReductionScale")) {
                writeF32(bytes, off, 1);
            } else if (eql(name, "g_PointerPosition")) {
                writeVec2(bytes, off, frame.mouse[0] * vw, frame.mouse[1] * vh);
            } else if (eql(name, "g_PointerPositionLast")) {
                writeVec2(bytes, off, frame.mouse[0] * vw, frame.mouse[1] * vh);
            } else if (eql(name, "g_TexelSize")) {
                writeVec2(bytes, off, 1.0 / vw, 1.0 / vh);
            } else if (eql(name, "g_TexelSizeHalf")) {
                writeVec2(bytes, off, 0.5 / vw, 0.5 / vh);
            } else if (eql(name, "g_LightAmbientColor")) {
                writeVec3(bytes, off, scene.ambient.x, scene.ambient.y, scene.ambient.z);
            } else if (eql(name, "g_LightSkylightColor")) {
                writeVec3(bytes, off, scene.skylight.x, scene.skylight.y, scene.skylight.z);
            } else if (std.mem.startsWith(u8, name, "g_AudioSpectrum")) {
                // silent spectrum (no loopback capture in this pass)
                const cnt: u32 = u.count;
                var i: u32 = 0;
                while (i < cnt) : (i += 1) writeF32(bytes, off + i * 4, 0);
            } else if (eql(name, "g_Position") or eql(name, "g_ObjectPosition")) {
                writeVec3(bytes, off, origin.x, origin.y, origin.z);
            } else if (u.kind == .float) {
                writeF32(bytes, off, 0);
            } else if (u.kind == .vec4) {
                writeVec4(bytes, off, 0, 0, 0, 0);
            }
        }
    }
};

fn texSlot(name: []const u8) ?u8 {
    // g_Texture0Resolution
    const prefix = "g_Texture";
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    if (name.len < prefix.len + 1) return null;
    const ch = name[prefix.len];
    if (ch < '0' or ch > '7') return null;
    return ch - '0';
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn writeF32(bytes: [*]u8, off: u32, v: f32) void {
    @memcpy(bytes[off..][0..4], std.mem.asBytes(&v));
}

fn writeVec2(bytes: [*]u8, off: u32, x: f32, y: f32) void {
    writeF32(bytes, off, x);
    writeF32(bytes, off + 4, y);
}

fn writeVec3(bytes: [*]u8, off: u32, x: f32, y: f32, z: f32) void {
    writeF32(bytes, off, x);
    writeF32(bytes, off + 4, y);
    writeF32(bytes, off + 8, z);
}

fn writeVec4(bytes: [*]u8, off: u32, x: f32, y: f32, z: f32, w: f32) void {
    writeF32(bytes, off, x);
    writeF32(bytes, off + 4, y);
    writeF32(bytes, off + 8, z);
    writeF32(bytes, off + 12, w);
}

/// UV rect of the sprite frame active at `time` (loops on total_time).
fn animRect(anim: types.Animation, time: f32) [4]f32 {
    if (anim.frames.len == 0 or anim.total_time <= 0) return .{ 0, 0, 1, 1 };
    var t = @mod(time, anim.total_time);
    for (anim.frames) |f| {
        if (t < f.frametime) return .{ f.u0, f.v0, f.u1, f.v1 };
        t -= f.frametime;
    }
    const last = anim.frames[anim.frames.len - 1];
    return .{ last.u0, last.v0, last.u1, last.v1 };
}
