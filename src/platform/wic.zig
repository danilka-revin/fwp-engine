//! Minimal WIC (Windows Imaging Component) decode to BGRA for previews/covers.
const std = @import("std");
const d3 = @import("../gfx/d3d11.zig");

const com = struct {
    const c = @cImport({
        @cDefine("WIN32_LEAN_AND_MEAN", "1");
        @cInclude("windows.h");
        @cInclude("wincodec.h");
    });
};

pub const Image = struct {
    width: u32,
    height: u32,
    /// BGRA, top-down, `width*4` stride, owned by the caller allocator.
    bgra: []u8,
};

/// Decodes a file (jpg/png/...) into BGRA, downscaling the longest side to
/// `max_dim` while decoding. Caller frees `bgra`.
pub fn loadFile(allocator: std.mem.Allocator, path: []const u8, max_dim: u32) !Image {
    var wpath: [std.fs.max_path_bytes]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(&wpath, path) catch return error.PathTooLong;
    wpath[n] = 0;

    var pixels: ?[*]u8 = null;
    var width: u32 = 0;
    var height: u32 = 0;
    var stride: u32 = 0;
    if (d3.failed(d3.com.c.fwp_wic_load_bgra(&wpath, max_dim, @ptrCast(&pixels), &width, &height, &stride)) or pixels == null) {
        return error.DecodeFailed;
    }
    defer d3.com.c.CoTaskMemFree(pixels);
    if (width == 0 or height == 0 or stride < width * 4) return error.DecodeFailed;

    const bytes = try allocator.alloc(u8, @as(usize, width) * height * 4);
    errdefer allocator.free(bytes);
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        const src_row = pixels.?[y * stride ..][0 .. width * 4];
        @memcpy(bytes[y * width * 4 ..][0 .. width * 4], src_row);
    }
    return .{ .width = width, .height = height, .bgra = bytes };
}

/// Box-filter downscale to an exact size (for preview cards).
pub fn resizeBgra(allocator: std.mem.Allocator, src: Image, w: u32, h: u32) !Image {
    const out = try allocator.alloc(u8, @as(usize, w) * h * 4);
    errdefer allocator.free(out);
    const sx = @as(f32, @floatFromInt(src.width)) / @as(f32, @floatFromInt(w));
    const sy = @as(f32, @floatFromInt(src.height)) / @as(f32, @floatFromInt(h));
    var y: u32 = 0;
    while (y < h) : (y += 1) {
        const sy0: u32 = @intFromFloat(@as(f32, @floatFromInt(y)) * sy);
        const sy1: u32 = @max(sy0 + 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(y + 1)) * sy)));
        var x: u32 = 0;
        while (x < w) : (x += 1) {
            const sx0: u32 = @intFromFloat(@as(f32, @floatFromInt(x)) * sx);
            const sx1: u32 = @max(sx0 + 1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(x + 1)) * sx)));
            var acc: [4]u32 = .{ 0, 0, 0, 0 };
            var count: u32 = 0;
            var yy = sy0;
            while (yy < @min(sy1, src.height)) : (yy += 1) {
                var xx = sx0;
                while (xx < @min(sx1, src.width)) : (xx += 1) {
                    const i = (@as(usize, yy) * src.width + xx) * 4;
                    acc[0] += src.bgra[i];
                    acc[1] += src.bgra[i + 1];
                    acc[2] += src.bgra[i + 2];
                    acc[3] += src.bgra[i + 3];
                    count += 1;
                }
            }
            const o = (@as(usize, y) * w + x) * 4;
            if (count == 0) count = 1;
            out[o] = @intCast(acc[0] / count);
            out[o + 1] = @intCast(acc[1] / count);
            out[o + 2] = @intCast(acc[2] / count);
            out[o + 3] = @intCast(acc[3] / count);
        }
    }
    return .{ .width = w, .height = h, .bgra = out };
}
