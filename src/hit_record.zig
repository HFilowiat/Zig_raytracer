const core = @import("core.zig");
const Vec3 = core.Vec3;
const Point3 = core.Point3;
const Ray = core.Ray;

const Material = @import("material.zig").Material;

pub const HitRecord = struct {
    p: Point3,
    normal: Vec3,
    t: f32,
    front_face: bool,
    mat: *const Material,

    pub fn set_face_normal(self: *HitRecord, r: Ray, outward_normal: Vec3) void {
        self.front_face = core.dot(r.direction, outward_normal) < 0;
        self.normal = if (self.front_face) outward_normal else -outward_normal;
    }
};
