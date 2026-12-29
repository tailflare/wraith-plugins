//! Makes the cameras `AddedCameras` lists, each a GameObject with a copied Camera, off till shown.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Camera = @import("Camera.zig");
const Engine = @import("Engine.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const U = @import("unityplugin").UnityPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const V = W.ManagedValue.Value;
const gpa = sdk.allocator;

/// Each render pipeline's camera data, which a copy takes too.
const pipelines = [_][]const u8{
    "UnityEngine.Rendering.Universal.UniversalAdditionalCameraData",
    "UnityEngine.Rendering.HighDefinition.HDAdditionalCameraData",
};

var api: W.Api = .none;
var scene: W.Scene = .none;
var applied: Skry.Owned = .none;
var map: Skry.Owned = .none;

/// Their GameObjects, by key. The main thread's.
var made: std.array_hash_map.Auto(u32, Engine.Object) = .empty;

/// Some had no camera to copy. The main thread's.
var is_waiting: bool = false;

/// After Scene's started.
pub fn start(given: W.Api) void {
    if (!Scene.following()) return;
    if (U.Behaviour.set_enabled_find() == null or U.Component.get_transform_find() == null)
        return sdk.log.write(.info, "This Unity can't turn a camera off or place it, so none can be added", .{});
    api = given;
    scene = given.scene();
    map = scene.components(W.AddedCamera).map(.from(read)).asOwned();
    applied = scene.components(W.AddedCameras).apply(.from(apply));
}

/// Before Scene stops. What's made is destroyed as nothing's asked for.
pub fn stop() void {
    sdk.drop(&applied);
    sdk.drop(&map);
    made.deinit(gpa);
    made = .empty;
    is_waiting = false;
    scene = .none;
}

fn read(entity: W.EntityId, into: *W.AddedCamera) bool {
    if (!Scene.isMain()) return false;
    const id = Scene.numberOf(entity) orelse return false;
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
    var asked: Asked = .{ .now = now };
    api.tasks().within(W.Update, .after, .init(&asked, Asked.run)) catch |err| return failed(sdk.log.explain(err));
    if (!asked.is_done) return failed("the update isn't on Unity's main thread");
}

const Asked = struct {
    now: []const W.NewCamera,
    is_done: bool = false,

    fn run(x: *Asked) void {
        if (!Scene.isMain()) return;
        change(x.now);
        x.is_done = true;
    }
};

fn change(now: []const W.NewCamera) void {
    var i = made.count();
    while (i > 0) {
        i -= 1;
        for (now) |w| {
            if (w.key == made.keys()[i]) break;
        } else {
            if (made.values()[i].isThere()) destroy(made.values()[i].handle);
            made.swapRemoveAt(i);
        }
    }
    for (now) |w| if (!made.contains(w.key)) make(w);
}

/// Makes those that had no camera to copy yet, like as the scene's first read. Main thread.
pub fn again() void {
    if (!is_waiting) return;
    is_waiting = false;
    const v = scene.view();
    if (v.table == null) return;
    defer v.drop();
    if (scene.components(W.AddedCameras).read(v, W.game_entity)) |x| change(x.cameras.slice());
}

fn failed(why: []const u8) W.SceneError.Error {
    sdk.log.write(.warn, "Cameras can't be added or removed: {s}", .{why});
    return error.Failed;
}

fn make(w: W.NewCamera) void {
    const b = Engine.current() orelse return;
    const like = (if (w.like.get()) |e| (if (Scene.liveCamera(e)) |c| c.camera else null) else null) orelse Camera.activeHandle() orelse {
        is_waiting = true;
        return;
    };
    const object = Handle.from(Engine.call("UnityEngine.GameObject:.ctor(System.String)", .{V{ .text = w.name }}) catch return);
    if (object == .none) return;
    const camera = addComponent(b, object, "UnityEngine.Camera");
    if (camera == .none) return destroy(object);
    copy(b, like, object, camera);
    Camera.resetProjection(camera.as(U.Camera));
    placeAs(Scene.entityOfCamera(like.id()), object, camera);
    // Whatever the other drew to, it's the screen's
    if (U.Camera.set_targetTexture_find()) |set| set(camera.as(U.Camera), null);
    // Off till it's shown
    camera.as(U.Behaviour).set_enabled(false);
    _ = object.invoke("UnityEngine.Object:DontDestroyOnLoad(UnityEngine.Object)", .{}) catch {};
    const x: Engine.Object = .of(object);
    made.put(gpa, w.key, x) catch return sdk.log.write(.warn, "Out of memory for an added camera", .{});
    const e = scene.addEntity(.of(.{ .number = x.id }));
    scene.components(W.AddedCamera).add(e, .{}) catch {};
}

pub fn addComponent(b: *const Engine.Bindings, object: Handle, class: []const u8) Handle {
    const t = b.runtime.typeObject(class) catch return .none;
    return Handle.from(object.invoke("UnityEngine.GameObject:AddComponent(System.Type)", .{V{ .object = t }}) catch return .none);
}

/// Its settings and place, then its pipeline's camera data.
pub fn copy(b: *const Engine.Bindings, from: Handle, object: Handle, camera: Handle) void {
    const other = from.pin();
    defer other.release();
    if (other.at == 0) return;
    _ = camera.invoke("UnityEngine.Camera:CopyFrom(UnityEngine.Camera)", .{V{ .object = other.at }}) catch {};
    for (pipelines) |class| {
        const t = b.runtime.typeObject(class) catch continue;
        const data = Handle.from(from.invoke("UnityEngine.Component:GetComponent(System.Type)", .{V{ .object = t }}) catch continue);
        if (data == .none) continue;
        const to = addComponent(b, object, class);
        if (to != .none) copyValues(b, class, data, to);
    }
    copyLayer(b, from, object, camera) catch |err| sdk.log.write(.info, "An added camera has no post-processing, as {t}", .{err});
}

const layer_class = "UnityEngine.Rendering.PostProcessing.PostProcessLayer";

/// Post-Processing v2's, if `from` has one. It's set up as it's enabled, so off till it's filled.
fn copyLayer(b: *const Engine.Bindings, from: Handle, object: Handle, camera: Handle) !void {
    const t = b.runtime.typeObject(layer_class) catch return;
    const data = Handle.from(try from.invoke("UnityEngine.Component:GetComponent(System.Type)", .{V{ .object = t }}));
    if (data == .none) return;
    _ = try object.invoke("UnityEngine.GameObject:SetActive", .{V{ .flag = false }});
    defer _ = object.invoke("UnityEngine.GameObject:SetActive", .{V{ .flag = true }}) catch {};
    const to = addComponent(b, object, layer_class);
    if (to == .none) return error.NotFound;
    const x = data.pin();
    defer x.release();
    const y = to.pin();
    defer y.release();
    const own = Handle.from(try camera.invoke("UnityEngine.Component:get_transform", .{})).pin();
    defer own.release();
    if (x.at == 0 or y.at == 0 or own.at == 0) return error.NotFound;
    try b.runtime.set(y.at, "m_Resources", try b.runtime.get(x.at, "m_Resources"));
    try b.runtime.set(y.at, "volumeTrigger", .of(.{ .object = own.at }));
    try copyMask(b, x.at, y.at, "volumeLayer");
    // Not every version has them
    for ([_][]const u8{ "antialiasingMode", "stopNaNPropagation", "finalBlitToCameraTarget" }) |name|
        b.runtime.set(y.at, name, b.runtime.get(x.at, name) catch continue) catch {};
    smoothEdges(b, y.at) catch {};
    for (layer_settings) |s| {
        const theirs = objectIn(b, x.at, s[0]) orelse continue;
        defer theirs.drop();
        const ours = objectIn(b, y.at, s[0]) orelse continue;
        defer ours.drop();
        for (s[1]) |name| b.runtime.set(ours.address(), name, b.runtime.get(theirs.address(), name) catch continue) catch {};
    }
}

/// SMAA, as a game's own in a script isn't copied, and a copy's temporal one smears as it moves.
fn smoothEdges(b: *const Engine.Bindings, layer: usize) !void {
    const mode = (try b.runtime.get(layer, "antialiasingMode")).get() orelse return;
    if (mode == .integer and (mode.integer == none or mode.integer == temporal)) try b.runtime.set(layer, "antialiasingMode", .of(.{ .integer = smaa }));
}

const none = 0;
const smaa = 2;
const temporal = 3;

/// The layer's settings that are objects, and their fields a copy takes.
const layer_settings = [_]struct { []const u8, []const []const u8 }{
    .{ "fastApproximateAntialiasing", &.{ "fastMode", "keepAlpha" } },
    .{ "subpixelMorphologicalAntialiasing", &.{"quality"} },
    .{ "fog", &.{ "enabled", "excludeSkybox" } },
};

fn objectIn(b: *const Engine.Bindings, at: usize, name: []const u8) ?W.ManagedHold {
    const value = (b.runtime.get(at, name) catch return null).get() orelse return null;
    if (value != .object or value.object == 0) return null;
    return b.runtime.hold(value.object) catch null;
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
    const t = Handle.of(object.as(U.GameObject).get_transform());
    if (t == .none) return;
    if (U.Transform.set_position_find()) |f| f(t.as(U.Transform), place.position.cast(f32));
    if (U.Transform.set_rotation_find()) |f| f(t.as(U.Transform), place.rotation.cast(f32));
    if (U.Camera.set_fieldOfView_find()) |f| f(camera.as(U.Camera), @floatCast(std.math.radiansToDegrees(lens.fov)));
}

/// Its flags, numbers, enums and layers, as references like its camera are its own.
fn copyValues(b: *const Engine.Bindings, class: []const u8, from: Handle, to: Handle) void {
    const fields = b.runtime.fields(class) catch return;
    const x = from.pin();
    defer x.release();
    const y = to.pin();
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

fn destroy(object: Handle) void {
    _ = object.invoke("UnityEngine.Object:Destroy(UnityEngine.Object)", .{}) catch {};
}
