const std = @import("std");

const core = @import("core.zig");
const Vec3 = core.Vec3;

const CameraConfig = @import("camera.zig").CameraConfig;
const scene = @import("scene.zig");
const Scene = scene.Scene;
const MaterialId = scene.MaterialId;
const Material = @import("material.zig").Material;
const obj_scene = @import("obj_scene.zig");

/// ZON lacks a vector with 4 lanes. Scene files use 3 element arrays. Loaders
/// widen them to `Vec3`.
pub const Vec = [3]f32;

pub const CameraSpec = struct {
    lookfrom: Vec = .{ 0.0, 0.0, 0.0 },
    lookat: Vec = .{ 0.0, 0.0, -1.0 },
    vup: Vec = .{ 0.0, 1.0, 0.0 },
    vfov: f32 = 90.0,
};

pub const MaterialSpec = union(enum) {
    lambertian: struct {
        albedo: Vec = .{ 0.8, 0.8, 0.8 },
    },
    metal: struct {
        albedo: Vec = .{ 0.8, 0.8, 0.8 },
        fuzz: f32 = 0.0,
    },
    dielectric: struct {
        ior: f32 = 1.5,
    },
    emissive: struct {
        color: Vec = .{ 1.0, 1.0, 1.0 },
    },
    transparent: struct {
        albedo: Vec = .{ 1.0, 1.0, 1.0 },
        opacity: f32 = 1.0,
    },
};

pub const ObjectSpec = union(enum) {
    sphere: struct {
        center: Vec,
        radius: f32,
        material: u16 = 0,
    },
    quad: struct {
        a: Vec,
        b: Vec,
        c: Vec,
        d: Vec,
        material: u16 = 0,
    },
    box: struct {
        min: Vec,
        max: Vec,
        material: u16 = 0,
    },
    mesh: struct {
        path: []const u8,
        /// Forces one scene material on every face. Null uses OBJ `.mtl`
        /// materials.
        material: ?u16 = null,
        scale: f32 = 1.0,
        translate: Vec = .{ 0.0, 0.0, 0.0 },
        fit_size: ?f32 = null,
    },
};

/// Whole `.zon` file. Every field optional. Minimal scene is object list only.
pub const SceneSpec = struct {
    camera: CameraSpec = .{},
    /// Color for escaped rays. Null keeps sky gradient.
    background: ?Vec = null,
    materials: []const MaterialSpec = &.{},
    objects: []const ObjectSpec = &.{},
};

pub const LoadedScene = struct {
    camera: CameraConfig,
    /// Flat background from scene file, null for sky gradient.
    background: ?Vec3 = null,
    obj_materials: usize = 0,
    meshes: usize = 0,
    triangles: usize = 0,
};

/// Loads `.zon` file and referenced meshes into `scene_state`.
pub fn load(
    scene_state: *Scene,
    io: std.Io,
    gpa: std.mem.Allocator,
    path: []const u8,
) !LoadedScene {
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(source);

    const dir_path = std.fs.path.dirname(path) orelse ".";
    const dir = std.Io.Dir.cwd().openDir(io, dir_path, .{}) catch
        return error.InvalidSceneDirectory;
    defer dir.close(io);

    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return build_scene(scene_state, io, gpa, dir, source, &diagnostics) catch |err| {
        if (err == error.SceneParse) diagnostics.log(path);
        return err;
    };
}

/// Builds scene from ZON bytes without parse diagnostics logging. `dir` is
/// base for mesh paths.
pub fn load_from_bytes_in(
    scene_state: *Scene,
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    source: []const u8,
) !LoadedScene {
    return build_scene(scene_state, io, gpa, dir, source, null);
}

fn build_scene(
    scene_state: *Scene,
    io: std.Io,
    gpa: std.mem.Allocator,
    dir: std.Io.Dir,
    source: []const u8,
    diagnostics_out: ?*std.zon.parse.Diagnostics,
) !LoadedScene {
    var local_diagnostics: std.zon.parse.Diagnostics = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const source_z = try gpa.dupeSentinel(u8, source, 0);
    defer gpa.free(source_z);

    const spec = std.zon.parse.fromSlice(SceneSpec, .{
        .gpa = gpa,
        .arena = arena,
        .source = source_z,
        .diagnostics = diagnostics_out orelse &local_diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return error.SceneParse,
    };

    var loaded: LoadedScene = .{
        .camera = .{
            .lookfrom = widen(spec.camera.lookfrom),
            .lookat = widen(spec.camera.lookat),
            .vup = widen(spec.camera.vup),
            .vfov_degrees = spec.camera.vfov,
        },
        .background = if (spec.background) |bg| widen(bg) else null,
    };

    const ids = try arena.alloc(MaterialId, spec.materials.len);
    for (spec.materials, ids) |spec_material, *id| {
        id.* = try scene_state.add_material(to_material(spec_material));
    }

    for (spec.objects) |object| {
        switch (object) {
            .sphere => |s| {
                try scene_state.add_sphere(widen(s.center), s.radius, try material_id(ids, s.material));
            },
            .quad => |q| {
                _ = try scene_state.add_quad(
                    widen(q.a),
                    widen(q.b),
                    widen(q.c),
                    widen(q.d),
                    try material_id(ids, q.material),
                );
                loaded.meshes += 1;
            },
            .box => |b| {
                _ = try scene_state.add_box(widen(b.min), widen(b.max), try material_id(ids, b.material));
                loaded.meshes += 1;
            },
            .mesh => |m| {
                const result = try obj_scene.add_obj_file_in(dir, scene_state, io, gpa, m.path, .{
                    .scale = m.scale,
                    .translate = widen(m.translate),
                    .fit_size = m.fit_size,
                    .material_override = if (m.material) |index| try material_id(ids, index) else null,
                });
                loaded.obj_materials += result.materials;
                loaded.meshes += result.meshes;
                loaded.triangles += result.triangles;
            },
        }
    }

    return loaded;
}

fn material_id(ids: []const MaterialId, index: u16) !MaterialId {
    if (@as(usize, index) >= ids.len) return error.InvalidMaterial;
    return ids[index];
}

fn to_material(spec: MaterialSpec) Material {
    return switch (spec) {
        .lambertian => |m| .{ .lambertian = .{ .albedo = widen(m.albedo) } },
        .metal => |m| .{ .metal = .{ .albedo = widen(m.albedo), .fuzz = m.fuzz } },
        .dielectric => |m| .{ .dielectric = .{ .ior = m.ior } },
        .emissive => |m| .{ .emissive = .{ .color = widen(m.color) } },
        .transparent => |m| .{ .transparent = .{ .albedo = widen(m.albedo), .opacity = m.opacity } },
    };
}

fn widen(v: Vec) Vec3 {
    return .{ v[0], v[1], v[2], 0.0 };
}

fn test_io() std.Io {
    const S = struct {
        var threaded = std.Io.Threaded.init_single_threaded;
    };
    return S.threaded.io();
}

test "parses camera, materials and primitives from ZON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const src =
        \\.{
        \\    .camera = .{
        \\        .lookfrom = .{ 1.0, 2.0, 3.0 },
        \\        .lookat = .{ 0.0, 0.0, -1.0 },
        \\        .vfov = 60.0,
        \\    },
        \\    .materials = .{
        \\        .{ .lambertian = .{ .albedo = .{ 0.8, 0.2, 0.2 } } },
        \\        .{ .metal = .{ .albedo = .{ 0.9, 0.9, 0.9 }, .fuzz = 0.1 } },
        \\        .{ .dielectric = .{ .ior = 1.5 } },
        \\    },
        \\    .objects = .{
        \\        .{ .sphere = .{ .center = .{ 0.0, 0.0, -1.0 }, .radius = 0.5, .material = 0 } },
        \\        .{ .quad = .{
        \\            .a = .{ -1.0, -1.0, -2.0 },
        \\            .b = .{ 1.0, -1.0, -2.0 },
        \\            .c = .{ 1.0, 1.0, -2.0 },
        \\            .d = .{ -1.0, 1.0, -2.0 },
        \\            .material = 1,
        \\        } },
        \\        .{ .box = .{ .min = .{ 0.0, 0.0, 0.0 }, .max = .{ 1.0, 1.0, 1.0 }, .material = 2 } },
        \\    },
        \\}
    ;

    const loaded = try load_from_bytes_in(&scene_state, test_io(), allocator, std.Io.Dir.cwd(), src);

    try std.testing.expectEqual(@as(usize, 3), scene_state.materials.items.len);
    try std.testing.expectEqual(@as(usize, 2), loaded.meshes);
    try std.testing.expectEqual(@as(usize, 0), loaded.triangles);

    try std.testing.expectApproxEqAbs(@as(f32, 1.0), loaded.camera.lookfrom[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), loaded.camera.lookfrom[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), loaded.camera.lookfrom[2], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 60.0), loaded.camera.vfov_degrees, 1e-6);

    try std.testing.expect(scene_state.materials.items[0].* == .lambertian);
    try std.testing.expect(scene_state.materials.items[1].* == .metal);
    try std.testing.expect(scene_state.materials.items[2].* == .dielectric);

    try scene_state.finalize();
    var triangles: usize = 0;
    for (scene_state.meshes.items) |tris| triangles += tris.len;
    try std.testing.expectEqual(@as(usize, 14), triangles);
}

test "an unknown material index is a clean error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const src =
        \\.{
        \\    .materials = .{ .{ .lambertian = .{} } },
        \\    .objects = .{
        \\        .{ .sphere = .{ .center = .{ 0, 0, -1 }, .radius = 0.5, .material = 3 } },
        \\    },
        \\}
    ;

    try std.testing.expectError(
        error.InvalidMaterial,
        load_from_bytes_in(&scene_state, test_io(), allocator, std.Io.Dir.cwd(), src),
    );
}

test "malformed ZON reports a parse error" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const src =
        \\.{
        \\    .objects = .{
        \\        .{ .sphere = .{ .center = .{ 0, 0, -1 }, .radius = } },
        \\    },
        \\}
    ;

    try std.testing.expectError(
        error.SceneParse,
        load_from_bytes_in(&scene_state, test_io(), allocator, std.Io.Dir.cwd(), src),
    );
}

test "empty scene files are valid" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const loaded = try load_from_bytes_in(&scene_state, test_io(), allocator, std.Io.Dir.cwd(), ".{}");

    try std.testing.expectEqual(@as(usize, 0), scene_state.materials.items.len);
    try std.testing.expectEqual(@as(usize, 0), loaded.meshes);
    try std.testing.expectApproxEqAbs(@as(f32, 90.0), loaded.camera.vfov_degrees, 1e-6);
    try std.testing.expect(loaded.background == null);
}

test "background color is parsed" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const loaded = try load_from_bytes_in(
        &scene_state,
        test_io(),
        allocator,
        std.Io.Dir.cwd(),
        ".{ .background = .{ 0.1, 0.2, 0.3 } }",
    );

    try std.testing.expect(loaded.background != null);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), loaded.background.?[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), loaded.background.?[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), loaded.background.?[2], 1e-6);
}

test "mesh paths and mtllib names resolve against the scene directory" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    const io = test_io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.writeFile(io, .{
        .sub_path = "mesh.obj",
        .data =
        \\mtllib mesh.mtl
        \\v 0 0 0
        \\v 1 0 0
        \\v 0 1 0
        \\usemtl paint
        \\f 1 2 3
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "mesh.mtl",
        .data =
        \\newmtl paint
        \\Kd 0.2 0.4 0.8
        ,
    });

    var scene_state = Scene.init(allocator);
    defer scene_state.deinit();

    const src =
        \\.{
        \\    .objects = .{
        \\        .{ .mesh = .{ .path = "mesh.obj", .fit_size = 2.0 } },
        \\    },
        \\}
    ;

    const loaded = try load_from_bytes_in(&scene_state, io, allocator, tmp.dir, src);

    try std.testing.expectEqual(@as(usize, 1), loaded.triangles);
    try std.testing.expectEqual(@as(usize, 1), loaded.meshes);
    try std.testing.expectEqual(@as(usize, 2), loaded.obj_materials);

    try scene_state.finalize();
}
