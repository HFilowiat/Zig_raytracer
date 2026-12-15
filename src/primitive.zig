const core = @import("core.zig");
const Point3 = core.Point3;
const Ray = core.Ray;
const Interval = core.Interval;

const Aabb = @import("aabb.zig").Aabb;
const HitRecord = @import("hit_record.zig").HitRecord;
const Sphere = @import("sphere.zig").Sphere;
const Triangle = @import("triangle.zig").Triangle;

/// Primitives owned elsewhere: spheres boxed by `Scene.add_sphere`, triangles
/// live in mesh slices. `Light` also references them. This type only carries
/// reference, allowing BVH to permute leaves without moving geometry.
pub const Primitive = union(enum) {
    sphere: *const Sphere,
    triangle: *const Triangle,

    pub inline fn hit(self: Primitive, r: Ray, a: f32, inv_a: f32, ray_t: Interval, rec: *HitRecord) bool {
        @setFloatMode(.optimized);
        return switch (self) {
            .sphere => |s| s.hit(r, a, inv_a, ray_t, rec),
            .triangle => |t| t.hit(r, a, inv_a, ray_t, rec),
        };
    }

    /// Occlusion dispatch for shadow rays. Skips hit record work.
    pub inline fn hit_occluded(self: Primitive, r: Ray, a: f32, ray_t: Interval) bool {
        @setFloatMode(.optimized);
        return switch (self) {
            .sphere => |s| s.hit_occluded(r, a, ray_t),
            .triangle => |t| t.hit_occluded(r, ray_t),
        };
    }

    pub fn bounding_box(self: Primitive) Aabb {
        return switch (self) {
            .sphere => |s| s.bounding_box(),
            .triangle => |t| t.bounding_box(),
        };
    }

    pub fn centroid(self: Primitive) Point3 {
        return self.bounding_box().centroid();
    }
};
