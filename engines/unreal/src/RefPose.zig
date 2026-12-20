//! Each bone's rest pose, from the mesh's `RefSkeleton`. Ported from wraith1's.

const std = @import("std");
const Bones = @import("Bones.zig");
const log = @import("log.zig");
const Reflection = @import("Reflection.zig");
const math = @import("wraith_math").Wraith.Math;

const RefPose = @This();
const TArray = Reflection.TArray;
const Mat4d = math.Mat4d;

ue: *const Reflection,
layout: Bones.Layout,

/// The component's `SkinnedAsset`, or `SkeletalMesh` before 5.1.
mesh_at: usize,

/// How much of a `USkeletalMesh` to look through.
mesh_size: usize,

/// The bone infos' array in the mesh, the transforms' just after, once found.
found: ?usize = null,

tries: u32 = 0,

const max_tries = 16;

/// Past `UObject`'s own fields.
const object_size = 0x28;

const max_mesh_size = 0x2000;

pub fn init(ue: *const Reflection, layout: Bones.Layout, mesh_at: usize, skeletal_mesh: usize) ?RefPose {
    const size: usize = @intCast(@max(0, ue.structSize(skeletal_mesh) orelse return null));
    return .{ .ue = ue, .layout = layout, .mesh_at = mesh_at, .mesh_size = @min(size, max_mesh_size) };
}

/// Bones at rest, relative to their parents. Game thread, mesh live.
pub fn read(r: *RefPose, component: usize, root: []const u8, out: []Mat4d) bool {
    const mesh = r.ue.mem.live(usize, component + r.mesh_at);
    if (mesh == 0) return false;
    const total: u32 = @intCast(out.len);
    const at = r.found orelse r.learn(mesh, total, root) orelse return false;
    const pair = r.ue.mem.read([2]TArray, mesh + at) orelse return false;
    if (!r.isPair(pair, total, root)) return false;
    const size = r.layout.size();
    var buf: [0x60]u8 = undefined;
    for (out, 0..) |*m, i| {
        if (!r.ue.mem.bytes(@intFromPtr(pair[1].data) + i * size, buf[0..size])) return false;
        m.* = r.layout.read(@intFromPtr(&buf));
    }
    return true;
}

/// Where the arrays are, guessed from a few meshes, read with checks.
fn learn(r: *RefPose, mesh: usize, total: u32, root: []const u8) ?usize {
    if (r.tries >= max_tries) return null;
    r.tries += 1;
    var obj: [max_mesh_size]u8 align(8) = undefined;
    const size = r.mesh_size;
    if (size <= object_size or !r.ue.mem.bytes(mesh, obj[0..size])) return null;
    var o: usize = object_size;
    while (o + 2 * @sizeOf(TArray) <= size) : (o += @alignOf(TArray)) {
        const pair = std.mem.bytesAsValue([2]TArray, obj[o..][0 .. 2 * @sizeOf(TArray)]).*;
        if (!r.isPair(pair, total, root)) continue;
        r.found = o;
        log.write(.info, "Bones' rest poses are at +0x{x} in skeletal meshes", .{o});
        return o;
    }
    if (r.tries == max_tries) log.write(.info, "Can't find skeletal meshes' rest poses, so posing goes without", .{});
    return null;
}

/// Bone infos then transforms, `total` each, the first info the root with no parent.
fn isPair(r: *const RefPose, pair: [2]TArray, total: u32, root: []const u8) bool {
    const n: i32 = @intCast(total);
    for (pair) |a| if (a.num != n or a.max < a.num or a.data == null) return false;
    const info = @intFromPtr(pair[0].data);
    var buf: [Reflection.Names.text_most]u8 = undefined;
    if (!std.mem.eql(u8, r.ue.fname(info, &buf) orelse return false, root)) return false;
    if ((r.ue.mem.read(i32, info + r.ue.name_size) orelse return false) != -1) return false;
    return r.layout.plausible(r.ue, @intFromPtr(pair[1].data));
}
