//! Every actor as an entity, with components made from its classes.

const std = @import("std");
const Camera = @import("Camera.zig");
const Console = @import("Console.zig");
const Speed = @import("Speed.zig");
const Hdr = @import("Hdr.zig");
const Hud = @import("Hud.zig");
const Posing = @import("Posing.zig");
const Declarations = @import("Declarations.zig");
const Listeners = @import("Listeners.zig");
const log = @import("log.zig");
const Loop = @import("Loop.zig");
const memory = @import("memory.zig");
const Reflection = @import("Reflection.zig");
const wraith = @import("wraith");
const U = @import("unrealplugin").UnrealPlugin;
const skry = @import("skry").skry;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Vec3d = @import("wraith_math").Wraith.Math.Vec3d;

const gpa = memory.allocator;
const io = @import("io.zig").io;
const object = Reflection.object;
const P = @import("Mem.zig").ptr_size;
const TArray = Reflection.TArray;

const Scene = @This();

maps: [7]Skry.Owned = @splat(.none),

var api: W.Api = .none;

/// Told as classes are made or freed.
var types: ?*Declarations = null;

var scene: W.Scene = .none;
var ue: *const Reflection = undefined;
var found: Found = .{};

/// Runs `follow` once after the next update, when something's changed.
var queue: Skry.Queue = .none;

var posted: bool = false;

/// Makes components from classes and adds them, off the game thread.
var making: W.TaskGroup = .none;

var working: bool = false;

/// What a round of `follow` works in, reused.
var round: std.heap.ArenaAllocator = .init(gpa);

const round_room = 1 << 20;

/// Something may have come or gone, so `follow` looks again.
var changed: bool = true;

/// The game thread's.
var list_stamp: u64 = 0;

/// Actors by address, under `lock`.
var nodes: std.AutoHashMapUnmanaged(usize, Node) = .empty;

/// Actors' `CameraComponent`s by address, each an entity under its actor, under `lock`.
var lenses: std.AutoHashMapUnmanaged(usize, Lens) = .empty;

var lock: std.Io.Mutex = .init;

/// Classes made into components, by their UClass, under `lock`.
var class_ids: std.AutoHashMapUnmanaged(usize, u32) = .empty;

var classes: std.ArrayList(*Class) = .empty;

/// Fields of each actor class that may hold its components, under `lock`.
var holders: std.AutoHashMapUnmanaged(usize, []const usize) = .empty;

/// For `making`, under `lock`.
var changes: std.ArrayList(Change) = .empty;

/// Names of actors gone, freed a round later, as reads may hold them.
var gone_names: std.ArrayList([]const u8) = .empty;

var gone_before: std.ArrayList([]const u8) = .empty;

const Found = struct {
    actor: usize = 0,
    component: usize = 0,

    /// `Pawn`, whose kinds are characters.
    pawn: usize = 0,

    /// `CameraComponent`, or 0 if this game hasn't it.
    camera: usize = 0,

    /// `MeshComponent`, whose bounds an actor's are, or 0 if they can't be read.
    mesh: usize = 0,

    /// Whether components' transforms can be read and set.
    component_transforms: bool = false,

    /// `GEngine`, whose viewport's world is played. Found on the first update.
    engine: usize = 0,

    /// It's not there on the first update, so the scene stays empty.
    no_engine: bool = false,

    /// `ULevel::Actors`, which isn't reflected, found by its first being the level's `WorldSettings`.
    level_actors: ?usize = null,

    /// Whether `Actor.GetTransform` is there.
    transforms: bool = false,

    /// Names of `ReceiveBeginPlay` and `ReceiveEndPlay`, by index.
    begin_play: u32 = 0,

    end_play: u32 = 0,
};

const Node = struct {
    /// Its UClass, to tell it from another object at its address.
    class: usize,

    name: []const u8,

    /// The actor it's attached to, or 0.
    parent: usize,

    character: bool,

    /// Itself, then its components.
    parts: std.ArrayList(Part) = .empty,
};

const Part = struct { object: usize, class: u32 };

/// A `CameraComponent`, an entity of its own.
const Lens = struct {
    actor: usize,

    /// Its UClass, to tell it from another object at its address.
    class: usize,

    name: []const u8,
};

/// A class of actor or component, and the component made from it.
const Class = struct {
    object: usize,

    /// Like `Engine.StaticMeshComponent`, as `ue` lists it.
    name: []const u8,

    made: W.MadeComponent = .none,

    /// Bytes of its objects a read copies.
    size: usize = 0,

    /// Making it failed, so it isn't tried again.
    failed: bool = false,
};

/// An entity gets the component made from a class.
const Change = struct { class: u32, entity: W.EntityId };

/// After the reflection's found, before the loop starts.
pub fn start(s: *Scene, given: W.Api, reflection: *const Reflection, declarations: *Declarations) void {
    types = declarations;
    api = given;
    scene = given.scene();
    ue = reflection;
    var engine: [5]usize = undefined;
    ue.findIn("/Script/Engine", &.{ "Actor", "ActorComponent", "Pawn", "CameraComponent", "MeshComponent" }, &engine);
    const actor, const component, const pawn, const camera, const mesh = engine;
    if (actor == 0 or component == 0) return log.write(.err, "Unreal's Actor or ActorComponent isn't there, so the scene is empty", .{});
    // Each that's missing is logged as it's looked for
    if (U.Engine.GameViewport_place_find() == null or U.GameViewportClient.World_place_find() == null or U.World.PersistentLevel_place_find() == null or U.Level.WorldSettings_place_find() == null)
        return log.write(.err, "Unreal's scene is empty, as its levels can't be found", .{});
    found = .{
        .actor = actor,
        .component = component,
        .pawn = pawn,
        .camera = camera,
        .mesh = if (U.KismetSystemLibrary.GetComponentBounds_find() != null and U.SceneComponent.IsVisible_find() != null) mesh else 0,
        .component_transforms = U.SceneComponent.K2_GetComponentToWorld_find() != null and U.SceneComponent.K2_SetWorldTransform_find() != null,
        .transforms = U.Actor.GetTransform_find() != null and U.Actor.K2_SetActorTransform_find() != null,
        .begin_play = nameIndex(ue.functionNamed(actor, "ReceiveBeginPlay")),
        .end_play = nameIndex(ue.functionNamed(actor, "ReceiveEndPlay")),
    };
    if (found.begin_play == 0 or found.end_play == 0) {
        found.begin_play = 0;
        found.end_play = 0;
        log.write(.warn, "Actors made or gone after the first look aren't seen, as ReceiveBeginPlay or ReceiveEndPlay isn't there", .{});
    }
    s.maps = .{
        scene.components(W.World).map(.from(readWorld)).asOwned(),
        scene.components(W.Name).map(.from(readName)).asOwned(),
        scene.components(W.Parent).map(.from(readParent)).asOwned(),
        scene.components(W.Character).map(.from(readCharacter)).asOwned(),
        if (found.mesh != 0) scene.components(W.Bounds).map(.from(readBounds)).asOwned() else .none,
        if (found.transforms) scene.objects(U.Actor).find(.from(actorFor)) else .none,
        scene.objects(U.CameraComponent).find(.from(lensFor)),
    };
    scene.components(W.World).add(W.game_entity, .{}) catch {};
    Listeners.start(reflection, actor, &lookAgain);
    making = given.tasks().group();
    queue = given.phases().queue(W.Update, .after);
    wake();
}

fn nameIndex(function: ?usize) u32 {
    const f = function orelse return 0;
    return (ue.readName(f + object.name) orelse return 0).index;
}

/// After the loop's stopped, so `saw` isn't running.
pub fn stop(s: *Scene) void {
    Listeners.stop();
    if (queue.table != null) queue.drop();
    queue = .none;
    @atomicStore(bool, &posted, false, .release);
    // Has `make` end
    @atomicStore(?*Declarations, &types, null, .release);
    if (making.table != null) making.drop();
    making = .none;
    working = false;
    for (s.maps) |m| if (m.table != null) m.drop();
    meshes.deinit(gpa);
    meshes = .empty;
    lock.lockUncancelable(io);
    var each = nodes.valueIterator();
    while (each.next()) |n| {
        gpa.free(n.name);
        n.parts.deinit(gpa);
    }
    nodes.deinit(gpa);
    nodes = .empty;
    var each_lens = lenses.valueIterator();
    while (each_lens.next()) |l| gpa.free(l.name);
    lenses.deinit(gpa);
    lenses = .empty;
    var fields = holders.valueIterator();
    while (fields.next()) |f| gpa.free(f.*);
    holders.deinit(gpa);
    holders = .empty;
    var all = classes;
    classes = .empty;
    class_ids.deinit(gpa);
    class_ids = .empty;
    changes.deinit(gpa);
    changes = .empty;
    for ([_]*std.ArrayList([]const u8){ &gone_names, &gone_before }) |list| {
        for (list.items) |n| gpa.free(n);
        list.deinit(gpa);
        list.* = .empty;
    }
    lock.unlock(io);
    // Dropped without the lock, as dropping one reads back
    for (all.items) |c| {
        if (c.made.table != null) c.made.drop();
        gpa.free(c.name);
        gpa.destroy(c);
    }
    all.deinit(gpa);
    changed = true;
    found = .{};
    round.deinit();
    round = .init(gpa);
    s.* = .{};
}

// Following it

/// From `ProcessEvent`'s hook, any thread. Blueprint actors begin and end play through it.
pub fn saw(function: usize) void {
    if (found.begin_play == 0 or Listeners.isLive()) return;
    const index = @as(*align(1) const u32, @ptrFromInt(function + object.name)).*;
    if (index != found.begin_play and index != found.end_play) return;
    lookAgain();
}

/// Follows the scene again after the next update. Any thread.
pub fn lookAgain() void {
    @atomicStore(bool, &changed, true, .release);
    wake();
}

/// Has `follow` run after the next update, once however often it's asked. Any thread.
fn wake() void {
    if (@atomicRmw(bool, &posted, .Xchg, true, .acq_rel)) return;
    if (queue.table == null or !queue.post(.init(&queue, follow))) @atomicStore(bool, &posted, false, .release);
}

/// Tells Wraith the engine's version, like `4.27.2-0+++UE4+Release-4.27`.
fn sayEngine(said: []const u8) void {
    log.write(.info, "The engine says it's {s}", .{said});
    const dash = std.mem.indexOfScalar(u8, said, '-') orelse said.len;
    const branch = if (std.mem.indexOf(u8, said, "+++")) |at| said[at + 3 ..] else null;
    api.setEngine(.{ .id = .from("unreal"), .label = .from("Unreal Engine"), .version = .from(said[0..dash]), .variant = .from(branch), .file = .from(null) });
}

/// After an update, on the game thread.
fn follow(_: *Skry.Queue) void {
    @atomicStore(bool, &posted, false, .release);
    if (!@atomicRmw(bool, &changed, .Xchg, false, .acq_rel)) return;
    if (found.no_engine) return;
    if (found.engine == 0) {
        found.engine = ue.findInstance("GameEngine") orelse {
            found.no_engine = true;
            return log.write(.err, "Unreal's engine isn't there, so the scene is empty", .{});
        };
        if (U.KismetSystemLibrary.GetEngineVersion().get()) |v| sayEngine(v.slice()) else |_| {}
    }
    defer _ = round.reset(.{ .retain_with_limit = round_room });
    var news: News = .{};
    news.gather(round.allocator()) catch |err| log.write(.warn, "Can't follow Unreal's scene: {t}", .{err});
    news.report();
    if (Listeners.takeClasses()) types.?.changed();
    const world = worldNow();
    Listeners.step(world);
    Camera.step(world);
    Speed.step(world);
    Posing.step();
    Hud.step(world);
    Hdr.step();
    Console.step(world);
}

/// The world the viewport shows, or 0. Game thread only.
pub fn worldNow() usize {
    const viewport = viewportNow();
    if (viewport == 0) return 0;
    return @intFromPtr(U.GameViewportClient.World(@ptrFromInt(viewport)));
}

/// The game's `GameViewportClient`, or 0. Game thread only.
pub fn viewportNow() usize {
    if (found.engine == 0) return 0;
    return @intFromPtr(U.Engine.GameViewport(@ptrFromInt(found.engine)));
}

/// Changes as actors come and go. Game thread only.
pub fn listed() u64 {
    return list_stamp;
}

/// Actors and components of `class`, in `out`. Game thread only.
pub fn every(a: std.mem.Allocator, class: usize, out: *std.ArrayList(usize)) error{OutOfMemory}!void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    var each = nodes.iterator();
    while (each.next()) |n| {
        // The last look's, so any can be freed by now
        if (ue.isListed(n.key_ptr.*) and ue.isLive(n.key_ptr.*, class)) try out.append(a, n.key_ptr.*);
        for (n.value_ptr.parts.items) |p| if (ue.isListed(p.object) and ue.isLive(p.object, class)) try out.append(a, p.object);
    }
}

/// The `GameEngine`, or 0 before the first look.
pub fn engineNow() usize {
    return found.engine;
}

/// `world`'s settings, or 0. Game thread only.
pub fn settingsIn(world: usize) usize {
    if (world == 0) return 0;
    const level = U.World.PersistentLevel(@ptrFromInt(world)) orelse return 0;
    return @intFromPtr(level.WorldSettings());
}

/// What changed in a round, told to Wraith after `lock`'s let go.
const News = struct {
    const Added = struct { actor: usize, parented: bool, character: bool, classes: []const u32 };

    added: std.ArrayList(Added) = .empty,
    removed: std.ArrayList(usize) = .empty,

    /// `CameraComponent`s, after their actors are added and before they're removed.
    lenses_added: std.ArrayList(usize) = .empty,

    lenses_removed: std.ArrayList(usize) = .empty,

    /// The actors in the world's levels now, against those known.
    fn gather(n: *News, a: std.mem.Allocator) error{OutOfMemory}!void {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        for (gone_before.items) |name| gpa.free(name);
        gone_before.clearRetainingCapacity();
        std.mem.swap(std.ArrayList([]const u8), &gone_before, &gone_names);
        var seen: std.AutoHashMapUnmanaged(usize, void) = .empty;
        var levels: std.ArrayList(usize) = .empty;
        try levelsNow(a, &levels);
        for (levels.items) |level| {
            const actors = found.level_actors orelse actorsAt(level) orelse continue;
            found.level_actors = actors;
            const list = @as(*align(1) const TArray, @ptrFromInt(level + actors)).*;
            const data = @intFromPtr(list.data orelse continue);
            for (0..@intCast(@max(list.num, 0))) |i| {
                const actor = plainAt(data + i * P);
                if (!ue.isLive(actor, found.actor)) continue;
                try seen.put(a, actor, {});
                if (nodes.get(actor)) |node| {
                    if (node.class == plainAt(actor + object.class)) continue;
                    try n.remove(a, actor);
                }
                try n.add(a, actor);
            }
        }
        var gone: std.ArrayList(usize) = .empty;
        var each = nodes.keyIterator();
        while (each.next()) |actor| if (!seen.contains(actor.*)) try gone.append(a, actor.*);
        for (gone.items) |actor| try n.remove(a, actor);
        if (gone.items.len > 0 or n.added.items.len > 0) list_stamp += 1;
    }

    /// The played world's persistent level, then its streaming ones.
    fn levelsNow(a: std.mem.Allocator, out: *std.ArrayList(usize)) error{OutOfMemory}!void {
        const at = worldNow();
        if (at == 0) return;
        const world: *U.World = @ptrFromInt(at);
        const persistent = @intFromPtr(world.PersistentLevel());
        if (persistent != 0) try out.append(a, persistent);
        if (U.World.Levels_place_find() == null) return;
        const list = world.Levels();
        const data = @intFromPtr(list.data orelse return);
        for (0..@intCast(@max(list.num, 0))) |i| {
            const level = plainAt(data + i * P);
            if (level != 0 and std.mem.indexOfScalar(usize, out.items, level) == null) try out.append(a, level);
        }
    }

    /// With its components. Under `lock`, on the game thread.
    fn add(n: *News, a: std.mem.Allocator, actor: usize) error{OutOfMemory}!void {
        var buf: [Reflection.Names.text_most]u8 = undefined;
        const class = plainAt(actor + object.class);
        var node: Node = .{
            .class = class,
            .name = try gpa.dupe(u8, ue.nameOfLive(actor, &buf) orelse ""),
            .parent = attachedTo(actor),
            .character = found.pawn != 0 and ue.isLive(actor, found.pawn),
        };
        errdefer gpa.free(node.name);
        errdefer node.parts.deinit(gpa);
        try node.parts.append(gpa, .{ .object = actor, .class = try classId(class) });
        try componentsOf(actor, &node);
        const ids = try a.alloc(u32, node.parts.items.len);
        for (node.parts.items, ids) |p, *id| id.* = p.class;
        try n.added.append(a, .{ .actor = actor, .parented = node.parent != 0, .character = node.character, .classes = ids });
        errdefer _ = n.added.pop();
        try nodes.put(gpa, actor, node);
        if (found.camera == 0) return;
        for (node.parts.items[1..]) |p| {
            if (!ue.isLive(p.object, found.camera) or lenses.contains(p.object)) continue;
            const name = try gpa.dupe(u8, ue.nameOfLive(p.object, &buf) orelse "");
            errdefer gpa.free(name);
            try lenses.put(gpa, p.object, .{ .actor = actor, .class = plainAt(p.object + object.class), .name = name });
            try n.lenses_added.append(a, p.object);
        }
    }

    fn remove(n: *News, a: std.mem.Allocator, actor: usize) error{OutOfMemory}!void {
        var node = (nodes.fetchRemove(actor) orelse return).value;
        for (node.parts.items) |p| if (lenses.fetchRemove(p.object)) |l| {
            try gone_names.append(gpa, l.value.name);
            try n.lenses_removed.append(a, p.object);
        };
        node.parts.deinit(gpa);
        try gone_names.append(gpa, node.name);
        try n.removed.append(a, actor);
    }

    fn report(n: *const News) void {
        const names = scene.components(W.Name);
        const parents = scene.components(W.Parent);
        const characters = scene.components(W.Character);
        const transforms = scene.components(W.Transform);
        var batch: std.ArrayList(Change) = .empty;
        defer batch.deinit(gpa);
        // Removed first, as an address can be another actor's now
        for (n.lenses_removed.items) |x| scene.removeEntity(handleOf(x));
        for (n.removed.items) |actor| scene.removeEntity(handleOf(actor));
        for (n.added.items) |x| {
            const e = scene.addEntity(handleOf(x.actor));
            names.add(e, .{}) catch {};
            if (found.transforms) transforms.add(e, .{}) catch {};
            if (found.mesh != 0) scene.components(W.Bounds).add(e, .{}) catch {};
            if (x.parented) parents.add(e, .{}) catch {};
            if (x.character) characters.add(e, .{}) catch {};
            for (x.classes) |c| batch.append(gpa, .{ .class = c, .entity = e }) catch break;
        }
        for (n.lenses_added.items) |lens| {
            const e = scene.addEntity(handleOf(lens));
            names.add(e, .{}) catch {};
            parents.add(e, .{}) catch {};
            scene.components(W.Camera).add(e, .{}) catch {};
            Camera.addSettings(e);
            if (found.component_transforms) transforms.add(e, .{}) catch {};
        }
        if (batch.items.len == 0) return;
        lock.lockUncancelable(io);
        changes.appendSlice(gpa, batch.items) catch log.write(.warn, "Out of memory for Unreal's components", .{});
        lock.unlock(io);
        if (!@atomicRmw(bool, &working, .Xchg, true, .acq_rel)) {
            if (making.table == null or !making.start(.init(&making, make))) @atomicStore(bool, &working, false, .release);
        }
    }
};

/// Where a level's `Actors` is, the TArray starting with its `WorldSettings`.
fn actorsAt(level: usize) ?usize {
    const settings = @intFromPtr(U.Level.WorldSettings(@ptrFromInt(level)) orelse return null);
    var o = ue.objectSize();
    while (o < 0x400) : (o += P) {
        const list = ue.mem.read(TArray, level + o) orelse return null;
        if (list.num <= 0 or list.num > list.max) continue;
        if (ue.mem.read(usize, @intFromPtr(list.data orelse continue)) == settings) return o;
    }
    log.write(.debug, "Can't find a level's actors yet", .{});
    return null;
}

fn plainAt(at: usize) usize {
    return @as(*align(1) const usize, @ptrFromInt(at)).*;
}

/// The actor this one's root is attached to, or 0. Game thread only.
fn attachedTo(actor: usize) usize {
    const root = U.Actor.RootComponent(@ptrFromInt(actor)) orelse return 0;
    if (!ue.isListed(@intFromPtr(root))) return 0;
    const parent = @intFromPtr(root.AttachParent() orelse return 0);
    if (!ue.isListed(parent)) return 0;
    const owner = plainAt(parent + ue.outerAt());
    return if (owner != actor and ue.isLive(owner, found.actor)) owner else 0;
}

/// Its components, in fields or made at runtime. Under `lock`, game thread.
fn componentsOf(actor: usize, node: *Node) error{OutOfMemory}!void {
    for (try holdersOf(node.class)) |o| try addPart(actor, plainAt(actor + o), node);
    const of: *U.Actor = @ptrFromInt(actor);
    if (U.Actor.InstanceComponents_place_find() != null) for (Reflection.itemsOf(of.InstanceComponents())) |c| try addPart(actor, @intFromPtr(c), node);
    if (U.Actor.BlueprintCreatedComponents_place_find() != null) for (Reflection.itemsOf(of.BlueprintCreatedComponents())) |c| try addPart(actor, @intFromPtr(c), node);
}

fn addPart(actor: usize, obj: usize, node: *Node) error{OutOfMemory}!void {
    // A field can still hold one that's freed
    if (obj == 0 or !ue.isListed(obj) or !ue.isLive(obj, found.component) or plainAt(obj + ue.outerAt()) != actor) return;
    for (node.parts.items) |p| if (p.object == obj) return;
    try node.parts.append(gpa, .{ .object = obj, .class = try classId(plainAt(obj + object.class)) });
}

/// Offsets of a class's object properties, through its supers. Under `lock`.
fn holdersOf(class: usize) error{OutOfMemory}![]const usize {
    if (holders.get(class)) |f| return f;
    var list: std.ArrayList(usize) = .empty;
    defer list.deinit(gpa);
    var at: ?usize = class;
    var depth: usize = 0;
    var buf: [Reflection.Names.text_most]u8 = undefined;
    while (at) |c| : (at = ue.superOf(c)) {
        depth += 1;
        if (depth > 64) break;
        var field = ue.firstField(c);
        while (field) |f| : (field = ue.nextField(f)) {
            const kind = ue.fieldKind(f, &buf) orelse continue;
            if (!std.mem.eql(u8, kind, "ObjectProperty") and !std.mem.eql(u8, kind, "ObjectPtrProperty")) continue;
            const p = ue.property(f) orelse continue;
            if (p.offset < 0 or p.size != P) continue;
            for (0..@intCast(@max(p.count, 1))) |i| try list.append(gpa, @as(usize, @intCast(p.offset)) + i * P);
        }
    }
    const copy = try gpa.dupe(usize, list.items);
    errdefer gpa.free(copy);
    try holders.put(gpa, class, copy);
    return copy;
}

/// Its number among `classes`. Under `lock`.
fn classId(class: usize) error{OutOfMemory}!u32 {
    if (class_ids.get(class)) |i| return i;
    const c = try gpa.create(Class);
    errdefer gpa.destroy(c);
    const name = try Declarations.declaredName(ue, gpa, class) orelse try gpa.dupe(u8, "");
    errdefer gpa.free(name);
    c.* = .{ .object = class, .name = name, .failed = name.len == 0 };
    try classes.append(gpa, c);
    errdefer _ = classes.pop();
    const id: u32 = @intCast(classes.items.len - 1);
    try class_ids.put(gpa, class, id);
    return id;
}

// Its classes as components

/// Adds the components made from classes, each made when first wanted.
fn make(_: *W.TaskGroup) void {
    var batch: std.ArrayList(Change) = .empty;
    defer batch.deinit(gpa);
    while (true) {
        {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            batch.clearRetainingCapacity();
            std.mem.swap(std.ArrayList(Change), &batch, &changes);
            if (batch.items.len == 0) {
                @atomicStore(bool, &working, false, .release);
                return;
            }
        }
        for (batch.items) |c| {
            if (@atomicLoad(?*Declarations, &types, .acquire) == null) return;
            lock.lockUncancelable(io);
            const class = classes.items[c.class];
            lock.unlock(io);
            if (class.made.table == null and !class.failed) makeFrom(class);
            if (class.made.table != null) class.made.add(c.entity) catch {};
        }
    }
}

/// A component from the class's outline in `Types`, named as `ue` names it.
fn makeFrom(class: *Class) void {
    // It may have been unloaded since
    const known = (@atomicLoad(?*Declarations, &types, .acquire) orelse return).know(class.object) catch return;
    if (!known) return;
    class.failed = true;
    const outline = api.types().outline("ue", class.name) catch |err|
        return log.write(.debug, "Can't make a component of {s}: {s}", .{ class.name, log.explain(err) });
    class.size = outline.size.get() orelse return;
    class.made = scene.make(class.name, "ue", class.name, .init(class, readMade), .none) catch |err|
        return log.write(.debug, "Can't make a component of {s}: {s}", .{ class.name, log.explain(err) });
    class.failed = false;
}

/// A copy of the entity's actor, or its first component of `class`.
fn readMade(class: *Class, entity: W.EntityId, into: *anyopaque) bool {
    const actor = actorOf(entity) orelse return false;
    const obj = part: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const node = nodes.getPtr(actor) orelse return false;
        const id = class_ids.get(class.object) orelse return false;
        for (node.parts.items) |p| if (p.class == id) break :part p.object;
        return false;
    };
    if (!ue.objects.isObject(obj)) return false;
    api.memory().read(obj, @as([*]u8, @ptrCast(into))[0..class.size]) catch return false;
    return true;
}

// Wraith's components

fn handleOf(actor: usize) W.GameHandle {
    return .of(.{ .pointer = @ptrFromInt(actor) });
}

/// An actor's components, as of the last look. Any thread.
pub fn partsOf(a: std.mem.Allocator, actor: usize, out: *std.ArrayList(usize)) error{OutOfMemory}!void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const node = nodes.get(actor) orelse return;
    for (node.parts.items[1..]) |p| try out.append(a, p.object);
}

/// An actor's entity, or 0 if the scene hasn't added it yet.
pub fn entityOf(actor: usize) W.EntityId {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        if (!nodes.contains(actor)) return @fromBackingInt(@intCast(0));
    }
    return scene.fromHandle(handleOf(actor));
}

fn actorOf(entity: W.EntityId) ?usize {
    const h = scene.fromId(entity) orelse return null;
    return switch (h.get() orelse return null) {
        .pointer => |p| @intFromPtr(p),
        else => null,
    };
}

fn nodeOf(entity: W.EntityId) ?Node {
    const actor = actorOf(entity) orelse return null;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return nodes.get(actor);
}

/// The `CameraComponent` it is, if it's one.
fn lensOf(entity: W.EntityId) ?Lens {
    const obj = actorOf(entity) orelse return null;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return lenses.get(obj);
}

/// The `CameraComponent` if it's still there. Game thread only.
fn liveLens(entity: W.EntityId) ?usize {
    const obj = actorOf(entity) orelse return null;
    const known = lensOf(entity) orelse return null;
    if (ue.objects.isObjectPlain(obj) and plainAt(obj + object.class) == known.class) return obj;
    lookAgain();
    return null;
}

// Its objects, as Wraith's components. Game thread only

comptime {
    U.Actor.place.give(placeOfActor);
    U.Actor.move.give(moveActor);
    U.CameraComponent.place.give(placeOfLens);
    U.CameraComponent.move.give(moveLens);
    U.CameraComponent.lens.give(lensSeen);
    U.CameraComponent.setLens.give(setLens);
}

fn actorFor(entity: W.EntityId) ?*U.Actor {
    if (!Loop.onGameThread() or Camera.isCamera(entity) or lensOf(entity) != null) return null;
    return @ptrFromInt(liveActor(entity) orelse return null);
}

fn lensFor(entity: W.EntityId) ?*U.CameraComponent {
    if (!Loop.onGameThread()) return null;
    return @ptrFromInt(liveLens(entity) orelse return null);
}

fn placeOfActor(actor: *U.Actor) skry.Opt(W.Transform) {
    return .from(asPlace(actor.GetTransform().get() catch return .none));
}

fn moveActor(actor: *U.Actor, to: W.Transform) U.UnrealError {
    const moved: U.UnrealError.Error!void = if (actor.K2_SetActorTransform(asUnreal(to), false, true).get()) |_| {} else |err| err;
    return .from(moved);
}

fn placeOfLens(c: *U.CameraComponent) skry.Opt(W.Transform) {
    if (!found.component_transforms) return .none;
    return .from(asPlace(U.SceneComponent.K2_GetComponentToWorld(@ptrCast(c)).get() catch return .none));
}

fn moveLens(c: *U.CameraComponent, to: W.Transform) U.UnrealError {
    return U.SceneComponent.K2_SetWorldTransform(@ptrCast(c), asUnreal(to), false, true);
}

fn lensSeen(c: *U.CameraComponent) skry.Opt(W.Camera) {
    if (U.CameraComponent.FieldOfView_place_find() == null) return .none;
    const place = placeOfLens(c).get() orelse return .none;
    return .from(Camera.lensAt(place, std.math.degreesToRadians(@as(f64, c.FieldOfView())), Camera.constrainedOf(c)));
}

fn setLens(c: *U.CameraComponent, to: W.Camera) U.UnrealError {
    return c.SetFieldOfView(@floatCast(std.math.radiansToDegrees(Camera.horizontalOf(to, Camera.constrainedOf(c)))));
}

fn asPlace(t: U.Transform) W.Transform {
    return .{ .position = t.translation, .rotation = t.rotation, .scale = t.scale };
}

fn asUnreal(t: W.Transform) U.Transform {
    return .{ .rotation = t.rotation, .translation = t.position, .scale = t.scale };
}

/// The actor if it's still there. Game thread only.
fn liveActor(entity: W.EntityId) ?usize {
    const actor = actorOf(entity) orelse return null;
    const node = nodeOf(entity) orelse return null;
    if (ue.objects.isObjectPlain(actor) and plainAt(actor + object.class) == node.class) return actor;
    lookAgain();
    return null;
}

/// Unreal's: Z up, +X ahead, left-handed, in centimetres.
fn readWorld(_: W.EntityId, into: *W.World) bool {
    into.* = .{ .up = .z, .forward = .x, .leftHanded = true, .unitsPerMetre = 100 };
    return true;
}

fn readName(entity: W.EntityId, into: *W.Name) bool {
    if (Camera.isCamera(entity)) {
        into.text = .from("Camera");
        return true;
    }
    if (lensOf(entity)) |l| {
        into.text = .from(l.name);
        return true;
    }
    const node = nodeOf(entity) orelse return false;
    into.text = .from(node.name);
    return true;
}

fn readParent(entity: W.EntityId, into: *W.Parent) bool {
    if (lensOf(entity)) |l| {
        into.* = .{ .entity = scene.fromHandle(handleOf(l.actor)) };
        return true;
    }
    const node = nodeOf(entity) orelse return false;
    if (node.parent == 0) return false;
    into.* = .{ .entity = scene.fromHandle(handleOf(node.parent)) };
    return true;
}

fn readCharacter(entity: W.EntityId, _: *W.Character) bool {
    const node = nodeOf(entity) orelse return false;
    return node.character;
}

/// The box around its visible meshes, in the world. Game thread only.
fn readBounds(entity: W.EntityId, into: *W.Bounds) bool {
    if (!Loop.onGameThread()) return false;
    const actor = liveActor(entity) orelse return false;
    meshes.clearRetainingCapacity();
    partsOf(gpa, actor, &meshes) catch return false;
    var any = false;
    for (meshes.items) |c| {
        if (!ue.objects.isObjectPlain(c) or !ue.isLive(c, found.mesh)) continue;
        if (!isDrawn(c)) continue;
        var middle: Vec3d = .init(0, 0, 0);
        var half: Vec3d = .init(0, 0, 0);
        U.KismetSystemLibrary.GetComponentBounds(@ptrFromInt(c), &middle, &half).check() catch continue;
        const min = middle.sub(half);
        const max = middle.add(half);
        into.* = if (any) .{ .min = into.min.min(min), .max = into.max.max(max) } else .{ .min = min, .max = max };
        any = true;
    }
    return any;
}

/// Whether the player sees it, as games hide meshes for captures and lighting.
fn isDrawn(c: usize) bool {
    if (!(U.SceneComponent.IsVisible(@ptrFromInt(c)).get() catch false)) return false;
    if (flag(c, U.SceneComponent, "bHiddenInGame", false)) return false;
    if (flag(c, U.PrimitiveComponent, "bVisibleInSceneCaptureOnly", false)) return false;
    if (flag(c, U.PrimitiveComponent, "bOwnerNoSee", false)) return false;
    if (flag(c, U.PrimitiveComponent, "bOnlyOwnerSee", false)) return false;
    return flag(c, U.PrimitiveComponent, "bRenderInMainPass", true);
}

/// `otherwise` if this Unreal doesn't have it.
fn flag(c: usize, comptime T: type, comptime name: []const u8, otherwise: bool) bool {
    return if (@field(T, name ++ "_place_find")() != null) @field(T, name)(@ptrFromInt(c)) else otherwise;
}

/// For `readBounds`, reused.
var meshes: std.ArrayList(usize) = .empty;
