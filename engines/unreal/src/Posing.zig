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
const U = @import("unreal").Unreal;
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

/// Writes remembered for each bone, as Unreal swaps its arrays.
const wrote_most = 4;

var api: W.Api = .none;
var scene: W.Scene = .none;
var ue: *const Reflection = undefined;
var maps: [4]Skry.Owned = @splat(.none);
var applied: [2]Skry.Owned = @splat(.none);

/// Builds skeletons and learns where bones are, before the next update.
var queue: Skry.Queue = .none;

var posted: bool = false;

var found: Found = .{};

var native_hook: W.Hook = .none;
var native_original: usize = 0;

/// A skeleton or pose was asked for, so where bones are is learned.
var wanted: bool = false;

/// Characters and those posed, under `lock`. Only the game thread adds or removes.
var lock: std.Io.Mutex = .init;

var characters: std.AutoHashMapUnmanaged(W.EntityId, *Character) = .empty;
var posed: std.array_hash_map.Auto(W.EntityId, void) = .empty;
var blended: std.array_hash_map.Auto(W.EntityId, void) = .empty;

/// Holds the posed meshes each update, while any are posed or held, under `holding`.
var each_update: Skry.Owned = .none;

var holding: std.Io.Mutex = .init;

// Game thread only from here down

var bones: ?Bones = null;

/// Meshes' rest poses. Game thread only.
var ref_pose: ?RefPose = null;

/// Every mesh post-evaluated, by component.
var meshes: std.AutoHashMapUnmanaged(usize, Mesh) = .empty;

/// Those animated since the last update, for learning.
var animated: std.ArrayList(Live) = .empty;

var input: std.ArrayList(Mat4d) = .empty;
var held_wanted: std.ArrayList(Live) = .empty;
var stales: std.ArrayList(bool) = .empty;
var worlds: std.ArrayList(Mat4d) = .empty;
var weights: std.ArrayList(f64) = .empty;
var weights_in: std.ArrayList(f64) = .empty;

const Found = struct {
    /// `SkeletalMeshComponent`.
    skeletal: usize = 0,

    skinned: usize = 0,

    anim_instance: usize = 0,
    leader: ?usize = null,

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

    /// No longer blended, so what was set is handed back.
    unblend: bool = false,

    /// Each bone as the game last set it, in mesh space. Game thread only.
    base: []Mat4d = &.{},

    /// Hashes of the last writes into each bone. Game thread only.
    wrote: [][wrote_most]u64 = &.{},

    ring: u8 = 0,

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
    const anim_at = declared(U.Posing.animInstance_find) orelse return log.write(.err, "Unreal's AnimScriptInstance isn't there, so nothing can be posed", .{});
    const s = U.SkinnedMeshComponent;
    if (s.GetNumBones_find() == null or s.GetBoneName_find() == null or s.GetParentBone_find() == null or U.SceneComponent.K2_GetComponentToWorld_find() == null)
        return log.write(.err, "Unreal's bones can't be listed, so nothing can be posed", .{});
    found = .{ .skeletal = skeletal, .skinned = skinned, .anim_instance = anim_at, .leader = declared(U.Posing.leader_find) };
    if (ue.functionNamed(anim, "BlueprintPostEvaluateAnimation")) |f| {
        found.post_evaluate = (ue.readName(f + object.name) orelse return).index;
    } else if (!hookNative(skeletal, anim_at)) return;
    queue = given.phases().queue(W.Update, .before);
    maps = .{
        scene.components(W.Skeleton).map(.from(readSkeleton), .none, .none),
        scene.components(W.Pose).map(.from(readPose), .none, .none),
        scene.components(W.BlendShapes).map(.from(readShapes), .none, .none),
        scene.components(W.BlendWeights).map(.from(readWeights), .none, .none),
    };
    applied[0] = scene.components(W.SkeletonOverride).apply(.from(pose));
    if (canBlend()) {
        applied[1] = scene.components(W.BlendShapesOverride).apply(.from(blend));
    } else log.write(.info, "Unreal's morph targets can't be set, so blend shapes stay the game's", .{});
    Holding.start(ue, skinned, found.leader);
    Animation.start(given, ue, anim_at);
    const layout: Bones.Layout = .{ .doubles = ue.layout.doubles };
    if (skeletal_mesh != 0) if (declared(U.Posing.asset_find)) |at| {
        ref_pose = RefPose.init(ue, layout, at, skeletal_mesh);
    };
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
    native_hook = api.hooks().add(at, @intFromPtr(&onNative), .{ .original = &native_original, .direct = true }).get() catch |err| {
        log.write(.err, "Can't hook PostEvaluateAnimation, so nothing can be posed: {s}", .{log.explain(err)});
        return false;
    };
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
    for (&applied) |*x| {
        if (x.table != null) x.drop();
        x.* = .none;
    }
    for (&maps) |*m| {
        if (m.table != null) m.drop();
        m.* = .none;
    }
    if (native_hook.table != null) native_hook.drop();
    native_hook = .none;
    // After what posts to it, waiting out a `between` still running
    if (queue.table != null) queue.drop();
    queue = .none;
    @atomicStore(bool, &posted, false, .release);
    if (anyWritten() or anySet() or Holding.any() or Animation.anyPlaying()) {
        var nothing: u8 = 0;
        api.tasks().within(W.Update, .after, .init(&nothing, putBack)).check() catch |err|
            log.write(.warn, "Posed bones are left as they were, as {t}", .{err});
    }
    @atomicStore(bool, &wanted, false, .release);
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
    blended.deinit(gpa);
    blended = .empty;
    meshes.deinit(gpa);
    meshes = .empty;
    inline for (.{ &animated, &input, &held_wanted, &stales, &worlds, &weights, &weights_in }) |list| {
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
        restore(c.*);
        handBack(c.*);
    };
    Holding.releaseAll();
    Animation.putBack();
}

/// Whether a bone may still have what posing wrote. Game thread or stopped.
fn anyWritten() bool {
    var each = characters.valueIterator();
    while (each.next()) |c| if (edited(c.*)) return true;
    return false;
}

fn edited(c: *const Character) bool {
    for (c.wrote) |w| if (std.mem.findNone(u64, &w, &.{0}) != null) return true;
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
    @as(*const PostEvaluateFn, @ptrFromInt(native_original))(anim_instance);
    evaluated(anim_instance);
}

/// An anim instance has animated its mesh, which is live, so it's read plainly.
fn evaluated(anim_instance: usize) void {
    const b = if (bones) |*b| b else return;
    if (!Loop.onGameThread()) return;
    if (Animation.isActive()) wake();
    const mem = ue.mem;
    const component = mem.live(usize, anim_instance + ue.outerAt());
    if (component == 0) return;
    const entry = meshes.getOrPut(gpa, component) catch return;
    // A new one, or another at a freed one's address
    if (!entry.found_existing or !ue.objects.isAt(component, entry.value_ptr.slot))
        entry.value_ptr.* = .{ .slot = ue.objects.slotOf(component), .skip = !ue.isLive(component, found.skeletal) };
    const m = entry.value_ptr;
    if (m.skip) return;
    // Linked and post-process instances get this too, only the main one counts
    if (mem.live(usize, component + found.anim_instance) != anim_instance) return;
    // Draws a leader's bones, so the leader's posed instead
    if (found.leader) |at| if (mem.live(i32, component + at) >= 0 and mem.live(i32, component + at + 4) != 0) return;
    b.animated(component);
    if ((!b.ready() or b.learningRequired()) and @atomicLoad(bool, &wanted, .acquire)) {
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
    if (b.ready()) if (wants.character) |c| if (wants.posed or edited(c)) poseOne(b, c, wants.posed) catch {};
    if (wants.blended) blendOne(m.entity, anim_instance) catch {};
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
    inline for (.{ W.Skeleton, W.Pose, W.BlendShapes, W.BlendWeights }) |T| _ = scene.components(T).add(entity, .{});
    Animation.joined(entity, c.mesh);
    return entity;
}

/// Its character once built, which only the game thread removes.
fn overridden(entity: W.EntityId) struct { posed: bool, blended: bool, character: ?*Character } {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const c = characters.get(entity);
    return .{ .posed = posed.contains(entity), .blended = blended.contains(entity), .character = if (c != null and c.?.built) c else null };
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
    unblendAll();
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

/// Bones posing wrote, put back as the game set them. Game thread, mesh live.
fn restore(c: *Character) void {
    const b = if (bones) |*b| b else return;
    const size = b.layout.size();
    for ([_]?Bones.Array{ b.drawn(c.mesh.component), b.justAnimated(c.mesh.component) }) |got| {
        const array = got orelse continue;
        if (array.count != c.total) continue;
        for (c.base, c.wrote, c.map) |base, wrote, k| {
            const at = array.data + k * size;
            if (std.mem.findScalar(u64, &wrote, hashOf(at, size)) != null) b.layout.write(at, base);
        }
    }
    for (c.wrote) |*w| w.* = @splat(0);
}

fn hashOf(at: usize, size: usize) u64 {
    return std.hash.Wyhash.hash(0, @as([*]const u8, @ptrFromInt(at))[0..size]);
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
            _ = blended.swapRemove(c.entity);
        }
    }
    for (gone.items) |c| {
        _ = meshes.remove(c.mesh.component);
        Animation.forget(c.entity);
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
        // Bones still holding a write go back first, as they're listed afresh
        if (!first) restore(c);
        c.base = a.alloc(Mat4d, got.bones.len) catch continue;
        c.wrote = a.alloc([wrote_most]u64, got.bones.len) catch continue;
        for (c.wrote) |*w| w.* = @splat(0);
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
        scene.components(W.Skeleton).reread(c.entity);
        if (!first) continue;
        if (c.shapes.len > 0) {
            scene.components(W.BlendShapes).reread(c.entity);
        } else {
            _ = scene.components(W.BlendShapes).remove(c.entity);
            _ = scene.components(W.BlendWeights).remove(c.entity);
        }
    }
}

/// Morph targets of its mesh and its followers. Game thread.
fn shapesOf(c: *Character) error{OutOfMemory}![]const W.BlendShape {
    if (!canBlend()) return &.{};
    const asset_at = declared(U.Posing.asset_find) orelse return &.{};
    const targets_at = declared(U.Posing.morphTargets_find) orelse return &.{};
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
        const asset = ue.mem.live(usize, x + asset_at);
        if (asset == 0) continue;
        const list = ue.mem.live(Reflection.TArray, asset + targets_at);
        const data = @intFromPtr(list.data);
        if (data == 0 or list.num <= 0) continue;
        const mesh = try a.dupe(u8, ue.nameOfLive(asset, &buf) orelse "?");
        for (0..@intCast(list.num)) |i| {
            const target = ue.mem.live(usize, data + i * @sizeOf(usize));
            if (target == 0) continue;
            const name = try a.dupe(u8, ue.nameOfLive(target, &buf) orelse continue);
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
        declared(U.Posing.asset_find) != null and declared(U.Posing.morphTargets_find) != null;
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

fn blend(entity: W.EntityId, to: skry.Opt(W.BlendShapesOverride)) W.SceneError.Error!void {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (to.get() != null) {
            blended.put(gpa, entity, {}) catch log.write(.warn, "Out of memory to blend entity {d}", .{@backingInt(entity)});
            return;
        }
        _ = blended.swapRemove(entity);
        const c = characters.get(entity) orelse return;
        c.unblend = true;
    }
    wake();
}

/// Hands back what's no longer blended.
fn unblendAll() void {
    var each = characters.valueIterator();
    while (each.next()) |c| {
        const was = was: {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            defer c.*.unblend = false;
            break :was c.*.unblend and !blended.contains(c.*.entity);
        };
        if (was and ue.objects.isAt(c.*.mesh.component, c.*.mesh.slot)) handBack(c.*);
    }
}

fn handBack(c: *Character) void {
    for (c.morphs) |*m| setMorph(m, null);
}

/// The animation's weights through Wraith, changes set over them. Game thread.
fn blendOne(entity: W.EntityId, anim_instance: usize) error{OutOfMemory}!void {
    const c = c: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const c = characters.get(entity) orelse return;
        if (!c.built or c.morphs.len == 0) return;
        break :c c;
    };
    const n = c.morphs.len;
    try weights.resize(gpa, n);
    try weights_in.resize(gpa, n);
    for (c.morphs, weights_in.items) |m, *w| w.* = weightOf(m, anim_instance);
    @memcpy(weights.items, weights_in.items);
    const any = scene.blend(entity, .from(weights.items));
    for (c.morphs, weights.items, weights_in.items) |*m, w, was| setMorph(m, if (any and w != was) @floatCast(w) else null);
}

/// From its mesh's animation, else the body's.
fn weightOf(m: Morph, body: usize) f64 {
    const anim = if (ue.objects.isAt(m.mesh.component, m.mesh.slot)) ue.mem.live(usize, m.mesh.component + found.anim_instance) else 0;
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

fn pose(entity: W.EntityId, to: skry.Opt(W.SkeletonOverride)) W.SceneError.Error!void {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (to.get() != null) posed.put(gpa, entity, {}) catch log.write(.warn, "Out of memory to pose entity {d}", .{@backingInt(entity)}) else _ = posed.swapRemove(entity);
        @atomicStore(bool, &wanted, true, .release);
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
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        var each = characters.valueIterator();
        while (each.next()) |c| if (c.*.built and (posed.contains(c.*.entity) or edited(c.*))) held_wanted.append(gpa, c.*.mesh) catch break;
    }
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
    holding.lockUncancelable(io);
    defer holding.unlock(io);
    if (each_update.table != null) each_update.drop();
    each_update = .none;
}

/// Hands Wraith the bones just animated, and writes back what changed.
fn poseOne(b: *const Bones, c: *Character, is_posed: bool) error{OutOfMemory}!void {
    const count = c.base.len;
    const array = b.justAnimated(c.mesh.component) orelse return;
    if (array.count != c.total) return;
    const to_world = toWorld(c.mesh.component) orelse return;
    const size = b.layout.size();
    try input.resize(gpa, count);
    try worlds.resize(gpa, count);
    try stales.resize(gpa, count);
    for (input.items, stales.items, c.base, c.wrote, c.map) |*m, *stale, *base, wrote, k| {
        const at = array.data + k * size;
        stale.* = std.mem.findNone(u64, &wrote, &.{0}) != null and std.mem.findScalar(u64, &wrote, hashOf(at, size)) != null;
        if (!stale.*) base.* = b.layout.read(at);
        m.* = base.mul(to_world);
    }
    @memcpy(worlds.items, input.items);
    const any = is_posed and scene.pose(c.entity, .from(worlds.items));
    const from_world = to_world.inverse() orelse return;
    c.ring = (c.ring + 1) % wrote_most;
    for (worlds.items, input.items, stales.items, c.base, c.wrote, c.map) |world, was, stale, base, *wrote, k| {
        const at = array.data + k * size;
        const changed = any and !std.meta.eql(world, was);
        if (changed) b.layout.write(at, world.mul(from_world)) else if (stale) b.layout.write(at, base);
        wrote[c.ring] = if (changed) hashOf(at, size) else 0;
    }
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

/// Each bone in the world, as drawn. Game thread only.
fn readPose(entity: W.EntityId, into: *W.Pose) bool {
    if (!Loop.onGameThread()) {
        return false;
    }
    @atomicStore(bool, &wanted, true, .release);
    const b = if (bones) |*b| b else return false;
    if (!b.ready()) return false;
    // Only the game thread removes it or builds it again
    const c = c: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const c = characters.get(entity) orelse return false;
        if (!c.built) return false;
        break :c c;
    };
    if (!ue.objects.isAt(c.mesh.component, c.mesh.slot)) return false;
    const array = b.drawn(c.mesh.component) orelse return false;
    if (array.count != c.total) return false;
    const to_world = toWorld(c.mesh.component) orelse return false;
    if (!into.bones.resize(c.map.len)) return false;
    const size = b.layout.size();
    for (into.bones.items().slice(), c.map) |*m, k| m.* = b.layout.read(array.data + k * size).mul(to_world);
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
    const c = c: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const c = characters.get(entity) orelse return false;
        if (!c.built or c.morphs.len == 0) return false;
        break :c c;
    };
    if (!ue.objects.isAt(c.mesh.component, c.mesh.slot)) return false;
    const anim_instance = ue.mem.live(usize, c.mesh.component + found.anim_instance);
    if (anim_instance == 0 or !into.weights.resize(c.morphs.len)) return false;
    for (into.weights.items().slice(), c.morphs) |*w, m| w.* = weightOf(m, anim_instance);
    return true;
}

fn declared(find: anytype) ?usize {
    const o = find() orelse return null;
    return if (o.* == 0) null else o.*;
}
