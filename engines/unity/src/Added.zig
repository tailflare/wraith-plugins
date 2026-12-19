//! Makes the cameras `AddedCameras` lists, each a GameObject with a copied Camera, off till shown.

const std = @import("std");
const Camera = @import("Camera.zig");
const Engine = @import("Engine.zig");
const Scene = @import("Scene.zig");
const log = @import("log.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unity").Unity;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const V = W.ManagedValue.Value;
const gpa = memory.allocator;
const io = @import("io.zig").io;

/// Each render pipeline's camera data, which a copy takes too.
const pipelines = [_][]const u8{
    "UnityEngine.Rendering.Universal.UniversalAdditionalCameraData",
    "UnityEngine.Rendering.HighDefinition.HDAdditionalCameraData",
};

var api: W.Api = .none;
var scene: W.Scene = .none;
var applied: Skry.Owned = .none;
var map: Skry.Owned = .none;
var queue: Skry.Queue = .none;
var posted: bool = false;

/// The list as last applied, and what's made of it, under `lock`. Only the main thread changes `made`.
var lock: std.Io.Mutex = .init;

var wanted: std.heap.ArenaAllocator = .init(gpa);
var list: []const Want = &.{};
var made: std.array_hash_map.Auto(u32, Made) = .empty;

const Want = struct { key: u32, name: []const u8, like: ?W.EntityId };

/// Its GameObject, and that's id.
const Made = struct { object: Handle, id: u64 };

/// After Scene's started.
pub fn start(given: W.Api) void {
    if (!Scene.following()) return;
    if (U.Behaviour.set_enabled_find() == null or U.Component.get_transform_find() == null)
        return log.write(.info, "This Unity can't turn a camera off or place it, so none can be added", .{});
    api = given;
    scene = given.scene();
    queue = given.phases().queue(W.Update, .after);
    map = scene.components(W.AddedCamera).map(.from(read), .none, .none);
    applied = scene.components(W.AddedCameras).apply(.from(apply));
}

/// Before Scene stops. Unity's main thread destroys what's made, if it still runs.
pub fn stop() void {
    for ([_]*Skry.Owned{ &applied, &map }) |x| {
        if (x.table != null) x.drop();
        x.* = .none;
    }
    if (made.count() > 0) {
        var nothing: u8 = 0;
        api.tasks().within(W.Update, .after, .init(&nothing, destroyAll)).check() catch |err|
            log.write(.info, "The added cameras weren't destroyed, as {t}", .{err});
    }
    if (queue.table != null) queue.drop();
    queue = .none;
    @atomicStore(bool, &posted, false, .release);
    made.deinit(gpa);
    made = .empty;
    list = &.{};
    wanted.deinit();
    wanted = .init(gpa);
    scene = .none;
}

fn read(entity: W.EntityId, into: *W.AddedCamera) bool {
    const h = scene.fromId(entity).get() orelse return false;
    const id = switch (h.get() orelse return false) {
        .number => |x| x,
        else => return false,
    };
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    for (made.keys(), made.values()) |key, m| if (m.id == id) {
        into.key = key;
        return true;
    };
    return false;
}

/// Any thread. The game has one list.
fn apply(entity: W.EntityId, to: skry.Opt(W.AddedCameras)) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        _ = wanted.reset(.retain_capacity);
        list = copied(wanted.allocator(), if (to.get()) |x| x.cameras.slice() else &.{}) catch &.{};
    }
    if (@atomicRmw(bool, &posted, .Xchg, true, .acq_rel)) return;
    if (queue.table == null or !queue.post(.init(&queue, sync))) @atomicStore(bool, &posted, false, .release);
}

fn copied(a: std.mem.Allocator, all: []const W.NewCamera) error{OutOfMemory}![]const Want {
    const out = try a.alloc(Want, all.len);
    for (all, out) |x, *w| w.* = .{ .key = x.key, .name = try a.dupe(u8, x.name.slice()), .like = x.like.get() };
    return out;
}

/// After an update, on the main thread: destroys those gone from the list, and makes the new ones.
fn sync(_: *Skry.Queue) void {
    @atomicStore(bool, &posted, false, .release);
    if (std.Thread.getCurrentId() != Scene.main_id) return;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const now = now: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        break :now copiedWants(arena.allocator(), list) catch return log.write(.warn, "Out of memory for the added cameras", .{});
    };
    var i = made.count();
    while (i > 0) {
        i -= 1;
        const key = made.keys()[i];
        if (find(now, key) != null) continue;
        destroy(made.values()[i]);
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        made.swapRemoveAt(i);
    }
    for (now) |w| if (!made.contains(w.key)) make(w);
}

fn copiedWants(a: std.mem.Allocator, all: []const Want) error{OutOfMemory}![]const Want {
    const out = try a.alloc(Want, all.len);
    for (all, out) |x, *w| w.* = .{ .key = x.key, .name = try a.dupe(u8, x.name), .like = x.like };
    return out;
}

fn find(all: []const Want, key: u32) ?*const Want {
    for (all) |*w| if (w.key == key) return w;
    return null;
}

fn make(w: Want) void {
    const b = Engine.current() orelse return;
    const object = Engine.objectIn(Engine.call("UnityEngine.GameObject:.ctor(System.String)", .{V{ .text = skry.String.from(w.name) }}) catch return);
    if (object == .none) return;
    const camera = addComponent(b, object, "UnityEngine.Camera");
    if (camera == .none) return destroy(.{ .object = object, .id = 0 });
    const like: ?Handle = if (w.like) |e| like: {
        const l = Scene.cameraOf(e) orelse break :like null;
        break :like if (Engine.stillIs(l.camera, l.id)) l.camera else null;
    } else Camera.activeHandle();
    if (like) |l| copy(b, l, object, camera);
    // Whatever the other drew to, it's the screen's
    if (U.Camera.set_targetTexture_find()) |set| set(Scene.ptr(U.Camera, camera), null);
    // Off till it's shown
    U.Behaviour.set_enabled(Scene.ptr(U.Behaviour, camera), false);
    _ = Engine.invoke("UnityEngine.Object:DontDestroyOnLoad(UnityEngine.Object)", object, .{}) catch {};
    const id = Engine.idOf(object);
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        made.put(gpa, w.key, .{ .object = object, .id = id }) catch return log.write(.warn, "Out of memory for an added camera", .{});
    }
    const e = scene.addEntity(.of(.{ .number = id }));
    _ = scene.components(W.AddedCamera).add(e, .{});
}

fn addComponent(b: *const Engine.Bindings, object: Handle, class: []const u8) Handle {
    const t = b.runtime.typeObject(.from(class)).get() catch return .none;
    return Engine.objectIn(Engine.invoke("UnityEngine.GameObject:AddComponent(System.Type)", object, .{V{ .object = t }}) catch return .none);
}

/// Its settings and place, then its pipeline's camera data.
fn copy(b: *const Engine.Bindings, from: Handle, object: Handle, camera: Handle) void {
    const other = Engine.pin(from);
    defer other.release();
    if (other.at == 0) return;
    _ = Engine.invoke("UnityEngine.Camera:CopyFrom(UnityEngine.Camera)", camera, .{V{ .object = other.at }}) catch {};
    for (pipelines) |class| {
        const t = b.runtime.typeObject(.from(class)).get() catch continue;
        const data = Engine.objectIn(Engine.invoke("UnityEngine.Component:GetComponent(System.Type)", from, .{V{ .object = t }}) catch continue);
        if (data == .none) continue;
        const to = addComponent(b, object, class);
        if (to != .none) copyValues(b, class, data, to);
    }
}

/// Its flags, numbers and enums, as references like its camera are its own.
fn copyValues(b: *const Engine.Bindings, class: []const u8, from: Handle, to: Handle) void {
    const fields = b.runtime.fields(.from(class)).get() catch return;
    const x = Engine.pin(from);
    defer x.release();
    const y = Engine.pin(to);
    defer y.release();
    if (x.at == 0 or y.at == 0) return;
    for (fields.slice()) |f| {
        if (f.offset.get() == null) continue;
        const value = b.runtime.get(x.at, f.name).get() catch continue;
        switch (value.get() orelse continue) {
            .flag, .integer, .number => b.runtime.set(y.at, f.name, value).check() catch {},
            else => {},
        }
    }
}

/// Where the active camera is.
fn destroy(m: Made) void {
    if (m.id != 0 and !Engine.stillIs(m.object, m.id)) return;
    _ = Engine.invoke("UnityEngine.Object:Destroy(UnityEngine.Object)", m.object, .{}) catch {};
}

fn destroyAll(_: *u8) void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    for (made.values()) |m| destroy(m);
    made.clearRetainingCapacity();
}
