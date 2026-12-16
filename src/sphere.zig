const std = @import("std");

const core = @import("core.zig");
const Vec3 = core.Vec3;
const Point3 = core.Point3;
const Ray = core.Ray;
const Interval = core.Interval;

const Aabb = @import("aabb.zig").Aabb;
const HitRecord = @import("hit_record.zig").HitRecord;
const Material = @import("material.zig").Material;

pub const Sphere = struct {
    center: Vec3,
    radius: f32,
    mat: *const Material,

    pub fn init(center: Point3, radius: f32, mat: *const Material) Sphere {
        return .{ .center = center, .radius = radius, .mat = mat };
    }

    /// `a` is dot(direction, direction), `inv_a` its reciprocal. Caller
    /// computes both once per ray.
    pub fn hit(self: *const Sphere, r: Ray, a: f32, inv_a: f32, ray_t: Interval, rec: *HitRecord) bool {
        const numerator = self.first_root(r, a, ray_t) orelse return false;
        rec.t = numerator * inv_a;
        rec.p = r.at(rec.t);
        const outward_normal: Vec3 = (rec.p - self.center) / core.splat(self.radius);
        rec.set_face_normal(r, outward_normal);
        rec.mat = self.mat;
        return true;
    }

    /// Occlusion variant for shadow rays. Same roots, no hit record.
    pub fn hit_occluded(self: *const Sphere, r: Ray, a: f32, ray_t: Interval) bool {
        return self.first_root(r, a, ray_t) != null;
    }

    /// Smallest root in `ray_t`, scaled by `a` (hit distance = value * 1/a).
    /// Null when ray misses sphere or both roots fall outside interval.
    fn first_root(self: *const Sphere, r: Ray, a: f32, ray_t: Interval) ?f32 {
        @setFloatMode(.optimized);
        const oc: Vec3 = self.center - r.origin;
        const h: f32 = core.dot(r.direction, oc);
        const c: f32 = core.length_squared(oc) - self.radius * self.radius;

        const discriminant = h * h - a * c;
        if (discriminant < 0) {
            return null;
        }
        const sqrt_discriminant = @sqrt(discriminant);

        // Roots are (h -/+ sqrt) / a. With a > 0, comparing numerators against
        // min * a and max * a equals comparing roots against interval. Avoids
        // division for common reject case.
        const near = h - sqrt_discriminant;
        const min_a = ray_t.min * a;
        if (is_unbounded(ray_t.max)) {
            return root_in_unbounded_interval(near, h, sqrt_discriminant, min_a);
        }
        const max_a = ray_t.max * a;

        if (near > min_a and near < max_a) {
            return near;
        }
        const far = h + sqrt_discriminant;
        if (far > min_a and far < max_a) {
            return far;
        }
        return null;
    }

    pub fn bounding_box(self: *const Sphere) Aabb {
        return Aabb.from_sphere(self.center, self.radius);
    }
};

/// Compare bits because optimized float mode lets the compiler assume the
/// value isn't infinite and fold a float comparison.
inline fn is_unbounded(max: f32) bool {
    return @as(u32, @bitCast(max)) == @as(u32, @bitCast(core.infinity));
}

/// Strict float mode keeps comparison with infinity well defined. Optimized
/// mode lets the compiler assume operands aren't infinite.
fn root_in_unbounded_interval(near: f32, h: f32, sqrt_discriminant: f32, min_a: f32) ?f32 {
    @setFloatMode(.strict);
    if (near > min_a and near < core.infinity) {
        return near;
    }
    const far = h + sqrt_discriminant;
    if (far > min_a and far < core.infinity) {
        return far;
    }
    return null;
}

test "sphere hit records t, normal and material" {
    const mat: Material = .{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } };
    const s = Sphere.init(.{ 0.0, 0.0, -1.0, 0.0 }, 0.5, &mat);

    var rec: HitRecord = undefined;
    const r = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });
    const a = core.length_squared(r.direction);
    try std.testing.expect(s.hit(r, a, 1.0 / a, .{ .min = 0.001, .max = core.infinity }, &rec));
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), rec.t, 1e-5);
    try std.testing.expect(rec.front_face);
    try std.testing.expectEqual(&mat, rec.mat);

    const miss = Ray.init(.{ 3.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });
    const miss_a = core.length_squared(miss.direction);
    try std.testing.expect(!s.hit(miss, miss_a, 1.0 / miss_a, .{ .min = 0.001, .max = core.infinity }, &rec));
}

test "sphere selects far root in unbounded interval" {
    const mat: Material = .{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } };
    const s = Sphere.init(.{ 0.0, 0.0, 0.0, 0.0 }, 1.0, &mat);

    var rec: HitRecord = undefined;
    const r = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });
    const a = core.length_squared(r.direction);
    try std.testing.expect(s.hit(r, a, 1.0 / a, .{ .min = 0.001, .max = core.infinity }, &rec));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rec.t, 1e-5);
}

test "sphere rejects roots behind unbounded interval" {
    const mat: Material = .{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } };
    const s = Sphere.init(.{ 0.0, 0.0, -1.0, 0.0 }, 0.5, &mat);

    var rec: HitRecord = undefined;
    const r = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, 1.0, 0.0 });
    const a = core.length_squared(r.direction);
    try std.testing.expect(!s.hit(r, a, 1.0 / a, .{ .min = 0.001, .max = core.infinity }, &rec));
}

test "sphere bounding box" {
    const mat: Material = .{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } };
    const s = Sphere.init(.{ 0.0, 0.0, -1.0, 0.0 }, 0.5, &mat);
    const box = s.bounding_box();
    try std.testing.expectEqual(@as(f32, 0.5), box.max[0]);
    try std.testing.expectEqual(@as(f32, -1.5), box.min[2]);
}
