const std = @import("std");

const core = @import("core.zig");
const Vec3 = core.Vec3;
const Ray = core.Ray;
const Interval = core.Interval;

const Aabb = @import("aabb.zig").Aabb;
const HitRecord = @import("hit_record.zig").HitRecord;
const Primitive = @import("primitive.zig").Primitive;
const Triangle = @import("triangle.zig").Triangle;
const Material = @import("material.zig").Material;

const sah_bins: usize = 12;
/// Caps build depth to bound traversal stack and recursion depth if SAH
/// splits are heavily unbalanced.
const max_tree_depth: usize = 62;
/// Deepest interior node is `max_tree_depth - 1`. Expanding it pushes two
/// children while one pending sibling can sit on each ancestor. Traversal
/// needs `max_tree_depth + 1` slots.
const traversal_stack_size: usize = max_tree_depth + 1;

/// Bounding volume hierarchy over primitive slice.
///
/// Tree stored in flat array. Primitives slice reordered to give every leaf
/// contiguous range:
///
///   Node { bounds, first, count }
///     count > 0  -> leaf, range is primitives[first..][0..count]
///     count == 0 -> interior, left child is index + 1, right is `first`
pub const Bvh = struct {
    nodes: []Node,
    primitives: []Primitive,

    /// 32 bytes: box corners with `first` and `count` packed into their
    /// padding lanes. Slab test only reads x, y, z, freeing fourth lane.
    /// Separate fields push node to 48 bytes from vector alignment of 16
    /// bytes, spreading tree over half again as many cache lines.
    pub const Node = struct {
        /// Box min, `.w` holds `first`.
        min: Vec3,
        /// Box max, `.w` holds `count`.
        max: Vec3,

        /// Box view for slab test. `.w` lanes hold index data the slab test
        /// never reads.
        inline fn bounds(self: Node) Aabb {
            return .{ .min = self.min, .max = self.max };
        }

        /// Leaf: first primitive index. Interior: right child index.
        inline fn first(self: Node) u32 {
            return @bitCast(self.min[3]);
        }

        /// Leaf primitive count. Zero marks interior node.
        inline fn count(self: Node) u32 {
            return @bitCast(self.max[3]);
        }

        inline fn init(box: Aabb, first_: u32, count_: u32) Node {
            var min = box.min;
            var max = box.max;
            min[3] = @bitCast(first_);
            max[3] = @bitCast(count_);
            return .{ .min = min, .max = max };
        }
    };

    /// Target leaf size. Tighter boxes reject more primitives before
    /// intersection tests, and node count grows to about 2n. Depth cap or zero
    /// surface area can stop subdivision with multiple primitives in a leaf.
    /// Traversal doesn't assume one primitive per leaf.
    pub const leaf_size: usize = 1;

    pub fn build(allocator: std.mem.Allocator, primitives: []Primitive) !Bvh {
        if (primitives.len == 0) {
            return .{ .nodes = &.{}, .primitives = primitives };
        }

        var builder = Builder{
            .allocator = allocator,
            .primitives = primitives,
        };
        _ = try builder.build_node(0, primitives.len, 0);

        return .{
            .nodes = try builder.nodes.toOwnedSlice(allocator),
            .primitives = primitives,
        };
    }

    /// `noinline` keeps traversal code out of `World.hit`, leaving linear path
    /// small when scene has no BVH.
    ///
    /// Children are box tested when parent is expanded. Farther one pushes
    /// first, making nearer one pop next. `closest_so_far` shrinks before far
    /// subtree visit.
    pub noinline fn hit(self: *const Bvh, r: Ray, a: f32, inv_a: f32, ray_t: Interval, rec: *HitRecord) bool {
        @setFloatMode(.optimized);
        if (self.nodes.len == 0) {
            return false;
        }

        const inv_dir = r.inv_direction();

        const Entry = struct { index: u32, entry: f32 };
        var stack: [traversal_stack_size]Entry = undefined;
        var stack_size: usize = 0;

        const root_entry = self.nodes[0].bounds().hit_distance(r, inv_dir, ray_t) orelse return false;
        stack[0] = .{ .index = 0, .entry = root_entry };
        stack_size = 1;

        var hit_anything = false;
        var closest_so_far = ray_t.max;

        while (stack_size > 0) {
            stack_size -= 1;
            const item = stack[stack_size];

            // A closer hit found after this node was pushed can make it redundant.
            if (item.entry >= closest_so_far) {
                continue;
            }

            const node = self.nodes[@as(usize, item.index)];

            if (node.count() > 0) {
                const first: usize = node.first();
                const count: usize = node.count();
                if (comptime Bvh.leaf_size == 1) {
                    if (count == 1) {
                        if (self.primitives[first].hit(r, a, inv_a, .{ .min = ray_t.min, .max = closest_so_far }, rec)) {
                            hit_anything = true;
                            closest_so_far = rec.t;
                        }
                        continue;
                    }
                }
                for (self.primitives[first..][0..count]) |*prim| {
                    if (prim.hit(r, a, inv_a, .{ .min = ray_t.min, .max = closest_so_far }, rec)) {
                        hit_anything = true;
                        closest_so_far = rec.t;
                    }
                }
                continue;
            }

            const left: u32 = item.index + 1;
            const right: u32 = node.first();
            const window: Interval = .{ .min = ray_t.min, .max = closest_so_far };
            const left_entry = self.nodes[left].bounds().hit_distance(r, inv_dir, window);
            const right_entry = self.nodes[right].bounds().hit_distance(r, inv_dir, window);

            std.debug.assert(stack_size + 2 <= stack.len);
            if (left_entry) |lt| {
                if (right_entry) |rt| {
                    if (lt <= rt) {
                        stack[stack_size] = .{ .index = right, .entry = rt };
                        stack[stack_size + 1] = .{ .index = left, .entry = lt };
                    } else {
                        stack[stack_size] = .{ .index = left, .entry = lt };
                        stack[stack_size + 1] = .{ .index = right, .entry = rt };
                    }
                    stack_size += 2;
                } else {
                    stack[stack_size] = .{ .index = left, .entry = lt };
                    stack_size += 1;
                }
            } else if (right_entry) |rt| {
                stack[stack_size] = .{ .index = right, .entry = rt };
                stack_size += 1;
            }
        }

        return hit_anything;
    }

    /// Occlusion query for shadow rays: true as soon as anything intersects
    /// segment.
    ///
    /// Unlike `hit`, `ray_t.max` stays fixed. Every node prunes against
    /// segment leading to light sample, not whole ray. Primitives use
    /// occlusion tests. Nothing here needs hit record or distance.
    pub noinline fn hit_any(self: *const Bvh, r: Ray, ray_t: Interval) bool {
        @setFloatMode(.optimized);
        if (self.nodes.len == 0) {
            return false;
        }

        const inv_dir = r.inv_direction();
        const a = core.length_squared(r.direction);

        // No separate root test: popping root runs same slab test.
        var stack: [traversal_stack_size]u32 = undefined;
        stack[0] = 0;
        var stack_size: usize = 1;

        while (stack_size > 0) {
            stack_size -= 1;
            const node_index = stack[stack_size];
            const node = self.nodes[node_index];

            if (!node.bounds().hit(r, inv_dir, ray_t)) {
                continue;
            }

            if (node.count() > 0) {
                const first: usize = node.first();
                const count: usize = node.count();
                if (comptime Bvh.leaf_size == 1) {
                    if (count == 1) {
                        if (self.primitives[first].hit_occluded(r, a, ray_t)) {
                            return true;
                        }
                        continue;
                    }
                }
                for (self.primitives[first..][0..count]) |*prim| {
                    if (prim.hit_occluded(r, a, ray_t)) {
                        return true;
                    }
                }
            } else {
                std.debug.assert(stack_size + 2 <= stack.len);
                stack[stack_size] = node.first();
                stack_size += 1;
                stack[stack_size] = node_index + 1;
                stack_size += 1;
            }
        }

        return false;
    }

    const Builder = struct {
        allocator: std.mem.Allocator,
        primitives: []Primitive,
        nodes: std.ArrayList(Bvh.Node) = .empty,

        fn build_node(self: *Builder, start: usize, count: usize, depth: usize) !u32 {
            const index: u32 = @intCast(self.nodes.items.len);
            const slot: usize = @intCast(index);
            try self.nodes.append(self.allocator, undefined);

            const slice = self.primitives[start..][0..count];
            const bounds = bounds_of(slice);
            if (count <= Bvh.leaf_size or depth >= max_tree_depth or bounds.surface_area() == 0.0) {
                self.nodes.items[slot] = Bvh.Node.init(bounds, @intCast(start), @intCast(count));
                return index;
            }

            const split = best_split(slice) orelse Split{
                .axis = longest_axis(bounds),
                .left_count = count / 2,
            };
            sort_by_axis(slice, split.axis);

            const mid = start + split.left_count;
            // Appending before recursing makes left child `index + 1`.
            _ = try self.build_node(start, mid - start, depth + 1);
            const right = try self.build_node(mid, start + count - mid, depth + 1);

            self.nodes.items[slot] = Bvh.Node.init(bounds, right, 0);
            return index;
        }
    };
};

const Split = struct {
    axis: usize,
    left_count: usize,
};

/// Bins primitive centroids along each axis and picks the split minimizing
/// `area(left) * count(left) + area(right) * count(right)` using centroid
/// bounds. Returns null when centroids have no spread on any axis, letting
/// caller fall back to median.
fn best_split(primitives: []const Primitive) ?Split {
    var centroid_bounds = Aabb.empty();
    for (primitives) |prim| {
        const c = prim.centroid();
        centroid_bounds = centroid_bounds.union_with(.{ .min = c, .max = c });
    }

    var best: ?Split = null;
    var best_cost: f32 = std.math.inf(f32);

    inline for (0..3) |axis| {
        const lo = centroid_bounds.min[axis];
        const extent = centroid_bounds.max[axis] - lo;
        if (extent > 0.0) {
            if (best_axis_split(primitives, axis, lo, extent)) |candidate| {
                if (candidate.cost < best_cost) {
                    best_cost = candidate.cost;
                    best = .{ .axis = axis, .left_count = candidate.left_count };
                }
            }
        }
    }

    return best;
}

const AxisSplit = struct {
    left_count: usize,
    cost: f32,
};

fn best_axis_split(
    primitives: []const Primitive,
    comptime axis: usize,
    lo: f32,
    extent: f32,
) ?AxisSplit {
    var bin_bounds: [sah_bins]Aabb = undefined;
    var bin_counts: [sah_bins]usize = undefined;
    for (&bin_bounds) |*b| b.* = Aabb.empty();
    for (&bin_counts) |*c| c.* = 0;

    for (primitives) |prim| {
        const c = prim.centroid();
        const t = std.math.clamp((c[axis] - lo) / extent, 0.0, 1.0);
        const bin = @min(sah_bins - 1, @as(usize, @intFromFloat(t * @as(f32, @floatFromInt(sah_bins)))));
        bin_bounds[bin] = bin_bounds[bin].union_with(Aabb.init(c, c));
        bin_counts[bin] += 1;
    }

    var left_bounds: [sah_bins]Aabb = undefined;
    var left_counts: [sah_bins]usize = undefined;
    var running_bounds = Aabb.empty();
    var running_count: usize = 0;
    for (0..sah_bins) |i| {
        if (bin_counts[i] > 0) {
            running_bounds = running_bounds.union_with(bin_bounds[i]);
            running_count += bin_counts[i];
        }
        left_bounds[i] = running_bounds;
        left_counts[i] = running_count;
    }

    var right_bounds: [sah_bins]Aabb = undefined;
    var right_counts: [sah_bins]usize = undefined;
    running_bounds = Aabb.empty();
    running_count = 0;
    var i: usize = sah_bins;
    while (i > 0) {
        i -= 1;
        if (bin_counts[i] > 0) {
            running_bounds = running_bounds.union_with(bin_bounds[i]);
            running_count += bin_counts[i];
        }
        right_bounds[i] = running_bounds;
        right_counts[i] = running_count;
    }

    var best: ?AxisSplit = null;
    var best_cost: f32 = std.math.inf(f32);
    for (0..sah_bins - 1) |split_bin| {
        const left_count = left_counts[split_bin];
        const right_count = right_counts[split_bin + 1];
        if (left_count == 0 or right_count == 0) continue;
        const cost = left_bounds[split_bin].surface_area() * @as(f32, @floatFromInt(left_count)) +
            right_bounds[split_bin + 1].surface_area() * @as(f32, @floatFromInt(right_count));
        if (cost < best_cost) {
            best_cost = cost;
            best = .{ .left_count = left_count, .cost = cost };
        }
    }
    return best;
}

fn bounds_of(primitives: []const Primitive) Aabb {
    var bounds = Aabb.empty();
    for (primitives) |prim| {
        bounds = bounds.union_with(prim.bounding_box());
    }
    return bounds;
}

fn longest_axis(bounds: Aabb) usize {
    const ex = bounds.extent(0);
    const ey = bounds.extent(1);
    const ez = bounds.extent(2);
    if (ex >= ey and ex >= ez) return 0;
    if (ey >= ez) return 1;
    return 2;
}

fn sort_by_axis(primitives: []Primitive, axis: usize) void {
    switch (axis) {
        0 => sort_axis(primitives, 0),
        1 => sort_axis(primitives, 1),
        2 => sort_axis(primitives, 2),
        else => unreachable,
    }
}

fn sort_axis(primitives: []Primitive, comptime axis: usize) void {
    const Ctx = struct {
        fn lessThan(_: void, lhs: Primitive, rhs: Primitive) bool {
            return lhs.centroid()[axis] < rhs.centroid()[axis];
        }
    };
    std.mem.sortUnstable(Primitive, primitives, {}, Ctx.lessThan);
}

/// Linear reference for differential test.
fn linear_hit(primitives: []const Primitive, r: Ray, a: f32, inv_a: f32, ray_t: Interval, rec: *HitRecord) bool {
    var hit_anything = false;
    var closest_so_far = ray_t.max;

    for (primitives) |*prim| {
        if (prim.hit(r, a, inv_a, .{ .min = ray_t.min, .max = closest_so_far }, rec)) {
            hit_anything = true;
            closest_so_far = rec.t;
        }
    }
    return hit_anything;
}

test "empty bvh never hits" {
    const bvh = try Bvh.build(std.testing.allocator, &.{});
    defer if (bvh.nodes.len > 0) std.testing.allocator.free(bvh.nodes);

    const r = Ray.init(.{ 0.0, 0.0, 0.0, 0.0 }, .{ 0.0, 0.0, -1.0, 0.0 });
    const a = core.length_squared(r.direction);
    var rec: HitRecord = undefined;
    try std.testing.expect(!bvh.hit(r, a, 1.0 / a, .{ .min = 0.001, .max = core.infinity }, &rec));
}

test "bvh matches linear traversal on random triangles" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const allocator = arena_state.allocator();

    const test_material: Material = .{ .lambertian = .{ .albedo = .{ 0.5, 0.5, 0.5, 0.0 } } };

    var prng = std.Random.DefaultPrng.init(0x5EED);
    const rand = prng.random();

    const triangle_count = 200;
    const triangles = try allocator.alloc(Triangle, triangle_count);
    const primitives = try allocator.alloc(Primitive, triangle_count);
    for (triangles, primitives) |*tri, *prim| {
        const base = Vec3{
            rand.float(f32) * 10.0 - 5.0,
            rand.float(f32) * 10.0 - 5.0,
            rand.float(f32) * 10.0 - 5.0,
            0.0,
        };
        const d1 = Vec3{
            rand.float(f32) * 1.0 + 0.1,
            rand.float(f32) * 1.0 + 0.1,
            rand.float(f32) * 1.0 + 0.1,
            0.0,
        };
        const d2 = Vec3{
            rand.float(f32) * 1.0 + 0.1,
            rand.float(f32) * 1.0 + 0.1,
            rand.float(f32) * 1.0 + 0.1,
            0.0,
        };
        tri.* = Triangle.init(base, base + d1, base + d2, &test_material);
        prim.* = .{ .triangle = tri };
    }

    const bvh = try Bvh.build(allocator, primitives);

    const ray_t: Interval = .{ .min = 0.001, .max = core.infinity };
    for (0..4000) |_| {
        const origin = Vec3{
            rand.float(f32) * 20.0 - 10.0,
            rand.float(f32) * 20.0 - 10.0,
            rand.float(f32) * 20.0 - 10.0,
            0.0,
        };
        const dir = Vec3{
            rand.float(f32) * 2.0 - 1.0,
            rand.float(f32) * 2.0 - 1.0,
            rand.float(f32) * 2.0 - 1.0,
            0.0,
        };
        const r = Ray.init(origin, dir);
        const a = core.length_squared(dir);
        const inv_a = 1.0 / a;

        var rec_linear: HitRecord = undefined;
        const hit_linear = linear_hit(primitives, r, a, inv_a, ray_t, &rec_linear);

        var rec_bvh: HitRecord = undefined;
        const hit_bvh = bvh.hit(r, a, inv_a, ray_t, &rec_bvh);

        try std.testing.expectEqual(hit_linear, hit_bvh);
        try std.testing.expectEqual(hit_linear, bvh.hit_any(r, ray_t));
        if (hit_linear) {
            try std.testing.expectApproxEqAbs(rec_linear.t, rec_bvh.t, 1e-4);
        }
    }
}
