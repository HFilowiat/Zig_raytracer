const std = @import("std");

const core = @import("core.zig");
const Vec3 = core.Vec3;
const Point3 = core.Point3;
const Color = core.Color;
const Ray = core.Ray;
const Interval = core.Interval;

const HitRecord = @import("hit_record.zig").HitRecord;
const scene = @import("scene.zig");
const World = scene.World;

/// 1 / pi, lambertian BRDF constant for next event estimation.
const inv_pi: f32 = 1.0 / std.math.pi;

/// Background gradient: white at sky bottom, blue at top.
const white: Vec3 = @splat(1.0);
const sky_blue: Vec3 = .{ 0.5, 0.7, 1.0, 0.0 };

const LightSample = struct {
    point: Point3,
    normal: Vec3,
};

pub const CameraConfig = struct {
    lookfrom: Point3 = .{ 0.0, 0.0, 0.0, 0.0 },
    lookat: Point3 = .{ 0.0, 0.0, -1.0, 0.0 },
    vup: Vec3 = .{ 0.0, 1.0, 0.0, 0.0 },
    vfov_degrees: f32 = 90.0,
};

/// Guards against `@intFromFloat` overflow from extreme aspect ratio.
const max_image_dimension: f32 = 1 << 20;

pub const Camera = struct {
    aspect_ratio: f32 = 1.0,
    image_width: usize = 100,
    samples_per_pixel: u32 = 10,
    max_bounce_depth: u32 = 10,
    config: CameraConfig = .{},
    /// When set, escaped rays return this color instead of sky gradient.
    /// Enclosed scenes need it: otherwise sky leaks through openings.
    background: ?Color = null,

    image_height: usize = undefined,
    center: Point3 = undefined,
    pixel00_loc: Point3 = undefined,
    pixel_delta_u: Vec3 = undefined,
    pixel_delta_v: Vec3 = undefined,
    pixel_samples_scale: f32 = undefined,

    pub const InitError = error{ InvalidAspectRatio, InvalidFieldOfView };

    const JobContext = struct {
        cam: *Camera,
        world: *const World,
        buffer: []u8,
        row_counter: *std.atomic.Value(usize),
        total_rows: usize,
        progress: std.Progress.Node,
        seed: u64,
    };

    fn process_rows(ctx: JobContext) void {
        const cam = ctx.cam;
        while (true) {
            const y = ctx.row_counter.fetchAdd(1, .monotonic);
            if (y >= ctx.total_rows) {
                break;
            }

            cam.render_row(ctx.world, ctx.buffer, y, ctx.seed);
            ctx.progress.completeOne();
        }
    }

    /// Selects `ray_color` instantiation per row. Scenes with simple
    /// materials compile out emission and next event estimation.
    fn render_row(self: *const Camera, world: *const World, buffer: []u8, y: usize, seed: u64) void {
        if (world.simple_materials) {
            self.render_row_impl(world, true, buffer, y, seed);
        } else {
            self.render_row_impl(world, false, buffer, y, seed);
        }
    }

    fn render_row_impl(
        self: *const Camera,
        world: *const World,
        comptime simple_materials: bool,
        buffer: []u8,
        y: usize,
        seed: u64,
    ) void {
        @setFloatMode(.optimized);
        core.seed_row(seed, y);

        for (0..self.image_width) |x| {
            var pixel_color: Color = @splat(0.0);
            for (0..self.samples_per_pixel) |_| {
                const r = self.get_ray(x, y);
                pixel_color = pixel_color + self.ray_color(r, self.max_bounce_depth, world, simple_materials);
            }
            pixel_color = pixel_color * core.splat(self.pixel_samples_scale);
            const idx = (y * self.image_width + x) * 3;
            buffer[idx..][0..3].* = core.color_to_bytes(pixel_color);
        }
    }

    pub fn render(
        self: *Camera,
        io: std.Io,
        allocator: std.mem.Allocator,
        world: *const World,
        writer: anytype,
        seed: u64,
    ) !void {
        try self.init();

        try writer.print("P6\n{0} {1}\n255\n", .{ self.image_width, self.image_height });

        const progress = std.Progress.start(io, .{ .root_name = "render" });
        defer progress.end();

        const rows = progress.start("rows", self.image_height);
        defer rows.end();

        const total_pixels = self.image_height * self.image_width;

        var row_counter: std.atomic.Value(usize) = .init(0);

        const num_threads = std.Thread.getCpuCount() catch 1;

        const pixel_bytes = try allocator.alloc(u8, total_pixels * 3);
        defer allocator.free(pixel_bytes);

        const ctx = JobContext{
            .cam = self,
            .world = world,
            .buffer = pixel_bytes,
            .row_counter = &row_counter,
            .total_rows = self.image_height,
            .progress = rows,
            .seed = seed,
        };

        var group: std.Io.Group = .init;
        defer group.cancel(io);

        for (0..num_threads) |_| {
            try group.concurrent(io, process_rows, .{ctx});
        }

        try group.await(io);

        try writer.writeAll(pixel_bytes);
        try writer.flush();
    }

    fn init(self: *Camera) InitError!void {
        std.debug.assert(self.image_width > 0);
        std.debug.assert(self.samples_per_pixel > 0);

        const image_height_float: f32 = @as(f32, @floatFromInt(self.image_width)) / self.aspect_ratio;
        if (!std.math.isFinite(image_height_float) or image_height_float > max_image_dimension) {
            return error.InvalidAspectRatio;
        }
        self.image_height = @max(1, @as(usize, @intFromFloat(image_height_float)));

        if (self.config.vfov_degrees <= 0.0 or self.config.vfov_degrees >= 180.0) {
            return error.InvalidFieldOfView;
        }

        self.pixel_samples_scale = 1.0 / @as(f32, @floatFromInt(self.samples_per_pixel));

        // Build viewport from position, target + vfov
        // (Ray Tracing in One Weekend, section 11).
        const theta = std.math.degreesToRadians(self.config.vfov_degrees);
        const viewport_height: f32 = 2.0 * @tan(theta * 0.5);
        const viewport_width: f32 = viewport_height * self.aspect_ratio;

        self.center = self.config.lookfrom;

        const w = core.normalize(self.config.lookfrom - self.config.lookat);
        const u = core.normalize(core.cross(self.config.vup, w));
        const v = core.cross(w, u);

        const viewport_u = u * core.splat(viewport_width);
        const viewport_v = v * core.splat(-viewport_height);

        const width: f32 = @floatFromInt(self.image_width);
        const height: f32 = @floatFromInt(self.image_height);
        self.pixel_delta_u = viewport_u / core.splat(width);
        self.pixel_delta_v = viewport_v / core.splat(height);

        const focal_length: f32 = 1.0;
        const viewport_upper_left = self.center - w * core.splat(focal_length) - viewport_u / core.splat(2.0) - viewport_v / core.splat(2.0);

        self.pixel00_loc = viewport_upper_left + self.pixel_delta_u * core.splat(0.5) + self.pixel_delta_v * core.splat(0.5);
    }

    /// Jitters inside pixel. Samples form box filter.
    inline fn sample_square() Vec3 {
        return .{
            core.uniform(-0.5, 0.5),
            core.uniform(-0.5, 0.5),
            0.0,
            0.0,
        };
    }

    inline fn get_ray(self: *const Camera, x: usize, y: usize) Ray {
        @setFloatMode(.optimized);
        const offset = sample_square();

        const x_float: f32 = @as(f32, @floatFromInt(x));
        const y_float: f32 = @as(f32, @floatFromInt(y));

        const pixel_sample = self.pixel00_loc + self.pixel_delta_u * core.splat(x_float + offset[0]) + self.pixel_delta_v * core.splat(y_float + offset[1]);

        const ray_direction = pixel_sample - self.center;
        return Ray.init(self.center, ray_direction);
    }

    fn ray_color(
        self: *const Camera,
        r: Ray,
        depth: u32,
        world: *const World,
        comptime simple_materials: bool,
    ) Color {
        @setFloatMode(.optimized);
        var current_ray = r;
        var current_depth = depth;
        // Color gathered along path, attenuated by each material it scatters
        // off.
        var accum_color: Vec3 = @splat(1.0);
        // Direct light from next event estimation. Later bounces mustn't
        // attenuate it. Tracked apart from `accum_color`.
        var radiance: Vec3 = @splat(0.0);
        // Set when previous bounce sampled lights. Emissive hit now would
        // count same light twice.
        var last_nee: bool = false;

        while (current_depth > 0) {
            var rec: HitRecord = undefined;
            // Avoids acne on surface the ray left.
            const ray_t: Interval = .{ .min = 0.001, .max = core.infinity };

            // Computed once per bounce, not inside every primitive.
            const direction = current_ray.direction;
            const a = core.length_squared(direction);
            const inv_a = 1.0 / a;

            if (world.hit(current_ray, a, inv_a, ray_t, &rec)) {
                if (comptime !simple_materials) {
                    if (rec.mat.emitted()) |emitted| {
                        // Camera ray or specular bounce reaches here without
                        // sampling lights. This hit is only estimate of their
                        // contribution.
                        if (current_depth == depth or !last_nee) return radiance + accum_color * emitted;
                        return radiance;
                    }

                    last_nee = false;
                    // Only diffuse surfaces get direct light. Small emitter is
                    // otherwise found by chance, which is most noise in enclosed
                    // scenes.
                    if (rec.mat.diffuse_albedo()) |albedo| {
                        if (world.lights.len != 0) {
                            radiance += accum_color * direct_light(world, rec.p, rec.normal, albedo);
                            last_nee = true;
                        }
                    }
                }

                var attenuation: Color = undefined;
                var scattered: Ray = undefined;
                const scattered_ok = if (comptime simple_materials)
                    rec.mat.scatter_simple(current_ray, rec.p, rec.normal, &attenuation, &scattered)
                else
                    rec.mat.scatter(current_ray, rec.p, rec.normal, rec.front_face, &attenuation, &scattered);

                if (!scattered_ok) return radiance;

                accum_color = accum_color * attenuation;
                current_ray = scattered;
                current_depth -= 1;
            } else {
                if (self.background) |background| return radiance + accum_color * background;

                const unit_direction = direction * core.splat(1.0 / @sqrt(a));
                const a_sky = 0.5 * (unit_direction[1] + 1.0);
                const sky = white * core.splat(1.0 - a_sky) + sky_blue * core.splat(a_sky);
                return radiance + accum_color * sky;
            }
        }

        return radiance;
    }
};

/// Next event estimation with one sample for diffuse surface at `p`.
///
/// Picks emitter proportional to area, samples uniform point, traces shadow
/// ray. Result includes surface BRDF. Caller only multiplies it by path
/// throughput.
fn direct_light(
    world: *const World,
    p: Point3,
    normal: Vec3,
    albedo: Color,
) Color {
    @setFloatMode(.optimized);

    const lights = world.lights;
    if (lights.len == 0 or world.light_area <= 0.0) return @splat(0.0);

    // Pick weighted by area. Combined density over every emitter is
    // 1 / `light_area`.
    const pick = core.uniform(0.0, world.light_area);
    var index: usize = 0;
    var area_so_far: f32 = 0.0;
    while (index + 1 < lights.len) : (index += 1) {
        area_so_far += lights[index].area;
        if (pick < area_so_far) break;
    }
    const light = lights[index];

    const sample: LightSample = switch (light.shape) {
        .triangle => |tri| blk: {
            // Uniform barycentric point by area.
            var b1 = @sqrt(core.uniform(0.0, 1.0));
            var b2 = core.uniform(0.0, 1.0);
            if (b1 + b2 > 1.0) {
                b1 = 1.0 - b1;
                b2 = 1.0 - b2;
            }
            break :blk .{
                .point = tri.v0 + tri.e1 * core.splat(b1) + tri.e2 * core.splat(b2),
                .normal = tri.normal,
            };
        },
        .sphere => |s| blk: {
            const n = core.random_unit();
            break :blk .{
                .point = s.center + n * core.splat(s.radius),
                .normal = n,
            };
        },
    };

    // Shadow direction stays unnormalised: t = 1 lands on sampled point.
    // Shadow interval can then exclude emitter itself.
    const to_light = sample.point - p;
    const dist_sq = core.length_squared(to_light);
    if (dist_sq <= 0.0) return @splat(0.0);

    // cos(theta) = dot(n, d) / |d|. Kept unnormalised for shadow ray.
    const cos_surface = core.dot(normal, to_light);
    if (cos_surface <= 0.0) return @splat(0.0);
    const cos_light = @abs(core.dot(sample.normal, to_light));
    if (cos_light <= 0.0) return @splat(0.0);

    const dist = @sqrt(dist_sq);
    const cos_surface_norm = cos_surface / dist;

    const shadow_ray = Ray.init(p, to_light);
    const shadow_t: Interval = .{ .min = 0.001, .max = 0.999 };
    if (world.hit_any(shadow_ray, shadow_t)) return @splat(0.0);

    // (albedo / pi) * Le * cos_s * Omega, where Omega is projected solid angle
    // emitter covers. Area sampling produces area * cos_l / dist^2, which
    // diverges when light is closer than its own size. A hemisphere covers at
    // most pi. Cap it to avoid white fireflies.
    const projected = @min(world.light_area * (cos_light / dist) / dist_sq, std.math.pi);
    const scale = inv_pi * cos_surface_norm * projected;
    return albedo * light.emission * core.splat(scale);
}

test "image height is set with the correct aspect ratio" {
    var cam: Camera = .{ .image_width = 1920, .aspect_ratio = 16.0 / 9.0 };
    try cam.init();
    try std.testing.expectEqual(@as(usize, 1080), cam.image_height);

    var narrow: Camera = .{ .image_width = 100, .aspect_ratio = 4.0 };
    try narrow.init();
    try std.testing.expectEqual(@as(usize, 25), narrow.image_height);
}

test "invalid camera settings are rejected" {
    var bad_aspect: Camera = .{ .image_width = 100, .aspect_ratio = 0.0 };
    try std.testing.expectError(error.InvalidAspectRatio, bad_aspect.init());

    var bad_fov: Camera = .{ .image_width = 100, .aspect_ratio = 1.0 };
    bad_fov.config.vfov_degrees = 180.0;
    try std.testing.expectError(error.InvalidFieldOfView, bad_fov.init());
}

test "camera looks from lookfrom toward lookat" {
    var cam: Camera = .{
        .image_width = 101,
        .aspect_ratio = 1.0,
        .samples_per_pixel = 1,
        .max_bounce_depth = 1,
        .config = .{
            .lookfrom = .{ 5.0, 5.0, 5.0, 0.0 },
            .lookat = .{ 0.0, 0.0, 0.0, 0.0 },
        },
    };
    try cam.init();

    try std.testing.expectEqualDeep(@as(Vec3, .{ 5.0, 5.0, 5.0, 0.0 }), cam.center);

    const r = cam.get_ray(cam.image_width / 2, cam.image_height / 2);
    const forward = core.normalize(Vec3{ -5.0, -5.0, -5.0, 0.0 });
    const ray_direction = core.normalize(r.direction);
    try std.testing.expect(core.dot(ray_direction, forward) > 0.99);
}

test "seeded row rendering is reproducible" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = scene.Scene.init(allocator);
    defer scene_state.deinit();

    const lambertian = try scene_state.add_material(.{ .lambertian = .{ .albedo = .{ 0.8, 0.8, 0.0, 0.0 } } });
    const metal = try scene_state.add_material(.{ .metal = .{ .albedo = .{ 0.8, 0.6, 0.2, 0.0 } } });
    try scene_state.add_sphere(.{ 0.0, -100.5, -1.0, 0.0 }, 100.0, lambertian);
    try scene_state.add_sphere(.{ 0.0, 0.0, -1.2, 0.0 }, 0.5, lambertian);
    try scene_state.add_sphere(.{ 1.0, 0.0, -1.0, 0.0 }, 0.5, metal);

    var cam: Camera = .{
        .image_width = 16,
        .aspect_ratio = 1.0,
        .samples_per_pixel = 4,
        .max_bounce_depth = 4,
    };
    try cam.init();

    const size = cam.image_width * cam.image_height * 3;
    const first = try allocator.alloc(u8, size);
    const second = try allocator.alloc(u8, size);
    const different = try allocator.alloc(u8, size);

    for (0..cam.image_height) |y| cam.render_row(&scene_state.world, first, y, 1234);
    for (0..cam.image_height) |y| cam.render_row(&scene_state.world, second, y, 1234);
    for (0..cam.image_height) |y| cam.render_row(&scene_state.world, different, y, 4321);

    try std.testing.expectEqualSlices(u8, first, second);
    try std.testing.expect(!std.mem.eql(u8, first, different));
}

test "a flat background replaces the sky" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var scene_state = scene.Scene.init(allocator);
    defer scene_state.deinit();
    try scene_state.finalize();

    var cam: Camera = .{
        .image_width = 4,
        .aspect_ratio = 1.0,
        .samples_per_pixel = 1,
        .max_bounce_depth = 1,
        .background = .{ 1.0, 0.0, 0.0, 0.0 },
    };
    try cam.init();

    const pixels = try allocator.alloc(u8, cam.image_width * cam.image_height * 3);
    for (0..cam.image_height) |y| cam.render_row(&scene_state.world, pixels, y, 1);

    var window = std.mem.window(u8, pixels, 3, 3);
    while (window.next()) |pixel| {
        try std.testing.expectEqual(@as(u8, 255), pixel[0]);
        try std.testing.expectEqual(@as(u8, 0), pixel[1]);
        try std.testing.expectEqual(@as(u8, 0), pixel[2]);
    }
}

/// Floor at y = 0 with 2 x 2 emissive panel at y = 2. Optional occluder blocks
/// every shadow ray from origin.
fn build_nee_scene(allocator: std.mem.Allocator, occluder: bool) !scene.Scene {
    var s = scene.Scene.init(allocator);
    errdefer s.deinit();

    const wall = try s.add_material(.{ .lambertian = .{ .albedo = .{ 0.8, 0.8, 0.8, 0.0 } } });
    const glow = try s.add_material(.{ .emissive = .{ .color = .{ 10.0, 10.0, 10.0, 0.0 } } });

    _ = try s.add_quad(
        .{ -2.0, 0.0, -2.0, 0.0 },
        .{ 2.0, 0.0, -2.0, 0.0 },
        .{ 2.0, 0.0, 2.0, 0.0 },
        .{ -2.0, 0.0, 2.0, 0.0 },
        wall,
    );
    _ = try s.add_quad(
        .{ -1.0, 2.0, -1.0, 0.0 },
        .{ 1.0, 2.0, -1.0, 0.0 },
        .{ 1.0, 2.0, 1.0, 0.0 },
        .{ -1.0, 2.0, 1.0, 0.0 },
        glow,
    );
    if (occluder) {
        _ = try s.add_quad(
            .{ -4.0, 0.5, -4.0, 0.0 },
            .{ 4.0, 0.5, -4.0, 0.0 },
            .{ 4.0, 0.5, 4.0, 0.0 },
            .{ -4.0, 0.5, 4.0, 0.0 },
            wall,
        );
    }

    try s.finalize();
    return s;
}

test "next event estimation samples the lights and respects occlusion" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    var lit = try build_nee_scene(allocator, false);
    defer lit.deinit();

    try std.testing.expectEqual(@as(usize, 2), lit.world.lights.len);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), lit.world.light_area, 1e-4);

    const p: Point3 = .{ 0.0, 0.0, 0.0, 0.0 };
    const up: Vec3 = .{ 0.0, 1.0, 0.0, 0.0 };
    const albedo: Color = .{ 0.8, 0.8, 0.8, 0.0 };

    // Enough samples for area weighted pick to try both triangles.
    var sum: f32 = 0.0;
    for (0..32) |_| {
        const direct = direct_light(&lit.world, p, up, albedo);
        try std.testing.expect(std.math.isFinite(direct[0]));
        sum += direct[0];
    }
    try std.testing.expect(sum > 0.0);

    var blocked = try build_nee_scene(allocator, true);
    defer blocked.deinit();
    for (0..32) |_| {
        const direct = direct_light(&blocked.world, p, up, albedo);
        try std.testing.expectEqual(@as(f32, 0.0), direct[0]);
    }
}
