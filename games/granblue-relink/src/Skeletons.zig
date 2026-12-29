//! Each actor's joints, from the game's own array. The hierarchy is worked out once, so later only poses are copied.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const Parents = @import("Parents.zig");
const Places = @import("Places.zig");
const Posing = @import("Posing.zig");
const Relink = @import("granbluerelink").GranblueRelink;
const Mat4d = @import("wraith_math").Wraith.Math.Mat4d;
const Mat4f = @import("wraith_math").Wraith.Math.Mat4f;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Actor = Relink.Actor;
const Joints = Relink.Joints;
const Node = Relink.Node;

const Skeletons = @This();

scene: W.Scene = .none,
places: *const Places = undefined,
posing: *Posing = undefined,
parents: *Parents = undefined,
maps: [2]Skry.Owned = @splat(.none),
poses: W.ComponentMap(W.Pose) = .none,
phases: W.Phases = .none,

/// Each actor's.
joints: W.EntityData(Joints) = .none,

/// For what's in those, as one can be read again on any thread.
lock: std.Io.Mutex = .init,

/// Some joints in their bones' order, while they're posed.
ordered: std.ArrayList(Mat4d) = .empty,

const io = sdk.io;

pub fn start(s: *Skeletons, given: W.Api, places: *const Places, posing: *Posing, parents: *Parents) void {
    s.scene = given.scene();
    s.places = places;
    s.posing = posing;
    s.parents = parents;
    s.phases = given.phases();
    s.joints = s.scene.entityData(Joints);
    if (s.joints.table == null) return;
    s.joints.removed(.from(forget));
    s.poses = s.scene.components(W.Pose).map(.init(s, readPose));
    s.maps = .{ s.scene.components(W.Skeleton).map(.init(s, read)).asOwned(), s.poses.asOwned() };
}

/// Has edits go on for `WriteBones`. Before any are added.
pub fn writeInRounds(s: *Skeletons) void {
    if (s.poses.table == null) return;
    s.poses.apply(Relink.WriteBones, .on, .init(s, writePose)) catch return;
    s.poses.rollback(Relink.WriteBones, .after, .init(s, writePose)) catch {};
}

pub fn stop(s: *Skeletons) void {
    for (s.maps) |x| x.drop();
    s.joints.drop();
    s.ordered.deinit(sdk.allocator);
    s.* = .{};
}

pub fn add(s: *Skeletons, entity: W.EntityId) void {
    if (s.joints.table == null) return;
    s.joints.add(entity, .{}) catch return;
    s.scene.components(W.Skeleton).add(entity, .{}) catch {};
    s.scene.components(W.Pose).add(entity, .{}) catch {};
}

fn forget(_: W.EntityId, k: *Joints) void {
    sdk.allocator.free(k.order.slice());
    sdk.allocator.free(k.bones.slice());
}

/// The ones that `joints` were read as, if they still are. Under the lock.
fn readFrom(s: *const Skeletons, entity: W.EntityId, joints: []const Node) ?*Joints {
    if (s.joints.table == null) return null;
    const k = s.joints.get(entity) orelse return null;
    return if (@intFromPtr(k.first) == @intFromPtr(joints.ptr) and k.count == joints.len) k else null;
}

/// None if it has no model, or one without joints.
pub fn jointsOf(actor: *const Actor) []const Node {
    const model = Places.modelOf(actor) orelse return &.{};
    const n = model.jointCount();
    if (n <= 0) return &.{};
    var first: ?*Node = null;
    _ = model.joint(&first, 0);
    return @as([*]const Node, @ptrCast(first orelse return &.{}))[0..@intCast(n)];
}

fn read(s: *Skeletons, entity: W.EntityId, into: *W.Skeleton) bool {
    const actor = s.places.actorOf(entity) orelse return false;
    const joints = jointsOf(actor);
    if (joints.len == 0) return false;
    // Freed once they're copied
    var lent: sdk.Heap = .{ .heap = s.scene.lent() };
    if (lent.heap.table == null) return false;
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    into.bones = .from(s.learn(lent.allocator(), entity, actor, joints) catch return false);
    return true;
}

fn readPose(s: *Skeletons, entity: W.EntityId, into: *W.Pose) bool {
    const actor = s.places.actorOf(entity) orelse return false;
    const joints = jointsOf(actor);
    if (joints.len == 0) return false;
    if (Places.nodeOf(actor)) |root| into.model = root.world.cast(f64);
    {
        // Where they're posed, which the joints are only in a round
        const posed: Posing.Held = if (s.phases.context(Relink.Skinning) != null) .{} else s.posing.holdWorlds(actor, joints);
        defer s.posing.letGo(posed);
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        if (s.readFrom(entity, joints)) |k| {
            if (!into.bones.resize(joints.len)) return false;
            const to = into.bones.items();
            if (k.order.len == 0) {
                if (posed.worlds) |x| @memcpy(to, x) else for (to, joints) |*world, *joint| world.* = joint.world.cast(f64);
            } else for (to, k.order.slice()) |*world, i| world.* = if (posed.worlds) |x| x[i] else joints[i].world.cast(f64);
            return true;
        }
    }
    // It has its model now, or another
    s.scene.components(W.Skeleton).reread(entity);
    return false;
}

/// Only in a round, so nothing else has its joints.
fn writePose(s: *Skeletons, entity: W.EntityId, to: W.Pose) W.SceneError.Error!void {
    const actor = s.places.actorOf(entity) orelse return;
    const joints: []Node = @constCast(jointsOf(actor));
    const worlds = to.bones.items();
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    const k = s.readFrom(entity, joints) orelse return;
    if (worlds.len != joints.len) return;
    const order = k.order.slice();
    for (worlds, 0..) |world, i| joints[if (order.len > 0) order[i] else i].world = world.cast(f32);
}

/// Reads its bones again if its model changed.
pub fn check(s: *Skeletons, entity: W.EntityId, actor: *const Actor) void {
    const joints = jointsOf(actor);
    if (joints.len == 0) return;
    {
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        if (s.readFrom(entity, joints) != null) return;
    }
    s.scene.components(W.Skeleton).reread(entity);
}

/// Puts its override on `worlds`, where its `joints` are. False if that changes nothing.
pub fn pose(s: *Skeletons, entity: W.EntityId, joints: []const Node, worlds: []Mat4d) bool {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    const k = s.readFrom(entity, joints) orelse return false;
    if (k.order.len == 0) return s.scene.pose(entity, worlds);
    s.ordered.resize(sdk.allocator, joints.len) catch return false;
    for (s.ordered.items, k.order.slice()) |*to, i| to.* = worlds[i];
    if (!s.scene.pose(entity, s.ordered.items)) return false;
    for (s.ordered.items, k.order.slice()) |world, i| worlds[i] = world;
    return true;
}

/// Its bones, in `a`. Under the lock.
fn learn(s: *Skeletons, a: std.mem.Allocator, entity: W.EntityId, actor: *const Actor, joints: []const Node) error{ OutOfMemory, Gone }![]const W.Bone {
    const k = s.joints.get(entity) orelse return error.Gone;
    const order = try sdk.allocator.dupe(u32, try orderOf(a, joints));
    errdefer sdk.allocator.free(order);
    const ids = try sdk.allocator.alloc(W.PartId, joints.len);
    errdefer sdk.allocator.free(ids);
    const bones = try a.alloc(W.Bone, joints.len);
    // Where each joint is in `order`
    const places = try a.alloc(u32, joints.len);
    for (0..joints.len) |i| places[if (order.len > 0) order[i] else i] = @intCast(i);
    const skeletons = s.scene.components(W.Skeleton);
    const rests = try restOf(a, actor, joints);
    s.parents.lock.lockUncancelable(io);
    defer s.parents.lock.unlock(io);
    const copied = s.parents.copiesOf(entity, joints);
    const theirs = if (copied) |x| if (s.places.actorOf(x.over)) |over| jointsOf(over) else &.{} else &.{};
    for (bones, ids, 0..) |*b, *id, i| {
        const joint = &joints[if (order.len > 0) order[i] else i];
        const on = parentOf(joints, joint);
        // One it's not after is one it's on itself, which isn't a skeleton's
        const parent = if (on) |p| if (places[p] < i) places[p] else null else null;
        const number: u16 = @bitCast(joint.number);
        id.* = skeletons.addPart(entity, .of(.{ .number = number }));
        b.* = .{
            .id = id.*,
            .name = .from(&names[number % names.len]),
            .parent = if (parent) |p| .from(p) else .none,
            .rest = .from(rests[if (order.len > 0) order[i] else i]),
        };
        if (copied) |x| {
            const of = x.copies[if (order.len > 0) order[i] else i];
            if (of < theirs.len) {
                const copy = skeletons.addPart(x.over, .of(.{ .number = @as(u16, @bitCast(theirs[of].number)) }));
                if (@backingInt(copy) != 0) b.copies = .from(copy);
            }
        }
    }
    // Another model can be missing some of its bones
    for (k.bones.slice()) |was| if (std.mem.findScalar(W.PartId, ids, was) == null) s.scene.removePart(was);
    forget(entity, k);
    k.* = .{ .first = @constCast(&joints[0]), .count = @intCast(joints.len), .order = .from(order), .bones = .from(ids) };
    return bones;
}

/// Each joint at rest relative to its parent, from its model's inverse bind matrices.
fn restOf(a: std.mem.Allocator, actor: *const Actor, joints: []const Node) error{OutOfMemory}![]?Mat4d {
    const out = try a.alloc(?Mat4d, joints.len);
    @memset(out, null);
    const model = Places.modelOf(actor) orelse return out;
    const vtable = Relink.skinnedVtable_find() orelse return out;
    if (@as(*const usize, @ptrCast(@alignCast(model))).* != @intFromPtr(vtable)) return out;
    const skinned: *const Relink.SkinnedModel = @ptrCast(@alignCast(model));
    const skin = skinned.skin orelse return out;
    const inverse: [*]const Mat4f = @ptrCast((skinned.binds orelse return out).inverse orelse return out);
    const listed: [*]const u16 = @ptrCast(skin.joints orelse return out);
    if (skin.count <= 0) return out;
    // Where each was bound, in the model's space
    const bound = try a.alloc(?Mat4d, joints.len);
    @memset(bound, null);
    for (listed[0..@intCast(skin.count)]) |j| if (j < joints.len) {
        bound[j] = inverse[j].cast(f64).inverse();
    };
    const locals = try a.alloc(Mat4d, joints.len);
    for (joints, locals) |*joint, *m| m.* = .transform(joint.position.cast(f64), joint.rotation.cast(f64), joint.scale.cast(f64));
    for (out, bound, joints) |*rest, bind_, *joint| {
        const bind = bind_ orelse continue;
        var between: Mat4d = .identity;
        var at = parentOf(joints, joint);
        var climbed: usize = 0;
        while (at) |k| : (at = parentOf(joints, &joints[k])) {
            if (bound[k]) |up| {
                rest.* = bind.mul(between.mul(up).inverse() orelse break);
                break;
            }
            between = between.mul(locals[k]);
            climbed += 1;
            // Some are on each other
            if (climbed > joints.len) break;
        }
    }
    return out;
}

/// Null if its parent isn't in `joints`.
pub fn parentOf(joints: []const Node, joint: *const Node) ?u32 {
    const parent = @intFromPtr(joint.parent orelse return null);
    const first = @intFromPtr(joints.ptr);
    if (parent < first or parent >= first + joints.len * @sizeOf(Node)) return null;
    return @intCast((parent - first) / @sizeOf(Node));
}

/// Each after the one it's on, empty if they are already.
fn orderOf(a: std.mem.Allocator, joints: []const Node) error{OutOfMemory}![]const u32 {
    for (joints, 0..) |*joint, i| {
        if (parentOf(joints, joint)) |p| if (p >= i) break;
    } else return &.{};
    const order = try a.alloc(u32, joints.len);
    const is_in = try a.alloc(bool, joints.len);
    @memset(is_in, false);
    var n: usize = 0;
    while (n < joints.len) {
        const had = n;
        for (joints, 0..) |*joint, i| {
            if (is_in[i]) continue;
            if (parentOf(joints, joint)) |p| if (!is_in[p]) continue;
            is_in[i] = true;
            order[n] = @intCast(i);
            n += 1;
        }
        if (n > had) continue;
        // Some are on each other
        for (is_in, 0..) |is, i| if (!is) {
            order[n] = @intCast(i);
            n += 1;
        };
    }
    return order;
}

/// What the game's own files call each, by its number.
const names = made: {
    @setEvalBranchQuota(100_000);
    var all: [0x1000][4]u8 = undefined;
    const digits = "0123456789abcdef";
    for (&all, 0..) |*name, i| name.* = .{ '_', digits[i >> 8], digits[(i >> 4) & 15], digits[i & 15] };
    break :made all;
};

const tests = struct {
    test "bones are after those they're on, whichever order the game has them in" {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var joints: [4]Node = @splat(std.mem.zeroes(Node));
        for (joints[1..], joints[0..3]) |*joint, *on| joint.parent = on;
        try testing.expectEqual(0, (try orderOf(arena.allocator(), &joints)).len);
        joints[0].parent = &joints[3];
        joints[1].parent = null;
        try testing.expectEqualSlices(u32, &.{ 1, 2, 3, 0 }, try orderOf(arena.allocator(), &joints));
        // Each on the other
        joints[1].parent = &joints[0];
        try testing.expectEqual(4, (try orderOf(arena.allocator(), &joints)).len);
        try testing.expectEqualStrings("_a3f", &names[0xa3f]);
    }
};

test {
    _ = tests;
}
