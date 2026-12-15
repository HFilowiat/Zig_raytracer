const std = @import("std");

const obj = @import("obj");

const core = @import("core.zig");
const Vec3 = core.Vec3;
const Point3 = core.Point3;
const Color = core.Color;

const scene = @import("scene.zig");
const Scene = scene.Scene;
const MaterialId = scene.MaterialId;
const Material = @import("material.zig").Material;
const MeshBuilder = @import("mesh.zig").MeshBuilder;
const Aabb = @import("aabb.zig").Aabb;

/// Placement for every parsed mesh position.
pub const LoadOptions = struct {
    /// Uniform scale applied after `fit_size` normalisation.
    scale: f32 = 1.0,
    /// Offset applied after scaling.
    translate: Point3 = .{ 0.0, 0.0, 0.0, 0.0 },
    /// When set, scales longest bbox axis to this size and centers box on
    /// origin before `scale` + `translate`.
    fit_size: ?f32 = null,
    /// Forces every face to this scene material, ignores .mtl.
    material_override: ?MaterialId = null,
};

/// Normalises mesh bounds. `scale` maps longest axis to requested size.
const Fit = struct {
    scale: f32 = 1.0,
    center: [3]f32 = .{ 0.0, 0.0, 0.0 },

    fn compute(positions: []const obj.Vec3, target: ?f32) Fit {
        if (target == null or positions.len == 0) return .{};

        var lo = positions[0];
        var hi = positions[0];
        for (positions[1..]) |position| {
            for (0..3) |axis| {
                lo[axis] = @min(lo[axis], position[axis]);
                hi[axis] = @max(hi[axis], position[axis]);
            }
        }

        const extent = [3]f32{ hi[0] - lo[0], hi[1] - lo[1], hi[2] - lo[2] };
        const longest = @max(extent[0], @max(extent[1], extent[2]));

        var fit: Fit = .{
            .center = .{
                (lo[0] + hi[0]) * 0.5,
                (lo[1] + hi[1]) * 0.5,
                (lo[2] + hi[2]) * 0.5,
            },
        };
        if (longest > 0.0) fit.scale = target.? / longest;
        return fit;
    }
};

pub const LoadResult = struct {
    meshes: usize = 0,
    triangles: usize = 0,
    /// Scene materials from .mtl plus default when needed. Zero with
    /// `material_override`.
    materials: usize = 0,
};

/// Maps MTL material onto closest renderer material.
pub fn map_mtl(mtl: obj.Material) Material {
    const kd: Color = .{ mtl.diffuse[0], mtl.diffuse[1], mtl.diffuse[2], 0.0 };
    const ks: Color = .{ mtl.specular[0], mtl.specular[1], mtl.specular[2], 0.0 };
    const ke: Color = .{ mtl.emission[0], mtl.emission[1], mtl.emission[2], 0.0 };

    // 1. Emissive wins over everything else.
    if (!core.near_zero(ke)) {
        return .{ .emissive = .{ .color = ke } };
    }

    // 2. Ni above vacuum refracts only when material also advertises
    // transparency or refraction. Otherwise opaque surface carries exporter's
    // default IOR.
    const transmits = mtl.alpha < 0.999 or mtl.illumination >= 4;
    if (mtl.refraction > 1.001 and transmits) {
        return .{ .dielectric = .{ .ior = mtl.refraction } };
    }

    // 3. d / Tr below one is partially dissolved surface.
    if (mtl.alpha < 0.999) {
        return .{ .transparent = .{
            .albedo = kd,
            .opacity = std.math.clamp(mtl.alpha, 0.0, 1.0),
        } };
    }

    // 4. Ks above threshold is specular. Inverts Ns into book's fuzz.
    const max_ks = @reduce(.Max, ks);
    if (max_ks > 0.04) {
        return .{ .metal = .{
            .albedo = @max(kd, ks),
            .fuzz = 1.0 - std.math.clamp(mtl.shininess / 1000.0, 0.0, 0.95),
        } };
    }

    // 5. Everything else is diffuse.
    return .{ .lambertian = .{ .albedo = kd } };
}

/// Reads OBJ + referenced material libraries from disk. Resolves every
/// relative path (OBJ + `mtllib` entries) against `dir`.
pub fn add_obj_file_in(
    dir: std.Io.Dir,
    scene_state: *Scene,
    io: std.Io,
    allocator: std.mem.Allocator,
    path: []const u8,
    options: LoadOptions,
) !LoadResult {
    var mesh = try obj.fs.readFileIn(dir, io, allocator, path, .{});
    defer mesh.deinit();

    return add_obj_mesh(scene_state, allocator, &mesh, options);
}

/// Same as `add_obj_file_in` for callers holding bytes. `parse_options.mtls`
/// supplies .mtl without filesystem access.
pub fn add_obj_bytes(
    scene_state: *Scene,
    allocator: std.mem.Allocator,
    bytes: []const u8,
    parse_options: obj.Options,
    options: LoadOptions,
) !LoadResult {
    var mesh = try obj.parse(allocator, bytes, parse_options);
    defer mesh.deinit();

    return add_obj_mesh(scene_state, allocator, &mesh, options);
}

fn add_obj_mesh(
    scene_state: *Scene,
    allocator: std.mem.Allocator,
    mesh: *const obj.Mesh,
    options: LoadOptions,
) !LoadResult {
    // Parser doesn't range check indices for speed
    try mesh.validate();

    // One scene material per OBJ material, plus fallback for faces parsed
    // before first `usemtl` (`materialIndex` returns noIndex).
    const overridden = options.material_override != null;
    const slot_count: usize = if (overridden) 1 else mesh.materials.len + 1;

    const ids = try allocator.alloc(MaterialId, slot_count);
    defer allocator.free(ids);

    if (options.material_override) |id| {
        ids[0] = id;
    } else {
        for (mesh.materials, 0..) |mtl, i| {
            ids[i] = try scene_state.add_material(map_mtl(mtl));
        }
        // Faces without a material, files without an .mtl.
        ids[slot_count - 1] = try scene_state.add_material(.{ .lambertian = .{
            .albedo = .{ 0.8, 0.8, 0.8, 0.0 },
        } });
    }

    var result: LoadResult = .{ .materials = if (overridden) 0 else slot_count };

    // One triangle list per material, built in scene allocator. Meshes own
    // finished slices.
    const builders = try allocator.alloc(MeshBuilder, slot_count);
    defer allocator.free(builders);
    for (builders) |*builder| builder.* = MeshBuilder.init(scene_state.allocator);
    errdefer for (builders) |*builder| builder.deinit();

    const fit = Fit.compute(mesh.positions, options.fit_size);
    const scale = fit.scale * options.scale;

    var it = mesh.trianglesWithEntry();
    while (it.next()) |source| {
        const slot = slot_index(mesh, overridden, source.entry, slot_count);

        var corners: [3]Point3 = undefined;
        for (source.corners, 0..) |corner, i| {
            const position = mesh.positions[corner.position];
            corners[i] = .{
                (position[0] - fit.center[0]) * scale + options.translate[0],
                (position[1] - fit.center[1]) * scale + options.translate[1],
                (position[2] - fit.center[2]) * scale + options.translate[2],
                0.0,
            };
        }

        try builders[slot].add_triangle(corners[0], corners[1], corners[2], scene_state.material(ids[slot]));
        result.triangles += 1;
    }

    for (builders) |*builder| {
        if (builder.list.items.len == 0) continue;
        _ = try scene_state.add_mesh_owned(try builder.finish());
        result.meshes += 1;
    }

    return result;
}

/// Scene material slot for `entry`. `0` when `material_override` collapses
/// materials, `slot_count - 1` before first `usemtl`, else OBJ material index.
inline fn slot_index(
    mesh: *const obj.Mesh,
    overridden: bool,
    entry: usize,
    slot_count: usize,
) usize {
    if (overridden) return 0;
    const material_index = mesh.materialIndex(entry);
    return if (material_index == obj.noIndex) slot_count - 1 else material_index;
}

test "map_mtl follows precedence" {
    // Ke wins over everything else.
    const emissive = map_mtl(.{ .emission = .{ 1.0, 0.5, 0.25 } });
    try std.testing.expect(emissive == .emissive);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), emissive.emissive.color[0], 1e-6);

    // Ni + transmission evidence makes dielectric, even with strong Ks.
    const glass = map_mtl(.{ .refraction = 1.5, .specular = .{ 1.0, 1.0, 1.0 }, .illumination = 7 });
    try std.testing.expect(glass == .dielectric);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), glass.dielectric.ior, 1e-6);

    const frosted = map_mtl(.{ .refraction = 1.33, .alpha = 0.6 });
    try std.testing.expect(frosted == .dielectric);
    try std.testing.expectApproxEqAbs(@as(f32, 1.33), frosted.dielectric.ior, 1e-6);

    // Ni alone maybe exporter default, must stay opaque. Shipped Cornell walls
    // rely on this: `Ni 1.5000` with `illum 2` is matte wall.
    const opaque_wall = map_mtl(.{ .refraction = 1.5, .diffuse = .{ 0.63, 0.065, 0.05 }, .illumination = 2 });
    try std.testing.expect(opaque_wall == .lambertian);
    try std.testing.expectApproxEqAbs(@as(f32, 0.63), opaque_wall.lambertian.albedo[0], 1e-6);

    // ...and strong Ks makes same opaque surface specular, not glass.
    const glazed = map_mtl(.{
        .refraction = 1.5,
        .specular = .{ 0.9, 0.9, 0.9 },
        .shininess = 40.0,
        .illumination = 2,
    });
    try std.testing.expect(glazed == .metal);

    // d below one becomes stochastic alpha.
    const leaf = map_mtl(.{ .alpha = 0.4, .diffuse = .{ 0.2, 0.6, 0.2 } });
    try std.testing.expect(leaf == .transparent);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), leaf.transparent.opacity, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), leaf.transparent.albedo[1], 1e-6);

    // Strong Ks becomes fuzzy metal. Ns controls fuzz.
    const chrome = map_mtl(.{
        .diffuse = .{ 0.2, 0.2, 0.2 },
        .specular = .{ 0.9, 0.9, 0.9 },
        .shininess = 200.0,
    });
    try std.testing.expect(chrome == .metal);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), chrome.metal.albedo[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), chrome.metal.fuzz, 1e-6);

    // Weak Ks is plain diffuse.
    const matte = map_mtl(.{ .diffuse = .{ 0.1, 0.2, 0.3 } });
    try std.testing.expect(matte == .lambertian);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), matte.lambertian.albedo[2], 1e-6);
}

test "loads the cube fixture and batches one scene mesh per material" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const result = try add_obj_bytes(
        &scene_state,
        allocator,
        @embedFile("assets/cube.obj"),
        .{ .mtls = &.{.{ .name = "cube.mtl", .bytes = @embedFile("assets/cube.mtl") }} },
        .{ .scale = 2.0, .translate = .{ 0.0, 0.0, -4.0, 0.0 } },
    );

    try std.testing.expectEqual(@as(usize, 3), result.materials);
    try std.testing.expectEqual(@as(usize, 2), result.meshes);
    // six quads, fan triangulated
    try std.testing.expectEqual(@as(usize, 12), result.triangles);

    // shell has strong Ks -> metal. trim has none -> diffuse
    const shell = scene_state.materials.items[0];
    try std.testing.expect(shell.* == .metal);
    const trim = scene_state.materials.items[1];
    try std.testing.expect(trim.* == .lambertian);

    var triangles: usize = 0;
    for (scene_state.meshes.items) |tris| triangles += tris.len;
    try std.testing.expectEqual(@as(usize, 12), triangles);

    const bounds = scene_bounds(&scene_state);
    try std.testing.expectApproxEqAbs(@as(f32, -2.0), bounds.min[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), bounds.max[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -6.0), bounds.min[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2.0), bounds.max[2], 1e-5);
}

test "n-gons fan triangulate into n - 2 triangles without a de-index pass" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    // A pentagon: three triangles in fallback material slot.
    const src =
        "v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0.5 1.5 0\nv 0 1 0\n" ++
        "f 1 2 3 4 5\n";

    const result = try add_obj_bytes(&scene_state, allocator, src, .{}, .{});

    try std.testing.expectEqual(@as(usize, 1), result.meshes);
    try std.testing.expectEqual(@as(usize, 3), result.triangles);

    const triangles = scene_state.meshes.items[0];
    try std.testing.expectEqual(@as(usize, 3), triangles.len);

    // Fan keeps source winding: triangle k is (v0, v[k + 1], v[k + 2]).
    const vertices = [_]Point3{
        .{ 0.0, 0.0, 0.0, 0.0 },
        .{ 1.0, 0.0, 0.0, 0.0 },
        .{ 1.0, 1.0, 0.0, 0.0 },
        .{ 0.5, 1.5, 0.0, 0.0 },
        .{ 0.0, 1.0, 0.0, 0.0 },
    };
    for (triangles, 0..) |tri, k| {
        try expect_point(vertices[0], tri.v0);
        try expect_point(vertices[k + 1], tri.v0 + tri.e1);
        try expect_point(vertices[k + 2], tri.v0 + tri.e2);
    }
}

test "material_override ignores .mtl" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const red = try scene_state.add_material(.{ .lambertian = .{ .albedo = .{ 1.0, 0.0, 0.0, 0.0 } } });

    const result = try add_obj_bytes(
        &scene_state,
        allocator,
        @embedFile("assets/cube.obj"),
        .{ .mtls = &.{.{ .name = "cube.mtl", .bytes = @embedFile("assets/cube.mtl") }} },
        .{ .material_override = red },
    );

    try std.testing.expectEqual(@as(usize, 0), result.materials);
    try std.testing.expectEqual(@as(usize, 1), result.meshes);
    try std.testing.expectEqual(@as(usize, 1), scene_state.materials.items.len);

    for (scene_state.meshes.items[0]) |tri| {
        try std.testing.expectEqual(scene_state.materials.items[0], tri.mat);
    }
}

test "fit_size scales the longest axis and centres the box on the origin" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    // 10 x 20 in XY plane, deliberately off origin.
    const src =
        "v 5 10 0\nv 15 10 0\nv 5 30 0\n" ++
        "f 1 2 3\n";

    _ = try add_obj_bytes(&scene_state, allocator, src, .{}, .{ .fit_size = 2.0 });

    const bounds = scene_bounds(&scene_state);

    // longest axis (Y, extent 20) becomes 2, scale 0.1. Shorter X axis keeps
    // proportions
    try std.testing.expectApproxEqAbs(@as(f32, -0.5), bounds.min[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), bounds.max[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), bounds.min[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), bounds.max[1], 1e-5);
}

test "a mesh without materials still becomes one scene mesh" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const src =
        "v 0 0 0\nv 1 0 0\nv 0 1 0\n" ++
        "f 1 2 3\n";

    const result = try add_obj_bytes(&scene_state, allocator, src, .{}, .{});

    try std.testing.expectEqual(@as(usize, 1), result.materials);
    try std.testing.expectEqual(@as(usize, 1), result.meshes);
    try std.testing.expectEqual(@as(usize, 1), result.triangles);
}

fn expect_point(expected: Point3, actual: Point3) !void {
    try std.testing.expectApproxEqAbs(expected[0], actual[0], 1e-6);
    try std.testing.expectApproxEqAbs(expected[1], actual[1], 1e-6);
    try std.testing.expectApproxEqAbs(expected[2], actual[2], 1e-6);
}

fn scene_bounds(scene_state: *const Scene) Aabb {
    var bounds = Aabb.empty();
    for (scene_state.meshes.items) |triangles| {
        for (triangles) |*tri| bounds = bounds.union_with(tri.bounding_box());
    }
    return bounds;
}

fn test_io() std.Io {
    const S = struct {
        var threaded = std.Io.Threaded.init_single_threaded;
    };
    return S.threaded.io();
}

test "the shipped Cornell box loads as eight meshes with one light" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const result = try add_obj_file_in(std.Io.Dir.cwd(), &scene_state, test_io(), allocator, "scenes/Cornell_boxes/CornellBox-Original.obj", .{});

    try std.testing.expectEqual(@as(usize, 9), result.materials);
    try std.testing.expectEqual(@as(usize, 8), result.meshes);
    // 18 quads, fan triangulated.
    try std.testing.expectEqual(@as(usize, 36), result.triangles);

    try scene_state.finalize();

    try std.testing.expectEqual(@as(usize, 2), scene_state.world.lights.len);
    try std.testing.expectApproxEqAbs(@as(f32, 0.47 * 0.38), scene_state.world.light_area, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 17.0), scene_state.world.lights[0].emission[0], 1e-6);

    try std.testing.expect(!scene_state.world.simple_materials);
}

test "invalid indices are rejected instead of trapping" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const src =
        "v 0 0 0\nv 1 0 0\nv 0 1 0\n" ++
        "f 1 2 9\n";

    try std.testing.expectError(error.InvalidPosition, add_obj_bytes(&scene_state, allocator, src, .{}, .{}));
}
