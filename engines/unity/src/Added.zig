//! Makes the cameras `AddedCameras` lists, each a GameObject with a copied Camera, off till shown.

const std = @import("std");
const Camera = @import("Camera.zig");
const Engine = @import("Engine.zig");
const Scene = @import("Scene.zig");
const log = @import("log.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unityplugin").UnityPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const V = W.ManagedValue.Value;
const gpa = memory.allocator;

/// Each render pipeline's camera data, which a copy takes too.
const pipelines = [_][]const u8{
    "UnityEngine.Rendering.Universal.UniversalAdditionalCameraData",
    "UnityEngine.Rendering.HighDefinition.HDAdditionalCameraData",
};

var api: W.Api = .none;
var scene: W.Scene = .none;
var applied: Skry.Owned = .none;
var map: Skry.Owned = .none;

/// By key. The main thread's.
var made: std.array_hash_map.Auto(u32, Made) = .empty;

/// Its GameObject, and that's id.
const Made = struct { object: Handle, id: u64 };

/// After Scene's started.
pub fn start(given: W.Api) void {
    if (!Scene.following()) return;
    if (U.Behaviour.set_enabled_find() == null or U.Component.get_transform_find() == null)
        return log.write(.info, "This Unity can't turn a camera off or place it, so none can be added", .{});
    api = given;
    scene = given.scene();
    map = scene.components(W.AddedCamera).map(.from(read)).asOwned();
    applied = scene.components(W.AddedCameras).apply(.from(apply));
}

/// Before Scene stops. What's made is destroyed as nothing's asked for.
pub fn stop() void {
    for ([_]*Skry.Owned{ &applied, &map }) |x| {
        if (x.table != null) x.drop();
        x.* = .none;
    }
    made.deinit(gpa);
    made = .empty;
    scene = .none;
}

fn read(entity: W.EntityId, into: *W.AddedCamera) bool {
    const h = scene.fromId(entity) orelse return false;
    const id = switch (h.get() orelse return false) {
        .number => |x| x,
        else => return false,
    };
    if (std.Thread.getCurrentId() != Scene.main_id) return false;
    for (made.keys(), made.values()) |key, m| if (m.id == id) {
        into.key = key;
        return true;
    };
    return false;
}

/// Destroys those gone from the list, and makes the new ones, on the main thread. The game has one list.
fn apply(entity: W.EntityId, to: ?W.AddedCameras) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    const now = if (to) |x| x.cameras.slice() else &.{};
    const tasks = api.tasks();
    tasks.toPhase(W.Update, .after) catch return error.Failed;
    defer tasks.toWorker() catch {};
    if (std.Thread.getCurrentId() != Scene.main_id) return error.Failed;
    var i = made.count();
    while (i > 0) {
        i -= 1;
        for (now) |w| {
            if (w.key == made.keys()[i]) break;
        } else {
            destroy(made.values()[i]);
            made.swapRemoveAt(i);
        }
    }
    for (now) |w| if (!made.contains(w.key)) make(w);
}

fn make(w: W.NewCamera) void {
    const b = Engine.current() orelse return;
    const object = Engine.objectIn(Engine.call("UnityEngine.GameObject:.ctor(System.String)", .{V{ .text = w.name }}) catch return);
    if (object == .none) return;
    const camera = addComponent(b, object, "UnityEngine.Camera");
    if (camera == .none) return destroy(.{ .object = object, .id = 0 });
    const like: ?Handle = if (w.like.get()) |e| like: {
        const l = Scene.cameraOf(e) orelse break :like null;
        break :like if (Engine.stillIs(l.camera, l.id)) l.camera else null;
    } else Camera.activeHandle();
    if (like) |l| {
        copy(b, l, object, camera);
        placeAs(Scene.entityOfCamera(Engine.idOf(l)), object, camera);
    }
    // Whatever the other drew to, it's the screen's
    if (U.Camera.set_targetTexture_find()) |set| set(Scene.ptr(U.Camera, camera), null);
    // Off till it's shown
    U.Behaviour.set_enabled(Scene.ptr(U.Behaviour, camera), false);
    _ = Engine.invoke("UnityEngine.Object:DontDestroyOnLoad(UnityEngine.Object)", object, .{}) catch {};
    const id = Engine.idOf(object);
    made.put(gpa, w.key, .{ .object = object, .id = id }) catch return log.write(.warn, "Out of memory for an added camera", .{});
    const e = scene.addEntity(.of(.{ .number = id }));
    scene.components(W.AddedCamera).add(e, .{}) catch {};
}

pub fn addComponent(b: *const Engine.Bindings, object: Handle, class: []const u8) Handle {
    const t = b.runtime.typeObject(class) catch return .none;
    return Engine.objectIn(Engine.invoke("UnityEngine.GameObject:AddComponent(System.Type)", object, .{V{ .object = t }}) catch return .none);
}

/// Its settings and place, then its pipeline's camera data.
fn copy(b: *const Engine.Bindings, from: Handle, object: Handle, camera: Handle) void {
    const other = Engine.pin(from);
    defer other.release();
    if (other.at == 0) return;
    _ = Engine.invoke("UnityEngine.Camera:CopyFrom(UnityEngine.Camera)", camera, .{V{ .object = other.at }}) catch {};
    for (pipelines) |class| {
        const t = b.runtime.typeObject(class) catch continue;
        const data = Engine.objectIn(Engine.invoke("UnityEngine.Component:GetComponent(System.Type)", from, .{V{ .object = t }}) catch continue);
        if (data == .none) continue;
        const to = addComponent(b, object, class);
        if (to != .none) copyValues(b, class, data, to);
    }
    copyLayer(b, from, object, camera) catch |err| log.write(.info, "An added camera has no post-processing, as {t}", .{err});
}

const layer_class = "UnityEngine.Rendering.PostProcessing.PostProcessLayer";

/// Post-Processing v2's, if `from` has one. It's set up as it's enabled, so off till it's filled.
fn copyLayer(b: *const Engine.Bindings, from: Handle, object: Handle, camera: Handle) !void {
    const t = b.runtime.typeObject(layer_class) catch return;
    const data = Engine.objectIn(try Engine.invoke("UnityEngine.Component:GetComponent(System.Type)", from, .{V{ .object = t }}));
    if (data == .none) return;
    _ = try Engine.invoke("UnityEngine.GameObject:SetActive", object, .{V{ .flag = false }});
    defer _ = Engine.invoke("UnityEngine.GameObject:SetActive", object, .{V{ .flag = true }}) catch {};
    const to = addComponent(b, object, layer_class);
    if (to == .none) return error.NotFound;
    const x = Engine.pin(data);
    defer x.release();
    const y = Engine.pin(to);
    defer y.release();
    const own = Engine.pin(Engine.objectIn(try Engine.invoke("UnityEngine.Component:get_transform", camera, .{})));
    defer own.release();
    if (x.at == 0 or y.at == 0 or own.at == 0) return error.NotFound;
    try b.runtime.set(y.at, "m_Resources", try b.runtime.get(x.at, "m_Resources"));
    try b.runtime.set(y.at, "volumeTrigger", .of(.{ .object = own.at }));
    try copyMask(b, x.at, y.at, "volumeLayer");
    // Not every version has them
    for ([_][]const u8{ "antialiasingMode", "stopNaNPropagation", "finalBlitToCameraTarget" }) |name|
        b.runtime.set(y.at, name, b.runtime.get(x.at, name) catch continue) catch {};
}

/// A `LayerMask`, one number in a struct, which is given by where it is.
fn copyMask(b: *const Engine.Bindings, from: usize, to: usize, name: []const u8) !void {
    const x = try b.runtime.get(from, name);
    const y = try b.runtime.get(to, name);
    const a = x.get() orelse return error.NotFound;
    const c = y.get() orelse return error.NotFound;
    if (a != .object or c != .object) return error.NotFound;
    @as(*align(1) u32, @ptrFromInt(c.object)).* = @as(*align(1) const u32, @ptrFromInt(a.object)).*;
}

/// Where `like`'s drawn, as Unity copies where the game has it.
fn placeAs(like: ?W.EntityId, object: Handle, camera: Handle) void {
    const place = scene.components(W.Transform).raw(like orelse return) orelse return;
    const lens = scene.components(W.Camera).raw(like.?) orelse return;
    const t = Scene.handle(U.GameObject.get_transform(Scene.ptr(U.GameObject, object)));
    if (t == .none) return;
    const at = Scene.ptr(U.Transform, t);
    if (U.Transform.set_position_find()) |f| f(at, place.position.cast(f32));
    if (U.Transform.set_rotation_find()) |f| f(at, place.rotation.cast(f32));
    if (U.Camera.set_fieldOfView_find()) |f| f(Scene.ptr(U.Camera, camera), @floatCast(std.math.radiansToDegrees(lens.fov)));
}

/// Its flags, numbers, enums and layers, as references like its camera are its own.
fn copyValues(b: *const Engine.Bindings, class: []const u8, from: Handle, to: Handle) void {
    const fields = b.runtime.fields(class) catch return;
    const x = Engine.pin(from);
    defer x.release();
    const y = Engine.pin(to);
    defer y.release();
    if (x.at == 0 or y.at == 0) return;
    for (fields) |f| {
        if (f.offset.get() == null) continue;
        const value = b.runtime.get(x.at, f.name.slice()) catch continue;
        switch (value.get() orelse continue) {
            .flag, .integer, .number => b.runtime.set(y.at, f.name.slice(), value) catch {},
            .object => if (std.mem.eql(u8, f.type.slice(), "UnityEngine.LayerMask")) copyMask(b, x.at, y.at, f.name.slice()) catch {},
            else => {},
        }
    }
}

fn destroy(m: Made) void {
    if (m.id != 0 and !Engine.stillIs(m.object, m.id)) return;
    _ = Engine.invoke("UnityEngine.Object:Destroy(UnityEngine.Object)", m.object, .{}) catch {};
}
