//! Where a mesh's drawn bones are, learned by watching animated meshes.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Reflection = @import("Reflection.zig");
const math = @import("wraith_math").Wraith.Math;

const TArray = Reflection.TArray;
const gpa = sdk.allocator;
const Mat4d = math.Mat4d;
const Vec3d = math.Vec3d;

/// More than this isn't a skeleton.
pub const most_bones = 1 << 16;

/// Frames with no second array before taking it there's one.
const single_after = 120;

const flip_votes = 16;

/// Frames on one mesh before trying another, as some never swap.
const stall_after = 300;

/// An FTransform, as floats before UE5 and doubles after.
pub const Layout = struct {
    doubles: bool,

    pub fn size(l: Layout) usize {
        return if (l.doubles) 0x60 else 0x30;
    }

    pub fn read(l: Layout, at: usize) Mat4d {
        var v: [12]f64 = undefined;
        if (l.doubles) v = @as(*align(1) const [12]f64, @ptrFromInt(at)).* else for (&v, @as(*align(1) const [12]f32, @ptrFromInt(at)).*) |*o, x| {
            o.* = x;
        }
        return .transform(.{ .x = v[4], .y = v[5], .z = v[6] }, .{ .x = v[0], .y = v[1], .z = v[2], .w = v[3] }, .{ .x = v[8], .y = v[9], .z = v[10] });
    }

    pub fn write(l: Layout, at: usize, m: Mat4d) void {
        const t = m.getTranslation();
        const r = m.rotation();
        const s: Vec3d = .{ .x = m.row(0).xyz().length(), .y = m.row(1).xyz().length(), .z = m.row(2).xyz().length() };
        const v = [12]f64{ r.x, r.y, r.z, r.w, t.x, t.y, t.z, 0, s.x, s.y, s.z, 0 };
        if (l.doubles) @as(*align(1) [12]f64, @ptrFromInt(at)).* = v else for (@as(*align(1) [12]f32, @ptrFromInt(at)), v) |*o, x| {
            o.* = @floatCast(x);
        }
    }

    /// A unit rotation and a scale that isn't flat. Read with checks.
    pub fn plausible(l: Layout, ue: *const Reflection, at: usize) bool {
        var buf: [0x60]u8 = undefined;
        if (!ue.mem.bytes(at, buf[0..l.size()])) return false;
        const m = l.read(@intFromPtr(&buf));
        var q: [4]f64 = undefined;
        if (l.doubles) q = std.mem.bytesAsValue([4]f64, buf[0..32]).* else for (&q, std.mem.bytesAsValue([4]f32, buf[0..16]).*) |*o, x| {
            o.* = x;
        }
        const len = @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
        if (@abs(len - 1) > 0.01) return false;
        const s = m.row(0).xyz().length();
        return s > 0.001 and s < 1000;
    }
};

/// A mesh's bones, read afresh each time, as Unreal swaps whole arrays around.
pub const Array = struct { data: usize, count: u32 };

/// What follows the bone arrays, watched for the 0 and 1 buffer indexes swapping.
const Probe = struct {
    const slots = 116;
    const enough = 30;

    samples: u32 = 0,
    last: [slots]i32 = undefined,

    /// Only ever 0 or 1.
    flag: [slots]bool = @splat(true),

    /// Changed between samples.
    flips: [slots]u32 = @splat(0),

    /// This and the next always differ.
    differs: [slots]bool = @splat(true),

    fn add(p: *Probe, values: [slots]i32) void {
        for (values, 0..) |v, k| {
            if (v != 0 and v != 1) p.flag[k] = false;
            if (p.samples > 0 and v != p.last[k]) p.flips[k] += 1;
            if (k + 1 < slots and v == values[k + 1]) p.differs[k] = false;
        }
        p.last = values;
        p.samples += 1;
    }

    /// The first of the pair, editable then read.
    fn pick(p: *const Probe) ?usize {
        for (0..slots - 1) |k| {
            if (p.flag[k] and p.flag[k + 1] and p.differs[k] and p.flips[k] >= 2) return k;
        }
        return null;
    }
};

const Bones = @This();

ue: *const Reflection,
layout: Layout,

/// Where `USkinnedMeshComponent`'s fields start.
from: usize,

to: usize,

/// Where `USkeletalMeshComponent`'s fields start, for `RequiredBones`.
skeletal_from: usize = 0,

skeletal_to: usize = 0,

/// `RequiredBones`, a sorted `TArray<u16>`, once found.
required: ?usize = null,

required_tries: u32 = 0,

/// Where the two arrays are.
arrays: ?usize = null,

/// `CurrentReadComponentTransforms`, with the editable index just before it.
read_index: ?usize = null,

/// Said that the arrays can't be found.
warned: bool = false,

/// No mesh's had a second array, so there's only the one.
single: bool = false,

flips_after: ?bool = null,

// Learning, from one mesh with both arrays

probe: Probe = .{},
watching: usize = 0,

/// Its slot in the object array, to tell it's still there without reading it.
watching_slot: u32 = 0,

watching_animated: bool = false,

/// Frames on the one watched, and where the next is picked from.
watched_for: u32 = 0,

watch_from: usize = 0,
read_then: i32 = -1,
votes: [2]u32 = .{ 0, 0 },
single_frames: u32 = 0,

pub fn ready(b: *const Bones) bool {
    return b.arrays != null and (b.single or b.flips_after != null);
}

/// Game thread, as a mesh's been animated, at its anim instance's post-evaluate.
pub fn animated(b: *Bones, component: usize) void {
    if (b.ready() or component != b.watching) return;
    b.watching_animated = true;
    if (b.read_index) |r| b.read_then = b.ue.mem.live(i32, component + r);
}

/// Once a frame after animating, game thread, all live.
pub fn learn(b: *Bones, meshes: []const usize, first_count: ?u32) void {
    if (meshes.len == 0 or b.ready()) return;
    const arrays = b.arrays orelse {
        b.arrays = b.findArrays(meshes[0], first_count orelse return);
        if (b.arrays == null and !b.warned) {
            b.warned = true;
            sdk.log.write(.warn, "Can't find where a skinned mesh keeps its bones yet, so nothing can be posed", .{});
        }
        return;
    };
    b.watched_for += 1;
    if (b.watched_for > stall_after) {
        b.watch_from +%= 1;
        b.watching = 0;
    }
    if (!b.ue.objects.isAt(b.watching, b.watching_slot) or !b.doubled(b.watching)) {
        b.watching = for (0..meshes.len) |k| {
            const c = meshes[(b.watch_from + k) % meshes.len];
            if (b.doubled(c)) break c;
        } else 0;
        if (b.watching != 0) b.watching_slot = b.ue.objects.slotOf(b.watching);
        b.probe = .{};
        b.votes = .{ 0, 0 };
        b.watching_animated = false;
        b.watched_for = 0;
        if (b.watching != 0) return;
        b.single_frames += 1;
        if (b.single_frames < single_after) return;
        b.single = true;
        sdk.log.write(.info, "Bones are at +0x{x} in skinned meshes, a single buffer", .{arrays});
        return;
    }
    b.single_frames = 0;
    if (!b.watching_animated) return;
    b.watching_animated = false;
    const r = b.read_index orelse {
        b.probe.add(b.ue.mem.live([Probe.slots]i32, b.watching + arrays + 2 * @sizeOf(TArray)));
        if (b.probe.samples < Probe.enough) return;
        // Not animated every frame, maybe, so it's another go
        const k = b.probe.pick() orelse {
            b.probe = .{};
            return;
        };
        b.read_index = arrays + 2 * @sizeOf(TArray) + (k + 1) * 4;
        b.watched_for = 0;
        sdk.log.write(.info, "Bones are at +0x{x} in skinned meshes, drawn as +0x{x} says", .{ arrays, b.read_index.? });
        return;
    };
    const then = b.read_then;
    b.read_then = -1;
    if (then < 0) return;
    const now = b.ue.mem.live(i32, b.watching + r);
    b.votes[@intFromBool(now != then)] += 1;
    const after, const before = .{ b.votes[1], b.votes[0] };
    if (after + before < flip_votes) return;
    b.flips_after = after > before;
    sdk.log.write(.info, "Bones are posed as they're animated, {s} the game flips them", .{if (after > before) "before" else "after"});
}

/// Looks for `RequiredBones`, once the bones are found. Game thread, all live.
pub fn learnRequired(b: *Bones, meshes: []const usize) void {
    if (!b.learningRequired() or meshes.len == 0) return;
    const c = meshes[b.required_tries % meshes.len];
    b.required_tries += 1;
    const bones = b.drawn(c) orelse return;
    var o = std.mem.alignForward(usize, b.skeletal_from, @alignOf(TArray));
    while (o + @sizeOf(TArray) <= b.skeletal_to) : (o += @alignOf(TArray)) {
        const a = b.ue.mem.live(TArray, c + o);
        // Fewer than all, so it's not just any count of the bones
        if (a.num <= 1 or a.num >= bones.count or a.max < a.num or a.data == null) continue;
        // Only a guess, so read with checks
        const list = gpa.alloc(u16, @intCast(a.num)) catch return;
        defer gpa.free(list);
        if (!b.ue.mem.bytes(@intFromPtr(a.data), std.mem.sliceAsBytes(list)) or !isRequiredList(list, bones.count)) continue;
        b.required = o;
        sdk.log.write(.info, "Posing skips bones meshes don't animate, as +0x{x} lists", .{o});
        return;
    }
    if (b.required_tries == most_required_tries) sdk.log.write(.info, "Can't find which bones meshes animate, so posing shows them all", .{});
}

pub fn learningRequired(b: *const Bones) bool {
    return b.required == null and b.required_tries < most_required_tries;
}

/// The bones a mesh animates, by index. Game thread, just animated.
pub fn requiredOf(b: *const Bones, component: usize, count: u32) ?[]const u16 {
    const at = b.required orelse return null;
    const a = b.ue.mem.live(TArray, component + at);
    if (a.num <= 0 or a.num > count or a.max < a.num or a.data == null) return null;
    const list = @as([*]const u16, @ptrCast(@alignCast(a.data)))[0..@intCast(a.num)];
    return if (isRequiredList(list, count)) list else null;
}

/// Meshes looked through for `RequiredBones` before giving up.
const most_required_tries = 600;

fn isRequiredList(list: []const u16, count: u32) bool {
    if (list.len == 0 or list[0] != 0) return false;
    for (list[1..], list[0 .. list.len - 1]) |v, prev| if (v <= prev) return false;
    return list[list.len - 1] < count;
}

/// What the game just animated into, drawn once flipped. Game thread, mesh live.
pub fn justAnimated(b: *const Bones, component: usize) ?Array {
    return b.array(component, b.flips_after == true);
}

/// What's drawn. Game thread, with the mesh live.
pub fn drawn(b: *const Bones, component: usize) ?Array {
    return b.array(component, false);
}

fn array(b: *const Bones, component: usize, editable: bool) ?Array {
    const mem = b.ue.mem;
    const arrays = b.arrays orelse return null;
    const h = mem.live([2]TArray, component + arrays);
    const which: usize = if (b.read_index) |r| which: {
        if (!isDoubled(h)) break :which 0;
        break :which if (mem.live(i32, component + if (editable) r - 4 else r) == 1) 1 else 0;
    } else 0;
    const data = @intFromPtr(h[which].data);
    const count: u32 = @bitCast(h[which].num);
    if (data == 0 or count == 0 or count > most_bones) return null;
    return .{ .data = data, .count = count };
}

/// Has a second array as full as its first. On a live mesh.
fn doubled(b: *const Bones, component: usize) bool {
    const arrays = b.arrays orelse return false;
    return isDoubled(b.ue.mem.live([2]TArray, component + arrays));
}

fn isDoubled(h: [2]TArray) bool {
    return h[0].num != 0 and h[1].num == h[0].num and h[1].data != null;
}

/// Two `TArray<FTransform>`s of the bone count, or the second empty, checked.
fn findArrays(b: *const Bones, component: usize, n: u32) ?usize {
    const mem = b.ue.mem;
    var o = std.mem.alignForward(usize, b.from, @alignOf(TArray));
    while (o + 64 <= b.to) : (o += @alignOf(TArray)) {
        const first = mem.live(TArray, component + o);
        if (!countIs(first, n, false)) continue;
        if (!countIs(mem.live(TArray, component + o + @sizeOf(TArray)), n, true)) continue;
        if (!b.layout.plausible(b.ue, @intFromPtr(first.data))) continue;
        return o;
    }
    return null;
}

fn countIs(a: TArray, n: u32, or_empty: bool) bool {
    if (or_empty and a.num == 0) return true;
    return a.num == @as(i32, @intCast(n)) and a.max >= a.num;
}

const tests = struct {
    const Quatd = math.Quatd;

    test "a required list is sorted from 0 and under the count" {
        try std.testing.expect(isRequiredList(&.{ 0, 1, 2, 7 }, 8));
        try std.testing.expect(!isRequiredList(&.{ 1, 2 }, 8));
        try std.testing.expect(!isRequiredList(&.{ 0, 2, 2 }, 8));
        try std.testing.expect(!isRequiredList(&.{ 0, 9 }, 8));
    }

    const testing = std.testing;

    test "transforms both ways, as floats and doubles" {
        const m: Mat4d = .transform(.{ .x = 1, .y = 2, .z = 3 }, Quatd.fromAxisAngle(.{ .x = 0, .y = 0, .z = 1 }, 0.5), .{ .x = 1, .y = 1, .z = 2 });
        inline for (.{ false, true }) |doubles| {
            const layout: Layout = .{ .doubles = doubles };
            var buf: [0x60]u8 align(16) = @splat(0);
            layout.write(@intFromPtr(&buf), m);
            try testing.expect(layout.read(@intFromPtr(&buf)).approxEql(m, 1e-5));
        }
    }

    test "the buffer indexes are the pair that swaps" {
        var p: Probe = .{};
        for (0..Probe.enough) |f| {
            var v: [Probe.slots]i32 = @splat(0);
            // A pair that never swaps, the real one, then a non-flag
            v[2] = 1;
            v[10] = @intCast(f % 2);
            v[11] = @intCast(1 - f % 2);
            v[12] = 248;
            p.add(v);
        }
        try testing.expectEqual(10, p.pick().?);
    }

    test "bone counts in a TArray's header" {
        try testing.expect(countIs(.{ .data = null, .num = 70, .max = 70 }, 70, false));
        try testing.expect(!countIs(.{ .data = null, .num = 70, .max = 69 }, 70, false));
        try testing.expect(countIs(.{ .data = null, .num = 0, .max = 0 }, 70, true));
        try testing.expect(!countIs(.{ .data = null, .num = 0, .max = 0 }, 70, false));
    }
};

test {
    _ = tests;
}
