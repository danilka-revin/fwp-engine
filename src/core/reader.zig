//! Read-only little-endian cursor used by the binary parsers (pkg / tex).
const std = @import("std");

pub const Reader = struct {
    data: []const u8,
    pos: usize = 0,

    pub const Error = error{ UnexpectedEof, BadFormat };

    pub fn init(data: []const u8) Reader {
        return .{ .data = data };
    }

    pub fn remaining(self: Reader) usize {
        return self.data.len - self.pos;
    }

    pub fn take(self: *Reader, n: usize) Error![]const u8 {
        if (n > self.remaining()) return Error.UnexpectedEof;
        const out = self.data[self.pos .. self.pos + n];
        self.pos += n;
        return out;
    }

    pub fn skip(self: *Reader, n: usize) Error!void {
        _ = try self.take(n);
    }

    pub fn readU8(self: *Reader) Error!u8 {
        const b = try self.take(1);
        return b[0];
    }

    pub fn readU16(self: *Reader) Error!u16 {
        const b = try self.take(2);
        return std.mem.readInt(u16, b[0..2], .little);
    }

    pub fn readU32(self: *Reader) Error!u32 {
        const b = try self.take(4);
        return std.mem.readInt(u32, b[0..4], .little);
    }

    pub fn readI32(self: *Reader) Error!i32 {
        const b = try self.take(4);
        return std.mem.readInt(i32, b[0..4], .little);
    }

    pub fn readF32(self: *Reader) Error!f32 {
        const b = try self.take(4);
        return @bitCast(std.mem.readInt(u32, b[0..4], .little));
    }

    /// Length-prefixed string (u32 byte length, then the bytes).
    pub fn sizedString(self: *Reader) Error![]const u8 {
        const n = try self.readU32();
        return self.take(n);
    }

    /// NUL-terminated string.
    pub fn cstring(self: *Reader) Error![]const u8 {
        const start = self.pos;
        while (self.pos < self.data.len) : (self.pos += 1) {
            if (self.data[self.pos] == 0) {
                const out = self.data[start..self.pos];
                self.pos += 1; // consume terminator
                return out;
            }
        }
        return Error.UnexpectedEof;
    }
};

test "sized string roundtrip" {
    const bytes = [_]u8{ 4, 0, 0, 0, 'a', 'b', 'c', 'd' };
    var r = Reader.init(&bytes);
    try std.testing.expectEqualStrings("abcd", try r.sizedString());
    try std.testing.expectEqual(@as(usize, 0), r.remaining());
}

test "cstring" {
    const bytes = "hello\x00rest".*;
    var r = Reader.init(&bytes);
    try std.testing.expectEqualStrings("hello", try r.cstring());
    try std.testing.expectEqual(@as(usize, 4), r.remaining());
}

test "eof" {
    var r = Reader.init("ab");
    try std.testing.expectError(error.UnexpectedEof, r.cstring());
}
