//! Numeric foundation: vectors, rays, intervals, color encoding, RNG per thread.
const std = @import("std");

pub const infinity: f32 = std.math.inf(f32);

/// Vector with 4 lanes. Geometry vectors keep `.w` at 0.0 as padding.
/// `Bvh.Node` repurposes `.w` for index data.
///
/// `@Vector(3, f32)` has 3 addressable lanes. The fourth lane lets
/// `Bvh.Node` pack `first` and `count`.
pub const Vec3 = @Vector(4, f32);

/// Position in space. Same representation as `Vec3`.
pub const Point3 = Vec3;

/// Linear RGB color. Same representation as `Vec3`.
pub const Color = Vec3;

pub fn zero() Vec3 {
    return @splat(0.0);
}

pub inline fn splat(v: f32) Vec3 {
    return @splat(v);
}

pub fn cross(a: Vec3, b: Vec3) Vec3 {
    @setFloatMode(.optimized);
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
        0.0,
    };
}

pub fn normalize(self: Vec3) Vec3 {
    @setFloatMode(.optimized);
    const len = length(self);
    if (len == 0.0) {
        return zero();
    }
    return self / splat(len);
}

pub fn length_squared(self: Vec3) f32 {
    @setFloatMode(.optimized);
    return @reduce(.Add, self * self);
}

pub fn length(self: Vec3) f32 {
    @setFloatMode(.optimized);
    return @sqrt(length_squared(self));
}

pub fn near_zero(self: Vec3) bool {
    @setFloatMode(.optimized);
    const s: f32 = 1e-8;
    return @reduce(.And, @abs(self) < splat(s));
}

pub fn dot(a: Vec3, b: Vec3) f32 {
    @setFloatMode(.optimized);
    return @reduce(.Add, a * b);
}

pub fn reflect(v: Vec3, n: Vec3) Vec3 {
    @setFloatMode(.optimized);
    return v - n * splat(2.0 * dot(v, n));
}

pub fn refract(uv: Vec3, n: Vec3, eta_ratio: f32) Vec3 {
    const cos_theta = @min(dot(-uv, n), 1.0);
    const r_out_perp = (uv + n * splat(cos_theta)) * splat(eta_ratio);
    const tmp = 1.0 - @reduce(.Add, r_out_perp * r_out_perp);
    if (tmp <= 0.0) return zero();
    return r_out_perp + n * splat(-@sqrt(tmp));
}

/// Marsaglia rejection sampling in unit disc.
pub fn random_unit() Vec3 {
    @setFloatMode(.optimized);
    while (true) {
        const u = uniform(-1.0, 1.0);
        const v = uniform(-1.0, 1.0);
        const s = u * u + v * v;
        if (s < 1.0) {
            const t = @sqrt(1.0 - s);
            return .{ 2.0 * u * t, 2.0 * v * t, 1.0 - 2.0 * s, 0.0 };
        }
    }
}

pub const Ray = struct {
    origin: Point3,
    direction: Vec3,

    pub fn init(origin: Point3, direction: Vec3) Ray {
        return .{ .origin = origin, .direction = direction };
    }

    pub fn at(self: Ray, t: f32) Point3 {
        return self.origin + self.direction * splat(t);
    }

    /// 1 / direction per component. Allows AABB slab test to multiply.
    /// Zero components become infinity. Test handles it.
    pub fn inv_direction(self: Ray) Vec3 {
        return splat(1.0) / self.direction;
    }
};

pub const Interval = struct {
    min: f32,
    max: f32,

    pub fn surrounds(self: Interval, x: f32) bool {
        return self.min < x and x < self.max;
    }
};

/// Gamma encodes linear color channel.
inline fn linear_to_gamma(linear_component: f32) f32 {
    return @sqrt(@max(linear_component, 0.0));
}

pub fn color_to_bytes(pixel_color: Color) [3]u8 {
    const r = std.math.clamp(linear_to_gamma(pixel_color[0]), 0.0, 0.999);
    const g = std.math.clamp(linear_to_gamma(pixel_color[1]), 0.0, 0.999);
    const b = std.math.clamp(linear_to_gamma(pixel_color[2]), 0.0, 0.999);
    return .{
        @intFromFloat(256 * r),
        @intFromFloat(256 * g),
        @intFromFloat(256 * b),
    };
}

const Prng = std.Random.Xoshiro256;

const row_seed_stride: u64 = 0x9E3779B97F4A7C15;

threadlocal var prng: Prng = Prng.init(0x853C49E6748FEA9B);

fn set_seed(seed: u64) void {
    prng = Prng.init(seed);
}

/// Seeds calling thread from render seed + row index. Allows rows to render in
/// any order and produce identical image.
pub fn seed_row(base: u64, row: usize) void {
    set_seed(base +% (@as(u64, @intCast(row)) *% row_seed_stride));
}

inline fn rand_unit() f32 {
    // Top 24 bits fill f32 mantissa exactly.
    return @as(f32, @floatFromInt(prng.next() >> 40)) * (1.0 / 16777216.0);
}

pub fn uniform(at_least: f32, less_than: f32) f32 {
    @setFloatMode(.optimized);
    return at_least + rand_unit() * (less_than - at_least);
}

test "random floats stay in the unit interval" {
    set_seed(7);
    for (0..1024) |_| {
        const x = rand_unit();
        try std.testing.expect(x >= 0.0 and x < 1.0);
    }
}
