//! Every GameObject as an entity, with a component for each class of its Unity components.

const std = @import("std");
const sdk = @import("wraith_sdk");
const AddedCameras = @import("Added.zig");
const Camera = @import("Camera.zig");
const Pictures = @import("Pictures.zig");
const CameraLook = @import("CameraLook.zig");
const Engine = @import("Engine.zig");
const Hud = @import("Hud.zig");
const Listing = @import("Listing.zig");
const Posing = @import("Posing.zig");
const wraith = @import("wraith");
const U = @import("unityplugin").UnityPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Declared = U.Scene;
const Handle = Engine.Handle;
const gpa = sdk.allocator;
const io = sdk.io;

const Scene = @This();

maps: [4]Skry.Owned = @splat(.none),
hooks: std.ArrayList(W.Hook) = .empty,

var api: W.Api = .none;
var scene: W.Scene = .none;

/// Where its classes are outlined in `Types`, like `il2cpp`.
var source: []const u8 = "";

/// Runs `follow` after the next update, when the hooks saw something.
var rounds: W.AskedWork = .none;

/// Makes components from classes and adds them, in order, off Unity's main thread.
var making: W.TaskGroup = .none;

var working: bool = false;

/// What a round of `follow` works in, its memory reused.
var round: std.heap.ArenaAllocator = .init(gpa);

/// The most of it that's reused.
pub const round_room = 1 << 20;

var crawling: W.Scope = .none;
var components_scope: W.Scope = .none;

/// Unity's main thread, which transforms are read and written on. Set before the first crawl.
var main_id: std.Thread.Id = 0;

/// What's known, by its GameObject's id, and each one's by its Transform's, under `lock`.
var nodes: std.AutoHashMapUnmanaged(u64, Node) = .empty;

var by_transform: std.AutoHashMapUnmanaged(u64, u64) = .empty;
var lock: std.Io.Mutex = .init;

/// Unity components, by their id, and their classes, by name, under `lock`.
var attached: std.AutoHashMapUnmanaged(u64, Attached) = .empty;

var class_ids: std.array_hash_map.String(u32) = .empty;
var classes: std.ArrayList(*Class) = .empty;

/// Unity cameras and `RawImage`s, by id, for `Camera`, under `lock`.
var cameras: std.array_hash_map.Auto(u64, void) = .empty;

var images: std.array_hash_map.Auto(u64, void) = .empty;

/// Unity canvases, by id, for `Hud`, under `lock`.
var canvases: std.array_hash_map.Auto(u64, void) = .empty;

/// SkinnedMeshRenderers, by id, for `Posing`, under `lock`.
var skins: std.array_hash_map.Auto(u64, void) = .empty;

/// Destroyed, but maybe there till their delay, so a crawl leaves them out. Those gone are dropped as it doubles.
var doomed: std.AutoHashMapUnmanaged(u64, Handle) = .empty;

var doomed_after: usize = 0;

/// For `making`, under `lock`.
var changes: std.ArrayList(Change) = .empty;

/// Names of ones gone, freed a round later, as a read may still have one.
var gone_names: std.ArrayList([]const u8) = .empty;

var gone_before: std.ArrayList([]const u8) = .empty;

const Node = struct {
    entity: W.EntityId,

    /// For Unity's calls.
    object: Handle,

    transform: Handle,
    transform_id: u64,

    /// Its parent's GameObject's id, or 0, and its children's.
    parent: u64,

    children: std.ArrayList(u64) = .empty,

    /// Its scene's handle, if it's at the top. Those under it are in its.
    scene: i32,

    name: []const u8,

    /// The crawl that last found it.
    seen: u32,

    /// Its Unity components' ids.
    attached: std.ArrayList(u64) = .empty,
};

const Attached = struct {
    component: Handle,

    /// Its GameObject's id.
    object: u64,

    class: u32,
    seen: u32,
};

/// A class of Unity component, and the component made from it.
const Class = struct {
    name: []const u8,
    made: W.MadeComponent = .none,

    /// It comes from `UnityEngine.Component`.
    component: bool,

    /// What `Camera` wants to know of.
    role: Role = .other,

    /// Bytes of its object a read copies.
    size: usize = 0,

    /// Making it failed, so it isn't tried again.
    failed: bool = false,

    /// It comes from `UnityEngine.SkinnedMeshRenderer`.
    skinned: bool = false,
};

const Role = enum { other, camera, image, mesh, canvas, animator };

/// An entity gets or loses the component made from a class.
const Change = struct { class: u32, entity: W.EntityId, add: bool };

/// An object a hook saw. Its handle's `none` if the hook didn't have it.
const Seen = Engine.Object;

/// A Unity component and its GameObject.
const Pair = struct { object: Seen, component: Seen };

/// What the hooks saw since the last round, under `events_lock`. They allocate only past the most they've held.
var made: std.ArrayList(Seen) = .empty;

var joined: std.ArrayList(Pair) = .empty;
var events_lock: std.Io.Mutex = .init;

/// By id: Transforms with a new parent, and GameObjects renamed or in another scene.
var moved: std.ArrayList(u64) = .empty;

var renamed: std.ArrayList(u64) = .empty;
var rescened: std.ArrayList(u64) = .empty;

/// Read before the call, as it may be read from its native object.
var destroyed: std.ArrayList(Seen) = .empty;

/// Scenes unloaded, by handle.
var unloaded: std.ArrayList(i32) = .empty;

/// A hook saw what may change which camera's on screen.
var views_changed: bool = false;

/// A hook couldn't say what it saw, or a scene was loaded: crawl again.
var crawl_asked: bool = true;

/// Why, for the log.
var crawl_why: []const u8 = "it's the first look";

var crawls: u32 = 0;

/// After the loop's started.
pub fn start(s: *Scene, given: W.Api, runtime: W.ManagedRuntime) void {
    api = given;
    scene = given.scene();
    source = @tagName(runtime.info().kind);
    if ((U.Object.FindObjectsByType_find() == null and U.Object.FindObjectsOfType_find() == null) or U.GameObject.get_transform_find() == null or
        U.Component.get_gameObject_find() == null or U.Transform.get_parent_find() == null)
    {
        sdk.log.write(.info, "This Unity has no list of its GameObjects, so the scene is empty", .{});
        return;
    }
    if (Declared.sceneOf_find() == null) sdk.log.write(.debug, "This Unity can't say a GameObject's scene, so an unloaded one is crawled", .{});
    s.maps = .{
        scene.components(W.Name).map(.from(readName)).asOwned(),
        scene.components(W.Parent).map(.from(readParent)).asOwned(),
        if (U.Renderer.get_bounds_find() != null) scene.components(W.Bounds).map(.from(readBounds)).asOwned() else .none,
        scene.objects(U.Transform).find(.from(transformFor)),
    };
    // Unity's is Wraith's: Y up, +Z ahead, left-handed, in metres
    scene.components(W.World).give(W.game_entity, .{}) catch {};
    Camera.start(given);
    crawling = given.scope("crawls");
    components_scope = given.scope("components");
    making = given.tasks().group();
    rounds = given.phases().whenAsked(W.Update, .after, .from(follow));
    reserve() catch {};
    s.hookAll(given, runtime);
    wake();
}

/// Room for a round's events, so hooks seldom allocate.
fn reserve() error{OutOfMemory}!void {
    try made.ensureTotalCapacity(gpa, 64);
    try joined.ensureTotalCapacity(gpa, 64);
    for ([_]*std.ArrayList(u64){ &moved, &renamed, &rescened }) |list| try list.ensureTotalCapacity(gpa, 64);
    try destroyed.ensureTotalCapacity(gpa, 64);
    try unloaded.ensureTotalCapacity(gpa, 4);
}

/// Ends following, first, as `follow` reaches what else stops. Returns once none runs.
pub fn unfollow(s: *Scene) void {
    for (s.hooks.items) |h| h.drop();
    s.hooks.clearRetainingCapacity();
    sdk.drop(&rounds);
}

/// After `unfollow`, and Camera's stopped.
pub fn stop(s: *Scene) void {
    s.hooks.deinit(gpa);
    sdk.drop(&making);
    working = false;
    for (&s.maps) |*m| sdk.drop(m);
    lock.lockUncancelable(io);
    var each = nodes.valueIterator();
    while (each.next()) |n| {
        freeName(n.name);
        n.attached.deinit(gpa);
        n.children.deinit(gpa);
    }
    nodes.deinit(gpa);
    nodes = .empty;
    by_transform.deinit(gpa);
    by_transform = .empty;
    attached.deinit(gpa);
    attached = .empty;
    doomed.deinit(gpa);
    doomed = .empty;
    cameras.deinit(gpa);
    cameras = .empty;
    images.deinit(gpa);
    images = .empty;
    canvases.deinit(gpa);
    canvases = .empty;
    skins.deinit(gpa);
    skins = .empty;
    var all = classes;
    classes = .empty;
    class_ids.deinit(gpa);
    class_ids = .empty;
    changes.deinit(gpa);
    changes = .empty;
    for ([_]*std.ArrayList([]const u8){ &gone_names, &gone_before }) |list| {
        for (list.items) |n| freeName(n);
        list.deinit(gpa);
        list.* = .empty;
    }
    lock.unlock(io);
    // Dropped without the lock, as dropping one reads back
    for (all.items) |c| {
        c.made.drop();
        gpa.free(c.name);
        gpa.destroy(c);
    }
    all.deinit(gpa);
    made.deinit(gpa);
    made = .empty;
    joined.deinit(gpa);
    joined = .empty;
    for ([_]*std.ArrayList(u64){ &moved, &renamed, &rescened }) |list| {
        list.deinit(gpa);
        list.* = .empty;
    }
    destroyed.deinit(gpa);
    destroyed = .empty;
    doomed_after = 0;
    unloaded.deinit(gpa);
    unloaded = .empty;
    crawl_asked = true;
    crawl_why = "it's the first look";
    views_changed = false;
    round.deinit();
    round = .init(gpa);
    s.* = .{};
}

// Following it

/// Has `follow` run after the next update. Any thread.
fn wake() void {
    if (rounds.table != null) rounds.ask();
}

/// After an update the hooks saw something in, on the main thread.
fn follow() void {
    main_id = std.Thread.getCurrentId();
    defer _ = round.reset(.{ .retain_with_limit = round_room });
    var news: News = .{};
    news.gather(round.allocator()) catch |err| sdk.log.write(.warn, "Can't follow Unity's scene: {t}", .{err});
    news.report();
}

/// What changed in a round, told to Wraith after `lock`'s let go, as that reads back.
const News = struct {
    const Added = struct { id: u64, parented: bool };

    added: std.ArrayList(Added) = .empty,
    parented: std.ArrayList(W.EntityId) = .empty,
    orphaned: std.ArrayList(W.EntityId) = .empty,
    renamed: std.ArrayList(W.EntityId) = .empty,
    removed: std.ArrayList(u64) = .empty,

    /// Entities that got their first camera or lost their last, and whether `Camera` picks again.
    cameras_on: std.ArrayList(W.EntityId) = .empty,

    cameras_off: std.ArrayList(W.EntityId) = .empty,

    /// Entities that got their first renderer or lost their last.
    bounds_on: std.ArrayList(W.EntityId) = .empty,

    bounds_off: std.ArrayList(W.EntityId) = .empty,
    views: bool = false,

    /// For `Hud`.
    canvases_new: std.ArrayList(Engine.Object) = .empty,

    canvases_gone: std.ArrayList(u64) = .empty,

    /// `Posing` finds its characters again.
    skins: bool = false,

    /// For `making`, once the entities are added.
    changes: std.ArrayList(Change) = .empty,

    fn gather(n: *News, a: std.mem.Allocator) error{OutOfMemory}!void {
        var asked = false;
        var why: []const u8 = "";
        var new: std.ArrayList(Seen) = .empty;
        var pairs: std.ArrayList(Pair) = .empty;
        var shifted: std.ArrayList(u64) = .empty;
        var named: std.ArrayList(u64) = .empty;
        var moved_scene: std.ArrayList(u64) = .empty;
        var killed: std.ArrayList(Seen) = .empty;
        var gone_scenes: std.ArrayList(i32) = .empty;
        {
            events_lock.lockUncancelable(io);
            defer events_lock.unlock(io);
            asked = crawl_asked;
            why = crawl_why;
            crawl_asked = false;
            n.views = views_changed;
            views_changed = false;
            try new.appendSlice(a, made.items);
            try pairs.appendSlice(a, joined.items);
            try shifted.appendSlice(a, moved.items);
            try named.appendSlice(a, renamed.items);
            try moved_scene.appendSlice(a, rescened.items);
            try killed.appendSlice(a, destroyed.items);
            try gone_scenes.appendSlice(a, unloaded.items);
            made.clearRetainingCapacity();
            joined.clearRetainingCapacity();
            moved.clearRetainingCapacity();
            renamed.clearRetainingCapacity();
            rescened.clearRetainingCapacity();
            destroyed.clearRetainingCapacity();
            unloaded.clearRetainingCapacity();
        }
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        for (gone_before.items) |name| freeName(name);
        gone_before.clearRetainingCapacity();
        std.mem.swap(std.ArrayList([]const u8), &gone_before, &gone_names);
        // Destroyed ones first, so nothing after reads them, and a crawl leaves out what's still there till its delay
        for (killed.items) |x| {
            if (nodes.contains(x.id)) try n.removeTree(a, x.id) else {
                try n.detach(a, x.id);
                try doomed.put(gpa, x.id, x.handle);
            }
        }
        for (gone_scenes.items) |x| {
            if (Declared.sceneOf_find() == null) {
                asked = true;
                why = "a scene was unloaded";
            } else try n.removeScene(a, x);
        }
        if (doomed.count() >= 2 * @max(doomed_after, 64)) prune();
        // Without a list of a GameObject's components, a crawl finds the new ones
        if (!asked and new.items.len > 0 and Declared.components_find() == null) {
            asked = true;
            why = "a new GameObject's components can't be listed";
        }
        for (new.items) |x| if (!asked and !try n.addTree(a, resolve(x))) {
            asked = true;
            why = "what was made can't be told";
        };
        for (pairs.items) |p| {
            if (asked) break;
            // Made where the hooks don't see, so it's added with all it's in that isn't known
            if (!nodes.contains(p.object.id)) {
                const object = resolve(p.object);
                if (!object.stillIs(p.object.id)) continue;
                if (Declared.components_find() == null or !try n.addTree(a, unknownTop(object))) {
                    asked = true;
                    why = "a component was added to a GameObject it can't add";
                }
            }
            // Its RequireComponent ones came with it
            if (nodes.contains(p.object.id)) try n.listAttached(a, p.object.id);
        }
        if (asked) {
            const entered = crawling.enter();
            defer crawling.leave(entered);
            try n.crawl(a, why);
        } else {
            for (shifted.items) |t| if (by_transform.get(t)) |id| try n.reparent(a, id);
        }
        for (named.items) |id| try n.rename(a, id);
        for (moved_scene.items) |id| if (nodes.getPtr(id)) |node| {
            node.scene = sceneOf(node.object);
        };
    }

    /// Goes over every GameObject and Unity component: adds new ones, removes gone ones, and checks the rest's parents.
    fn crawl(n: *News, a: std.mem.Allocator, why: []const u8) error{OutOfMemory}!void {
        crawls +%= 1;
        var found: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var all: std.ArrayList(Handle) = .empty;
        try every(a, "UnityEngine.GameObject", &all);
        for (all.items) |h| {
            const id = h.id();
            if (id == 0) continue;
            try found.put(a, id, {});
            if (doomed.contains(id)) continue;
            if (nodes.getPtr(id)) |node| {
                node.seen = crawls;
                node.object = h;
                try n.reparent(a, id);
            } else try n.add(a, h, id, false);
        }
        var gone: std.ArrayList(u64) = .empty;
        var each = nodes.iterator();
        while (each.next()) |e| if (e.value_ptr.seen != crawls) try gone.append(a, e.key_ptr.*);
        for (gone.items) |id| try n.remove(a, id);
        // Crawled in any order, so a parent's children are known once all are
        relink();
        try n.crawlAttached(a, &found);
        // What's destroyed and gone now
        var ended: std.ArrayList(u64) = .empty;
        var it = doomed.keyIterator();
        while (it.next()) |id| if (!found.contains(id.*)) try ended.append(a, id.*);
        for (ended.items) |id| _ = doomed.remove(id);
        doomed_after = doomed.count();
        sdk.log.write(.debug, "Unity's scene has {d} GameObjects and {d} components, crawled as {s}", .{ nodes.count(), attached.count(), why });
    }

    fn crawlAttached(n: *News, a: std.mem.Allocator, found: *std.AutoHashMapUnmanaged(u64, void)) error{OutOfMemory}!void {
        var all: std.ArrayList(Handle) = .empty;
        try every(a, "UnityEngine.Component", &all);
        for (all.items) |c| {
            const id = c.id();
            if (id == 0) continue;
            try found.put(a, id, {});
            if (doomed.contains(id)) continue;
            const object = gameObjectOf(c);
            if (object != .none) try n.attach(a, object.id(), c);
        }
        var gone: std.ArrayList(u64) = .empty;
        var each = attached.iterator();
        while (each.next()) |e| if (e.value_ptr.seen != crawls) try gone.append(a, e.key_ptr.*);
        for (gone.items) |id| try n.detach(a, id);
    }

    /// A GameObject and everything under it, as made by `Instantiate`.
    fn addTree(n: *News, a: std.mem.Allocator, made_one: Handle) error{OutOfMemory}!bool {
        var object = made_one;
        if (object == .none) return false;
        if (!object.isAlive()) return true;
        const name = object.class() orelse return false;
        if (!std.mem.eql(u8, name, "UnityEngine.GameObject")) {
            // Not in the scene, like a material
            const class = try classId(name);
            if (!classes.items[class].component) return true;
            object = gameObjectOf(object);
            if (object == .none) return true;
        }
        const transform = transformOf(object);
        if (transform == .none) return true;
        var stack: std.ArrayList(Handle) = .empty;
        try stack.append(a, transform);
        while (stack.pop()) |t| {
            const o = gameObjectOf(t);
            if (o != .none) {
                const id = o.id();
                if (id != 0 and !nodes.contains(id) and !doomed.contains(id)) try n.add(a, o, id, true);
            }
            const children = if (U.Transform.get_childCount_find()) |f| f(t.as(U.Transform)) else 0;
            const child = U.Transform.GetChild_find() orelse continue;
            for (0..@intCast(@max(children, 0))) |i| {
                const c = Handle.of(child(t.as(U.Transform), @intCast(i)));
                if (c != .none) try stack.append(a, c);
            }
        }
        return true;
    }

    /// With its Unity components if `listed`, else a crawl finds them.
    fn add(n: *News, a: std.mem.Allocator, object: Handle, id: u64, listed: bool) error{OutOfMemory}!void {
        const transform = transformOf(object);
        if (transform == .none) return;
        const transform_id = transform.id();
        const name = try nameOf(object);
        errdefer freeName(name);
        const parent = parentOf(transform);
        try nodes.put(gpa, id, .{
            .entity = scene.fromHandle(.of(.{ .number = id })),
            .object = object,
            .transform = transform,
            .transform_id = transform_id,
            .parent = parent,
            .scene = if (parent == 0) sceneOf(object) else 0,
            .name = name,
            .seen = crawls,
        });
        try by_transform.put(gpa, transform_id, id);
        try link(id, parent);
        try n.added.append(a, .{ .id = id, .parented = parent != 0 });
        if (listed) try n.listAttached(a, id);
    }

    fn listAttached(n: *News, a: std.mem.Allocator, id: u64) error{OutOfMemory}!void {
        const f = Declared.components_find() orelse return;
        const node = nodes.get(id) orelse return;
        const found = f(node.object.as(U.GameObject), .from("UnityEngine.Component"), true, false, true, false, null);
        var all: std.ArrayList(Handle) = .empty;
        for (found.slice()) |c| try all.append(a, Handle.of(c));
        for (all.items) |c| try n.attach(a, id, c);
    }

    /// A Unity component of a GameObject that's known. Marks it found if it already is.
    fn attach(n: *News, a: std.mem.Allocator, object: u64, component: Handle) error{OutOfMemory}!void {
        const id = component.id();
        if (id == 0 or doomed.contains(id)) return;
        if (attached.getPtr(id)) |x| {
            x.seen = crawls;
            x.component = component;
            return;
        }
        const node = nodes.getPtr(object) orelse return;
        const class = try classId(component.class() orelse return);
        try attached.put(gpa, id, .{ .component = component, .object = object, .class = class, .seen = crawls });
        errdefer _ = attached.remove(id);
        try node.attached.append(gpa, id);
        // The first of its class
        if (count(node, class) == 1) try n.changes.append(a, .{ .class = class, .entity = node.entity, .add = true });
        if (classes.items[class].skinned) {
            try skins.put(gpa, id, {});
            n.skins = true;
        }
        switch (classes.items[class].role) {
            .camera => {
                try cameras.put(gpa, id, {});
                if (has(node, .camera) == 1) try n.cameras_on.append(a, node.entity);
                n.views = true;
            },
            .image => {
                try images.put(gpa, id, {});
                n.views = true;
            },
            .mesh => if (has(node, .mesh) == 1) try n.bounds_on.append(a, node.entity),
            .canvas => {
                try canvases.put(gpa, id, {});
                try n.canvases_new.append(a, .{ .id = id, .handle = component });
            },
            .other, .animator => {},
        }
    }

    fn detach(n: *News, a: std.mem.Allocator, component: u64) error{OutOfMemory}!void {
        const x = attached.fetchRemove(component) orelse return;
        const node = nodes.getPtr(x.value.object) orelse return;
        if (std.mem.findScalar(u64, node.attached.items, component)) |i| _ = node.attached.swapRemove(i);
        // The last of its class
        if (count(node, x.value.class) == 0) try n.changes.append(a, .{ .class = x.value.class, .entity = node.entity, .add = false });
        if (skins.swapRemove(component)) n.skins = true;
        switch (classes.items[x.value.class].role) {
            .camera => {
                _ = cameras.swapRemove(component);
                if (has(node, .camera) == 0) try n.cameras_off.append(a, node.entity);
                n.views = true;
            },
            .image => {
                _ = images.swapRemove(component);
                n.views = true;
            },
            .mesh => if (has(node, .mesh) == 0) try n.bounds_off.append(a, node.entity),
            .canvas => {
                _ = canvases.swapRemove(component);
                try n.canvases_gone.append(a, component);
            },
            .other, .animator => {},
        }
    }

    fn rename(n: *News, a: std.mem.Allocator, id: u64) error{OutOfMemory}!void {
        const node = nodes.getPtr(id) orelse return;
        const name = try nameOf(node.object);
        try gone_names.append(gpa, node.name);
        node.name = name;
        try n.renamed.append(a, node.entity);
    }

    /// Looks at what its parent is now.
    fn reparent(n: *News, a: std.mem.Allocator, id: u64) error{OutOfMemory}!void {
        const node = nodes.getPtr(id) orelse return;
        const now = parentOf(node.transform);
        if (now == node.parent) return;
        unlink(id, node.parent);
        node.parent = now;
        if (now == 0) node.scene = sceneOf(node.object);
        try link(id, now);
        try (if (now == 0) &n.orphaned else &n.parented).append(a, node.entity);
        if (skins.count() > 0 and (Posing.uses(id) or holdsSkin(node.*))) n.skins = true;
    }

    fn holdsSkin(node: Node) bool {
        for (node.attached.items) |c| if (skins.contains(c)) return true;
        return false;
    }

    /// With everything under it. A crawl leaves them out till they're gone, as Unity may destroy them later.
    fn removeTree(n: *News, a: std.mem.Allocator, id: u64) error{OutOfMemory}!void {
        var stack: std.ArrayList(u64) = .empty;
        try stack.append(a, id);
        while (stack.pop()) |at| {
            const node = nodes.get(at) orelse continue;
            try stack.appendSlice(a, node.children.items);
            try doomed.put(gpa, at, node.object);
            try n.remove(a, at);
        }
    }

    /// Everything in scene `handle`, which Unity's unloaded.
    fn removeScene(n: *News, a: std.mem.Allocator, handle: i32) error{OutOfMemory}!void {
        var gone: std.ArrayList(u64) = .empty;
        var each = nodes.iterator();
        while (each.next()) |e| if (e.value_ptr.parent == 0 and e.value_ptr.scene == handle) try gone.append(a, e.key_ptr.*);
        for (gone.items) |id| try n.removeTree(a, id);
    }

    /// With its Unity components, whose made ones go with the entity.
    fn remove(n: *News, a: std.mem.Allocator, id: u64) error{OutOfMemory}!void {
        var node = (nodes.fetchRemove(id) orelse return).value;
        defer node.attached.deinit(gpa);
        defer node.children.deinit(gpa);
        unlink(id, node.parent);
        _ = by_transform.remove(node.transform_id);
        try gone_names.append(gpa, node.name);
        if (skins.count() > 0 and Posing.uses(id)) n.skins = true;
        for (node.attached.items) |c| {
            _ = attached.remove(c);
            if (skins.swapRemove(c)) n.skins = true;
            if (cameras.swapRemove(c) or images.swapRemove(c)) n.views = true;
            if (canvases.swapRemove(c)) try n.canvases_gone.append(a, c);
        }
        try n.removed.append(a, id);
    }

    fn report(n: *const News) void {
        const parents = scene.components(W.Parent);
        const names = scene.components(W.Name);
        for (n.added.items) |x| {
            const e = scene.addEntity(.of(.{ .number = x.id }));
            names.add(e, .{}) catch {};
            scene.components(W.Transform).add(e, .{}) catch {};
            if (x.parented) parents.add(e, .{}) catch {};
        }
        for (n.parented.items) |e| {
            parents.add(e, .{}) catch {};
            parents.reread(e);
        }
        for (n.orphaned.items) |e| parents.remove(e) catch {};
        for (n.renamed.items) |e| names.reread(e);
        for (n.removed.items) |id| scene.removeEntity(.of(.{ .number = id }));
        for (n.cameras_on.items) |e| {
            Camera.add(e);
            CameraLook.add(e);
        }
        for (n.cameras_off.items) |e| {
            Camera.remove(e);
            CameraLook.remove(e);
        }
        const boxes = scene.components(W.Bounds);
        for (n.bounds_on.items) |e| boxes.add(e, .{}) catch {};
        for (n.bounds_off.items) |e| boxes.remove(e) catch {};
        if (n.views) {
            Camera.picks();
            CameraLook.prune();
            AddedCameras.again();
        }
        Hud.gone(n.canvases_gone.items);
        Hud.found(n.canvases_new.items);
        if (n.skins) Posing.regroup();
        if (n.changes.items.len == 0) return;
        lock.lockUncancelable(io);
        changes.appendSlice(gpa, n.changes.items) catch sdk.log.write(.warn, "Out of memory for Unity's components", .{});
        lock.unlock(io);
        if (!@atomicRmw(bool, &working, .Xchg, true, .acq_rel)) {
            if (making.table == null or !making.start(.init(&making, make))) @atomicStore(bool, &working, false, .release);
        }
    }
};

/// Drops what's destroyed and gone from `doomed`. Under `lock`.
fn prune() void {
    var gone: std.ArrayList(u64) = .empty;
    defer gone.deinit(gpa);
    var each = doomed.iterator();
    while (each.next()) |e| if (!e.value_ptr.stillIs(e.key_ptr.*)) gone.append(gpa, e.key_ptr.*) catch return;
    for (gone.items) |id| _ = doomed.remove(id);
    doomed_after = doomed.count();
}

/// Adds `id` to its parent's children. Under `lock`.
fn link(id: u64, parent: u64) error{OutOfMemory}!void {
    const p = nodes.getPtr(parent) orelse return;
    try p.children.append(gpa, id);
}

fn unlink(id: u64, parent: u64) void {
    const p = nodes.getPtr(parent) orelse return;
    if (std.mem.findScalar(u64, p.children.items, id)) |i| _ = p.children.swapRemove(i);
}

/// Each one's children again, from their parents. Under `lock`.
fn relink() void {
    var each = nodes.valueIterator();
    while (each.next()) |node| node.children.clearRetainingCapacity();
    var it = nodes.iterator();
    while (it.next()) |e| link(e.key_ptr.*, e.value_ptr.parent) catch {};
}

/// How many components of `role` a GameObject has.
fn has(node: *const Node, role: Role) usize {
    var n: usize = 0;
    for (node.attached.items) |c| if (attached.get(c)) |x| {
        if (classes.items[x.class].role == role) n += 1;
    };
    return n;
}

/// A Unity camera, its GameObject's entity, and its Transform.
pub const Viewer = struct { id: u64, camera: Handle, entity: W.EntityId, transform: Handle, transform_id: u64 };

/// Every Unity camera there is, in `a`.
pub fn allCameras(a: std.mem.Allocator) error{OutOfMemory}![]Viewer {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    var out: std.ArrayList(Viewer) = .empty;
    errdefer out.deinit(a);
    for (cameras.keys()) |id| {
        const x = attached.get(id) orelse continue;
        const node = nodes.get(x.object) orelse continue;
        try out.append(a, .{ .id = id, .camera = x.component, .entity = node.entity, .transform = node.transform, .transform_id = node.transform_id });
    }
    return out.toOwnedSlice(a);
}

/// Every `RawImage` there is, and its Transform, in `a`.
pub fn allImages(a: std.mem.Allocator) error{OutOfMemory}![]Image {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    var out: std.ArrayList(Image) = .empty;
    errdefer out.deinit(a);
    for (images.keys()) |id| {
        const x = attached.get(id) orelse continue;
        const node = nodes.get(x.object) orelse continue;
        try out.append(a, .{ .id = id, .image = x.component, .transform = node.transform });
    }
    return out.toOwnedSlice(a);
}

pub const Image = struct { id: u64, image: Handle, transform: Handle };

/// A SkinnedMeshRenderer, with its GameObject's id.
pub const Skin = struct { id: u64, component: Handle, object: u64 };

pub fn allSkins(a: std.mem.Allocator) error{OutOfMemory}![]Skin {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const out = try a.alloc(Skin, skins.count());
    var n: usize = 0;
    for (skins.keys()) |id| if (attached.get(id)) |x| {
        out[n] = .{ .id = id, .component = x.component, .object = x.object };
        n += 1;
    };
    return out[0..n];
}

/// The id of the GameObject with Transform `transform_id`, if it's known.
pub fn objectOf(transform_id: u64) ?u64 {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return by_transform.get(transform_id);
}

/// A known GameObject's name, copied into `a`.
pub fn nameById(a: std.mem.Allocator, id: u64) error{OutOfMemory}![]const u8 {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const node = nodes.get(id) orelse return "";
    return a.dupe(u8, node.name);
}

pub fn cameraById(id: u64) ?Handle {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (!cameras.contains(id)) return null;
    return (attached.get(id) orelse return null).component;
}

pub fn entityOfCamera(id: u64) ?W.EntityId {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (!cameras.contains(id)) return null;
    return (nodes.get((attached.get(id) orelse return null).object) orelse return null).entity;
}

/// Every Unity canvas there is, in `a`.
pub fn allCanvases(a: std.mem.Allocator) error{OutOfMemory}![]Engine.Object {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    var out: std.ArrayList(Engine.Object) = .empty;
    errdefer out.deinit(a);
    for (canvases.keys()) |id| {
        const x = attached.get(id) orelse continue;
        try out.append(a, .{ .id = id, .handle = x.component });
    }
    return out.toOwnedSlice(a);
}

/// The canvas with this id, if it's known and the lock is free.
pub fn canvasOf(id: u64) ?Handle {
    if (!lock.tryLock()) return null;
    defer lock.unlock(io);
    if (!canvases.contains(id)) return null;
    return (attached.get(id) orelse return null).component;
}

/// Whether Unity component `inner` is on canvas `outer`'s GameObject or one under it.
pub fn under(inner: u64, outer: u64) bool {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const top = (attached.get(outer) orelse return false).object;
    var at = (attached.get(inner) orelse return false).object;
    while (at != 0) {
        if (at == top) return true;
        at = (nodes.get(at) orelse return false).parent;
    }
    return false;
}

/// Whether it follows Unity's scene, which this Unity may not let it.
pub fn following() bool {
    return rounds.table != null;
}

/// The entity's first Unity camera, if it's still there.
pub fn liveCamera(entity: W.EntityId) ?Viewer {
    const c = cameraOf(entity) orelse return null;
    return if (c.camera.stillIs(c.id)) c else null;
}

fn cameraOf(entity: W.EntityId) ?Viewer {
    const h = numberOf(entity) orelse return null;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const node = nodes.get(h) orelse return null;
    for (node.attached.items) |c| if (attached.get(c)) |x| if (classes.items[x.class].role == .camera)
        return .{ .id = c, .camera = x.component, .entity = entity, .transform = node.transform, .transform_id = node.transform_id };
    return null;
}

/// The Animator on the entity or the nearest above it, and the GameObject it's on.
pub fn animatorOf(entity: W.EntityId) ?struct { animator: Handle, id: u64, object: Handle } {
    var at = numberOf(entity) orelse return null;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    while (nodes.get(at)) |node| : (at = node.parent) {
        for (node.attached.items) |c| if (attached.get(c)) |x| if (classes.items[x.class].role == .animator)
            return .{ .animator = x.component, .id = c, .object = node.object };
        if (node.parent == 0) break;
    }
    return null;
}

/// How many of `class` a GameObject has.
fn count(node: *const Node, class: u32) usize {
    var n: usize = 0;
    for (node.attached.items) |c| if (attached.get(c)) |x| {
        if (x.class == class) n += 1;
    };
    return n;
}

// Its Unity components

/// Adds and removes the components made from classes, making each the first time it's wanted. A task.
fn make(_: *W.TaskGroup) void {
    const entered = components_scope.enter();
    defer components_scope.leave(entered);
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
            lock.lockUncancelable(io);
            const class = classes.items[c.class];
            lock.unlock(io);
            if (c.add) {
                if (class.made.table == null and !class.failed) makeFrom(class);
                if (class.made.table != null) class.made.add(c.entity) catch {};
            } else if (class.made.table != null) class.made.remove(c.entity) catch {};
        }
    }
}

/// A component from `class`'s outline in `Types`, named as the class is.
fn makeFrom(class: *Class) void {
    class.failed = true;
    const outline = api.types().outline(source, class.name) catch |err|
        return sdk.log.write(.debug, "Can't make a component of {s}: {s}", .{ class.name, sdk.log.explain(err) });
    class.size = outline.size.get() orelse return;
    class.made = scene.make(class.name, source, class.name, .init(class, readMade), .none) catch |err|
        return sdk.log.write(.debug, "Can't make a component of {s}: {s}", .{ class.name, sdk.log.explain(err) });
    class.failed = false;
}

/// A copy of the entity's first Unity component of `class`.
fn readMade(class: *Class, entity: W.EntityId, into: *anyopaque) bool {
    const found = componentOf(entity, class) orelse return false;
    if (!found.isThere()) return false;
    const object = found.handle.pin();
    defer object.release();
    if (object.at == 0) return false;
    api.memory().read(object.at, @as([*]u8, @ptrCast(into))[0..class.size]) catch return false;
    return true;
}

fn componentOf(entity: W.EntityId, class: *const Class) ?Seen {
    const h = numberOf(entity) orelse return null;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const node = nodes.get(h) orelse return null;
    const id = class_ids.get(class.name) orelse return null;
    for (node.attached.items) |c| if (attached.get(c)) |x| if (x.class == id) return .{ .id = c, .handle = x.component };
    return null;
}

/// Its number among `classes`, with whether it's a `Component` looked up once. Under `lock`.
fn classId(name: []const u8) error{OutOfMemory}!u32 {
    if (class_ids.get(name)) |i| return i;
    const c = try gpa.create(Class);
    errdefer gpa.destroy(c);
    // Copied first, as the runtime's next call reuses its text
    const copy = try gpa.dupe(u8, name);
    errdefer gpa.free(copy);
    const component = derives(copy, "UnityEngine.Component");
    const role: Role = if (!component) .other else if (derives(copy, "UnityEngine.Camera")) .camera else if (derives(copy, "UnityEngine.UI.RawImage")) .image else if (derives(copy, "UnityEngine.MeshRenderer") or derives(copy, "UnityEngine.SkinnedMeshRenderer")) .mesh else if (derives(copy, "UnityEngine.Canvas")) .canvas else if (derives(copy, "UnityEngine.Animator")) .animator else .other;
    c.* = .{ .name = copy, .component = component, .role = role, .skinned = role == .mesh and derives(copy, "UnityEngine.SkinnedMeshRenderer") };
    try classes.append(gpa, c);
    errdefer _ = classes.pop();
    const id: u32 = @intCast(classes.items.len - 1);
    try class_ids.put(gpa, c.name, id);
    return id;
}

/// Whether `class` is `base` or comes from it.
fn derives(class: []const u8, base: []const u8) bool {
    const b = Engine.current() orelse return false;
    var at = class;
    var steps: u32 = 0;
    while (at.len > 0 and steps < 64) : (steps += 1) {
        if (std.mem.eql(u8, at, base)) return true;
        const c = b.runtime.find(at) catch return false;
        at = c.parent.slice();
    }
    return false;
}

// Hooks

const sites = Declared.hooked;

/// The value `Behaviour.set_enabled` gets instead, for what Hud hides.
fn enabling(i: usize, object: usize, value: usize) usize {
    return if (Hud.hiding()) Hud.enabling(seenOf(i, object).id, value) else value;
}

/// Each site's hook, then its `_Injected` one's.
const Slot = struct {
    const Fn = fn (usize, usize, usize, usize, usize, usize) callconv(.c) usize;
    const Later = fn (usize, f32, usize, usize) callconv(.c) void;

    var words: [2 * sites.len]W.Detour(Fn) = undefined;
    var laters: [2 * sites.len]W.Detour(Later) = undefined;

    /// Hands on six words, whatever they are, as one with fewer takes from them what it needs.
    fn Of(comptime i: usize) type {
        return struct {
            fn detour(a0: usize, a1: usize, a2: usize, a3: usize, a4: usize, a5: usize) callconv(.c) usize {
                const gone = destroyedOne(i, a0);
                const saw = sites.slice()[i / 2].saw;
                const value = if (saw == .enable) enabling(i, a0, a1) else a1;
                const got = words[i].original(a0, value, a2, a3, a4, a5);
                seen(i, a0, got, gone);
                return got;
            }

            /// `Object.Destroy`'s, whose delay's a float.
            fn later(object: usize, delay: f32, a2: usize, a3: usize) callconv(.c) void {
                const gone = destroyedOne(i, object);
                laters[i].original(object, delay, a2, a3);
                seen(i, object, 0, gone);
            }
        };
    }
};

fn hookAll(s: *Scene, given: W.Api, runtime: W.ManagedRuntime) void {
    inline for (0..2 * sites.len) |i| {
        const site = sites.slice()[i / 2];
        const name = site.name.slice();
        const native = std.mem.indexOf(u8, name, "::") != null;
        const at = if (i % 2 == 0)
            (if (native) Engine.addressOf(runtime, name) else runtime.entry(name) catch null)
        else if (native) injected(runtime, name) else null;
        if (at) |address| {
            const hooks = given.hooks();
            const o: W.HookOptions = .{ .direct = true };
            const later = site.saw == .destroyLater;
            const added = if (later)
                hooks.add(Slot.Later, @ptrFromInt(address), .from(Slot.Of(i).later), &Slot.laters[i], o)
            else
                hooks.add(Slot.Fn, @ptrFromInt(address), .from(Slot.Of(i).detour), &Slot.words[i], o);
            if (added) {
                const h = if (later) Slot.laters[i].hook else Slot.words[i].hook;
                s.hooks.append(gpa, h) catch h.drop();
            } else |err| sdk.log.write(.debug, "Can't hook {s}: {s}", .{ name, sdk.log.explain(err) });
        }
    }
}

fn injected(runtime: W.ManagedRuntime, name: []const u8) ?usize {
    const full = std.fmt.allocPrint(gpa, "{s}_Injected", .{name}) catch return null;
    defer gpa.free(full);
    return Engine.addressOf(runtime, full);
}

/// An object as hook `i` was given it: C#, native, or an `EntityId` from Unity 7.
fn seenOf(i: usize, given: usize) Seen {
    if (given == 0) return .{};
    const gen = Engine.generation() orelse return .{};
    return switch (gen) {
        .entity => .{ .id = given, .handle = @fromBackingInt(@as(u64, given)) },
        .native => if (i % 2 == 1) .{ .id = Engine.idOfNative(given) } else ofObject(given),
        .classic => ofObject(given),
    };
}

fn ofObject(object: usize) Seen {
    return .of(.ofObject(object));
}

/// A destroyed object, read before it's gone, as its id may be read from its native object.
fn destroyedOne(i: usize, first: usize) Seen {
    return switch (sites.slice()[i / 2].saw) {
        .destroy, .destroyLater => seenOf(i, first),
        else => .{},
    };
}

/// On Unity's main thread, in hook `i`. `gone` is what a destroy was given.
fn seen(i: usize, first: usize, got: usize, gone: Seen) void {
    const site = sites.slice()[i / 2];
    const saw = site.saw;
    if (Pictures.isMaking() or (saw == .enable and Camera.isTurning())) return;
    if ((saw == .view or saw == .enable) and !showsView(i, site.name.slice(), first)) return;
    defer wake();
    events_lock.lockUncancelable(io);
    defer events_lock.unlock(io);
    switch (saw) {
        .loaded => {
            crawlAsked("a scene was loaded");
            Listing.sceneLoaded();
        },
        // The scene's handle, the one field of its struct
        .unloaded => unloaded.append(gpa, @bitCast(@as(u32, @truncate(first)))) catch crawlAsked(out_of_memory),
        .destroy, .destroyLater => if (gone.id != 0) destroyed.append(gpa, gone) catch crawlAsked(out_of_memory),
        .create, .clone => {
            const x = seenOf(i, if (saw == .clone) got else first);
            if (x.id == 0) return if (got != 0 or saw == .create) crawlAsked(unreadable);
            made.append(gpa, x) catch crawlAsked(out_of_memory);
        },
        .attach => {
            const object = seenOf(i, first);
            const component = seenOf(i, got);
            if (object.id == 0 or component.id == 0) return if (got != 0) crawlAsked(unreadable);
            joined.append(gpa, .{ .object = object, .component = component }) catch crawlAsked(out_of_memory);
        },
        .view, .enable => views_changed = true,
        .parent, .rename, .rescene => {
            const id = seenOf(i, first).id;
            if (id == 0) return crawlAsked(unreadable);
            const list = switch (saw) {
                .parent => &moved,
                .rename => &renamed,
                else => &rescened,
            };
            list.append(gpa, id) catch crawlAsked(out_of_memory);
        },
        _ => {},
    }
}

/// Whether a view hook's object is a camera or `RawImage`, or has one.
fn showsView(i: usize, name: []const u8, first: usize) bool {
    // A C# method's is a C# object, whatever Unity takes
    const id = (if (std.mem.indexOf(u8, name, "::") == null) ofObject(first) else seenOf(i, first)).id;
    if (id == 0) return false;
    // Taken while this thread holds it, by a call of Unity's it made
    if (!lock.tryLock()) return true;
    defer lock.unlock(io);
    if (cameras.contains(id) or images.contains(id)) return true;
    if (!nodes.contains(id)) return false;
    for ([_][]const u64{ cameras.keys(), images.keys() }) |ids| for (ids) |c| {
        var at = (attached.get(c) orelse continue).object;
        while (at != 0) {
            if (at == id) return true;
            at = (nodes.get(at) orelse break).parent;
        }
    };
    return false;
}

const out_of_memory = "a hook ran out of memory";
const unreadable = "a hooked call's object can't be read";

/// `why` lasts for good, like a constant.
fn crawlAsked(why: []const u8) void {
    crawl_asked = true;
    crawl_why = why;
}

// Unity's calls, through what plugins declare

/// Its handle, found by its id if the hook only had a native object.
fn resolve(x: Seen) Handle {
    if (x.handle != .none or x.id == 0) return x.handle;
    const f = Declared.fromInstanceId_find() orelse return .none;
    return Handle.of(f(@bitCast(@as(u32, @truncate(x.id)))));
}

/// Every object of `class` in Unity's scenes, inactive ones too, added to `out`.
pub fn every(a: std.mem.Allocator, class: []const u8, out: *std.ArrayList(Handle)) error{OutOfMemory}!void {
    const found = if (U.Object.FindObjectsByType_find()) |f| f(.from(class), .Include, .None) else if (U.Object.FindObjectsOfType_find()) |f| f(.from(class), true) else return;
    try out.ensureUnusedCapacity(a, found.slice().len);
    for (found.slice()) |o| out.appendAssumeCapacity(Handle.of(o));
}

fn transformOf(object: Handle) Handle {
    return Handle.of(object.as(U.GameObject).get_transform());
}

fn gameObjectOf(component: Handle) Handle {
    return Handle.of(component.as(U.Component).get_gameObject());
}

/// Its scene's handle, or 0 if it can't be told.
fn sceneOf(object: Handle) i32 {
    const f = Declared.sceneOf_find() orelse return 0;
    return f(object.as(U.GameObject)).handle;
}

/// A copy, in `gpa`.
fn nameOf(object: Handle) error{OutOfMemory}![]const u8 {
    const f = U.Object.get_name_find() orelse return "";
    const text = f(object.as(U.Object)).slice();
    if (text.len == 0) return "";
    return gpa.dupe(u8, text);
}

/// Its parent Transform's GameObject's id, or 0 at the top.
fn parentOf(transform: Handle) u64 {
    const p = Handle.of(transform.as(U.Transform).get_parent());
    if (p == .none) return 0;
    if (by_transform.get(p.id())) |id| return id;
    return gameObjectOf(p).id();
}

/// The highest GameObject above `object`, or itself, that isn't known.
fn unknownTop(object: Handle) Handle {
    var top = object;
    var t = transformOf(object);
    while (t != .none) {
        const p = Handle.of(t.as(U.Transform).get_parent());
        if (p == .none) break;
        const o = gameObjectOf(p);
        if (o == .none or nodes.contains(o.id())) break;
        top = o;
        t = p;
    }
    return top;
}

fn freeName(name: []const u8) void {
    if (name.len > 0) gpa.free(name);
}

// Wraith's components

/// Its GameObject's id.
pub fn numberOf(entity: W.EntityId) ?u64 {
    const h = scene.fromId(entity) orelse return null;
    return switch (h.get() orelse return null) {
        .number => |x| x,
        else => null,
    };
}

fn nodeOf(entity: W.EntityId) ?Node {
    const h = numberOf(entity) orelse return null;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return nodes.get(h);
}

fn readName(entity: W.EntityId, into: *W.Name) bool {
    const node = nodeOf(entity) orelse return false;
    into.text = .from(node.name);
    return true;
}

fn readParent(entity: W.EntityId, into: *W.Parent) bool {
    const node = nodeOf(entity) orelse return false;
    if (node.parent == 0) return false;
    into.* = .{ .entity = scene.fromHandle(.of(.{ .number = node.parent })) };
    return true;
}

/// Whether this is Unity's main thread.
pub fn isMain() bool {
    return std.Thread.getCurrentId() == main_id;
}

/// Only on the main thread.
fn transformFor(entity: W.EntityId) ?*U.Transform {
    if (!isMain()) return null;
    const node = nodeOf(entity) orelse return null;
    return if (node.transform.stillIs(node.transform_id)) node.transform.as(U.Transform) else null;
}

/// The box around its meshes, in the world, as trails and particles can reach anywhere. Only on the main thread.
fn readBounds(entity: W.EntityId, into: *W.Bounds) bool {
    if (!isMain()) return false;
    const f = U.Renderer.get_bounds_find() orelse return false;
    const h = numberOf(entity) orelse return false;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const node = nodes.get(h) orelse return false;
    var any = false;
    for (node.attached.items) |c| {
        const x = attached.get(c) orelse continue;
        if (classes.items[x.class].role != .mesh or !x.component.stillIs(c)) continue;
        const box = f(x.component.as(U.Renderer));
        const min = box.center.sub(box.extents).cast(f64);
        const max = box.center.add(box.extents).cast(f64);
        into.* = if (any) .{ .min = into.min.min(min), .max = into.max.max(max) } else .{ .min = min, .max = max };
        any = true;
    }
    return any;
}
