const std = @import("std");
const chilli = @import("chilli");

const scene = @import("scene.zig");
const Scene = scene.Scene;

const scene_file = @import("scene_file.zig");

const camera = @import("camera.zig");
const Camera = camera.Camera;

const RenderContext = struct {
    io: std.Io,
    /// Storage for process lifetime of scene data (init.arena).
    scene_allocator: std.mem.Allocator,
    /// Temporary allocations: pixel buffer, CLI bookkeeping (init.gpa).
    scratch_allocator: std.mem.Allocator,
};

const RenderSettings = struct {
    width: usize,
    aspect_ratio: f32,
    samples_per_pixel: u32,
    max_bounce_depth: u32,
    output_path: []const u8,
    seed: u64,
    scene_path: []const u8,
};

fn read_render_settings(ctx: chilli.CommandContext) !RenderSettings {
    const width_i64 = try ctx.getFlag("width", i64);
    const aspect_f64 = try ctx.getFlag("aspect", f64);
    const samples = try ctx.getFlag("samples", u32);
    const depth = try ctx.getFlag("depth", u32);
    const output_path = try ctx.getFlag("output", []const u8);
    const seed_i64 = try ctx.getFlag("seed", i64);
    const scene_path = try ctx.getFlag("scene", []const u8);

    if (width_i64 <= 0) {
        return error.InvalidImageWidth;
    }
    if (samples == 0) {
        return error.InvalidSamplesPerPixel;
    }
    if (depth == 0) {
        return error.InvalidMaxBounceDepth;
    }
    if (output_path.len == 0) {
        return error.InvalidOutputPath;
    }
    if (seed_i64 < 0) {
        return error.InvalidSeed;
    }

    const aspect_f32: f32 = @floatCast(aspect_f64);
    if (!std.math.isFinite(aspect_f32) or aspect_f32 <= 0.0) {
        return error.InvalidAspectRatio;
    }

    return .{
        .width = std.math.cast(usize, width_i64) orelse
            return error.InvalidImageWidth,
        .aspect_ratio = aspect_f32,
        .samples_per_pixel = samples,
        .max_bounce_depth = depth,
        .output_path = output_path,
        .seed = @intCast(seed_i64),
        .scene_path = scene_path,
    };
}

/// Draws fresh 64 bit seed from OS source. Remaps zero: CLI treats 0 as
/// random seed.
fn random_seed(io: std.Io) u64 {
    var source: std.Random.IoSource = .{ .io = io };
    var seed_bytes: [8]u8 = undefined;
    source.interface().bytes(&seed_bytes);
    const seed = std.mem.readInt(u64, &seed_bytes, .little);
    return if (seed == 0) 1 else seed;
}

/// Fallback scene for runs without scene file.
fn build_default_scene(scene_state: *Scene) !void {
    const material_ground = try scene_state.add_material(.{ .lambertian = .{ .albedo = .{ 0.8, 0.8, 0.0, 0.0 } } });
    const material_center = try scene_state.add_material(.{ .lambertian = .{ .albedo = .{ 0.1, 0.2, 0.5, 0.0 } } });
    const material_left = try scene_state.add_material(.{ .metal = .{ .albedo = .{ 0.8, 0.8, 0.8, 0.0 } } });
    const material_right = try scene_state.add_material(.{ .metal = .{ .albedo = .{ 0.8, 0.6, 0.2, 0.0 } } });

    try scene_state.add_sphere(.{ 0.0, -100.5, -1.0, 0.0 }, 100.0, material_ground);
    try scene_state.add_sphere(.{ 0.0, 0.0, -1.2, 0.0 }, 0.5, material_center);
    try scene_state.add_sphere(.{ -1.0, -0.3, -1.0, 0.0 }, 0.5, material_left);
    try scene_state.add_sphere(.{ 1.0, 0.0, -1.0, 0.0 }, 0.5, material_right);
    try scene_state.add_sphere(.{ -1.0, 0.0, -1.0, 0.0 }, 0.3, material_right);
    try scene_state.add_sphere(.{ 0.0, 0.0, 1.2, 0.0 }, 1.0, material_center);
}

fn render_exec(ctx: chilli.CommandContext) !void {
    const data = ctx.getContextData(RenderContext) orelse
        return error.MissingRenderContext;

    const settings = try read_render_settings(ctx);

    var scene_state = Scene.init(data.scene_allocator);
    defer scene_state.deinit();

    var scene_stats: ?scene_file.LoadedScene = null;
    if (settings.scene_path.len > 0) {
        scene_stats = try scene_file.load(
            &scene_state,
            data.io,
            data.scratch_allocator,
            settings.scene_path,
        );
    } else {
        try build_default_scene(&scene_state);
    }
    try scene_state.finalize();

    var cam: Camera = .{
        .aspect_ratio = settings.aspect_ratio,
        .image_width = settings.width,
        .samples_per_pixel = settings.samples_per_pixel,
        .max_bounce_depth = settings.max_bounce_depth,
    };

    // Scene file owns camera. CLI flags control render resolution, sampling
    // and output.
    if (scene_stats) |stats| {
        cam.config = stats.camera;
        cam.background = stats.background;
    }

    const seed = if (settings.seed != 0) settings.seed else random_seed(data.io);

    var output_file = try std.Io.Dir.cwd().createFile(
        data.io,
        settings.output_path,
        .{},
    );
    defer output_file.close(data.io);

    var err_buffer: [256]u8 = undefined;
    var err_writer = std.Io.File.Writer.initStreaming(
        std.Io.File.stderr(),
        data.io,
        &err_buffer,
    );
    const stderr = &err_writer.interface;
    defer err_writer.interface.flush() catch {};

    var out_buffer: [16384]u8 = undefined;
    var file_writer = output_file.writer(data.io, &out_buffer);
    const out_file = &file_writer.interface;

    const render_start = std.Io.Clock.awake.now(data.io);
    try cam.render(data.io, data.scratch_allocator, &scene_state.world, out_file, seed);
    const render_end = std.Io.Clock.awake.now(data.io);
    const render_duration = render_start.durationTo(render_end);

    try stderr.print("Render info: \n", .{});
    try stderr.print("  - resolution: {}x{}. \n", .{ cam.image_width, cam.image_height });
    try stderr.print("  - samples per pixel: {}. \n", .{cam.samples_per_pixel});
    try stderr.print("  - ray bounce depth: {}. \n", .{cam.max_bounce_depth});
    try stderr.print("  - seed: {}. \n", .{seed});
    if (scene_stats) |stats| {
        try stderr.print("  - scene: {s} ({d} meshes, {d} triangles, {d} obj materials). \n", .{
            settings.scene_path,
            stats.meshes,
            stats.triangles,
            stats.obj_materials,
        });
    }
    try stderr.print("  - output: {s}. \n", .{settings.output_path});
    try stderr.print("Finished in {} ms. \n", .{render_duration.toMilliseconds()});
    try stderr.flush();
}

pub fn main(init: std.process.Init) !void {
    var root_cmd = try chilli.Command.init(init.gpa, .{
        .name = "zig_raytracer",
        .description = "A multithreaded path tracer written in Zig",
        .version = "v0.1.0",
        .exec = render_exec,
    });
    defer root_cmd.deinit();

    const flags = [_]chilli.Flag{
        .{
            .name = "width",
            .shortcut = 'w',
            .description = "Output image width in pixels",
            .type = .Int,
            .default_value = .{ .Int = 1920 },
        },
        .{
            .name = "aspect",
            .shortcut = 'a',
            .description = "Output aspect ratio (width / height)",
            .type = .Float,
            .default_value = .{ .Float = 16.0 / 9.0 },
        },
        .{
            .name = "samples",
            .shortcut = 's',
            .description = "Samples per pixel",
            .type = .Int,
            .default_value = .{ .Int = 500 },
        },
        .{
            .name = "depth",
            .shortcut = 'd',
            .description = "Maximum ray bounce depth",
            .type = .Int,
            .default_value = .{ .Int = 20 },
        },
        .{
            .name = "seed",
            .shortcut = 'S',
            .description = "Random seed, 0 for a fresh one",
            .type = .Int,
            .default_value = .{ .Int = 0 },
        },
        .{
            .name = "scene",
            .description = "Render a ZON scene file instead of the built-in scene",
            .type = .String,
            .default_value = .{ .String = "" },
        },
        .{
            .name = "output",
            .shortcut = 'o',
            .description = "Output PPM file path",
            .type = .String,
            .default_value = .{ .String = "output.ppm" },
        },
    };
    for (flags) |flag| try root_cmd.addFlag(flag);

    var render_context = RenderContext{
        .io = init.io,
        .scene_allocator = init.arena.allocator(),
        .scratch_allocator = init.gpa,
    };

    try root_cmd.run(init.minimal.args, @ptrCast(&render_context));
}

test {
    _ = @import("core.zig");
    _ = @import("aabb.zig");
    _ = @import("sphere.zig");
    _ = @import("triangle.zig");
    _ = @import("mesh.zig");
    _ = @import("bvh.zig");
    _ = @import("scene.zig");
    _ = @import("camera.zig");
    _ = @import("material.zig");
    _ = @import("obj_scene.zig");
    _ = @import("scene_file.zig");
}
