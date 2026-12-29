//! What each actor is attached to, like a weapon to its holder. The game sets it after making the actor and can change it. The joint is worked out from positions.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const Places = @import("Places.zig");
const Skeletons = @import("Skeletons.zig");
const Relink = @import("granbluerelink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Mat4f = @import("wraith_math").Wraith.Math.Mat4f;
const Actor = Relink.Actor;
const Link = Relink.Link;
const Node = Relink.Node;

const Parents = @This();

scene: W.Scene = .none,
table: *?*Relink.ActorTable = undefined,
face: *Relink.ActorClass = undefined,
weapon: *Relink.ActorClass = undefined,
shot: *Relink.ActorClass = undefined,
map: Skry.Owned = .none,
ticking: Skry.Owned = .none,

/// Of actors that could be attached to another.
links: W.EntityData(Link) = .none,

/// For what's in those, which changes after the game's update and can be read on any thread.
lock: std.Io.Mutex = .init,

/// Changes to report after unlocking.
moved: std.ArrayList(Moved) = .empty,

const Moved = struct { entity: W.EntityId, is_new: bool = false, parent: bool = false, bones: bool = false };

/// How far a joint can be from the one it's on or copies.
pub const same = 1e-3;

/// How many times a face is checked for joints it copies, before assuming there are none.
const most_tries = 120;

const io = sdk.io;

pub const none = std.math.maxInt(u32);

/// If anything it needs is missing, nothing is attached, and the log says why.
pub fn start(p: *Parents, given: W.Api) void {
    p.scene = given.scene();
    p.table = Relink.actorTable_find() orelse return;
    p.face = Relink.faceClass_find() orelse return;
    p.weapon = Relink.weaponClass_find() orelse return;
    p.shot = Relink.shotClass_find() orelse return;
    p.links = p.scene.entityData(Link);
    if (p.links.table == null) return;
    p.links.removed(.from(gone));
    p.map = p.scene.components(W.Parent).map(.init(p, read)).asOwned();
    p.ticking = given.phases().after(W.Update, .init(p, look));
}

pub fn stop(p: *Parents) void {
    for ([_]Skry.Owned{ p.ticking, p.map }) |x| x.drop();
    p.links.drop();
    p.moved.deinit(sdk.allocator);
    p.* = .{};
}

pub fn add(p: *Parents, entity: W.EntityId, actor: *Actor) void {
    if (p.links.table != null) p.links.add(entity, .{ .actor = actor }) catch {};
}

fn gone(_: W.EntityId, x: *Link) void {
    forget(x);
}

/// What it knew of what it was attached to.
fn forget(x: *Link) void {
    sdk.allocator.free(x.copies.slice());
    x.* = .{ .actor = x.actor, .isKnown = x.isKnown };
}

/// Reports the ones that were attached, detached or moved to another bone.
fn look(p: *Parents) void {
    p.moved.clearRetainingCapacity();
    {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        p.links.each(.init(p, lookAt));
    }
    const parents = p.scene.components(W.Parent);
    for (p.moved.items) |x| {
        if (x.is_new) parents.add(x.entity, .{}) catch {};
        if (x.parent) parents.reread(x.entity);
        if (x.bones) p.scene.components(W.Skeleton).reread(x.entity);
    }
}

/// Under the lock.
fn lookAt(p: *Parents, entity: W.EntityId, x: *Link) void {
    if (!x.isKnown) {
        if (x.actor.behavior == null) return;
        if (p.linkOf(x.actor) == null) return p.links.remove(entity);
    }
    p.lookAtLinked(entity, x) catch sdk.log.write(.warn, "out of memory to say what's attached to what", .{});
}

fn lookAtLinked(p: *Parents, entity: W.EntityId, x: *Link) error{OutOfMemory}!void {
    var moved: Moved = .{ .entity = entity, .is_new = !x.isKnown };
    const over = p.overOf(x.actor);
    const its = if (over) |to| p.entityOf(to) else null;
    if (!std.meta.eql(its, x.over.get())) {
        forget(x);
        x.over = .from(its);
        moved.parent = true;
    }
    const was = x.joint.get();
    if (over) |to| if (isOf(x.actor, p.face)) {
        moved.bones = try copyOf(x, to);
    } else if (isOf(x.actor, p.weapon)) hold(x, to);
    if (!std.meta.eql(x.joint.get(), was)) moved.parent = true;
    if (moved.is_new or moved.parent or moved.bones) try p.moved.append(sdk.allocator, moved);
    x.isKnown = true;
}

/// Finds which joints a face copies, once it and its body have their models. True if that changed.
fn copyOf(x: *Link, over: *Actor) error{OutOfMemory}!bool {
    const its = Skeletons.jointsOf(x.actor);
    const theirs = Skeletons.jointsOf(over);
    if (its.len == 0 or theirs.len == 0) return false;
    const first = @constCast(&its[0]);
    const other = @constCast(&theirs[0]);
    if (x.its == first and x.theirs == other and x.copies.len == its.len) {
        if (x.joint.get() != null or x.tries == most_tries) return false;
    } else {
        const under = x.over;
        forget(x);
        x.over = under;
        x.copies = .from(try sdk.allocator.alloc(u32, its.len));
        x.its = first;
        x.theirs = other;
    }
    x.tries += 1;
    const joint = copy(x.copies.slice(), its, theirs);
    x.joint = .from(joint);
    return joint != null;
}

/// Finds which of `theirs` each of `its` copies. Returns the one most of the others are attached to.
fn copy(copies: []u32, its: []const Node, theirs: []const Node) ?u32 {
    for (copies, its) |*to, *joint| to.* = for (theirs, 0..) |*x, i| {
        if (numberOf(x) == numberOf(joint) and x.world.approxEql(joint.world, same)) break @intCast(i);
    } else none;
    var best: ?u32 = null;
    var most: usize = 0;
    for (copies) |one| {
        if (one == none or one == best) continue;
        var count: usize = 0;
        for (copies, its) |to, *joint| if (to == none) if (Skeletons.parentOf(its, joint)) |on| {
            if (copies[on] == one) count += 1;
        };
        if (count <= most) continue;
        most = count;
        best = one;
    }
    return best;
}

/// Its file names only use the low bits.
pub fn numberOf(joint: *const Node) u12 {
    return @truncate(@as(u16, @bitCast(joint.number)));
}

/// On whichever of `over`'s joints it's whole on. One on its way from one to another stays on the last.
fn hold(x: *Link, over: *Actor) void {
    const at = (Places.nodeOf(x.actor) orelse return).world;
    const theirs = Skeletons.jointsOf(over);
    if (x.joint.get()) |i| if (i < theirs.len and theirs[i].world.approxEql(at, same)) return;
    if (wholeOn(at, theirs)) |i| x.joint = .from(i);
}

fn wholeOn(at: Mat4f, theirs: []const Node) ?u32 {
    for (theirs, 0..) |*joint, i| if (joint.world.approxEql(at, same)) return @intCast(i);
    return null;
}

/// What `entity`'s joints copy, for as long as `lock` is held. Null for one that copies none.
pub fn copiesOf(p: *const Parents, entity: W.EntityId, joints: []const Node) ?struct { over: W.EntityId, copies: []const u32 } {
    if (p.links.table == null) return null;
    const x = p.links.get(entity) orelse return null;
    if (x.joint.get() == null or @intFromPtr(x.its) != @intFromPtr(joints.ptr) or x.copies.len != joints.len) return null;
    return .{ .over = x.over.get() orelse return null, .copies = x.copies.slice() };
}

fn entityOf(p: *const Parents, actor: *Actor) W.EntityId {
    return p.scene.fromHandle(.of(.{ .pointer = actor }));
}

fn read(p: *Parents, entity: W.EntityId, into: *W.Parent) bool {
    const handle = p.scene.fromId(entity) orelse return false;
    const actor: *Actor = switch (handle.get() orelse return false) {
        .pointer => |x| @ptrCast(@alignCast(x)),
        else => return false,
    };
    const over = p.overOf(actor) orelse return false;
    into.* = .{ .entity = p.entityOf(over) };
    const number = number: {
        p.lock.lockUncancelable(io);
        defer p.lock.unlock(io);
        const x = p.links.get(entity) orelse break :number null;
        const theirs = Skeletons.jointsOf(over);
        const i = x.joint.get() orelse break :number null;
        break :number if (x.over.get() == into.entity and i < theirs.len) theirs[i].number else null;
    };
    const id = p.scene.components(W.Skeleton).addPart(into.entity, .of(.{ .number = @as(u16, @bitCast(number orelse return true)) }));
    // It may not be in the scene yet
    if (@backingInt(id) != 0) into.bone = .from(id);
    return true;
}

/// Null if it isn't attached, or the other is gone.
fn overOf(p: *const Parents, actor: *Actor) ?*Actor {
    const link = p.linkOf(actor) orelse return null;
    const table = p.table.* orelse return null;
    const over = actorIn(table, link) orelse return null;
    return if (over == actor) null else over;
}

fn isOf(actor: *const Actor, kind: *Relink.ActorClass) bool {
    const classed: *Relink.Classed = @ptrCast(@alignCast(actor.behavior orelse return false));
    var class: ?*Relink.ActorClass = classed.class();
    while (class) |x| : (class = x.base) if (x == kind) return true;
    return false;
}

/// Where it stores what it's attached to, or null if its kind never is.
fn linkOf(p: *const Parents, actor: *const Actor) ?*const Relink.ActorHandle {
    const behavior = actor.behavior orelse return null;
    const classed: *Relink.Classed = @ptrCast(@alignCast(behavior));
    var class: ?*Relink.ActorClass = classed.class();
    while (class) |x| : (class = x.base) {
        if (x == p.face) return &@as(*const Relink.Face, @ptrCast(@alignCast(behavior))).of;
        if (x == p.weapon) return &@as(*const Relink.Weapon, @ptrCast(@alignCast(behavior))).holder;
        if (x == p.shot) return &@as(*const Relink.Shot, @ptrCast(@alignCast(behavior))).shooter;
    }
    return null;
}

/// Checks like the game does: a freed one has a different stamp.
fn actorIn(table: *const Relink.ActorTable, handle: *const Relink.ActorHandle) ?*Actor {
    if (handle.index == 0) return null;
    const i = handle.index - 1;
    const actors: [*]const ?*Actor = @ptrCast(table.actors);
    const stamps: [*]const u64 = @ptrCast(table.stamps);
    return if (stamps[i] == handle.stamp and actors[i] == handle.actor) handle.actor else null;
}

const tests = struct {
    test actorIn {
        var actor: Actor = undefined;
        var actors = [_]?*Actor{ null, &actor };
        var stamps = [_]u64{ 0, 7 };
        var table: Relink.ActorTable = undefined;
        table.actors = @ptrCast(&actors);
        table.stamps = @ptrCast(&stamps);
        var handle: Relink.ActorHandle = .{ .index = 2, .actor = &actor, .stamp = 7 };
        try std.testing.expectEqual(&actor, actorIn(&table, &handle).?);
        handle.stamp = 6;
        try std.testing.expectEqual(null, actorIn(&table, &handle));
        handle.index = 0;
        try std.testing.expectEqual(null, actorIn(&table, &handle));
    }

    test copy {
        const testing = std.testing;
        const at = struct {
            fn at(x: f32) Mat4f {
                return .translation(.init(x, 0, 0));
            }
        }.at;
        // A root, a neck and a head
        var theirs: [3]Node = @splat(std.mem.zeroes(Node));
        for (&theirs, 0..) |*x, i| {
            x.number = @intCast(i);
            x.world = at(@floatFromInt(i));
        }
        // All of them copied, then a jaw and two eyes on the head's, and one that only has the root's number
        var its: [7]Node = @splat(std.mem.zeroes(Node));
        for (&its, [_]i16{ 0, 1, 2, 50, 51, 52, 0 }, [_]f32{ 0, 1, 2, 2, 2, 2, 9 }) |*x, number, where| {
            x.number = number;
            x.world = at(where);
        }
        for ([_]usize{ 3, 4, 5 }) |i| its[i].parent = &its[2];
        its[6].parent = &its[0];
        var copies: [7]u32 = undefined;
        try testing.expectEqual(2, copy(&copies, &its, &theirs));
        try testing.expectEqualSlices(u32, &.{ 0, 1, 2, none, none, none, none }, &copies);
        try testing.expectEqual(1, wholeOn(at(1), &theirs));
        try testing.expectEqual(null, wholeOn(at(1.5), &theirs));
    }
};

test {
    _ = tests;
}
