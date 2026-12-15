const std = @import("std");

const core = @import("core.zig");
const Point3 = core.Point3;

const Material = @import("material.zig").Material;
const Triangle = @import("triangle.zig").Triangle;

/// Builds triangle list before handing it to scene. Works with arena
/// allocators. Call `finish` to take ownership.
pub const MeshBuilder = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(Triangle) = .empty,

    pub fn init(allocator: std.mem.Allocator) MeshBuilder {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MeshBuilder) void {
        self.list.deinit(self.allocator);
    }

    pub fn add_triangle(self: *MeshBuilder, v0: Point3, v1: Point3, v2: Point3, mat: *const Material) !void {
        try self.list.append(self.allocator, Triangle.init(v0, v1, v2, mat));
    }

    /// Adds planar quad as 2 triangles: (a, b, c) and (a, c, d).
    pub fn add_quad(self: *MeshBuilder, a: Point3, b: Point3, c: Point3, d: Point3, mat: *const Material) !void {
        try self.add_triangle(a, b, c, mat);
        try self.add_triangle(a, c, d, mat);
    }

    /// Axis aligned box, 12 triangles.
    pub fn add_box(self: *MeshBuilder, min: Point3, max: Point3, mat: *const Material) !void {
        const v000 = Point3{ min[0], min[1], min[2], 0.0 };
        const v100 = Point3{ max[0], min[1], min[2], 0.0 };
        const v110 = Point3{ max[0], max[1], min[2], 0.0 };
        const v010 = Point3{ min[0], max[1], min[2], 0.0 };
        const v001 = Point3{ min[0], min[1], max[2], 0.0 };
        const v101 = Point3{ max[0], min[1], max[2], 0.0 };
        const v111 = Point3{ max[0], max[1], max[2], 0.0 };
        const v011 = Point3{ min[0], max[1], max[2], 0.0 };

        // -Z and +Z
        try self.add_quad(v000, v100, v110, v010, mat);
        try self.add_quad(v001, v011, v111, v101, mat);
        // -X and +X
        try self.add_quad(v000, v010, v011, v001, mat);
        try self.add_quad(v100, v101, v111, v110, mat);
        // -Y and +Y
        try self.add_quad(v000, v001, v101, v100, mat);
        try self.add_quad(v010, v110, v111, v011, mat);
    }

    pub fn finish(self: *MeshBuilder) ![]Triangle {
        return self.list.toOwnedSlice(self.allocator);
    }
};

const test_material: Material = .{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } };

test "quad becomes two triangles" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var builder = MeshBuilder.init(arena_state.allocator());
    try builder.add_quad(
        .{ -1.0, 0.0, -1.0, 0.0 },
        .{ 1.0, 0.0, -1.0, 0.0 },
        .{ 1.0, 0.0, 1.0, 0.0 },
        .{ -1.0, 0.0, 1.0, 0.0 },
        &test_material,
    );

    const triangles = try builder.finish();
    try std.testing.expectEqual(@as(usize, 2), triangles.len);
}

test "box has twelve triangles and encloses its corners" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var builder = MeshBuilder.init(arena_state.allocator());
    try builder.add_box(
        .{ -1.0, -2.0, -3.0, 0.0 },
        .{ 1.0, 2.0, 3.0, 0.0 },
        &test_material,
    );

    const triangles = try builder.finish();
    try std.testing.expectEqual(@as(usize, 12), triangles.len);

    var bounds = triangles[0].bounding_box();
    for (triangles[1..]) |tri| bounds = bounds.union_with(tri.bounding_box());
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), bounds.min[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2.0), bounds.min[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -3.0), bounds.min[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), bounds.max[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), bounds.max[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), bounds.max[2], 1e-5);
}
