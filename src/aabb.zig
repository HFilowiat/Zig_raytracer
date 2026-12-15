const std = @import("std");

const core = @import("core.zig");
const Vec3 = core.Vec3;
const Point3 = core.Point3;
const Ray = core.Ray;
const Interval = core.Interval;

/// Axis aligned bounding box. Primitives report one for BVH bounding.
pub const Aabb = struct {
    min: Vec3,
    max: Vec3,

    /// Empty box is inverted (`max < min`). Slab test rejects it.
    pub fn empty() Aabb {
        return .{
            .min = .{ core.infinity, core.infinity, core.infinity, 0.0 },
            .max = .{ -core.infinity, -core.infinity, -core.infinity, 0.0 },
        };
    }

    pub fn init(min: Point3, max: Point3) Aabb {
        return .{ .min = min, .max = max };
    }

    pub fn from_sphere(center: Point3, radius: f32) Aabb {
        const offset: Vec3 = .{ radius, radius, radius, 0.0 };
        return .{ .min = center - offset, .max = center + offset };
    }

    pub fn union_with(self: Aabb, other: Aabb) Aabb {
        return .{
            .min = @min(self.min, other.min),
            .max = @max(self.max, other.max),
        };
    }

    /// Slab test. Zero direction component produces inf/NaN. Comparison falls
    /// back to other slab (book implementation).
    ///
    /// `inv_dir` is inverse ray direction per component, computed once per
    /// ray by `Ray.inv_direction`.
    pub fn hit(self: Aabb, r: Ray, inv_dir: Vec3, ray_t: Interval) bool {
        return self.hit_distance(r, inv_dir, ray_t) != null;
    }

    /// Entry distance of the slab test, or null when the box is missed.
    /// Used by BVH traversal to order near and far children.
    ///
    /// Early exit per axis matters: most node tests in closed scene are
    /// misses. Miss usually rejects on first or second slab.
    pub fn hit_distance(self: Aabb, r: Ray, inv_dir: Vec3, ray_t: Interval) ?f32 {
        @setFloatMode(.optimized);
        // Empty box has max < min and would otherwise pass slab test.
        if (self.max[0] < self.min[0]) {
            return null;
        }
        var t_min = ray_t.min;
        var t_max = ray_t.max;

        inline for (0..3) |axis| {
            const t0 = (self.min[axis] - r.origin[axis]) * inv_dir[axis];
            const t1 = (self.max[axis] - r.origin[axis]) * inv_dir[axis];
            t_min = @max(t_min, @min(t0, t1));
            t_max = @min(t_max, @max(t0, t1));
            if (t_max <= t_min) {
                return null;
            }
        }
        return t_min;
    }

    pub fn extent(self: Aabb, axis: usize) f32 {
        return switch (axis) {
            0 => self.max[0] - self.min[0],
            1 => self.max[1] - self.min[1],
            2 => self.max[2] - self.min[2],
            else => unreachable,
        };
    }

    pub fn centroid(self: Aabb) Point3 {
        return (self.min + self.max) / core.splat(2.0);
    }

    pub fn surface_area(self: Aabb) f32 {
        const d = self.max - self.min;
        return 2.0 * (d[0] * d[1] + d[1] * d[2] + d[2] * d[0]);
    }
};

test "aabb hits and misses" {
    const box = Aabb.init(.{ -1.0, -1.0, -1.0, 0.0 }, .{ 1.0, 1.0, 1.0, 0.0 });
    const ray_t: Interval = .{ .min = 0.001, .max = core.infinity };

    const through = Ray.init(.{ 0.0, 0.0, -5.0, 0.0 }, .{ 0.0, 0.0, 1.0, 0.0 });
    try std.testing.expect(box.hit(through, through.inv_direction(), ray_t));
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), box.hit_distance(through, through.inv_direction(), ray_t).?, 1e-5);

    const beside = Ray.init(.{ 3.0, 0.0, -5.0, 0.0 }, .{ 0.0, 0.0, 1.0, 0.0 });
    try std.testing.expect(!box.hit(beside, beside.inv_direction(), ray_t));

    const behind = Ray.init(.{ 0.0, 0.0, 5.0, 0.0 }, .{ 0.0, 0.0, 1.0, 0.0 });
    try std.testing.expect(!box.hit(behind, behind.inv_direction(), ray_t));
}

test "empty box doesn't get hit and absorbs unions" {
    const empty = Aabb.empty();
    const ray_t: Interval = .{ .min = 0.001, .max = core.infinity };
    const r = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });

    try std.testing.expect(!empty.hit(r, r.inv_direction(), ray_t));
    try std.testing.expect(empty.hit_distance(r, r.inv_direction(), ray_t) == null);

    const box = Aabb.init(.{ -1.0, -1.0, -1.0, 0.0 }, .{ 1.0, 1.0, 1.0, 0.0 });
    const grown = empty.union_with(box);
    try std.testing.expectEqualDeep(box, grown);
}

test "sphere box encloses the sphere" {
    const box = Aabb.from_sphere(.{ 0.0, 0.0, -2.0, 0.0 }, 0.5);
    try std.testing.expectEqual(@as(f32, -0.5), box.min[0]);
    try std.testing.expectEqual(@as(f32, -2.5), box.min[2]);
    try std.testing.expectEqual(@as(f32, 0.5), box.max[0]);
    try std.testing.expectEqual(@as(f32, 0.0), box.min[3]);
    try std.testing.expectEqual(@as(f32, 0.0), box.max[3]);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), box.surface_area(), 1e-5);
}
