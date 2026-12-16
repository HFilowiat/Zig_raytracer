const std = @import("std");

const core = @import("core.zig");
const Vec3 = core.Vec3;
const Point3 = core.Point3;
const Ray = core.Ray;
const Interval = core.Interval;

const Aabb = @import("aabb.zig").Aabb;
const HitRecord = @import("hit_record.zig").HitRecord;
const Material = @import("material.zig").Material;
const Sphere = @import("sphere.zig").Sphere;
const Triangle = @import("triangle.zig").Triangle;
const MeshBuilder = @import("mesh.zig").MeshBuilder;
const Bvh = @import("bvh.zig").Bvh;
const Primitive = @import("primitive.zig").Primitive;

/// Index into `Scene.materials`. Plain integer allows scene files to write it
/// directly (`.material = 1`). u16 allows 65536 materials.
pub const MaterialId = u16;

/// Index into `Scene.meshes`. u16 allows 65536 meshes.
pub const MeshId = u16;

/// Scenes without mesh triangles get a BVH when object count exceeds this.
/// Small object scenes stay linear: tree traversal is pure overhead for few
/// objects.
/// Scenes with mesh triangles always build a BVH because `World.hit_linear`
/// only walks `World.objects`.
pub const bvh_threshold: usize = 8;

const four_pi: f32 = 4.0 * std.math.pi;

/// Emitter the camera can sample directly. Area and emitted color are
/// precomputed. Sampling reads them directly.
pub const Light = struct {
    shape: union(enum) {
        triangle: *const Triangle,
        sphere: *const Sphere,
    },
    emission: Vec3,
    area: f32,

    /// Null when primitive isn't emissive or has no area.
    fn from(prim: Primitive) ?Light {
        return switch (prim) {
            .sphere => |s| blk: {
                const emission = s.mat.emitted() orelse return null;
                const area = four_pi * s.radius * s.radius;
                if (area <= 0.0) return null;
                break :blk .{ .shape = .{ .sphere = s }, .emission = emission, .area = area };
            },
            .triangle => |tri| blk: {
                const emission = tri.mat.emitted() orelse return null;
                const area = 0.5 * core.length(core.cross(tri.e1, tri.e2));
                if (area <= 0.0) return null;
                break :blk .{ .shape = .{ .triangle = tri }, .emission = emission, .area = area };
            },
        };
    }
};

/// View of primitives without ownership, plus acceleration and light data
/// derived by `Scene.finalize`.
pub const World = struct {
    objects: std.ArrayList(Primitive) = .empty,
    allocator: std.mem.Allocator,
    /// Built by `Scene.finalize` for scenes with mesh triangles or more than
    /// `bvh_threshold` objects. Null keeps linear path.
    bvh: ?*const Bvh = null,
    /// True when every material is `lambertian` or `metal`. Camera uses it to
    /// skip emission check and wider material dispatch.
    simple_materials: bool = false,
    /// Emissive primitives gathered by `Scene.finalize` for next event
    /// estimation. Empty when scene has no emitters.
    lights: []const Light = &.{},
    /// Sum of `lights[i].area`. Zero when no lights.
    light_area: f32 = 0.0,

    pub fn init(allocator: std.mem.Allocator) World {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *World) void {
        const allocator = self.allocator;
        self.objects.deinit(allocator);
        if (self.lights.len > 0) allocator.free(self.lights);
        self.* = .{ .allocator = allocator };
    }

    pub fn add(self: *World, object: Primitive) !void {
        try self.objects.append(self.allocator, object);
    }

    /// Uses BVH when present, else linear loop.
    pub fn hit(self: *const World, r: Ray, a: f32, inv_a: f32, ray_t: Interval, rec: *HitRecord) bool {
        if (self.bvh) |accel| {
            return accel.hit(r, a, inv_a, ray_t, rec);
        }
        return self.hit_linear(r, a, inv_a, ray_t, rec);
    }

    /// Primitives write `rec` only on hit. Caller can use record directly, no
    /// scratch copy needed.
    pub noinline fn hit_linear(self: *const World, r: Ray, a: f32, inv_a: f32, ray_t: Interval, rec: *HitRecord) bool {
        var hit_anything: bool = false;
        var closest_so_far: f32 = ray_t.max;

        for (self.objects.items) |*object| {
            if (object.hit(r, a, inv_a, .{ .min = ray_t.min, .max = closest_so_far }, rec)) {
                hit_anything = true;
                closest_so_far = rec.t;
            }
        }
        return hit_anything;
    }

    /// Occlusion query for next event estimation. Uses BVH traversal with
    /// early exit, or stops at first blocking primitive in small linear scenes.
    pub fn hit_any(self: *const World, r: Ray, ray_t: Interval) bool {
        if (self.bvh) |accel| {
            return accel.hit_any(r, ray_t);
        }
        return self.hit_any_linear(r, ray_t);
    }

    pub noinline fn hit_any_linear(self: *const World, r: Ray, ray_t: Interval) bool {
        const a = core.length_squared(r.direction);

        for (self.objects.items) |*object| {
            if (object.hit_occluded(r, a, ray_t)) {
                return true;
            }
        }
        return false;
    }
};

/// Owns scene description: material table, mesh table, primitive list.
pub const Scene = struct {
    allocator: std.mem.Allocator,
    materials: std.ArrayList(*const Material) = .empty,
    /// Triangle slices owned by scene. Must stay alive and unchanged to keep
    /// BVH pointers valid.
    meshes: std.ArrayList([]Triangle) = .empty,
    world: World,
    /// Set after `finalize` registers meshes and builds acceleration.
    finalized: bool = false,

    pub fn init(allocator: std.mem.Allocator) Scene {
        return .{
            .allocator = allocator,
            .world = World.init(allocator),
        };
    }

    pub fn deinit(self: *Scene) void {
        const allocator = self.allocator;
        self.materials.deinit(allocator);
        self.meshes.deinit(allocator);
        self.world.deinit();
        self.* = Scene.init(allocator);
    }

    /// Boxes one material at a time. Keeps pointers in primitives and hit
    /// records valid when list grows. Arena owns frees.
    pub fn add_material(self: *Scene, mat: Material) !MaterialId {
        const ptr = try self.allocator.create(Material);
        ptr.* = mat;
        try self.materials.append(self.allocator, ptr);
        return std.math.cast(MaterialId, self.materials.items.len - 1) orelse
            return error.TooManyMaterials;
    }

    pub fn material(self: *const Scene, id: MaterialId) *const Material {
        std.debug.assert(id < self.materials.items.len);
        return self.materials.items[id];
    }

    pub fn add_sphere(self: *Scene, center: Point3, radius: f32, mat: MaterialId) !void {
        std.debug.assert(!self.finalized);
        const prim = try self.allocator.create(Sphere);
        prim.* = Sphere.init(center, radius, self.material(mat));
        try self.world.add(.{ .sphere = prim });
    }

    /// Takes ownership of allocated triangle slice.
    pub fn add_mesh_owned(self: *Scene, triangles: []Triangle) !MeshId {
        std.debug.assert(!self.finalized);
        try self.meshes.append(self.allocator, triangles);
        return std.math.cast(MeshId, self.meshes.items.len - 1) orelse
            return error.TooManyMeshes;
    }

    /// Builds mesh from positions and triangle indices.
    pub fn add_mesh_with_material(self: *Scene, positions: []const Point3, indices: []const u32, mat: MaterialId) !MeshId {
        std.debug.assert(indices.len % 3 == 0);
        std.debug.assert(!self.finalized);

        var builder = MeshBuilder.init(self.allocator);
        const material_ptr = self.material(mat);

        var window = std.mem.window(u32, indices, 3, 3);
        while (window.next()) |tri| {
            const idx0: usize = tri[0];
            const idx1: usize = tri[1];
            const idx2: usize = tri[2];
            try builder.add_triangle(positions[idx0], positions[idx1], positions[idx2], material_ptr);
        }

        return self.add_mesh_owned(try builder.finish());
    }

    /// Planar quad as one mesh with 2 triangles: (a, b, c) and (a, c, d).
    pub fn add_quad(self: *Scene, a: Point3, b: Point3, c: Point3, d: Point3, mat: MaterialId) !MeshId {
        std.debug.assert(!self.finalized);

        const triangles = try self.allocator.alloc(Triangle, 2);
        const material_ptr = self.material(mat);
        triangles[0] = Triangle.init(a, b, c, material_ptr);
        triangles[1] = Triangle.init(a, c, d, material_ptr);
        return self.add_mesh_owned(triangles);
    }

    /// Axis aligned box as one mesh with 12 triangles.
    pub fn add_box(self: *Scene, min: Point3, max: Point3, mat: MaterialId) !MeshId {
        std.debug.assert(!self.finalized);

        var builder = MeshBuilder.init(self.allocator);
        try builder.add_box(min, max, self.material(mat));
        return self.add_mesh_owned(try builder.finish());
    }

    /// Registers every mesh triangle as a BVH primitive and builds tree when
    /// needed. Safe to call more than once. Only first call does work. Call after
    /// scene construction, before rendering.
    pub fn finalize(self: *Scene) !void {
        if (self.finalized) return;

        const simple_materials = self.all_simple_materials();

        var triangle_count: usize = 0;
        for (self.meshes.items) |triangles| {
            triangle_count += triangles.len;
        }

        const primitive_count = self.world.objects.items.len + triangle_count;

        if (triangle_count > 0 or primitive_count > bvh_threshold) {
            var primitives: std.ArrayList(Primitive) = .empty;
            try primitives.appendSlice(self.allocator, self.world.objects.items);
            for (self.meshes.items) |triangles| {
                for (triangles) |*tri| {
                    try primitives.append(self.allocator, .{ .triangle = tri });
                }
            }

            const accel = try self.allocator.create(Bvh);
            accel.* = try Bvh.build(self.allocator, try primitives.toOwnedSlice(self.allocator));
            self.world.bvh = accel;
        }

        if (!simple_materials) {
            try self.gather_lights();
        }

        self.world.simple_materials = simple_materials;
        self.finalized = true;
    }

    /// Collects every emitter for direct camera sampling. Emissive materials
    /// are only light source. Scene without them keeps empty list, camera skips
    /// sampling code.
    fn gather_lights(self: *Scene) !void {
        var lights: std.ArrayList(Light) = .empty;
        errdefer lights.deinit(self.allocator);

        var total_area: f32 = 0.0;
        for (self.world.objects.items) |object| {
            if (Light.from(object)) |light| {
                try lights.append(self.allocator, light);
                total_area += light.area;
            }
        }

        for (self.meshes.items) |triangles| {
            for (triangles) |*tri| {
                if (Light.from(.{ .triangle = tri })) |light| {
                    try lights.append(self.allocator, light);
                    total_area += light.area;
                }
            }
        }

        if (lights.items.len == 0) {
            lights.deinit(self.allocator);
            return;
        }

        self.world.lights = try lights.toOwnedSlice(self.allocator);
        self.world.light_area = total_area;
    }

    /// `scatter_simple` valid only when every material is `lambertian` or
    /// `metal`. Camera selects this path before rendering.
    fn all_simple_materials(self: *const Scene) bool {
        for (self.materials.items) |mat| {
            switch (mat.*) {
                .lambertian, .metal => {},
                else => return false,
            }
        }
        return true;
    }
};

test "material ids resolve to correct pointers" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var s = Scene.init(arena_state.allocator());
    defer s.deinit();

    const first = try s.add_material(.{ .lambertian = .{ .albedo = .{ 0.1, 0.2, 0.3, 0.0 } } });
    const first_ptr = s.material(first);
    const second = try s.add_material(.{ .metal = .{ .albedo = .{ 0.9, 0.9, 0.9, 0.0 } } });
    _ = second;

    try std.testing.expectEqual(first_ptr, s.material(first));
    try std.testing.expectEqual(@as(f32, 0.3), s.material(first).lambertian.albedo[2]);
}

test "scene primitives are reachable and bounded" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var s = Scene.init(arena_state.allocator());
    defer s.deinit();

    const mat = try s.add_material(.{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } });
    try s.add_sphere(.{ 0.0, 0.0, -1.0, 0.0 }, 0.5, mat);
    try s.add_sphere(.{ 2.0, 0.0, -1.0, 0.0 }, 0.5, mat);

    try std.testing.expectEqual(@as(usize, 2), s.world.objects.items.len);

    var bounds = Aabb.empty();
    for (s.world.objects.items) |object| bounds = bounds.union_with(object.bounding_box());
    try std.testing.expectEqual(@as(f32, -0.5), bounds.min[0]);
    try std.testing.expectEqual(@as(f32, 2.5), bounds.max[0]);
}

test "finalize keeps small sphere scenes on the linear path" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var s = Scene.init(arena_state.allocator());
    defer s.deinit();

    const mat = try s.add_material(.{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } });
    try s.add_sphere(.{ 0.0, 0.0, -1.0, 0.0 }, 0.5, mat);
    try s.add_sphere(.{ 2.0, 0.0, -1.0, 0.0 }, 0.5, mat);

    try s.finalize();

    try std.testing.expectEqual(@as(usize, 2), s.world.objects.items.len);
    try std.testing.expect(s.world.bvh == null);
}

test "finalize builds a bvh and traces larger scenes" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var s = Scene.init(arena_state.allocator());
    defer s.deinit();

    const mat = try s.add_material(.{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } });

    for (0..5) |i| {
        const z: f32 = -1.0 - @as(f32, @floatFromInt(i)) * 0.1;
        _ = try s.add_quad(
            .{ -2.0, -2.0, z, 0.0 },
            .{ 2.0, -2.0, z, 0.0 },
            .{ 2.0, 2.0, z, 0.0 },
            .{ -2.0, 2.0, z, 0.0 },
            mat,
        );
    }

    try s.finalize();

    try std.testing.expectEqual(@as(usize, 0), s.world.objects.items.len);
    try std.testing.expect(s.world.bvh != null);
    try std.testing.expectEqual(@as(usize, 10), s.world.bvh.?.primitives.len);

    const r = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });
    const a = core.length_squared(r.direction);
    var rec: HitRecord = undefined;
    try std.testing.expect(s.world.hit(r, a, 1.0 / a, .{ .min = 0.001, .max = core.infinity }, &rec));
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), rec.t, 1e-4);
}

test "emissive geometry becomes area lights" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var s = Scene.init(arena_state.allocator());
    defer s.deinit();

    const glow = try s.add_material(.{ .emissive = .{ .color = .{ 1.0, 1.0, 1.0, 0.0 } } });

    _ = try s.add_quad(
        .{ -1.0, 1.0, -1.0, 0.0 },
        .{ 1.0, 1.0, -1.0, 0.0 },
        .{ 1.0, 1.0, 1.0, 0.0 },
        .{ -1.0, 1.0, 1.0, 0.0 },
        glow,
    );
    try s.add_sphere(.{ 0.0, 0.0, 0.0, 0.0 }, 1.0, glow);

    try s.finalize();

    try std.testing.expectEqual(@as(usize, 3), s.world.lights.len);
    try std.testing.expectApproxEqAbs(4.0 + four_pi, s.world.light_area, 1e-3);
}

test "add_mesh_with_material builds indexed triangles" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();

    var s = Scene.init(arena_state.allocator());
    defer s.deinit();

    const mat = try s.add_material(.{ .metal = .{ .albedo = .{ 0.9, 0.9, 0.9, 0.0 } } });
    const positions = [_]Point3{
        .{ -1.0, -1.0, -1.0, 0.0 },
        .{ 1.0, -1.0, -1.0, 0.0 },
        .{ 0.0, 1.0, -1.0, 0.0 },
    };
    const indices = [_]u32{ 0, 1, 2 };

    const id = try s.add_mesh_with_material(&positions, &indices, mat);
    try std.testing.expectEqual(@as(usize, 1), s.meshes.items[id].len);

    try s.finalize();
    try std.testing.expect(s.world.bvh != null);
    try std.testing.expectEqual(@as(usize, 1), s.world.bvh.?.primitives.len);
}
