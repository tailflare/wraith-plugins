//! Characters, skinned meshes sharing a skeleton, animated, posed and blended after the game's update.

const std = @import("std");
const Engine = @import("Engine.zig");
const Listing = @import("Listing.zig");
const Scene = @import("Scene.zig");
const log = @import("log.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unity").Unity;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const Mat4d = @FieldType(W.Camera, "view");
const Vec3d = @FieldType(W.Transform, "position");
const Quatd = @FieldType(W.Transform, "rotation");
const gpa = memory.allocator;
const io = @import("io.zig").io;

/// How far up from a bone it looks for the rest of its skeleton.
const most_climbed = 64;

/// Unity's weights go to 100, Wraith's to 1.
const unity_weight = 100;

var api: W.Api = .none;
var scene: W.Scene = .none;
var maps: [7]Skry.Owned = @splat(.none);
var applied: [3]Skry.Owned = @splat(.none);

/// Poses and blends each update, while any entity has an override. Under `holding`, which `update` never takes.
var each_update: Skry.Owned = .none;

var holding: std.Io.Mutex = .init;

/// Puts back what was written, before the next update.
var restoring: Skry.Queue = .none;

/// Characters by entity, and entities with overrides, under `lock`. Only Unity's main thread changes `characters`.
var lock: std.Io.Mutex = .init;

var characters: std.array_hash_map.Auto(W.EntityId, *Character) = .empty;
var posed: std.array_hash_map.Auto(W.EntityId, void) = .empty;
var blended: std.array_hash_map.Auto(W.EntityId, void) = .empty;
var animated: std.array_hash_map.Auto(W.EntityId, void) = .empty;

/// GameObjects the characters are made of or under, by id, so only their moves and removals find them again.
var used: std.AutoHashMapUnmanaged(u64, void) = .empty;

/// Replaced ones, freed at the next `regroup`, as a read may still have their bones.
var retired: std.ArrayList(*Character) = .empty;

// Main thread only from here down

/// Edits, with what the game had.
var written: std.ArrayList(Written) = .empty;

var written_shapes: std.ArrayList(WrittenShape) = .empty;

/// What an update works on, kept for the next.
var entities: std.ArrayList(W.EntityId) = .empty;

var input: std.ArrayList(Mat4d) = .empty;
var worlds: std.ArrayList(Mat4d) = .empty;
var weights: std.ArrayList(f64) = .empty;
var weights_in: std.ArrayList(f64) = .empty;

/// A node went, so they're found again after the update.
var stale: bool = false;

const Character = struct {
    arena: std.heap.ArenaAllocator,
    entity: W.EntityId,

    /// Parents first, the root at 0.
    nodes: []Node = &.{},

    bones: []W.Bone = &.{},
    renderers: []Renderer = &.{},
    shapes: []W.BlendShape = &.{},

    /// Its Animator's GameObject, which the clips' paths start from.
    animator: ?Object = null,

    clips: []W.AnimationClip = &.{},

    /// Each clip's, in order.
    clip_objects: []Object = &.{},

    fn destroy(c: *Character) void {
        c.arena.deinit();
        gpa.destroy(c);
    }
};

/// A Unity object, and its id.
const Object = struct { handle: Handle, id: u64 };

/// A Transform in a skeleton, and its GameObject's id.
const Node = struct { transform: Handle, id: u64, object: u64, parent: ?u32 };

/// A SkinnedMeshRenderer, and where its shapes are among its character's.
const Renderer = struct { component: Handle, id: u64, first: u32, count: u32 };

const Written = struct { transform: Handle, id: u64, game: Local };
const WrittenShape = struct { renderer: Handle, id: u64, index: i32, game: f32 };

/// A transform's own position, rotation and scale, relative to its parent.
const Local = struct {
    position: Vec3d,
    rotation: Quatd,
    scale: Vec3d,

    fn read(t: Handle) Local {
        const at = Scene.ptr(U.Transform, t);
        return .{ .position = U.Transform.get_localPosition(at).cast(f64), .rotation = U.Transform.get_localRotation(at).cast(f64), .scale = U.Transform.get_localScale(at).cast(f64) };
    }

    fn write(l: Local, t: Handle) void {
        const at = Scene.ptr(U.Transform, t);
        U.Transform.set_localPosition(at, l.position.cast(f32));
        U.Transform.set_localRotation(at, l.rotation.cast(f32));
        U.Transform.set_localScale(at, l.scale.cast(f32));
    }

    fn matrix(l: Local) Mat4d {
        return .transform(l.position, l.rotation, l.scale);
    }

    /// Out of a matrix with no shear, which is all posing makes.
    fn of(m: Mat4d) Local {
        return .{ .position = m.getTranslation(), .rotation = m.rotation(), .scale = .{ .x = m.row(0).xyz().length(), .y = m.row(1).xyz().length(), .z = m.row(2).xyz().length() } };
    }

    fn near(a: Local, b: Local) bool {
        const flipped: Quatd = .{ .x = -b.rotation.x, .y = -b.rotation.y, .z = -b.rotation.z, .w = -b.rotation.w };
        return a.position.approxEql(b.position, 1e-4) and a.scale.approxEql(b.scale, 1e-5) and (a.rotation.approxEql(b.rotation, 1e-5) or a.rotation.approxEql(flipped, 1e-5));
    }
};

/// After Scene's started.
pub fn start(given: W.Api) void {
    if (!Scene.following()) return;
    if (U.SkinnedMeshRenderer.get_bones_find() == null) return log.write(.info, "This Unity can't list a mesh's bones, so nothing can be posed", .{});
    api = given;
    scene = given.scene();
    maps = .{
        scene.components(W.Skeleton).map(.from(readSkeleton), .none, .none),
        scene.components(W.Pose).map(.from(readPose), .none, .none),
        scene.components(W.BlendShapes).map(.from(readShapes), .none, .none),
        scene.components(W.BlendWeights).map(.from(readWeights), .none, .none),
        scene.components(W.Character).map(.from(readCharacter), .none, .none),
        scene.components(W.BoundsFromChildren).map(.from(readWhole), .none, .none),
        scene.components(W.AnimationClips).map(.from(readClips), .none, .none),
    };
    restoring = given.phases().queue(W.Update, .before);
    const t = U.Transform;
    if (t.get_localPosition_find() != null and t.set_localPosition_find() != null and t.get_localRotation_find() != null and t.set_localRotation_find() != null and
        t.get_localScale_find() != null and t.set_localScale_find() != null and t.get_localToWorldMatrix_find() != null)
    {
        applied[0] = scene.components(W.SkeletonOverride).apply(.from(pose));
    } else log.write(.info, "This Unity can't set a transform's own position, rotation and scale, so nothing can be posed", .{});
    const r = U.SkinnedMeshRenderer;
    if (r.get_sharedMesh_find() != null and r.GetBlendShapeWeight_find() != null and r.SetBlendShapeWeight_find() != null and
        U.Mesh.get_blendShapeCount_find() != null and U.Mesh.GetBlendShapeName_find() != null)
    {
        applied[1] = scene.components(W.BlendShapesOverride).apply(.from(blend));
    } else log.write(.info, "This Unity can't read blend shapes, so they can't be set", .{});
    if (canAnimate()) {
        applied[2] = scene.components(W.AnimationOverride).apply(.from(animate));
    } else log.write(.info, "This Unity can't list or sample an Animator's clips, so they can't be played", .{});
    // Scene may have found its skinned meshes already
    var nothing: u8 = 0;
    onMain(&nothing, regroupNow) catch |err| log.write(.info, "Characters weren't found yet, as {s}", .{Listing.whyNot(err)});
}

/// Through its own `api`, as Listing's may not have started.
fn onMain(ctx: *u8, comptime work: fn (*u8) void) W.PhaseError.Error!void {
    return api.tasks().within(W.Update, .after, .init(ctx, work)).check();
}

fn regroupNow(_: *u8) void {
    regroup();
}

/// Before Scene stops. Unity's main thread puts back what was written, if it still runs.
pub fn stop() void {
    for (&applied) |*x| {
        if (x.table != null) x.drop();
        x.* = .none;
    }
    {
        holding.lockUncancelable(io);
        defer holding.unlock(io);
        if (each_update.table != null) each_update.drop();
        each_update = .none;
    }
    if (written.items.len > 0 or written_shapes.items.len > 0) {
        var nothing: u8 = 0;
        onMain(&nothing, putBack) catch |err| log.write(.info, "Poses weren't put back, as {s}", .{Listing.whyNot(err)});
    }
    if (restoring.table != null) restoring.drop();
    restoring = .none;
    for (&maps) |*x| {
        if (x.table != null) x.drop();
        x.* = .none;
    }
    for (characters.values()) |c| c.destroy();
    characters.deinit(gpa);
    characters = .empty;
    for (retired.items) |c| c.destroy();
    retired.deinit(gpa);
    retired = .empty;
    used.deinit(gpa);
    used = .empty;
    posed.deinit(gpa);
    posed = .empty;
    blended.deinit(gpa);
    blended = .empty;
    animated.deinit(gpa);
    animated = .empty;
    written.deinit(gpa);
    written = .empty;
    written_shapes.deinit(gpa);
    written_shapes = .empty;
    inline for (.{ &entities, &input, &worlds, &weights, &weights_in }) |x| {
        x.deinit(gpa);
        x.* = .empty;
    }
    stale = false;
}

// Applying

fn pose(entity: W.EntityId, to: skry.Opt(W.SkeletonOverride)) W.SceneError.Error!void {
    track(&posed, entity, to.get() != null);
}

fn blend(entity: W.EntityId, to: skry.Opt(W.BlendShapesOverride)) W.SceneError.Error!void {
    track(&blended, entity, to.get() != null);
}

fn animate(entity: W.EntityId, to: skry.Opt(W.AnimationOverride)) W.SceneError.Error!void {
    track(&animated, entity, to.get() != null);
}

/// Runs each update while anything's overridden.
fn track(set: *std.array_hash_map.Auto(W.EntityId, void), entity: W.EntityId, on: bool) void {
    const any = any: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (on) set.put(gpa, entity, {}) catch log.write(.warn, "Out of memory to pose entity {d}", .{@backingInt(entity)}) else _ = set.swapRemove(entity);
        break :any posed.count() + blended.count() + animated.count() > 0;
    };
    holding.lockUncancelable(io);
    defer holding.unlock(io);
    if (any and each_update.table == null) each_update = api.phases().on(W.Bones, .from(update)) else if (!any and each_update.table != null) {
        each_update.drop();
        each_update = .none;
    }
}

/// Once the game's animated, before it's drawn.
fn update() void {
    if (std.Thread.getCurrentId() != Scene.main_id) return;
    animateAll();
    for ([_]*std.array_hash_map.Auto(W.EntityId, void){ &posed, &blended }, 0..) |set, i| {
        entities.clearRetainingCapacity();
        {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            entities.appendSlice(gpa, set.keys()) catch return;
        }
        for (entities.items) |e| if (characters.get(e)) |c| {
            if (i == 0) poseOne(c) catch {} else blendOne(c) catch {};
        };
    }
    if (written.items.len > 0 or written_shapes.items.len > 0) _ = restoring.post(.init(&restoring, restore));
    if (stale) regroup();
}

/// Their clips go first, so posing goes on top. What the game animates puts it back.
fn animateAll() void {
    entities.clearRetainingCapacity();
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        entities.appendSlice(gpa, animated.keys()) catch return;
    }
    if (entities.items.len == 0) return;
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    const overrides = scene.components(W.AnimationOverride);
    for (entities.items) |e| {
        const c = characters.get(e) orelse continue;
        const o = overrides.read(v, e) orelse continue;
        for (o.plays.slice()) |play| animateOne(c, play);
    }
}

/// Unity's clips play on the whole body, without blending.
fn animateOne(c: *Character, play: W.AnimationPlay) void {
    const object = c.animator orelse return;
    if (!Engine.stillIs(object.handle, object.id)) {
        stale = true;
        return;
    }
    for (c.clips, c.clip_objects) |clip, x| {
        if (clip.id != play.clip) continue;
        if (!Engine.stillIs(x.handle, x.id)) {
            stale = true;
            return;
        }
        return U.AnimationClip.SampleAnimation(Scene.ptr(U.GameObject, object.handle), Scene.ptr(U.AnimationClip, x.handle), @floatCast(scene.played(c.entity, play)), 0);
    }
}

fn canAnimate() bool {
    return U.Animator.get_runtimeAnimatorController_find() != null and U.RuntimeAnimatorController.get_animationClips_find() != null and
        U.AnimationClip.get_length_find() != null and U.AnimationClip.SampleAnimation_find() != null and U.Object.get_name_find() != null;
}

fn poseOne(c: *Character) error{OutOfMemory}!void {
    const n = c.nodes.len;
    try input.resize(gpa, n);
    try worlds.resize(gpa, n);
    const to_world = U.Transform.get_localToWorldMatrix_find().?;
    for (c.nodes, input.items) |node, *m| {
        if (!Engine.stillIs(node.transform, node.id)) {
            stale = true;
            return;
        }
        m.* = to_world(Scene.ptr(U.Transform, node.transform)).cast(f64);
    }
    @memcpy(worlds.items, input.items);
    if (!scene.pose(c.entity, .from(worlds.items))) return;
    // The root's parent isn't in the skeleton, so it's worked out from how the root is
    var root_parent: ?Mat4d = null;
    for (c.nodes, worlds.items, input.items) |node, world, was| {
        if (std.meta.eql(world, was)) continue;
        const parent = if (node.parent) |p| worlds.items[p] else root_parent orelse up: {
            root_parent = (Local.read(node.transform).matrix().inverse() orelse return).mul(was);
            break :up root_parent.?;
        };
        const want: Local = .of(world.mul(parent.inverse() orelse continue));
        const game: Local = .read(node.transform);
        // Under a posed bone, but not posed itself
        if (want.near(game)) continue;
        try written.append(gpa, .{ .transform = node.transform, .id = node.id, .game = game });
        want.write(node.transform);
    }
}

fn blendOne(c: *Character) error{OutOfMemory}!void {
    const n = c.shapes.len;
    if (n == 0) return;
    try weights.resize(gpa, n);
    try weights_in.resize(gpa, n);
    for (c.renderers) |r| {
        if (!Engine.stillIs(r.component, r.id)) {
            stale = true;
            return;
        }
        const at = Scene.ptr(U.SkinnedMeshRenderer, r.component);
        for (0..r.count) |j| weights.items[r.first + j] = U.SkinnedMeshRenderer.GetBlendShapeWeight(at, @intCast(j)) / unity_weight;
    }
    @memcpy(weights_in.items, weights.items);
    if (!scene.blend(c.entity, .from(weights.items))) return;
    for (c.renderers) |r| {
        const at = Scene.ptr(U.SkinnedMeshRenderer, r.component);
        for (0..r.count) |j| {
            const i = r.first + j;
            if (weights.items[i] == weights_in.items[i]) continue;
            try written_shapes.append(gpa, .{ .renderer = r.component, .id = r.id, .index = @intCast(j), .game = @floatCast(weights_in.items[i] * unity_weight) });
            U.SkinnedMeshRenderer.SetBlendShapeWeight(at, @intCast(j), @floatCast(weights.items[i] * unity_weight));
        }
    }
}

/// Before the game's next update.
fn restore(_: *Skry.Queue) void {
    putBack(undefined);
}

fn putBack(_: *u8) void {
    // Backwards, so a transform written twice ends as the game had it
    var i = written.items.len;
    while (i > 0) {
        i -= 1;
        const w = written.items[i];
        if (Engine.stillIs(w.transform, w.id)) w.game.write(w.transform);
    }
    written.clearRetainingCapacity();
    i = written_shapes.items.len;
    while (i > 0) {
        i -= 1;
        const w = written_shapes.items[i];
        if (Engine.stillIs(w.renderer, w.id)) U.SkinnedMeshRenderer.SetBlendShapeWeight(Scene.ptr(U.SkinnedMeshRenderer, w.renderer), w.index, w.game);
    }
    written_shapes.clearRetainingCapacity();
}

// Reading

/// Whatever's skinned is a character.
fn readCharacter(entity: W.EntityId, _: *W.Character) bool {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return characters.contains(entity);
}

/// A character's meshes are its children, with bounds of their own.
fn readWhole(entity: W.EntityId, _: *W.BoundsFromChildren) bool {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return characters.contains(entity);
}

fn readClips(entity: W.EntityId, into: *W.AnimationClips) bool {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const c = characters.get(entity) orelse return false;
    if (c.clips.len == 0) return false;
    into.clips = .from(c.clips);
    return true;
}

fn readSkeleton(entity: W.EntityId, into: *W.Skeleton) bool {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const c = characters.get(entity) orelse return false;
    into.bones = .from(c.bones);
    return true;
}

fn readShapes(entity: W.EntityId, into: *W.BlendShapes) bool {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const c = characters.get(entity) orelse return false;
    if (c.shapes.len == 0) return false;
    into.shapes = .from(c.shapes);
    return true;
}

/// Each bone in the world. Only on the main thread.
fn readPose(entity: W.EntityId, into: *W.Pose) bool {
    if (std.Thread.getCurrentId() != Scene.main_id) return false;
    const c = characters.get(entity) orelse return false;
    const to_world = U.Transform.get_localToWorldMatrix_find() orelse return false;
    if (!into.bones.resize(c.nodes.len)) return false;
    for (c.nodes, into.bones.items().slice()) |node, *m| {
        if (!Engine.stillIs(node.transform, node.id)) {
            stale = true;
            return false;
        }
        m.* = to_world(Scene.ptr(U.Transform, node.transform)).cast(f64);
    }
    return true;
}

/// Only on the main thread.
fn readWeights(entity: W.EntityId, into: *W.BlendWeights) bool {
    if (std.Thread.getCurrentId() != Scene.main_id) return false;
    const c = characters.get(entity) orelse return false;
    if (c.shapes.len == 0 or !into.weights.resize(c.shapes.len)) return false;
    const to = into.weights.items().slice();
    for (c.renderers) |r| {
        if (!Engine.stillIs(r.component, r.id)) return false;
        const at = Scene.ptr(U.SkinnedMeshRenderer, r.component);
        for (0..r.count) |j| to[r.first + j] = U.SkinnedMeshRenderer.GetBlendShapeWeight(at, @intCast(j)) / unity_weight;
    }
    return true;
}

// Finding them

/// One mesh's bones, while grouping.
const Mesh = struct {
    skin: Scene.Skin,

    /// The mesh's own transform, beside the skeleton under the model.
    transform: Handle,

    bones: []Handle,

    /// The bone at the top, or what's over the ones at the top.
    root: Handle,
};

/// Finds every character again, from Scene's skinned meshes. On Unity's main thread.
pub fn regroup() void {
    if (maps[0].table == null) return;
    stale = false;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // From gpa, as they become `characters` and `used`
    var made: std.array_hash_map.Auto(W.EntityId, *Character) = .empty;
    var now_used: std.AutoHashMapUnmanaged(u64, void) = .empty;
    find(a, &made, &now_used) catch |err| {
        log.write(.warn, "Can't find who to pose: {t}", .{err});
        for (made.values()) |c| c.destroy();
        made.deinit(gpa);
        now_used.deinit(gpa);
        return;
    };
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        used.deinit(gpa);
        used = now_used;
    }
    swap(&made);
}

/// Whether a character is made of or under GameObject `id`. Any thread.
pub fn uses(id: u64) bool {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return used.contains(id);
}

fn find(a: std.mem.Allocator, made: *std.array_hash_map.Auto(W.EntityId, *Character), now_used: *std.AutoHashMapUnmanaged(u64, void)) !void {
    var meshes: std.ArrayList(Mesh) = .empty;
    for (try Scene.allSkins(a)) |skin| if (try meshOf(a, skin)) |m| try meshes.append(a, m);
    for (try groupMeshes(a, meshes.items)) |g| {
        const model = modelOf(g.root.root, g.root.transform);
        const object = Scene.objectOf(Engine.idOf(model)) orelse continue;
        const entity = scene.fromHandle(.of(.{ .number = object }));
        if (@backingInt(entity) == 0 or made.contains(entity)) continue;
        const c = try build(entity, g);
        errdefer c.destroy();
        try made.put(gpa, entity, c);
        for (c.nodes) |node| try now_used.put(gpa, node.object, {});
        for (g.meshes) |m| try now_used.put(gpa, m.skin.object, {});
        for (try above(a, model)) |t| if (Scene.objectOf(Engine.idOf(t))) |up| try now_used.put(gpa, up, {});
    }
}

/// Its bones, without those gone. Null if it has none.
fn meshOf(a: std.mem.Allocator, skin: Scene.Skin) !?Mesh {
    if (!Engine.stillIs(skin.component, skin.id)) return null;
    const at = Scene.ptr(U.SkinnedMeshRenderer, skin.component);
    var bones: std.ArrayList(Handle) = .empty;
    for (U.SkinnedMeshRenderer.get_bones(at).slice()) |b| {
        const h = Scene.handle(b);
        if (h != .none and std.mem.findScalar(Handle, bones.items, h) == null) try bones.append(a, h);
    }
    if (bones.items.len == 0) return null;
    // The one whose parent isn't another of its bones, or what's over all of those
    var top: ?Handle = null;
    for (bones.items) |b| {
        const parent = parentOf(b);
        if (parent != .none and std.mem.findScalar(Handle, bones.items, parent) != null) continue;
        top = if (top) |t| commonAbove(t, b) orelse t else b;
    }
    return .{ .skin = skin, .transform = Scene.handle(U.Component.get_transform(Scene.ptr(U.Component, skin.component))), .bones = bones.items, .root = top orelse bones.items[0] };
}

fn parentOf(t: Handle) Handle {
    return Scene.handle(U.Transform.get_parent(Scene.ptr(U.Transform, t)));
}

/// `t` and what's above it.
fn above(a: std.mem.Allocator, t: Handle) ![]Handle {
    var out: std.ArrayList(Handle) = .empty;
    var at = t;
    while (at != .none and out.items.len < most_climbed) : (at = parentOf(at)) try out.append(a, at);
    return out.items;
}

/// The nearest transform both are, or are under. Null if they're in different trees.
fn commonAbove(x: Handle, y: Handle) ?Handle {
    var xs: [most_climbed]Handle = undefined;
    var n: usize = 0;
    var at = x;
    while (at != .none and n < xs.len) : (at = parentOf(at)) {
        xs[n] = at;
        n += 1;
    }
    at = y;
    var climbed: usize = 0;
    while (at != .none and climbed < most_climbed) : (at = parentOf(at)) {
        if (std.mem.findScalar(Handle, xs[0..n], at)) |i| return xs[i];
        climbed += 1;
    }
    return null;
}

/// What both the skeleton and its mesh are under, like `mdlCommando`. Else what the skeleton's under, or its root.
fn modelOf(root: Handle, mesh: Handle) Handle {
    var mesh_up: [most_climbed]Handle = undefined;
    var n: usize = 0;
    var at = mesh;
    while (at != .none and n < mesh_up.len) : (at = parentOf(at)) {
        mesh_up[n] = at;
        n += 1;
    }
    at = parentOf(root);
    var climbed: usize = 0;
    while (at != .none and climbed < most_climbed) : (at = parentOf(at)) {
        if (std.mem.findScalar(Handle, mesh_up[0..n], at) != null) return at;
        climbed += 1;
    }
    const up = parentOf(root);
    return if (up != .none) up else root;
}

/// Meshes that are one character, with the one whose root is the skeleton's.
const Group = struct { root: *const Mesh, meshes: []const *const Mesh };

/// Meshes by a transform of theirs, in order.
const Owners = std.hash_map.Auto(Handle, std.ArrayList(usize));

fn addOwner(a: std.mem.Allocator, owners: *Owners, node: Handle, mesh: usize) !void {
    const got = try owners.getOrPut(a, node);
    if (!got.found_existing) got.value_ptr.* = .empty;
    if (got.value_ptr.getLastOrNull() == mesh) return;
    try got.value_ptr.append(a, mesh);
}

fn ownersOf(owners: *const Owners, node: Handle) []const usize {
    return if (owners.getPtr(node)) |l| l.items else &.{};
}

fn groupOf(group_of: []usize, i: usize) usize {
    var at = i;
    while (group_of[at] != at) at = group_of[at];
    return at;
}

fn unite(group_of: []usize, i: usize, j: usize) void {
    const x = groupOf(group_of, i);
    const y = groupOf(group_of, j);
    if (x != y) group_of[y] = x;
}

/// Meshes go together when one's root is under another's, like hair on a head.
fn groupMeshes(a: std.mem.Allocator, meshes: []const Mesh) ![]Group {
    const n = meshes.len;
    var bone_owners: Owners = .empty;
    var root_owners: Owners = .empty;
    for (meshes, 0..) |*m, i| {
        for (m.bones) |b| try addOwner(a, &bone_owners, b, i);
        try addOwner(a, &root_owners, m.root, i);
    }
    const ups = try a.alloc([]Handle, n);
    for (meshes, ups) |*m, *up| up.* = try above(a, m.root);
    const group_of = try a.alloc(usize, n);
    for (group_of, 0..) |*g, i| g.* = i;
    const under_of = try a.alloc(bool, n);
    for (0..n) |j| {
        @memset(under_of, false);
        for (ups[j]) |node| {
            for (ownersOf(&bone_owners, node)) |i| under_of[i] = true;
            for (ownersOf(&root_owners, node)) |i| under_of[i] = true;
        }
        for (0..n) |i| if (i != j and under_of[i]) unite(group_of, i, j);
    }
    const Building = struct { root: ?*const Mesh = null, biggest: ?*const Mesh = null, meshes: std.ArrayList(*const Mesh) = .empty };
    const building = try a.alloc(Building, n);
    @memset(building, .{});
    for (meshes, 0..) |*m, j| {
        const g = &building[groupOf(group_of, j)];
        try g.meshes.append(a, m);
        if (g.biggest == null or m.bones.len > g.biggest.?.bones.len) g.biggest = m;
        // Under a different root, like hair's under the body's
        const under = find: {
            for (ups[j][1..]) |node| for (ownersOf(&root_owners, node)) |i| {
                if (i == j or groupOf(group_of, i) != groupOf(group_of, j) or meshes[i].root == m.root) continue;
                break :find true;
            };
            break :find false;
        };
        if (!under and (g.root == null or m.bones.len > g.root.?.bones.len)) g.root = m;
    }
    var out: std.ArrayList(Group) = .empty;
    for (building) |g| {
        const root = g.root orelse g.biggest orelse continue;
        try out.append(a, .{ .root = root, .meshes = g.meshes.items });
    }
    return out.items;
}

/// The skeleton under the group's root, from all its meshes' bones and what's between them, with their blend shapes.
fn build(entity: W.EntityId, g: Group) !*Character {
    const c = try gpa.create(Character);
    c.* = .{ .arena = .init(gpa), .entity = entity };
    errdefer c.destroy();
    const a = c.arena.allocator();
    var nodes: std.ArrayList(Node) = .empty;
    var index: std.hash_map.Auto(u64, u32) = .empty;
    _ = try add(a, &nodes, &index, g.root.root, null);
    for (g.meshes) |m| for (m.bones) |b| {
        _ = try join(a, &nodes, &index, b);
    };
    c.nodes = nodes.items;
    const skeletons = scene.components(W.Skeleton);
    const rest = try restOf(a, c, g.meshes);
    c.bones = try a.alloc(W.Bone, c.nodes.len);
    for (c.bones, c.nodes, 0..) |*b, node, i| b.* = .{
        .id = skeletons.addPart(entity, .of(.{ .number = node.object })),
        .name = .from(try Scene.nameById(a, node.object)),
        .parent = if (node.parent) |p| .from(p) else .none,
        .rest = if (rest[i]) |r| .from(r) else .none,
        .entity = .from(scene.fromHandle(.of(.{ .number = node.object }))),
    };
    try shapesOf(c, g.meshes);
    try clipsOf(c);
    return c;
}

/// Its Animator's, each once.
fn clipsOf(c: *Character) !void {
    if (!canAnimate()) return;
    const found = Scene.animatorOf(c.entity) orelse return;
    if (!Engine.stillIs(found.animator, found.id)) return;
    const controller = U.Animator.get_runtimeAnimatorController(Scene.ptr(U.Animator, found.animator)) orelse return;
    const a = c.arena.allocator();
    const parts = scene.components(W.AnimationClips);
    var clips: std.ArrayList(W.AnimationClip) = .empty;
    var objects: std.ArrayList(Object) = .empty;
    for (U.RuntimeAnimatorController.get_animationClips(controller).slice()) |clip| {
        const name = try a.dupe(u8, U.Object.get_name(@ptrCast(clip)).slice());
        const seen = for (clips.items) |x| {
            if (std.mem.eql(u8, x.name.slice(), name)) break true;
        } else false;
        if (seen or name.len == 0) continue;
        const h = Scene.handle(clip);
        try clips.append(a, .{
            .id = parts.addPart(c.entity, .of(.{ .text = .from(name) })),
            .name = .from(name),
            .length = U.AnimationClip.get_length(clip),
            .loops = if (U.Motion.get_isLooping_find() != null) U.Motion.get_isLooping(@ptrCast(clip)) else false,
        });
        try objects.append(a, .{ .handle = h, .id = Engine.idOf(h) });
    }
    c.animator = .{ .handle = found.object, .id = Engine.idOf(found.object) };
    c.clips = clips.items;
    c.clip_objects = objects.items;
}

/// Adds a node, unless its GameObject isn't known.
fn add(a: std.mem.Allocator, nodes: *std.ArrayList(Node), index: *std.hash_map.Auto(u64, u32), t: Handle, parent: ?u32) !?u32 {
    const id = Engine.idOf(t);
    const object = Scene.objectOf(id) orelse return null;
    const i: u32 = @intCast(nodes.items.len);
    try nodes.append(a, .{ .transform = t, .id = id, .object = object, .parent = parent });
    try index.put(a, id, i);
    return i;
}

/// Adds a bone and what's between it and what's in already, so each has its real parent.
fn join(a: std.mem.Allocator, nodes: *std.ArrayList(Node), index: *std.hash_map.Auto(u64, u32), bone: Handle) !?u32 {
    if (index.get(Engine.idOf(bone))) |i| return i;
    var chain: [most_climbed]Handle = undefined;
    var len: usize = 0;
    var at = bone;
    const top = while (len < most_climbed) {
        chain[len] = at;
        len += 1;
        at = parentOf(at);
        if (at == .none) return null;
        if (index.get(Engine.idOf(at))) |i| break i;
    } else return null;
    // From the top down, so parents come first
    var parent: u32 = top;
    while (len > 0) {
        len -= 1;
        parent = try add(a, nodes, index, chain[len], parent) orelse return null;
    }
    return parent;
}

/// Each node at rest relative to its parent, from its meshes' bind poses.
fn restOf(a: std.mem.Allocator, c: *const Character, meshes: []const *const Mesh) ![]?Mat4d {
    const out = try a.alloc(?Mat4d, c.nodes.len);
    @memset(out, null);
    if (U.SkinnedMeshRenderer.get_sharedMesh_find() == null or U.Mesh.get_bindposes_find() == null or U.Transform.get_localPosition_find() == null) return out;
    var bound: std.ArrayList(Bound) = .empty;
    for (meshes) |m| if (try boundOf(a, m.skin)) |b| try bound.append(a, b);
    if (bound.items.len == 0) return out;
    const now = try a.alloc(Mat4d, c.nodes.len);
    for (c.nodes, now) |node, *m| m.* = Local.read(node.transform).matrix();
    for (out, 0..) |*r, i| r.* = restAt(c, bound.items, now, i);
    return out;
}

/// Each of a mesh's bones where it was bound, in the mesh's space, by its Transform's id.
const Bound = std.hash_map.Auto(u64, Mat4d);

fn boundOf(a: std.mem.Allocator, skin: Scene.Skin) !?Bound {
    if (!Engine.stillIs(skin.component, skin.id)) return null;
    const at = Scene.ptr(U.SkinnedMeshRenderer, skin.component);
    const mesh = U.SkinnedMeshRenderer.get_sharedMesh(at) orelse return null;
    // Nulls and all, as the bind poses line up with it. Copied, as the next call reuses it
    const bones = try a.dupe(?*U.Transform, U.SkinnedMeshRenderer.get_bones(at).slice());
    const binds = U.Mesh.get_bindposes(mesh).slice();
    var out: Bound = .empty;
    for (bones[0..@min(bones.len, binds.len)], binds[0..@min(bones.len, binds.len)]) |b, bind| {
        const t = Scene.handle(b);
        if (t == .none) continue;
        try out.put(a, Engine.idOf(t), bind.cast(f64).inverse() orelse continue);
    }
    return out;
}

/// Node `i` at rest relative to its parent, if a mesh has it and something skinned above it.
fn restAt(c: *const Character, bound: []const Bound, now: []const Mat4d, i: usize) ?Mat4d {
    for (bound) |b| {
        const bind = b.get(c.nodes[i].id) orelse continue;
        // What's between it and the skinned one above, as it is now
        var between: Mat4d = .identity;
        var k = c.nodes[i].parent;
        while (k) |at| : (k = c.nodes[at].parent) {
            if (b.get(c.nodes[at].id)) |up| return bind.mul(between.mul(up).inverse() orelse break);
            between = between.mul(now[at]);
        }
    }
    return null;
}

/// Its meshes' blend shapes, each mesh's in a row.
fn shapesOf(c: *Character, meshes: []const *const Mesh) !void {
    if (U.SkinnedMeshRenderer.get_sharedMesh_find() == null or U.Mesh.get_blendShapeCount_find() == null or U.Mesh.GetBlendShapeName_find() == null) return;
    const a = c.arena.allocator();
    const parts = scene.components(W.BlendShapes);
    var renderers: std.ArrayList(Renderer) = .empty;
    var shapes: std.ArrayList(W.BlendShape) = .empty;
    for (meshes) |m| {
        if (!Engine.stillIs(m.skin.component, m.skin.id)) continue;
        const mesh = U.SkinnedMeshRenderer.get_sharedMesh(Scene.ptr(U.SkinnedMeshRenderer, m.skin.component)) orelse continue;
        const count: u32 = @intCast(@max(U.Mesh.get_blendShapeCount(mesh), 0));
        if (count == 0) continue;
        const name = try Scene.nameById(a, m.skin.object);
        try renderers.append(a, .{ .component = m.skin.component, .id = m.skin.id, .first = @intCast(shapes.items.len), .count = count });
        for (0..count) |j| {
            const key = try std.fmt.allocPrint(a, "{d}/{d}", .{ m.skin.id, j });
            try shapes.append(a, .{
                .id = parts.addPart(c.entity, .of(.{ .text = .from(key) })),
                .name = .from(try a.dupe(u8, U.Mesh.GetBlendShapeName(mesh, @intCast(j)).slice())),
                .mesh = .from(name),
            });
        }
    }
    c.renderers = renderers.items;
    c.shapes = shapes.items;
}

/// Puts `made` in place of what there was, telling the scene what changed.
fn swap(made: *std.array_hash_map.Auto(W.EntityId, *Character)) void {
    var old = old: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        for (retired.items) |c| c.destroy();
        retired.clearRetainingCapacity();
        const was = characters;
        characters = made.*;
        break :old was;
    };
    defer old.deinit(gpa);
    const skeletons = scene.components(W.Skeleton);
    const poses = scene.components(W.Pose);
    const sets = scene.components(W.BlendShapes);
    const weighed = scene.components(W.BlendWeights);
    const tags = scene.components(W.Character);
    const wholes = scene.components(W.BoundsFromChildren);
    const listed = scene.components(W.AnimationClips);
    for (old.values()) |was| {
        const now = characters.get(was.entity);
        // Parts it no longer has
        for (was.bones) |b| if (now == null or !hasPart(now.?.bones, b.id)) scene.removePart(b.id);
        for (was.shapes) |x| if (now == null or !hasShape(now.?.shapes, x.id)) scene.removePart(x.id);
        for (was.clips) |x| if (now == null or !hasClip(now.?.clips, x.id)) scene.removePart(x.id);
        if (was.clips.len > 0 and (now == null or now.?.clips.len == 0)) _ = listed.remove(was.entity);
        if (now == null) {
            _ = tags.remove(was.entity);
            _ = wholes.remove(was.entity);
            _ = skeletons.remove(was.entity);
            _ = poses.remove(was.entity);
        }
        if (now == null or now.?.shapes.len == 0) if (was.shapes.len > 0) {
            _ = sets.remove(was.entity);
            _ = weighed.remove(was.entity);
        };
        retired.append(gpa, was) catch was.destroy();
    }
    for (characters.values()) |c| {
        const was = old.get(c.entity);
        if (was == null) {
            _ = tags.add(c.entity, .{});
            _ = wholes.add(c.entity, .{});
            _ = skeletons.add(c.entity, .{});
            _ = poses.add(c.entity, .{});
        } else skeletons.reread(c.entity);
        if (c.clips.len > 0) if (was == null or was.?.clips.len == 0) {
            _ = listed.add(c.entity, .{});
        } else listed.reread(c.entity);
        if (c.shapes.len > 0) if (was == null or was.?.shapes.len == 0) {
            _ = sets.add(c.entity, .{});
            _ = weighed.add(c.entity, .{});
        } else sets.reread(c.entity);
    }
}

fn hasClip(clips: []const W.AnimationClip, id: W.PartId) bool {
    for (clips) |x| if (x.id == id) return true;
    return false;
}

fn hasPart(bones: []const W.Bone, id: W.PartId) bool {
    for (bones) |b| if (b.id == id) return true;
    return false;
}

fn hasShape(shapes: []const W.BlendShape, id: W.PartId) bool {
    for (shapes) |x| if (x.id == id) return true;
    return false;
}
