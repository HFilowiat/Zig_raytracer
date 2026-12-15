const std = @import("std");

const core = @import("core.zig");
const Vec3 = core.Vec3;
const Point3 = core.Point3;
const Color = core.Color;
const Ray = core.Ray;

pub const Lambertian = struct {
    albedo: Color,

    pub fn scatter(self: *const Lambertian, r_in: Ray, p: Point3, normal: Vec3, attenuation: *Color, scattered: *Ray) bool {
        @setFloatMode(.optimized);
        _ = r_in;

        var scatter_direction = normal + core.random_unit();

        if (core.near_zero(scatter_direction)) {
            scatter_direction = normal;
        }

        scattered.* = Ray.init(p, scatter_direction);
        attenuation.* = self.albedo;
        return true;
    }
};

pub const Metal = struct {
    albedo: Color,
    /// Roughness in [0, 1]. Default 0.0 is perfect mirror and must keep exact
    /// reflection path.
    fuzz: f32 = 0.0,

    pub fn scatter(self: *const Metal, r_in: Ray, p: Point3, normal: Vec3, attenuation: *Color, scattered: *Ray) bool {
        @setFloatMode(.optimized);
        if (self.fuzz <= 0.0) {
            scattered.* = Ray.init(p, core.reflect(r_in.direction, normal));
        } else {
            scattered.* = Ray.init(p, fuzzy_direction(r_in.direction, normal, self.fuzz));
        }
        attenuation.* = self.albedo;
        return true;
    }

    /// `noinline` keeps fuzzy branch out of `scatter` to keep mirror path
    /// small.
    noinline fn fuzzy_direction(direction: Vec3, normal: Vec3, fuzz: f32) Vec3 {
        @setFloatMode(.optimized);
        const reflected = core.normalize(core.reflect(direction, normal));
        const offset = reflected + core.random_unit() * core.splat(fuzz);
        return if (core.dot(offset, normal) > 0.0) offset else reflected;
    }
};

/// Surface that only emits. Camera adds its color and ray stops.
pub const Emissive = struct {
    color: Color,

    pub fn emitted(self: *const Emissive) Color {
        return self.color;
    }
};

/// Schlick approximation for Fresnel reflectance.
fn reflectance(cosine: f32, ref_idx: f32) f32 {
    @setFloatMode(.optimized);
    var r0 = (1.0 - ref_idx) / (1.0 + ref_idx);
    r0 = r0 * r0;
    const x = 1.0 - cosine;
    return r0 + (1.0 - r0) * x * x * x * x * x;
}

pub const Dielectric = struct {
    /// MTL `Ni`, index of refraction.
    ior: f32 = 1.5,

    pub fn scatter(self: *const Dielectric, r_in: Ray, p: Point3, normal: Vec3, front_face: bool, attenuation: *Color, scattered: *Ray) bool {
        @setFloatMode(.optimized);
        attenuation.* = @splat(1.0);

        // `front_face` is true when ray enters surface from air.
        const ratio = if (front_face) 1.0 / self.ior else self.ior;
        const unit_direction = core.normalize(r_in.direction);
        const cos_theta = @min(core.dot(-unit_direction, normal), 1.0);
        const sin_theta = @sqrt(@max(0.0, 1.0 - cos_theta * cos_theta));

        const cannot_refract = ratio * sin_theta > 1.0;
        const direction = if (cannot_refract or reflectance(cos_theta, ratio) > core.uniform(0.0, 1.0))
            core.reflect(unit_direction, normal)
        else
            core.refract(unit_direction, normal, ratio);

        scattered.* = Ray.init(p, direction);
        return true;
    }
};

/// MTL `d` (dissolve) as stochastic alpha. With probability `opacity`,
/// surface scatters like lambertian. Otherwise ray passes straight through.
pub const Transparent = struct {
    albedo: Color,
    opacity: f32 = 1.0,

    pub fn scatter(self: *const Transparent, r_in: Ray, p: Point3, normal: Vec3, attenuation: *Color, scattered: *Ray) bool {
        @setFloatMode(.optimized);

        if (core.uniform(0.0, 1.0) >= self.opacity) {
            scattered.* = Ray.init(p, r_in.direction);
            attenuation.* = @splat(1.0);
            return true;
        }

        var scatter_direction = normal + core.random_unit();
        if (core.near_zero(scatter_direction)) {
            scatter_direction = normal;
        }

        scattered.* = Ray.init(p, scatter_direction);
        attenuation.* = self.albedo;
        return true;
    }
};

/// Stored/passed as `*const`. Meshes share one material, hit records hold
/// pointer, not whole union.
pub const Material = union(enum) {
    lambertian: Lambertian,
    metal: Metal,
    emissive: Emissive,
    dielectric: Dielectric,
    transparent: Transparent,

    /// `front_face` lets dielectrics pick refraction ratio.
    pub fn scatter(self: *const Material, r_in: Ray, p: Point3, normal: Vec3, front_face: bool, attenuation: *Color, scattered: *Ray) bool {
        return switch (self.*) {
            .lambertian => |*m| m.scatter(r_in, p, normal, attenuation, scattered),
            .metal => |*m| m.scatter(r_in, p, normal, attenuation, scattered),
            .emissive => false,
            .dielectric => |*m| m.scatter(r_in, p, normal, front_face, attenuation, scattered),
            .transparent => |*m| m.scatter(r_in, p, normal, attenuation, scattered),
        };
    }

    /// Dispatch for scenes with only `lambertian` or `metal` materials.
    /// Switch with 2 arms keeps hot path small.
    pub fn scatter_simple(self: *const Material, r_in: Ray, p: Point3, normal: Vec3, attenuation: *Color, scattered: *Ray) bool {
        return switch (self.*) {
            .lambertian => |*m| m.scatter(r_in, p, normal, attenuation, scattered),
            .metal => |*m| m.scatter(r_in, p, normal, attenuation, scattered),
            .emissive, .dielectric, .transparent => unreachable,
        };
    }

    /// Albedo for next event estimation. Only plain diffuse surfaces get
    /// direct light sampling. Others rely on BSDF.
    pub fn diffuse_albedo(self: *const Material) ?Color {
        return switch (self.*) {
            .lambertian => |*m| m.albedo,
            else => null,
        };
    }

    /// Emission color for `emissive`. Null for other materials.
    pub fn emitted(self: *const Material) ?Color {
        return switch (self.*) {
            .emissive => |*m| m.emitted(),
            else => null,
        };
    }
};

test "fuzzy metal keeps the reflected side of the normal" {
    const mat: Material = .{ .metal = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 }, .fuzz = 0.5 } };
    const normal: Vec3 = .{ 0.0, 1.0, 0.0, 0.0 };
    const incoming = Ray.init(.{ 0.0, 1.0, 0.0, 0.0 }, .{ 0.0, -1.0, 0.0, 0.0 });

    for (0..64) |_| {
        var attenuation: Color = undefined;
        var scattered: Ray = undefined;
        try std.testing.expect(mat.scatter(incoming, .{ 0.0, 1.0, 0.0, 0.0 }, normal, true, &attenuation, &scattered));
        try std.testing.expect(core.dot(scattered.direction, normal) > 0.0);
    }
}

test "emissive reports its color and absorbs the ray" {
    const mat: Material = .{ .emissive = .{ .color = .{ 1.0, 0.5, 0.25, 0.0 } } };
    const emitted = mat.emitted().?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), emitted[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), emitted[1], 1e-6);

    var attenuation: Color = undefined;
    var scattered: Ray = undefined;
    try std.testing.expect(!mat.scatter(
        Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 }),
        .{ 0.0, 0.0, -1.0, 0.0 },
        .{ 0.0, 0.0, 1.0, 0.0 },
        true,
        &attenuation,
        &scattered,
    ));
}

test "non emissive materials emit nothing" {
    const mat: Material = .{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } };
    try std.testing.expect(mat.emitted() == null);
}

test "transparent passes rays through when fully dissolved" {
    const mat: Material = .{ .transparent = .{
        .albedo = .{ 1.0, 1.0, 1.0, 0.0 },
        .opacity = 0.0,
    } };
    const incoming = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.3, 0.4, -1.0, 0.0 });

    var attenuation: Color = undefined;
    var scattered: Ray = undefined;
    try std.testing.expect(mat.scatter(incoming, .{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, 1.0, 0.0 }, true, &attenuation, &scattered));

    try std.testing.expectApproxEqAbs(incoming.direction[0], scattered.direction[0], 1e-6);
    try std.testing.expectApproxEqAbs(incoming.direction[2], scattered.direction[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), attenuation[0], 1e-6);
}

test "dielectric total internal reflection stays outside" {
    const mat: Material = .{ .dielectric = .{ .ior = 1.5 } };

    // Inside surface (`front_face` false) at grazing angle: sin(theta) * ior
    // > 1. Refraction impossible.
    const incoming = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 1.0, 0.0, -0.5, 0.0 });

    var attenuation: Color = undefined;
    var scattered: Ray = undefined;
    try std.testing.expect(mat.scatter(incoming, .{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, 1.0, 0.0 }, false, &attenuation, &scattered));

    try std.testing.expectApproxEqAbs(@as(f32, 1.0), core.length(scattered.direction), 1e-5);
    try std.testing.expect(scattered.direction[2] > 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), attenuation[0], 1e-6);
}

test "dielectric with ior 1 continues straight through" {
    const mat: Material = .{ .dielectric = .{ .ior = 1.0 } };
    const incoming = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });

    var attenuation: Color = undefined;
    var scattered: Ray = undefined;
    try std.testing.expect(mat.scatter(incoming, .{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, 1.0, 0.0 }, true, &attenuation, &scattered));

    try std.testing.expectApproxEqAbs(@as(f32, -1.0), scattered.direction[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), core.length(scattered.direction), 1e-5);
}
