//! Column-major 4x4 matrix and small vector math (matches HLSL/GLSL layout so
//! Shader `uniform float4x4` uploads are straight memcpys).
const std = @import("std");

pub const Mat4 = struct {
    m: [16]f32 = .{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    },

    pub const identity = Mat4{};

    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        var out: Mat4 = undefined;
        // out = a * b, column-major: out[col][row] = sum_k a[k][row] * b[col][k]
        for (0..4) |col| {
            for (0..4) |row| {
                var sum: f32 = 0;
                for (0..4) |k| {
                    sum += a.m[k * 4 + row] * b.m[col * 4 + k];
                }
                out.m[col * 4 + row] = sum;
            }
        }
        return out;
    }

    pub fn translation(x: f32, y: f32, z: f32) Mat4 {
        var out = Mat4.identity;
        out.m[12] = x;
        out.m[13] = y;
        out.m[14] = z;
        return out;
    }

    pub fn scaling(x: f32, y: f32, z: f32) Mat4 {
        var out = Mat4.identity;
        out.m[0] = x;
        out.m[5] = y;
        out.m[10] = z;
        return out;
    }

    /// Rotation around the Z axis (radians).
    pub fn rotationZ(angle: f32) Mat4 {
        const c = @cos(angle);
        const s = @sin(angle);
        var out = Mat4.identity;
        out.m[0] = c;
        out.m[1] = s;
        out.m[4] = -s;
        out.m[5] = c;
        return out;
    }

    /// Rotation around X (radians).
    pub fn rotationX(angle: f32) Mat4 {
        const c = @cos(angle);
        const s = @sin(angle);
        var out = Mat4.identity;
        out.m[5] = c;
        out.m[6] = s;
        out.m[9] = -s;
        out.m[10] = c;
        return out;
    }

    /// Rotation around Y (radians).
    pub fn rotationY(angle: f32) Mat4 {
        const c = @cos(angle);
        const s = @sin(angle);
        var out = Mat4.identity;
        out.m[0] = c;
        out.m[2] = -s;
        out.m[8] = s;
        out.m[10] = c;
        return out;
    }

    /// Same as glm::ortho(left, right, bottom, top, near, far).
    pub fn ortho(left: f32, right: f32, bottom: f32, top: f32, near: f32, far: f32) Mat4 {
        var out = Mat4.identity;
        out.m[0] = 2 / (right - left);
        out.m[5] = 2 / (top - bottom);
        out.m[10] = -2 / (far - near);
        out.m[12] = -(right + left) / (right - left);
        out.m[13] = -(top + bottom) / (top - bottom);
        out.m[14] = -(far + near) / (far - near);
        return out;
    }

    /// glm::lookAt (right handed).
    pub fn lookAt(eye: [3]f32, center: [3]f32, up: [3]f32) Mat4 {
        const f = normalize3(sub3(center, eye));
        const s = normalize3(cross3(f, up));
        const u = cross3(s, f);
        var out = Mat4.identity;
        out.m[0] = s[0];
        out.m[4] = s[1];
        out.m[8] = s[2];
        out.m[1] = u[0];
        out.m[5] = u[1];
        out.m[9] = u[2];
        out.m[2] = -f[0];
        out.m[6] = -f[1];
        out.m[10] = -f[2];
        out.m[12] = -dot3(s, eye);
        out.m[13] = -dot3(u, eye);
        out.m[14] = dot3(f, eye);
        return out;
    }

    /// Transform a 2D point through the matrix (z = 0, w = 1), with perspective divide.
    pub fn transformPoint2(a: Mat4, p: [2]f32) [2]f32 {
        const x = a.m[0] * p[0] + a.m[4] * p[1] + a.m[12];
        const y = a.m[1] * p[0] + a.m[5] * p[1] + a.m[13];
        const w = a.m[3] * p[0] + a.m[7] * p[1] + a.m[15];
        if (@abs(w) > 1e-6) return .{ x / w, y / w };
        return .{ x, y };
    }

    pub fn toArray(self: Mat4) [16]f32 {
        // Zig array layout is already column-major as stored.
        return self.m;
    }
};

pub fn sub3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

pub fn dot3(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

pub fn cross3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

pub fn normalize3(v: [3]f32) [3]f32 {
    const len = @sqrt(dot3(v, v));
    if (len < 1e-8) return .{ 0, 0, 0 };
    return .{ v[0] / len, v[1] / len, v[2] / len };
}

// ---------------------------------------------------------------------------

test "identity mul" {
    const a = Mat4.identity.mul(Mat4.translation(3, 4, 5));
    try std.testing.expectApproxEqAbs(@as(f32, 3), a.m[12], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 4), a.m[13], 0.0001);
}

test "ortho maps corners like glm" {
    // glm::ortho(0, 100, 0, 100): (0,0) -> (-1,-1), (100,100) -> (1,1)
    const p = Mat4.ortho(0, 100, 0, 100, -1, 1);
    const a = p.transformPoint2(.{ 0, 0 });
    try std.testing.expectApproxEqAbs(@as(f32, -1), a[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, -1), a[1], 0.0001);
    const b = p.transformPoint2(.{ 100, 100 });
    try std.testing.expectApproxEqAbs(@as(f32, 1), b[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), b[1], 0.0001);
}

test "rotationZ 90 degrees" {
    const r = Mat4.rotationZ(@as(f32, std.math.pi) / 2.0);
    const p = r.transformPoint2(.{ 1, 0 });
    try std.testing.expectApproxEqAbs(@as(f32, 0), p[0], 0.0001);
    try std.testing.expectApproxEqAbs(@as(f32, 1), p[1], 0.0001);
}

test "lookAt sees origin from +z" {
    const v = Mat4.lookAt(.{ 0, 0, 10 }, .{ 0, 0, 0 }, .{ 0, 1, 0 });
    try std.testing.expectApproxEqAbs(@as(f32, -10), v.m[14], 0.0001);
}
