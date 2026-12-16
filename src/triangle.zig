const std = @import("std");

const core = @import("core.zig");
const Vec3 = core.Vec3;
const Point3 = core.Point3;
const Ray = core.Ray;
const Interval = core.Interval;

const Aabb = @import("aabb.zig").Aabb;
const HitRecord = @import("hit_record.zig").HitRecord;
const Material = @import("material.zig").Material;

/// Single triangle. `init` precomputes edges and geometric normal. Tests per
/// hit only read them.
pub const Triangle = struct {
    v0: Point3,
    e1: Vec3,
    e2: Vec3,
    normal: Vec3,
    mat: *const Material,

    pub fn init(v0: Point3, v1: Point3, v2: Point3, mat: *const Material) Triangle {
        const e1 = v1 - v0;
        const e2 = v2 - v0;
        return .{
            .v0 = v0,
            .e1 = e1,
            .e2 = e2,
            .normal = core.normalize(core.cross(e1, e2)),
            .mat = mat,
        };
    }

    /// Moller-Trumbore on both sides. `set_face_normal` resolves face
    /// orientation. Back faces aren't culled.
    ///
    /// `a` and `inv_a` unused here. Signature shared with `Sphere.hit`.
    pub fn hit(self: *const Triangle, r: Ray, a: f32, inv_a: f32, ray_t: Interval, rec: *HitRecord) bool {
        _ = a;
        _ = inv_a;
        const t = self.intersect(r, ray_t) orelse return false;
        rec.t = t;
        rec.p = r.at(t);
        rec.set_face_normal(r, self.normal);
        rec.mat = self.mat;
        return true;
    }

    /// Occlusion variant for shadow rays. Same intersection test as
    /// `hit`, but no record writes: no point, normal or material. Those writes
    /// are most of the work after barycentric test.
    pub fn hit_occluded(self: *const Triangle, r: Ray, ray_t: Interval) bool {
        return self.intersect(r, ray_t) != null;
    }

    fn intersect(self: *const Triangle, r: Ray, ray_t: Interval) ?f32 {
        @setFloatMode(.optimized);
        const pvec = core.cross(r.direction, self.e2);
        const det = core.dot(self.e1, pvec);
        if (@abs(det) < 1e-8) {
            return null;
        }

        const inv_det = 1.0 / det;
        const tvec = r.origin - self.v0;
        const u = core.dot(tvec, pvec) * inv_det;
        if (u < 0.0 or u > 1.0) {
            return null;
        }

        const qvec = core.cross(tvec, self.e1);
        const v = core.dot(r.direction, qvec) * inv_det;
        if (v < 0.0 or u + v > 1.0) {
            return null;
        }

        const t = core.dot(self.e2, qvec) * inv_det;
        return if (ray_t.surrounds(t)) t else null;
    }

    pub fn bounding_box(self: *const Triangle) Aabb {
        const v1 = self.v0 + self.e1;
        const v2 = self.v0 + self.e2;
        // Pads degenerate triangles with zero thickness. Zero extent with zero
        // direction component can yield inf or NaN in slab test.
        const pad: Vec3 = .{ 1e-6, 1e-6, 1e-6, 0.0 };
        return Aabb.init(
            @min(self.v0, @min(v1, v2)) - pad,
            @max(self.v0, @max(v1, v2)) + pad,
        );
    }
};

const test_material: Material = .{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } };

fn hit_test(tri: *const Triangle, r: Ray, ray_t: Interval, rec: *HitRecord) bool {
    const a = core.length_squared(r.direction);
    return tri.hit(r, a, 1.0 / a, ray_t, rec);
}

fn test_triangle() Triangle {
    return Triangle.init(
        .{ -0.5, -0.5, -1.0, 0.0 },
        .{ 0.5, -0.5, -1.0, 0.0 },
        .{ 0.0, 0.5, -1.0, 0.0 },
        &test_material,
    );
}

test "triangle hit records t, normal and material" {
    const tri = test_triangle();
    const ray_t: Interval = .{ .min = 0.001, .max = core.infinity };

    var rec: HitRecord = undefined;
    const r = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });
    try std.testing.expect(hit_test(&tri, r, ray_t, &rec));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rec.t, 1e-5);
    try std.testing.expect(rec.front_face);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rec.normal[2], 1e-5);
    try std.testing.expectEqual(tri.mat, rec.mat);
}

test "triangle hits from the back side" {
    const tri = test_triangle();
    const ray_t: Interval = .{ .min = 0.001, .max = core.infinity };

    var rec: HitRecord = undefined;
    const r = Ray.init(.{ 0.0, 0.0, -3.0, 0.0 }, .{ 0.0, 0.0, 1.0, 0.0 });
    try std.testing.expect(hit_test(&tri, r, ray_t, &rec));
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), rec.t, 1e-5);
    try std.testing.expect(!rec.front_face);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), rec.normal[2], 1e-5);
}

test "triangle misses outside the barycentric range and interval" {
    const tri = test_triangle();

    var rec: HitRecord = undefined;
    const beside = Ray.init(.{ 2.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });
    try std.testing.expect(!hit_test(&tri, beside, .{ .min = 0.001, .max = core.infinity }, &rec));

    const front = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });
    try std.testing.expect(!hit_test(&tri, front, .{ .min = 0.001, .max = 0.5 }, &rec));

    const behind = Ray.init(.{ 0.0, 0.0, 1.0, 0.0 }, .{ 0.0, 0.0, 1.0, 0.0 });
    try std.testing.expect(!hit_test(&tri, behind, .{ .min = 0.001, .max = core.infinity }, &rec));
}

test "degenerate triangle is rejected and box is padded" {
    const mat: Material = .{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } };
    const tri = Triangle.init(
        .{ 0.0, 0.0, -1.0, 0.0 },
        .{ 0.0, 0.0, -1.0, 0.0 },
        .{ 0.0, 0.0, -1.0, 0.0 },
        &mat,
    );

    var rec: HitRecord = undefined;
    const r = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });
    try std.testing.expect(!hit_test(&tri, r, .{ .min = 0.001, .max = core.infinity }, &rec));

    const box = tri.bounding_box();
    try std.testing.expect(box.max[0] > box.min[0]);
    try std.testing.expect(box.max[1] > box.min[1]);
    try std.testing.expect(box.max[2] > box.min[2]);
}

test "triangle bounding box encloses all vertices" {
    const tri = test_triangle();
    const box = tri.bounding_box();
    try std.testing.expect(box.min[0] <= -0.5);
    try std.testing.expect(box.max[0] >= 0.5);
    try std.testing.expect(box.min[1] <= -0.5);
    try std.testing.expect(box.max[1] >= 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), box.min[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), box.max[2], 1e-5);
}
