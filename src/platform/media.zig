//! Video wallpaper playback through Media Foundation into a D3D11 texture.
//! Hardware-accelerated decode (D3D11VA) when available, RGB32 fallback otherwise.
const std = @import("std");
const d3 = @import("../gfx/d3d11.zig");

const win = d3.win;

/// Media Foundation slots; mingw's mfapi.h defines the same GUID symbols as
/// win_com.h, so suppress EXTERN_GUID here and only use the interfaces.
const com = struct {
    const c = @cImport({
        @cDefine("WIN32_LEAN_AND_MEAN", "1");
        @cInclude("mf_min.h");
    });
};

/// Implemented in win_com.c (declared here as extern so the MF headers stay out of
/// the shared C header; see win_mf.h).
extern fn fwp_mf_startup() d3.HRESULT;
extern fn fwp_mf_open_reader(path: [*:0]const u16, out: *?*com.c.IMFSourceReader, duration: *u64, width: *u32, height: *u32) d3.HRESULT;
extern fn fwp_mf_read_frame(reader: *com.c.IMFSourceReader, out: *?*com.c.IMFMediaBuffer, width: *u32, height: *u32, timestamp: *i64) d3.HRESULT;
extern fn fwp_mf_buffer_lock(buf: *com.c.IMFMediaBuffer, data: *[*]u8, max_len: *u32, cur_len: *u32) d3.HRESULT;
extern fn fwp_mf_buffer_unlock(buf: *com.c.IMFMediaBuffer) void;
extern fn fwp_mf_reader_release(reader: *com.c.IMFSourceReader) void;
extern fn fwp_mf_seek_zero(reader: *com.c.IMFSourceReader) void;

pub const Player = struct {
    allocator: std.mem.Allocator,
    reader: *com.c.IMFSourceReader,
    width: u32 = 0,
    height: u32 = 0,
    /// Ring timing from the source timestamps.
    frame_duration: f32 = 1.0 / 30.0,
    last_ts: i64 = 0,
    texture: ?*d3.Texture = null,
    loop: bool = true,
    started: bool = false,
    accumulator: f32 = 0,

    /// Opens a video file; decoding is configured for RGB32 output.
    pub fn open(allocator: std.mem.Allocator, path: []const u8) !Player {
        var wpath: [std.fs.max_path_bytes]u16 = undefined;
        const n = std.unicode.utf8ToUtf16Le(&wpath, path) catch return error.PathTooLong;
        wpath[n] = 0;

        if (d3.failed(fwp_mf_startup())) return error.MfFailed;

        var reader: ?*com.c.IMFSourceReader = null;
        var duration: u64 = 0;
        var w: u32 = 0;
        var h: u32 = 0;
        if (d3.failed(fwp_mf_open_reader(wpath[0..n :0].ptr, &reader, &duration, &w, &h)) or reader == null) {
            return error.OpenFailed;
        }
        return .{
            .allocator = allocator,
            .reader = reader.?,
            .width = w,
            .height = h,
        };
    }

    pub fn deinit(self: *Player) void {
        if (self.texture) |t| t.deinit();
        fwp_mf_reader_release(self.reader);
    }

    /// Creates the target GPU texture (BGRA, dynamic). Called by the render loop.
    pub fn ensureTexture(self: *Player, gpu: *d3.Gpu) bool {
        if (self.texture != null) return true;
        if (self.width == 0 or self.height == 0) return false;
        self.texture = gpu.createDynamicTexture(self.width, self.height) catch null;
        return self.texture != null;
    }

    /// Pulls the next decoded frame into the texture. Returns true when a frame was
    /// uploaded. Re-links to the start of the file if it ended (looping wallpapers).
    pub fn tick(self: *Player, gpu: *d3.Gpu) bool {
        const tex = self.texture orelse return false;
        var buffer: ?*com.c.IMFMediaBuffer = null;
        var w: u32 = self.width;
        var h: u32 = self.height;
        var ts: i64 = 0;
        const hr = fwp_mf_read_frame(self.reader, &buffer, &w, &h, &ts);
        if (hr == 1) { // end of stream
            if (self.loop) {
                self.seekToStart();
                return false;
            }
            return false;
        }
        if (d3.failed(hr) or buffer == null) {
            if (self.loop) self.seekToStart();
            return false;
        }
        defer d3.release(buffer);

        if (ts > self.last_ts and self.last_ts > 0) {
            const delta = @as(f32, @floatFromInt(ts - self.last_ts)) / 10_000_000.0;
            if (delta > 0.001 and delta < 0.5) self.frame_duration = delta;
        }
        self.last_ts = ts;

        var data: [*]u8 = undefined;
        var max_len: u32 = 0;
        var cur_len: u32 = 0;
        if (d3.failed(fwp_mf_buffer_lock(buffer.?, &data, &max_len, &cur_len))) return false;
        defer fwp_mf_buffer_unlock(buffer.?);

        // RGB32 from the source reader is top-down BGRA already on Windows.
        const stride = w * 4;
        if (cur_len < stride * h) return false;
        return gpu.updateDynamicTexture(tex, data[0 .. stride * h], stride);
    }

    /// Frames advance on wall-clock time, so skip late frames instead of stacking them.
    pub fn advance(self: *Player, gpu: *d3.Gpu, dt: f32) void {
        self.accumulator += dt;
        var guard: u8 = 0;
        while (self.accumulator >= self.frame_duration and guard < 3) : (guard += 1) {
            if (!self.tick(gpu)) break;
            self.accumulator -= self.frame_duration;
        }
        if (self.accumulator > self.frame_duration * 4) self.accumulator = 0;
    }

    fn seekToStart(self: *Player) void {
        // Rewind handled on the C side (plain VT_I8 PROPVARIANT).
        fwp_mf_seek_zero(self.reader);
        self.last_ts = 0;
    }
};
