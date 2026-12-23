//! Each actor's skeleton and blend shapes, posed at post-evaluate. Ported from wraith1's.

const std = @import("std");
const Animation = @import("Animation.zig");
const Bones = @import("Bones.zig");
const Holding = @import("Holding.zig");
const log = @import("log.zig");
const Loop = @import("Loop.zig");
const memory = @import("memory.zig");
const PostEvaluate = @import("PostEvaluate.zig");
const Reflection = @import("Reflection.zig");
const RefPose = @import("RefPose.zig");
const Scene = @import("Scene.zig");
const Speed = @import("Speed.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const math = @import("wraith_math").Wraith.Math;
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Mat4d = math.Mat4d;
const gpa = memory.allocator;
const io = @import("io.zig").io;
const object = Reflection.object;

/// A UObject method, so `thiscall` in 32-bit games.
const PostEvaluateFn = fn (anim_instance: usize) callconv(skry.thiscall) void;

/// Post-evaluates between looks for a mesh's actor, while it isn't in the scene yet.
const retry_every = 60;

/// Skeletons listed before an update, as each is a few calls a bone.
const builds_at_once = 4;

/// How often it's animated after its override's gone, as Unreal swaps its arrays and each may have the pose.
const rounds_after = 4;

var api: W.Api = .none;
var scene: W.Scene = .none;
var ue: *const Reflection = undefined;
var maps: [4]Skry.Owned = @splat(.none);
var applied: Skry.Owned = .none;
var skinning: W.ProvidedPipeline(U.Skinning) = .none;

/// Builds skeletons and learns where bones are, before the next update.
var queue: Skry.Queue = .none;

var posted: bool = false;

var found: Found = .{};

var native_hook: W.Hook = .none;
var native: W.Detour(PostEvaluateFn) = undefined;

/// Characters and those posed, under `lock`. Only the game thread adds or removes.
var lock: std.Io.Mutex = .init;

var characters: std.AutoHashMapUnmanaged(W.EntityId, *Character) = .empty;
var posed: std.array_hash_map.Auto(W.EntityId, void) = .empty;

/// Holds the posed meshes each update, while any are posed or held, under `holding`.
var each_update: Skry.Owned = .none;

var holding: std.Io.Mutex = .init;

/// Held while bones are posed, on whichever thread animated them, and while what that uses changes. Taken before `lock`.
var applying: std.Io.Mutex = .init;

/// Some mesh is posed or being put back, so events off the game thread matter.
var is_holding: bool = false;

/// For `restore`, under `applying`.
var worlds: std.ArrayList(Mat4d) = .empty;

// Game thread only from here down

var bones: ?Bones = null;

/// Meshes' rest poses. Game thread only.
var ref_pose: ?RefPose = null;

/// Every mesh post-evaluated, by component.
var meshes: std.AutoHashMapUnmanaged(usize, Mesh) = .empty;

/// Those animated since the last update, for learning.
var animated: std.ArrayList(Live) = .empty;

var held_wanted: std.ArrayList(Live) = .empty;

const Found = struct {
    /// `SkeletalMeshComponent`.
    skeletal: usize = 0,

    skinned: usize = 0,

    /// `BlueprintPostEvaluateAnimation`'s name, by index, or 0 where the native one's hooked.
    post_evaluate: u32 = 0,
};

/// A component and its slot, to tell it's still there.
pub const Live = Holding.Live;

const Mesh = struct {
    slot: u32,

    /// Not one that's posed.
    skip: bool = false,

    /// Its actor's, once it's in the scene.
    entity: W.EntityId = @fromBackingInt(@intCast(0)),

    tries: u32 = 0,
};

const Character = struct {
    arena: std.heap.ArenaAllocator,
    entity: W.EntityId,
    mesh: Live,
    bones: []const W.Bone = &.{},
    shapes: []const W.BlendShape = &.{},

    /// The bones, built again into the other as the mesh animates others.
    built_in: [2]std.heap.ArenaAllocator,

    side: u1 = 0,

    /// Each bone's index among its mesh's. Game thread only.
    map: []const u32 = &.{},

    /// How many bones the mesh has. Game thread only.
    total: u32 = 0,

    /// Hash of the `RequiredBones` it was built for, 0 for all. Game thread only.
    required: u64 = 0,

    /// The mesh animates other bones now, so it's built again.
    rebuild: bool = false,

    /// Each shape's morph target, in order. Game thread only.
    morphs: []Morph = &.{},

    built: bool = false,

    /// Its skeleton was read before it was built.
    asked: bool = false,

    /// Where its mesh is, or was at the last update off the game thread. Under `applying`.
    to_world: ?Mat4d = null,

    /// Rounds left that may still have a pose to take off. Under `applying`.
    left: u8 = 0,

    fn destroy(c: *Character) void {
        for (&c.built_in) |*x| x.deinit();
        c.arena.deinit();
        gpa.destroy(c);
    }
};

/// A morph target, its mesh, and what we set over the animation.
const Morph = struct { mesh: Live, name: []const u8, set: ?f32 = null };

/// After the scene and the loop have started.
pub fn start(given: W.Api, reflection: *const Reflection) void {
    api = given;
    scene = given.scene();
    ue = reflection;
    var classes: [5]usize = undefined;
    ue.findIn("/Script/Engine", &.{ "AnimInstance", "MeshComponent", "SkinnedMeshComponent", "SkeletalMeshComponent", "SkeletalMesh" }, &classes);
    const anim, const mesh, const skinned, const skeletal, const skeletal_mesh = classes;
    if (anim == 0 or mesh == 0 or skinned == 0 or skeletal == 0) return log.write(.err, "Unreal's skeletal meshes aren't there, so nothing can be posed", .{});
    const anim_place = U.SkeletalMeshComponent.AnimScriptInstance_place_find() orelse return log.write(.err, "Unreal's AnimScriptInstance isn't there, so nothing can be posed", .{});
    const s = U.SkinnedMeshComponent;
    if (s.GetNumBones_find() == null or s.GetBoneName_find() == null or s.GetParentBone_find() == null or U.SceneComponent.K2_GetComponentToWorld_find() == null)
        return log.write(.err, "Unreal's bones can't be listed, so nothing can be posed", .{});
    found = .{ .skeletal = skeletal, .skinned = skinned };
    if (ue.functionNamed(anim, "BlueprintPostEvaluateAnimation")) |f| {
        found.post_evaluate = (ue.readName(f + object.name) orelse return).index;
    } else if (!hookNative(skeletal, anim_place.offset)) return;
    queue = given.phases().queue(W.Update, .before);
    skinning = given.phases().providePipeline(U.Skinning);
    const poses = scene.components(W.Pose).map(.from(readPose));
    const weights = scene.components(W.BlendWeights).map(.from(readWeights));
    maps = .{
        scene.components(W.Skeleton).map(.from(readSkeleton)).asOwned(),
        poses.asOwned(),
        scene.components(W.BlendShapes).map(.from(readShapes)).asOwned(),
        weights.asOwned(),
    };
    if (poses.table != null) poses.apply(U.WriteBones, .on, .from(writePose)) catch {};
    applied = scene.components(W.SkeletonOverride).apply(.from(posing));
    if (canBlend()) {
        // Unreal's functions can only be called on the game thread
        if (weights.table != null) weights.apply(W.Update, .after, .from(writeWeights)) catch {};
    } else log.write(.info, "Unreal's morph targets can't be set, so blend shapes stay the game's", .{});
    const main = given.memory().main();
    Holding.start(ue, skinned, sizeOf(skeletal), .{ .start = main.base, .end = main.base + main.size });
    Animation.start(given, ue);
    const layout: Bones.Layout = .{ .doubles = ue.layout.doubles };
    if (skeletal_mesh != 0 and U.SkinnedMeshComponent.SkinnedAsset_place_find() != null) ref_pose = RefPose.init(ue, layout, skeletal_mesh);
    // Last, as meshes join once it's there
    bones = .{
        .ue = ue,
        .layout = layout,
        .from = sizeOf(mesh),
        .to = sizeOf(skinned),
        .skeletal_from = sizeOf(skinned),
        .skeletal_to = sizeOf(skeletal),
    };
}

fn sizeOf(class: usize) usize {
    return @intCast(@max(ue.structSize(class) orelse 0, 0));
}

/// Before 4.20, `UAnimInstance::PostEvaluateAnimation`, found from the class default's vtable.
fn hookNative(skeletal: usize, anim_at: usize) bool {
    const default = ue.defaultOf(skeletal) orelse {
        log.write(.err, "SkeletalMeshComponent has no default object, so nothing can be posed", .{});
        return false;
    };
    const at = PostEvaluate.find(ue, default, anim_at) orelse {
        log.write(.err, "Can't find PostEvaluateAnimation, so nothing can be posed", .{});
        return false;
    };
    api.hooks().add(PostEvaluateFn, @ptrFromInt(at), .from(onNative), &native, .{ .direct = true }) catch |err| {
        log.write(.err, "Can't hook PostEvaluateAnimation, so nothing can be posed: {s}", .{log.explain(err)});
        return false;
    };
    native_hook = native.hook;
    log.write(.info, "No BlueprintPostEvaluateAnimation, so PostEvaluateAnimation is hooked at 0x{x}", .{at});
    return true;
}

/// Before the loop stops, as what was written goes back on the game thread.
pub fn stop() void {
    {
        holding.lockUncancelable(io);
        defer holding.unlock(io);
        if (each_update.table != null) each_update.drop();
        each_update = .none;
    }
    Animation.drop();
    if (applied.table != null) applied.drop();
    applied = .none;
    for (&maps) |*m| {
        if (m.table != null) m.drop();
        m.* = .none;
    }
    if (native_hook.table != null) native_hook.drop();
    native_hook = .none;
    if (skinning.table != null) skinning.drop();
    skinning = .none;
    // After what posts to it, waiting out a `between` still running
    if (queue.table != null) queue.drop();
    queue = .none;
    @atomicStore(bool, &posted, false, .release);
    if (anyWritten() or anySet() or Holding.any() or Animation.anyPlaying()) {
        var nothing: u8 = 0;
        api.tasks().within(W.Update, .after, .init(&nothing, putBack)) catch |err|
            log.write(.warn, "Posed bones are left as they were, as {t}", .{err});
    }
}

/// After the loop's stopped, so its hook no longer reads what's freed.
pub fn deinit() void {
    Animation.stop();
    Holding.deinit();
    var each = characters.valueIterator();
    while (each.next()) |c| c.*.destroy();
    characters.deinit(gpa);
    characters = .empty;
    posed.deinit(gpa);
    posed = .empty;
    meshes.deinit(gpa);
    meshes = .empty;
    inline for (.{ &animated, &held_wanted, &worlds }) |list| {
        list.deinit(gpa);
        list.* = .empty;
    }
    bones = null;
    ref_pose = null;
    found = .{};
}

fn putBack(_: *u8) void {
    var each = characters.valueIterator();
    while (each.next()) |c| if (ue.objects.isAt(c.*.mesh.component, c.*.mesh.slot)) {
        {
            applying.lockUncancelable(io);
            defer applying.unlock(io);
            restore(c.*);
        }
        handBack(c.*);
    };
    Holding.releaseAll();
    Animation.putBack();
}

/// Whether a bone may still have what posing wrote. Game thread or stopped.
fn anyWritten() bool {
    var each = characters.valueIterator();
    while (each.next()) |c| if (c.*.left > 0) return true;
    return false;
}

/// Whether any morph target's set. Game thread, or once it's stopped.
fn anySet() bool {
    var each = characters.valueIterator();
    while (each.next()) |c| for (c.*.morphs) |m| if (m.set != null) return true;
    return false;
}

// Hearing of meshes

/// From `ProcessEvent`'s hook, after the call.
pub fn called(obj: usize, function: usize) void {
    if (found.post_evaluate == 0 or obj == 0) return;
    if (@as(*align(1) const u32, @ptrFromInt(function + object.name)).* != found.post_evaluate) return;
    evaluated(obj);
}

fn onNative(anim_instance: usize) callconv(skry.thiscall) void {
    native.original(anim_instance);
    evaluated(anim_instance);
}

/// An anim instance has animated its mesh, which is live, so it's read plainly.
fn evaluated(anim_instance: usize) void {
    const b = if (bones) |*b| b else return;
    if (!Loop.onGameThread()) return evaluatedElsewhere(b, anim_instance);
    if (Animation.isActive()) wake();
    const component = ue.mem.live(usize, anim_instance + ue.outerAt());
    if (component == 0) return;
    const entry = meshes.getOrPut(gpa, component) catch return;
    // A new one, or another at a freed one's address
    if (!entry.found_existing or !ue.objects.isAt(component, entry.value_ptr.slot))
        entry.value_ptr.* = .{ .slot = ue.objects.slotOf(component), .skip = !ue.isLive(component, found.skeletal) };
    const m = entry.value_ptr;
    if (m.skip) return;
    // Linked and post-process instances get this too, only the main one counts
    const skeletal: *U.SkeletalMeshComponent = @ptrFromInt(component);
    if (@intFromPtr(skeletal.AnimScriptInstance()) != anim_instance) return;
    // Draws a leader's bones, so the leader's posed instead
    if (Holding.leaderOf(component)) |leader| if (leader.index >= 0 and leader.serial != 0) return;
    b.animated(component);
    // Learned before anything's posed, as nothing animates once it's paused
    if (!b.ready() or b.learningRequired()) {
        animated.append(gpa, .{ .component = component, .slot = m.slot }) catch {};
        wake();
    }
    if (@backingInt(m.entity) == 0) {
        m.tries +%= 1;
        if (m.tries % retry_every != 1) return;
        m.entity = join(component, m) orelse return;
    }
    const wants = overridden(m.entity);
    if (wants.character) |c| if (!@atomicLoad(bool, &c.rebuild, .acquire) and requiredHash(b, component, c.total) != c.required) {
        @atomicStore(bool, &c.rebuild, true, .release);
        wake();
    };
    if (b.ready()) if (wants.character) |c| {
        applying.lockUncancelable(io);
        defer applying.unlock(io);
        if (!wants.posed and c.left == 0) return;
        c.to_world = toWorld(c.mesh.component) orelse return;
        poseIn(c, wants.posed);
    };
}

/// As `evaluated`, on a worker, as some games animate there while paused. Unreal's functions can't be called here.
fn evaluatedElsewhere(b: *const Bones, anim_instance: usize) void {
    if (!@atomicLoad(bool, &is_holding, .acquire) or !b.ready()) return;
    const component = ue.mem.live(usize, anim_instance + ue.outerAt());
    applying.lockUncancelable(io);
    defer applying.unlock(io);
    // Only one that's a character is surely a skeletal mesh
    const c, const is_posed = c: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        var each = characters.valueIterator();
        while (each.next()) |c| if (c.*.mesh.component == component and c.*.built) break :c .{ c.*, posed.contains(c.*.entity) };
        return;
    };
    const skeletal: *U.SkeletalMeshComponent = @ptrFromInt(component);
    if (@intFromPtr(skeletal.AnimScriptInstance()) != anim_instance) return;
    if ((is_posed or c.left > 0) and c.to_world != null) poseIn(c, is_posed);
}

/// Has Wraith put its pose on, or take off what's left of it. Under `applying`.
fn poseIn(c: *Character, is_posed: bool) void {
    if (skinning.table == null) return;
    c.left = if (is_posed) rounds_after else c.left - 1;
    skinning.begin(.{ .entity = c.entity });
    skinning.end();
}

/// Makes `component` its actor's skeleton, if the actor's in the scene and hasn't one.
fn join(component: usize, m: *Mesh) ?W.EntityId {
    const actor = ue.outerOf(component) orelse return null;
    const entity = Scene.entityOf(actor);
    if (@backingInt(entity) == 0) return null;
    const c = gpa.create(Character) catch return null;
    c.* = .{ .arena = .init(gpa), .built_in = .{ .init(gpa), .init(gpa) }, .entity = entity, .mesh = .{ .component = component, .slot = m.slot } };
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const entry = characters.getOrPut(gpa, entity) catch {
            c.destroy();
            return null;
        };
        if (entry.found_existing) {
            c.destroy();
            // Another of its meshes is its skeleton
            if (entry.value_ptr.*.mesh.component != component) m.skip = true;
            return if (m.skip) null else entity;
        }
        entry.value_ptr.* = c;
    }
    inline for (.{ W.Skeleton, W.Pose, W.BlendShapes, W.BlendWeights }) |T| scene.components(T).add(entity, .{}) catch {};
    Animation.joined(entity, c.mesh);
    return entity;
}

/// Its character once built, which only the game thread removes.
fn overridden(entity: W.EntityId) struct { posed: bool, character: ?*Character } {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const c = characters.get(entity);
    return .{ .posed = posed.contains(entity), .character = if (c != null and c.?.built) c else null };
}

/// Has `between` run before the next update, once however often it's asked. Any thread.
pub fn wake() void {
    if (@atomicRmw(bool, &posted, .Xchg, true, .acq_rel)) return;
    if (queue.table == null or !queue.post(.init(&queue, between))) @atomicStore(bool, &posted, false, .release);
}

/// Before an update, on the game thread.
fn between(_: *Skry.Queue) void {
    @atomicStore(bool, &posted, false, .release);
    unhold();
    buildAsked();
    forgetGone();
    Animation.between();
    const b = if (bones) |*b| b else return;
    if (b.ready() and !b.learningRequired()) {
        animated.clearRetainingCapacity();
        return;
    }
    // Only those still there, read plainly after
    var live: std.ArrayList(usize) = .empty;
    defer live.deinit(gpa);
    for (animated.items) |x| if (ue.objects.isAt(x.component, x.slot)) live.append(gpa, x.component) catch break;
    animated.clearRetainingCapacity();
    if (b.ready()) return b.learnRequired(live.items);
    const first = if (live.items.len > 0 and b.arrays == null) numBones(live.items[0]) else null;
    b.learn(live.items, first);
}

/// Takes its pose off, as nothing may animate it again. Game thread, mesh live, under `applying`.
fn restore(c: *Character) void {
    if (c.left == 0) return;
    c.left = 0;
    const b = if (bones) |*b| b else return;
    const to_world = c.to_world orelse return;
    const from_world = to_world.inverse() orelse return;
    const size = b.layout.size();
    worlds.resize(gpa, c.map.len) catch return;
    for ([_]?Bones.Array{ b.drawn(c.mesh.component), b.justAnimated(c.mesh.component) }) |got| {
        const array = got orelse continue;
        if (array.count != c.total) continue;
        for (worlds.items, c.map) |*m, k| m.* = b.layout.read(array.data + k * size).mul(to_world);
        scene.unpose(c.entity, to_world, worlds.items);
        writeBones(b, c, array, worlds.items, from_world);
    }
}

/// Only those that aren't there already.
fn writeBones(b: *const Bones, c: *const Character, array: Bones.Array, to: []const Mat4d, from_world: Mat4d) void {
    const size = b.layout.size();
    for (to, c.map) |world, k| {
        const at = array.data + k * size;
        const want = world.mul(from_world);
        if (!want.approxEql(b.layout.read(at), 1e-5)) b.layout.write(at, want);
    }
}

/// Characters whose mesh has gone. Their entities went with their actors.
fn forgetGone() void {
    var gone: std.ArrayList(*Character) = .empty;
    defer gone.deinit(gpa);
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        var each = characters.iterator();
        while (each.next()) |kv| {
            if (ue.objects.isAt(kv.value_ptr.*.mesh.component, kv.value_ptr.*.mesh.slot)) continue;
            gone.append(gpa, kv.value_ptr.*) catch break;
        }
        for (gone.items) |c| {
            _ = characters.remove(c.entity);
            _ = posed.swapRemove(c.entity);
        }
    }
    for (gone.items) |c| {
        _ = meshes.remove(c.mesh.component);
        Animation.forget(c.entity);
        // One that's still posed elsewhere is done first
        applying.lockUncancelable(io);
        defer applying.unlock(io);
        c.destroy();
    }
}

/// From the scene after a look, on the game thread. Meshes gone are forgotten.
pub fn step() void {
    if (bones == null) return;
    var gone: std.ArrayList(usize) = .empty;
    defer gone.deinit(gpa);
    var each = meshes.iterator();
    while (each.next()) |kv| if (!ue.objects.isAt(kv.key_ptr.*, kv.value_ptr.slot)) gone.append(gpa, kv.key_ptr.*) catch break;
    for (gone.items) |c| _ = meshes.remove(c);
    forgetGone();
}

// Building skeletons

/// Those read before they were built.
fn buildAsked() void {
    var asked: std.ArrayList(*Character) = .empty;
    defer asked.deinit(gpa);
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        var each = characters.valueIterator();
        while (each.next()) |c| if ((c.*.asked and !c.*.built) or @atomicLoad(bool, &c.*.rebuild, .acquire)) asked.append(gpa, c.*) catch break;
    }
    // The rest before the next update
    if (asked.items.len > builds_at_once) wake();
    for (asked.items[0..@min(asked.items.len, builds_at_once)]) |c| {
        @atomicStore(bool, &c.rebuild, false, .release);
        if (!ue.objects.isAt(c.mesh.component, c.mesh.slot)) continue;
        // The other side may still be read, till the next build
        const fresh = &c.built_in[c.side ^ 1];
        _ = fresh.reset(.retain_capacity);
        const a = fresh.allocator();
        const got = build(c, a) catch |err| {
            log.write(.warn, "Can't list a skeleton's bones: {t}", .{err});
            continue;
        };
        const first = !c.built;
        const shapes = if (!first) c.shapes else shapesOf(c) catch |err| shapes: {
            log.write(.warn, "Can't list a skeleton's blend shapes: {t}", .{err});
            break :shapes &.{};
        };
        applying.lockUncancelable(io);
        // Off first, as they're listed afresh
        if (!first) restore(c);
        c.map = got.map;
        c.total = got.total;
        c.required = got.required;
        {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            c.bones = got.bones;
            c.shapes = shapes;
            c.side ^= 1;
            c.built = true;
        }
        applying.unlock(io);
        scene.components(W.Skeleton).reread(c.entity);
        if (!first) continue;
        if (c.shapes.len > 0) {
            scene.components(W.BlendShapes).reread(c.entity);
        } else {
            scene.components(W.BlendShapes).remove(c.entity) catch {};
            scene.components(W.BlendWeights).remove(c.entity) catch {};
        }
    }
}

/// Morph targets of its mesh and its followers. Game thread.
fn shapesOf(c: *Character) error{OutOfMemory}![]const W.BlendShape {
    if (!canBlend()) return &.{};
    const a = c.arena.allocator();
    var components: std.ArrayList(usize) = .empty;
    defer components.deinit(gpa);
    try components.append(gpa, c.mesh.component);
    // A face is often a separate mesh, following the body or animated alone
    var followers: std.ArrayList(Live) = .empty;
    defer followers.deinit(gpa);
    try Holding.followersOf(c.mesh.slot, &followers);
    for (followers.items) |f| try components.append(gpa, f.component);
    var parts_of: std.ArrayList(usize) = .empty;
    defer parts_of.deinit(gpa);
    try Scene.partsOf(gpa, ue.outerOf(c.mesh.component) orelse 0, &parts_of);
    for (parts_of.items) |x| {
        if (std.mem.findScalar(usize, components.items, x) != null) continue;
        if (ue.objects.isObjectPlain(x) and ue.isLive(x, found.skinned)) try components.append(gpa, x);
    }
    const parts = scene.components(W.BlendShapes);
    var shapes: std.ArrayList(W.BlendShape) = .empty;
    var morphs: std.ArrayList(Morph) = .empty;
    var buf: [Reflection.Names.text_most]u8 = undefined;
    for (components.items) |x| {
        const asset = U.SkinnedMeshComponent.SkinnedAsset(@ptrFromInt(x)) orelse continue;
        const targets = Reflection.itemsOf(asset.MorphTargets());
        if (targets.len == 0) continue;
        const mesh = try a.dupe(u8, ue.nameOfLive(@intFromPtr(asset), &buf) orelse "?");
        for (targets) |target| {
            const name = try a.dupe(u8, ue.nameOfLive(@intFromPtr(target orelse continue), &buf) orelse continue);
            const key = try std.fmt.allocPrint(a, "{x}/{s}", .{ x, name });
            try shapes.append(a, .{ .id = parts.addPart(c.entity, .of(.{ .text = .from(key) })), .name = .from(name), .mesh = .from(mesh) });
            try morphs.append(a, .{ .mesh = .{ .component = x, .slot = ue.objects.slotOf(x) }, .name = name });
        }
    }
    c.morphs = morphs.items;
    return shapes.items;
}

fn canBlend() bool {
    return U.SkeletalMeshComponent.SetMorphTarget_find() != null and U.AnimInstance.GetCurveValue_find() != null and
        U.SkinnedMeshComponent.SkinnedAsset_place_find() != null and U.SkeletalMesh.MorphTargets_place_find() != null;
}

/// Its bones by name, each after its parent, as Unreal lists them. Game thread.
/// The bones the mesh animates now, as `RequiredBones` lists, or all of them.
const Built = struct { bones: []const W.Bone, map: []const u32, total: u32, required: u64 };

/// Its bones and rest poses, in `a`. Game thread, mesh live.
fn build(c: *Character, a: std.mem.Allocator) error{ OutOfMemory, Unreadable }!Built {
    const mesh: *U.SkinnedMeshComponent = @ptrFromInt(c.mesh.component);
    const n = numBones(c.mesh.component) orelse return error.Unreadable;
    const names = try a.alloc([]const u8, n);
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    defer index.deinit(gpa);
    for (names, 0..) |*name, i| {
        name.* = try a.dupe(u8, (U.SkinnedMeshComponent.GetBoneName(mesh, @intCast(i)).get() catch return error.Unreadable).slice());
        try index.put(gpa, name.*, @intCast(i));
    }
    const parents = try gpa.alloc(?u32, n);
    defer gpa.free(parents);
    for (parents, names, 0..) |*p, name, i| {
        const parent = U.SkinnedMeshComponent.GetParentBone(mesh, .from(name)).get() catch return error.Unreadable;
        const at = index.get(parent.slice());
        // A parent after it would break posing's order
        p.* = if (at != null and at.? < i) at.? else null;
    }
    const required = if (bones) |*b| b.requiredOf(c.mesh.component, n) else null;
    const map = try a.alloc(u32, if (required) |r| r.len else n);
    if (required) |r| {
        for (map, r) |*m, k| m.* = k;
    } else for (map, 0..) |*m, k| {
        m.* = @intCast(k);
    }
    // Each mesh bone's place in the list, or null if it's left out
    const listed = try gpa.alloc(?u32, n);
    defer gpa.free(listed);
    @memset(listed, null);
    for (map, 0..) |k, i| listed[k] = @intCast(i);
    const rests = try restsOf(a, c.mesh.component, names, parents);
    const skeletons = scene.components(W.Skeleton);
    const list = try a.alloc(W.Bone, map.len);
    for (list, map) |*bone, k| {
        // The nearest listed one up, in case a parent's left out
        var p = parents[k];
        while (p) |x| : (p = parents[x]) if (listed[x] != null) break;
        bone.* = .{
            .id = skeletons.addPart(c.entity, .of(.{ .number = k })),
            .name = .from(names[k]),
            .parent = if (p) |x| .from(listed[x].?) else .none,
            .rest = if (rests) |r| .from(if (p) |x| r[k].mul(r[x].inverse() orelse Mat4d.identity) else r[k]) else .none,
        };
    }
    return .{ .bones = list, .map = map, .total = n, .required = if (required) |r| std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(r)) else 0 };
}

/// Each bone at rest in its mesh's space.
fn restsOf(a: std.mem.Allocator, component: usize, names: []const []const u8, parents: []const ?u32) error{OutOfMemory}!?[]const Mat4d {
    const r = if (ref_pose) |*r| r else return null;
    const locals = try a.alloc(Mat4d, names.len);
    if (names.len == 0 or !r.read(component, names[0], locals)) return null;
    for (locals, parents, 0..) |*m, p, i| if (p) |x| {
        if (x < i) m.* = m.mul(locals[x]);
    };
    return locals;
}

/// `RequiredBones` hashed as `build` has it, 0 for all of them.
fn requiredHash(b: *const Bones, component: usize, total: u32) u64 {
    const r = b.requiredOf(component, total) orelse return 0;
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(r));
}

fn numBones(component: usize) ?u32 {
    const n = U.SkinnedMeshComponent.GetNumBones(@ptrFromInt(component)).get() catch return null;
    return if (n > 0 and n <= Bones.most_bones) @intCast(n) else null;
}

// Applying

fn handBack(c: *Character) void {
    for (c.morphs) |*m| setMorph(m, null);
}

/// Sets those that aren't as they're animated, and hands back the rest.
fn writeWeights(entity: W.EntityId, to: W.BlendWeights) W.SceneError.Error!void {
    if (!Loop.onGameThread()) return error.Failed;
    const c = weighed(entity) orelse return;
    const anim_instance = animOf(c.mesh);
    const weights = to.weights.items();
    if (anim_instance == 0 or weights.len != c.morphs.len) return;
    for (c.morphs, weights) |*m, w| setMorph(m, if (@abs(w - weightOf(m.*, anim_instance)) > 1e-6) @floatCast(w) else null);
}

/// The character of `entity`, if it has shapes and its mesh is there. Game thread only.
fn weighed(entity: W.EntityId) ?*Character {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const c = characters.get(entity) orelse return null;
    return if (c.built and c.morphs.len > 0 and ue.objects.isAt(c.mesh.component, c.mesh.slot)) c else null;
}

/// The main one of a `SkeletalMeshComponent`, or 0. Game thread only.
pub fn animOf(mesh: Live) usize {
    if (!ue.objects.isAt(mesh.component, mesh.slot)) return 0;
    return @intFromPtr(U.SkeletalMeshComponent.AnimScriptInstance(@ptrFromInt(mesh.component)));
}

/// From its mesh's animation, else the body's.
fn weightOf(m: Morph, body: usize) f64 {
    const anim = animOf(m.mesh);
    return curve(if (anim != 0) anim else body, m.name);
}

fn curve(anim_instance: usize, name: []const u8) f64 {
    return U.AnimInstance.GetCurveValue(@ptrFromInt(anim_instance), .from(name)).get() catch 0;
}

/// Over the animation's, or null to hand back. Only on change, as it lasts.
fn setMorph(m: *Morph, value: ?f32) void {
    if (m.set == value) return;
    m.set = value;
    if (!ue.objects.isAt(m.mesh.component, m.mesh.slot)) return;
    U.SkeletalMeshComponent.SetMorphTarget(@ptrFromInt(m.mesh.component), .from(m.name), value orelse 0, value == null).check() catch {};
}

/// A posed mesh has to animate, whatever the game's doing.
fn posing(entity: W.EntityId, to: ?W.SkeletonOverride) W.SceneError.Error!void {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (to != null) posed.put(gpa, entity, {}) catch log.write(.warn, "Out of memory to pose entity {d}", .{@backingInt(entity)}) else _ = posed.swapRemove(entity);
        if (posed.count() == 0) return;
    }
    holding.lockUncancelable(io);
    defer holding.unlock(io);
    if (each_update.table == null) each_update = api.phases().on(W.Update, .from(update));
}

/// Holds meshes posed or being put back. Each update, game thread.
fn update() void {
    if (!Loop.onGameThread()) return;
    held_wanted.clearRetainingCapacity();
    {
        applying.lockUncancelable(io);
        defer applying.unlock(io);
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        var each = characters.valueIterator();
        while (each.next()) |c| if (c.*.built and (posed.contains(c.*.entity) or c.*.left > 0)) {
            if (ue.objects.isAt(c.*.mesh.component, c.*.mesh.slot)) c.*.to_world = toWorld(c.*.mesh.component);
            held_wanted.append(gpa, c.*.mesh) catch break;
        };
    }
    @atomicStore(bool, &is_holding, held_wanted.items.len > 0, .release);
    Holding.hold(held_wanted.items, Speed.paused());
    if (held_wanted.items.len == 0 and !Holding.any()) wake();
}

/// Stops holding once nothing's posed or held.
fn unhold() void {
    if (Holding.any()) return;
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (posed.count() > 0) return;
    }
    @atomicStore(bool, &is_holding, false, .release);
    holding.lockUncancelable(io);
    defer holding.unlock(io);
    if (each_update.table != null) each_update.drop();
    each_update = .none;
}

/// Over the bones just animated, in a round of its own.
fn writePose(entity: W.EntityId, to: W.Pose) W.SceneError.Error!void {
    const b = if (bones) |*b| b else return;
    const c = characterOf(entity) orelse return;
    const array = b.justAnimated(c.mesh.component) orelse return;
    if (array.count != c.total or to.bones.items().len != c.map.len) return;
    writeBones(b, c, array, to.bones.items(), (c.to_world orelse return).inverse() orelse return);
}

/// Once it's built. Only the game thread removes it, and not in a round of its own.
fn characterOf(entity: W.EntityId) ?*Character {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const c = characters.get(entity) orelse return null;
    return if (c.built) c else null;
}

fn toWorld(component: usize) ?Mat4d {
    const t = U.SceneComponent.K2_GetComponentToWorld(@ptrFromInt(component)).get() catch return null;
    return .transform(t.translation, t.rotation, t.scale);
}

// Reading

fn readSkeleton(entity: W.EntityId, into: *W.Skeleton) bool {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const c = characters.get(entity) orelse return false;
        if (c.built) {
            into.bones = .from(c.bones);
            return true;
        }
        c.asked = true;
    }
    wake();
    return false;
}

/// Each bone in the world, as drawn, or as just animated in a round of its own. Otherwise game thread only.
fn readPose(entity: W.EntityId, into: *W.Pose) bool {
    const in_round = if (api.phases().context(U.Skinning)) |x| x.entity == entity else false;
    if (!in_round and !Loop.onGameThread()) return false;
    const b = if (bones) |*b| b else return false;
    if (!b.ready()) return false;
    const c = characterOf(entity) orelse return false;
    if (!in_round and !ue.objects.isAt(c.mesh.component, c.mesh.slot)) return false;
    const array = (if (in_round) b.justAnimated(c.mesh.component) else b.drawn(c.mesh.component)) orelse return false;
    if (array.count != c.total) return false;
    const to_world = (if (in_round) c.to_world else toWorld(c.mesh.component)) orelse return false;
    if (!into.bones.resize(c.map.len)) return false;
    into.model = to_world;
    const size = b.layout.size();
    for (into.bones.items(), c.map) |*m, k| m.* = b.layout.read(array.data + k * size).mul(to_world);
    return true;
}

fn readShapes(entity: W.EntityId, into: *W.BlendShapes) bool {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const c = characters.get(entity) orelse return false;
        if (c.built) {
            if (c.shapes.len == 0) return false;
            into.shapes = .from(c.shapes);
            return true;
        }
        c.asked = true;
    }
    wake();
    return false;
}

/// What the animation has each at. Game thread only.
fn readWeights(entity: W.EntityId, into: *W.BlendWeights) bool {
    if (!Loop.onGameThread()) return false;
    const c = weighed(entity) orelse return false;
    const anim_instance = animOf(c.mesh);
    if (anim_instance == 0 or !into.weights.resize(c.morphs.len)) return false;
    for (into.weights.items(), c.morphs) |*w, m| w.* = weightOf(m, anim_instance);
    return true;
}
