//! Wallpaper Engine `.tex` texture container.
//!
//! Layout:
//!   "TEXV0005"                 9 bytes
//!   "TEXI0001"                 9 bytes
//!   format            u32      (0 ARGB8888, 1 RGB888, 2 RGB565, 3 DXT5, 4 DXT3, 5 DXT1,
//!                               6 RG88, 7 R8, 8 RG1616f, 9 R16f, 12 BC7, 13 RGBa1010102,
//!                               14 RGBA16161616f, 15 RGB161616f)
//!   flags             u32      (1 no interpolation, 2 clamp uv, 4 sprite sheet)
//!   textureWidth      u32
//!   textureHeight     u32
//!   width             u32
//!   height            u32
//!   unknown           u32      (skipped)
//!   container magic   9 bytes  "TEXB0001" | "TEXB0002" | "TEXB0003" | "TEXB0004"
//!   imageCount        u32
//!   [TEXB0003/4] freeImageFormat u32, [TEXB0004] isVideoMp4 u32
//!   for each image:
//!       mipmapCount   u32
//!       for each mipmap:
//!           [TEXB0002/3/4, and not video/whatever]     skip u32 guess
//!           width  u32
//!           height u32
//!           [TEXB0002/3/4] compression u32, uncompressedSize i32
//!           compressedSize i32 (== raw size when compression == 0)
//!           payload
//!   if animated (imageCount > 1 or sprite sheet):
//!       "TEXS0001|2|3" 9 bytes, frameCount u32, [TEXS0003] gifW u32 gifH u32, frames
//!
//! Compression: 0 = raw, 1 = LZ4 block (independent, no frame header).
const std = @import("std");
const reader = @import("../core/reader.zig");
const Reader = reader.Reader;

pub const Format = enum(u32) {
    argb8888 = 0,
    rgb888 = 1,
    rgb565 = 2,
    dxt5 = 3,
    dxt3 = 4,
    dxt1 = 5,
    rg88 = 6,
    r8 = 7,
    rg1616f = 8,
    r16f = 9,
    bc7 = 12,
    rgba1010102 = 13,
    rgba16161616f = 14,
    rgb161616f = 15,
    unknown = 0xFFFFFFFF,

    pub fn fromInt(v: u32) Format {
        return switch (v) {
            0 => .argb8888,
            1 => .rgb888,
            2 => .rgb565,
            3 => .dxt5,
            4 => .dxt3,
            5 => .dxt1,
            6 => .rg88,
            7 => .r8,
            8 => .rg1616f,
            9 => .r16f,
            12 => .bc7,
            13 => .rgba1010102,
            14 => .rgba16161616f,
            15 => .rgb161616f,
            else => .unknown,
        };
    }

    /// Bytes per 4x4 block (block compressed) or 0 for uncompressed formats.
    pub fn blockBytes(self: Format) u32 {
        return switch (self) {
            .dxt1 => 8,
            .dxt3, .dxt5, .bc7 => 16,
            else => 0,
        };
    }

    pub fn bytesPerPixel(self: Format) f32 {
        return switch (self) {
            .argb8888 => 4,
            .rgb888 => 3,
            .rgb565, .rg88, .rgba1010102 => 2,
            .r8 => 1,
            .rg1616f => 4,
            .r16f => 2,
            .rgba16161616f => 8,
            .rgb161616f => 6,
            else => 0,
        };
    }

    pub fn pixelBytes(self: Format, w: u32, h: u32) u32 {
        const bb = self.blockBytes();
        if (bb != 0) {
            const bx = (w + 3) / 4;
            const by = (h + 3) / 4;
            return bx * by * bb;
        }
        return @intFromFloat(self.bytesPerPixel() * @as(f32, @floatFromInt(w * h)));
    }
};

pub const Compression = enum(u32) { raw = 0, lz4 = 1, _ };

pub const Mipmap = struct {
    width: u32,
    height: u32,
    compression: Compression,
    /// Decompressed (or raw) pixel data. Owned by the arena of the Texture.
    data: []const u8,
};

pub const Frame = struct {
    frame_number: u32 = 0,
    frametime: f32 = 0,
    x: f32 = 0,
    y: f32 = 0,
    width1: f32 = 0,
    width2: f32 = 0,
    height1: f32 = 0,
    height2: f32 = 0,
};

pub const Texture = struct {
    format: Format,
    flags: u32,
    texture_width: u32,
    texture_height: u32,
    width: u32,
    height: u32,
    container_version: u8,
    free_image_format: i32 = -1,
    is_video_mp4: bool = false,
    /// All mipmap chains (image count is normally 1; >1 for sprite sheets / MP4 textures).
    images: []const []Mipmap,
    frames: []const Frame,
    gif_width: u32 = 0,
    gif_height: u32 = 0,
    total_duration: f32 = 0,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Texture) void {
        self.arena.deinit();
    }

    pub fn isAnimated(self: *const Texture) bool {
        return self.frames.len > 1;
    }

    pub fn isSpriteSheet(self: *const Texture) bool {
        return (self.flags & 4) != 0 and !self.is_video_mp4;
    }

    pub fn firstMip(self: *const Texture) ?*const Mipmap {
        if (self.images.len == 0 or self.images[0].len == 0) return null;
        return &self.images[0][0];
    }
};

pub fn parse(allocator: std.mem.Allocator, data: []const u8) !Texture {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    var r = Reader.init(data);

    const magic = try r.take(9);
    if (!std.mem.eql(u8, magic[0..8], "TEXV0005")) return error.BadMagic;
    const sub = try r.take(9);
    if (!std.mem.eql(u8, sub[0..8], "TEXI0001")) return error.BadMagic;

    const format = Format.fromInt(try r.readU32());
    const flags = try r.readU32();
    const tex_w = try r.readU32();
    const tex_h = try r.readU32();
    const w = try r.readU32();
    const h = try r.readU32();
    _ = try r.readU32(); // unused

    const ctr = try r.take(9);
    var container: u8 = 1;
    if (std.mem.eql(u8, ctr[0..8], "TEXB0004")) container = 4 else if (std.mem.eql(u8, ctr[0..8], "TEXB0003")) container = 3 else if (std.mem.eql(u8, ctr[0..8], "TEXB0002")) container = 2 else if (std.mem.eql(u8, ctr[0..8], "TEXB0001")) container = 1 else return error.BadMagic;

    const image_count = try r.readU32();
    if (image_count > 0x4000) return error.BadFormat;

    var free_fif: i32 = -1;
    var is_video = false;
    if (container >= 3) {
        free_fif = @bitCast(try r.readU32());
        if (container == 4) {
            is_video = (try r.readU32()) == 1;
        }
    }
    // TEXB0004 with a real FIF means mipmaps are laid out like TEXB0003.
    const mip_layout: u8 = container;

    const images = try a.alloc([]Mipmap, image_count);
    for (images) |*chain| {
        const mip_count = try r.readU32();
        if (mip_count > 64) return error.BadFormat;
        const mips = try a.alloc(Mipmap, mip_count);
        for (mips) |*m| {
            if (mip_layout >= 2 and mip_layout <= 4) {
                // TEXB0002+ keeps an extra uint before the dimensions. For video
                // containers it carries the frame index; either way it is skipped.
                _ = try r.readU32();
            }
            const mw = try r.readU32();
            const mh = try r.readU32();
            var compression: u32 = 0;
            var uncompressed_size: i64 = 0;
            if (mip_layout >= 2 and mip_layout <= 4) {
                compression = try r.readU32();
                uncompressed_size = try r.readI32();
            }
            const compressed_size = try r.readI32();
            if (compressed_size < 0) return error.BadFormat;
            if (compression == 0) uncompressed_size = compressed_size;
            const usz: usize = @intCast(uncompressed_size);
            if (usz > 512 * 1024 * 1024) return error.BadFormat;

            if (compression == 1) {
                const csz: usize = @intCast(compressed_size);
                const compressed = try r.take(csz);
                const out = try a.alloc(u8, usz);
                const n = try lz4Decompress(compressed, out);
                _ = n;
                m.* = .{ .width = mw, .height = mh, .compression = .lz4, .data = out };
            } else {
                const raw = try r.take(usz);
                m.* = .{ .width = mw, .height = mh, .compression = .raw, .data = raw };
            }
        }
        chain.* = mips;
    }

    // Animation section.
    var frames: []const Frame = &.{};
    var gif_w: u32 = 0;
    var gif_h: u32 = 0;

    // TEXS follows right after the image data if the texture is a sprite sheet or
    // has more than one image.
    const animated = (flags & 4) != 0 or image_count > 1;
    if (animated and r.remaining() >= 13) {
        const ver = try r.take(9);
        const v: u8 = if (std.mem.eql(u8, ver[0..8], "TEXS0001")) 1 else if (std.mem.eql(u8, ver[0..8], "TEXS0002")) 2 else if (std.mem.eql(u8, ver[0..8], "TEXS0003")) 3 else 0;
        if (v != 0) {
            const frame_count = try r.readU32();
            if (frame_count > 0x10000) return error.BadFormat;
            if (v == 3) {
                gif_w = try r.readU32();
                gif_h = try r.readU32();
            }
            const fs = try a.alloc(Frame, frame_count);
            for (fs) |*f| {
                f.frame_number = try r.readU32();
                f.frametime = try r.readF32();
                if (v == 1) {
                    f.x = @floatFromInt(try r.readU32());
                    f.y = @floatFromInt(try r.readU32());
                    f.width1 = @floatFromInt(try r.readU32());
                    _ = try r.readU32();
                    _ = try r.readU32();
                    f.height1 = @floatFromInt(try r.readU32());
                    f.width2 = f.width1;
                    f.height2 = f.height1;
                } else {
                    f.x = try r.readF32();
                    f.y = try r.readF32();
                    f.width1 = try r.readF32();
                    f.width2 = try r.readF32();
                    f.height2 = try r.readF32();
                    f.height1 = try r.readF32();
                }
            }
            frames = fs;
            if (v != 3 and fs.len > 0) {
                gif_w = @intFromFloat(fs[0].width1);
                gif_h = @intFromFloat(fs[0].height1);
            }
        }
    }
    if (gif_w == 0) gif_w = w;
    if (gif_h == 0) gif_h = h;

    return .{
        .format = format,
        .flags = flags,
        .texture_width = tex_w,
        .texture_height = tex_h,
        .width = w,
        .height = h,
        .container_version = container,
        .free_image_format = free_fif,
        .is_video_mp4 = is_video,
        .images = images,
        .frames = frames,
        .gif_width = gif_w,
        .gif_height = gif_h,
        .arena = arena,
    };
}

/// Minimal LZ4 block decompressor (independent blocks, as written by WE).
pub fn lz4Decompress(src: []const u8, dst: []u8) !usize {
    var s: usize = 0;
    var d: usize = 0;
    while (s < src.len) {
        const token = src[s];
        s += 1;
        var lit_len: usize = token >> 4;
        if (lit_len == 15) {
            while (true) {
                if (s >= src.len) return error.BadLz4;
                const b = src[s];
                s += 1;
                lit_len += b;
                if (b != 255) break;
            }
        }
        if (s + lit_len > src.len) return error.BadLz4;
        if (d + lit_len > dst.len) return error.BadLz4;
        @memcpy(dst[d .. d + lit_len], src[s .. s + lit_len]);
        s += lit_len;
        d += lit_len;

        if (s >= src.len) break; // last sequence has no match

        if (s + 2 > src.len) return error.BadLz4;
        const offset = (@as(usize, src[s]) | (@as(usize, src[s + 1]) << 8));
        s += 2;
        if (offset == 0 or offset > d) return error.BadLz4;
        var match_len: usize = token & 0x0F;
        if (match_len == 15) {
            while (true) {
                if (s >= src.len) return error.BadLz4;
                const b = src[s];
                s += 1;
                match_len += b;
                if (b != 255) break;
            }
        }
        match_len += 4;
        if (d + match_len > dst.len) return error.BadLz4;
        // Overlapping copies must be byte-by-byte.
        var i: usize = 0;
        while (i < match_len) : (i += 1) {
            dst[d + i] = dst[d + i - offset];
        }
        d += match_len;
    }
    return d;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn writeTexHeader(w: anytype, format: u32, width: u32, height: u32, container: []const u8, image_count: u32) !void {
    try w.writeAll("TEXV0005\x00");
    try w.writeAll("TEXI0001\x00");
    try w.writeInt(u32, format, .little);
    try w.writeInt(u32, 0, .little);
    try w.writeInt(u32, width, .little);
    try w.writeInt(u32, height, .little);
    try w.writeInt(u32, width, .little);
    try w.writeInt(u32, height, .little);
    try w.writeInt(u32, 0, .little);
    try w.writeAll(container);
    try w.writeByte(0);
    try w.writeInt(u32, image_count, .little);
}

test "parse TEXB0001 raw rgba texture" {
    var buf = std.ArrayList(u8).init(testing.allocator);
    defer buf.deinit();
    const w = buf.writer();

    try writeTexHeader(w, 0, 2, 2, "TEXB0001", 1);
    try w.writeInt(u32, 1, .little); // mipmap count
    try w.writeInt(u32, 2, .little); // width
    try w.writeInt(u32, 2, .little); // height
    try w.writeInt(i32, 16, .little); // size
    try w.writeAll(&([_]u8{0xAA} ** 16));

    var tex = try parse(testing.allocator, buf.items);
    defer tex.deinit();

    try testing.expectEqual(Format.argb8888, tex.format);
    try testing.expectEqual(@as(u32, 2), tex.width);
    try testing.expectEqual(@as(usize, 1), tex.images.len);
    const mip = tex.firstMip().?;
    try testing.expectEqual(@as(u32, 2), mip.width);
    try testing.expectEqual(@as(usize, 16), mip.data.len);
    try testing.expectEqual(@as(u8, 0xAA), mip.data[5]);
}

test "parse TEXB0003 lz4 compressed texture" {
    // LZ4 block: token 0x40 then a 2-byte offset is not valid alone; use a literal run.
    // token: literal length 4 (high nibble), match 0 (low nibble) => 4 literals then end.
    const lz4_block = [_]u8{ 0x40, 'a', 'b', 'c', 'd' };

    var buf = std.ArrayList(u8).init(testing.allocator);
    defer buf.deinit();
    const w = buf.writer();

    try writeTexHeader(w, 0, 1, 1, "TEXB0003", 1);
    try w.writeInt(u32, 13, .little); // free image format (unused in tests)
    try w.writeInt(u32, 1, .little); // mipmap count
    try w.writeInt(u32, 0, .little); // skipped uint
    try w.writeInt(u32, 1, .little); // width
    try w.writeInt(u32, 1, .little); // height
    try w.writeInt(u32, 1, .little); // compression
    try w.writeInt(i32, 4, .little); // uncompressed size
    try w.writeInt(i32, lz4_block.len, .little);
    try w.writeAll(&lz4_block);

    var tex = try parse(testing.allocator, buf.items);
    defer tex.deinit();

    const mip = tex.firstMip().?;
    try testing.expectEqual(Compression.lz4, mip.compression);
    try testing.expectEqualStrings("abcd", mip.data);
}

test "lz4 block decompression with match" {
    // "abcabcabc": literals "abc" (token 0x30), then offset 3 (0x03 0x00) with match len base 4.
    const block = [_]u8{ 0x32, 'a', 'b', 'c', 0x03, 0x00 };
    var out: [9]u8 = undefined;
    const n = try lz4Decompress(&block, &out);
    try testing.expectEqual(@as(usize, 9), n);
    try testing.expectEqualStrings("abcabcabc", &out);
}

test "block sizes" {
    try testing.expectEqual(@as(u32, 16), Format.dxt5.blockBytes());
    try testing.expectEqual(@as(u32, 8), Format.dxt1.pixelBytes(4, 4));
    try testing.expectEqual(@as(u32, 16), Format.argb8888.pixelBytes(2, 2));
}
