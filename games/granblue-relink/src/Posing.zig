//! Poses anything with a `SkeletonOverride`, only while the game builds its draw matrices, on several threads, so the rest of it never sees that. Faces and weapons follow.

const std = @import("std");
const sdk = @import("wraith_sdk");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const Parents = @import("Parents.zig");
const Places = @import("Places.zig");
const Skeletons = @import("Skeletons.zig");
const Relink = @import("granbluerelink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Mat4d = math.Mat4d;
const Actor = Relink.Actor;
const Node = Relink.Node;

const Posing = @This();

const same = Parents.same;
const numberOf = Parents.numberOf;

places: *const Places = undefined,
parents: *Parents = undefined,
skeletons: *Skeletons = undefined,
hook: W.Hook = .none,
applied: Skry.Owned = .none,
skinning: W.ProvidedPipeline(Relink.Skinning) = .none,
bones: W.ProvidedPhase = .none,
ticking: Skry.Owned = .none,

/// For what follows, and the joints of `targets`.
lock: std.Io.Mutex = .init,

/// Entities with an override.
posed: std.ArrayList(W.EntityId) = .empty,

/// What to pose, from the game's last update.
targets: std.ArrayList(Target) = .empty,

/// The last ones, while they're being found again.
before: std.ArrayList(Target) = .empty,

// A model's computed joints, then those of its parent, from the game and posed
worlds: std.ArrayList(Mat4d) = .empty,
body: std.ArrayList(Mat4d) = .empty,

/// The joints of what follows, as the game has them.
unmoved: std.ArrayList(Mat4d) = .empty,

/// The joint in `body` with each number. If two share one, the first.
numbered: [0x1000]u16 = undefined,

/// As many as `targets`, so most models are passed by without the lock.
count: usize = 0,

const io = sdk.io;

const Target = struct {
    actor: *Actor,
    model: *Relink.Model,

    /// The entity with the override, if it has its own.
    entity: ?W.EntityId = null,

    /// One with an override that it's on.
    on: ?On = null,

    /// The game's worked it out with it posed.
    skinned: bool = false,

    const On = struct { actor: *Actor, entity: W.EntityId };
};

/// There before the detour's first call.
var posing: *Posing = undefined;

const Skin = @typeInfo(Relink.skin_fn).pointer.child;
var hooked: W.Detour(Skin) = undefined;

/// Without what works a model out, nothing applies it. Why is in the log.
pub fn start(p: *Posing, given: W.Api, places: *const Places, parents: *Parents, skeletons: *Skeletons) void {
    const function = Relink.skin_find() orelse return;
    p.places = places;
    p.parents = parents;
    p.skeletons = skeletons;
    posing = p;
    given.hooks().add(Skin, function, .from(skinned), &hooked, .{ .direct = true }) catch |err| {
        given.log().write(.err, "can't hook the game's models, so posing won't work");
        given.log().write(.err, rt.explanation(given.runtime(), err));
        return;
    };
    p.hook = hooked.hook;
    p.skinning = given.phases().providePipeline(Relink.Skinning);
    p.bones = given.phases().provide(Relink.WriteBones);
    skeletons.writeInRounds();
    p.ticking = given.phases().after(W.Update, .init(p, look));
    p.applied = given.scene().components(W.SkeletonOverride).apply(.init(p, changed));
}

/// Call before stopping what it was started with.
pub fn stop(p: *Posing) void {
    for ([_]Skry.Owned{ p.applied, p.ticking }) |x| x.drop();
    p.hook.drop();
    p.applied = .none;
    p.ticking = .none;
    p.hook = .none;
    p.bones.drop();
    p.skinning.drop();
    p.bones = .none;
    p.skinning = .none;
    // A pose can still be read, so it's left as one with nothing posed
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    @atomicStore(usize, &p.count, 0, .release);
    for (p.targets.items) |t| restore(t);
    const a = sdk.allocator;
    p.posed.clearAndFree(a);
    p.targets.clearAndFree(a);
    p.before.clearAndFree(a);
    p.worlds.clearAndFree(a);
    p.body.clearAndFree(a);
    p.unmoved.clearAndFree(a);
}

/// It's about to be freed.
pub fn remove(p: *Posing, actor: *const Actor) void {
    if (@atomicLoad(usize, &p.count, .acquire) == 0) return;
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    var i: usize = 0;
    while (i < p.targets.items.len) {
        const t = &p.targets.items[i];
        if (t.on) |on| if (on.actor == actor) {
            t.on = null;
        };
        if (t.actor == actor) _ = p.targets.swapRemove(i) else i += 1;
    }
    @atomicStore(usize, &p.count, p.targets.items.len, .release);
}

fn changed(p: *Posing, entity: W.EntityId, to: ?W.SkeletonOverride) W.SceneError.Error!void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    const at = std.mem.findScalar(W.EntityId, p.posed.items, entity);
    if (to == null) {
        if (at) |i| _ = p.posed.swapRemove(i);
    } else if (at == null) p.posed.append(sdk.allocator, entity) catch return error.Failed;
}

/// Finds what to pose, and what to stop posing. Game thread only.
fn look(p: *Posing) void {
    p.lock.lockUncancelable(io);
    defer p.lock.unlock(io);
    if (p.posed.items.len == 0 and p.targets.items.len == 0) return;
    std.mem.swap(std.ArrayList(Target), &p.targets, &p.before);
    p.targets.clearRetainingCapacity();
    p.find() catch {};
    // Redraw it in the game's pose, though it may not move
    for (p.before.items) |was| for (p.targets.items) |*t| {
        if (t.model != was.model) continue;
        // Two can have the same one
        if (was.skinned) t.skinned = true;
        break;
    } else restore(was);
    @atomicStore(usize, &p.count, p.targets.items.len, .release);
}

fn find(p: *Posing) error{OutOfMemory}!void {
    const a = sdk.allocator;
    for (p.posed.items) |entity| {
        const actor = p.places.actorOf(entity) orelse continue;
        const model = Places.modelOf(actor) orelse continue;
        try p.targets.append(a, .{ .actor = actor, .model = model, .entity = entity });
        p.skeletons.check(entity, actor);
    }
    if (p.parents.links.table == null) return;
    p.parents.lock.lockUncancelable(io);
    defer p.parents.lock.unlock(io);
    p.parents.links.each(.init(p, findOn));
}

/// Also a target if it's on one with an override.
fn findOn(p: *Posing, entity: W.EntityId, x: *Relink.Link) void {
    const over = x.over.get() orelse return;
    const on: Target.On = for (p.targets.items) |t| {
        if (t.entity == over) break .{ .actor = t.actor, .entity = over };
    } else return;
    const model = Places.modelOf(x.actor) orelse return;
    for (p.targets.items) |*t| {
        if (t.entity != entity) continue;
        t.on = on;
        return;
    }
    p.targets.append(sdk.allocator, .{ .actor = x.actor, .model = model, .on = on }) catch {};
}

/// Unless it has another model since.
fn restore(t: Target) void {
    if (t.skinned and Places.modelOf(t.actor) == t.model) skinOf(t.model).isStale = true;
}

/// Only for one the game's had worked out, as the other kinds aren't laid out so.
fn skinOf(model: *Relink.Model) *Relink.SkinnedModel {
    return @ptrCast(@alignCast(model));
}

/// The joints are still the game's while one is held.
pub const Held = struct { is: bool = false, worlds: ?[]const Mat4d = null };

/// The posed joints of `actor`, if it is posed, held until released.
pub fn holdWorlds(p: *Posing, actor: *const Actor, joints: []const Node) Held {
    if (@atomicLoad(usize, &p.count, .acquire) == 0) return .{};
    p.lock.lockUncancelable(io);
    const worlds = for (p.targets.items) |*t| {
        if (t.actor == actor) break p.pose(t, joints) catch null;
    } else null;
    return .{ .is = true, .worlds = worlds };
}

pub fn letGo(p: *Posing, held: Held) void {
    if (held.is) p.lock.unlock(io);
}

fn pose(p: *Posing, t: *const Target, joints: []const Node) error{OutOfMemory}!?[]const Mat4d {
    const followed = try p.onBody(t, joints);
    if (followed == null) try copy(sdk.allocator, &p.worlds, joints);
    const is_posed = if (t.entity) |entity| p.skeletons.pose(entity, joints, p.worlds.items) else false;
    return if (is_posed or followed != null) p.worlds.items else null;
}

/// Where its joints are on the posed one it's on. Null if that doesn't move them.
fn onBody(p: *Posing, t: *const Target, joints: []const Node) error{OutOfMemory}!?[]const Mat4d {
    const on = t.on orelse return null;
    const a = sdk.allocator;
    try copy(a, &p.worlds, joints);
    const theirs = Skeletons.jointsOf(on.actor);
    try copy(a, &p.body, theirs);
    if (!p.skeletons.pose(on.entity, theirs, p.body.items)) return null;
    follow(p.worlds.items, joints, if (Places.nodeOf(t.actor)) |root| root.world.cast(f64) else null, theirs, p.body.items, &p.numbered);
    return p.worlds.items;
}

fn copy(a: std.mem.Allocator, to: *std.ArrayList(Mat4d), joints: []const Node) error{OutOfMemory}!void {
    try to.resize(a, joints.len);
    for (to.items, joints) |*world, *joint| world.* = joint.world.cast(f64);
}

/// Moves `worlds` along with the joints they're on, from `theirs` to `posed`. Any that match no joint follow `root`.
fn follow(worlds: []Mat4d, joints: []const Node, root: ?Mat4d, theirs: []const Node, posed: []const Mat4d, numbered: *[0x1000]u16) void {
    @memset(numbered, none);
    for (theirs, 0..) |*x, i| {
        const at = &numbered[numberOf(x)];
        if (at.* == none) at.* = @intCast(i);
    }
    const whole: ?usize = if (root) |r| for (theirs, 0..) |*x, i| {
        if (x.world.cast(f64).approxEql(r, same)) break i;
    } else null else null;
    for (worlds, joints) |*world, *joint| {
        var at: ?*const Node = joint;
        // No deeper than there are joints, as a bad one could be on itself
        const copied: ?usize = for (0..joints.len) |_| {
            const x = at orelse break null;
            if (copiedBy(x, theirs, numbered)) |i| break i;
            at = if (Skeletons.parentOf(joints, x)) |i| &joints[i] else null;
        } else null;
        const i = copied orelse whole orelse continue;
        if (std.meta.eql(theirs[i].world.cast(f64), posed[i])) continue;
        const undo = theirs[i].world.cast(f64).inverse() orelse continue;
        world.* = joint.world.cast(f64).mul(undo.mul(posed[i]));
    }
}

const none = std.math.maxInt(u16);

/// Which of `theirs` `joint` is a copy of.
fn copiedBy(joint: *const Node, theirs: []const Node, numbered: *const [0x1000]u16) ?usize {
    const i = numbered[numberOf(joint)];
    return if (i != none and theirs[i].world.approxEql(joint.world, same)) i else null;
}

/// On any of the game's threads, at once for different models.
fn skinned(skin: *Relink.SkinnedModel, frame: u32) callconv(.c) void {
    const call = hooked.original;
    const p = posing;
    if (@atomicLoad(usize, &p.count, .acquire) == 0) return call(skin, frame);
    p.lock.lockUncancelable(io);
    const t = for (p.targets.items) |*t| {
        if (@intFromPtr(t.model) == @intFromPtr(skin)) break t;
    } else {
        p.lock.unlock(io);
        return call(skin, frame);
    };
    defer p.lock.unlock(io);
    // It can have another model since
    if (Places.modelOf(t.actor) != t.model) return call(skin, frame);
    const joints: []Node = @constCast(Skeletons.jointsOf(t.actor));
    const moved = p.onBody(t, joints) catch null;
    if (moved == null and t.entity == null) return call(skin, frame);
    if (moved) |worlds| {
        copy(sdk.allocator, &p.unmoved, joints) catch return call(skin, frame);
        for (joints, worlds) |*joint, world| joint.world = world.cast(f32);
    }
    // Back to the game's, as only the drawing needs its parent's
    defer if (moved != null) for (joints, p.unmoved.items) |*joint, world| {
        joint.world = world.cast(f32);
    };
    // So it shows while the game's stopped too
    skin.isStale = true;
    t.skinned = true;
    const entity = t.entity orelse return call(skin, frame);
    if (p.skinning.table == null or p.bones.table == null) return call(skin, frame);
    p.skinning.begin(.{ .entity = entity });
    defer p.skinning.end();
    // Its override's on till it's over
    p.bones.begin();
    defer p.bones.end();
    call(skin, frame);
}

const tests = struct {
    test follow {
        const testing = std.testing;
        const at = struct {
            fn at(x: f64, y: f64) Mat4d {
                return .translation(.init(x, y, 0));
            }
        }.at;
        var theirs: [2]Node = @splat(std.mem.zeroes(Node));
        for (&theirs, [_]i16{ 1, 2 }, [_]Mat4d{ at(0, 0), at(0, 1) }) |*x, number, world| {
            x.number = number;
            x.world = world.cast(f32);
        }
        // The second's moved by 5
        const posed = [_]Mat4d{ at(0, 0), at(5, 1) };
        var joints: [4]Node = @splat(std.mem.zeroes(Node));
        // Copies of both, one attached to the second, and one with only the first's number
        for (&joints, [_]i16{ 2, 1, 9, 1 }, [_]Mat4d{ at(0, 1), at(0, 0), at(0, 3), at(7, 7) }) |*x, number, world| {
            x.number = number;
            x.world = world.cast(f32);
        }
        joints[2].parent = &joints[0];
        var worlds: [4]Mat4d = undefined;
        var numbered: [0x1000]u16 = undefined;
        for (&worlds, &joints) |*world, *x| world.* = x.world.cast(f64);
        follow(&worlds, &joints, null, &theirs, &posed, &numbered);
        for (worlds, [_]Mat4d{ at(5, 1), at(0, 0), at(5, 3), at(7, 7) }) |got, want| try testing.expect(got.approxEql(want, 1e-5));
        // Everything attached to the second, whatever its joints are
        for (&worlds, &joints) |*world, *x| {
            x.number = 50;
            world.* = x.world.cast(f64);
        }
        follow(&worlds, &joints, at(0, 1), &theirs, &posed, &numbered);
        for (worlds, [_]Mat4d{ at(5, 1), at(5, 0), at(5, 3), at(12, 7) }) |got, want| try testing.expect(got.approxEql(want, 1e-5));
    }
};

test {
    _ = tests;
}
