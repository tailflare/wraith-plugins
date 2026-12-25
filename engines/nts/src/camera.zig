//! The camera, as the game's about to draw from it. Edits only go in what's drawn, so the game's own stays as it is.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const math = @import("wraith_math").Wraith.Math;
const N = @import("ntsplugin").NtsPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Mat4f = math.Mat4f;
const io = sdk.io;

const SetCamera = fn (*anyopaque, *Mat4f, *Mat4f) callconv(skry.thiscall) void;

/// What the world's drawn from.
const Lens = struct {
    view: Mat4f,
    projection: Mat4f,

    fn place(l: Lens) ?W.Transform {
        const world = l.view.cast(f64).inverse() orelse return null;
        return .{ .position = world.getTranslation(), .rotation = world.rotation(), .scale = .one };
    }

    fn put(l: *Lens, at: W.Transform) void {
        const world: math.Mat4d = .transform(at.position, at.rotation.normalize(), .one);
        if (world.inverse()) |view| l.view = view.cast(f32);
    }

    fn fov(l: Lens) f64 {
        return 2 * std.math.atan(1 / @as(f64, l.projection.m[5]));
    }

    /// The picture keeps its shape.
    fn setFov(l: *Lens, to: f64) void {
        const by: f32 = @floatCast(1 / @tan(to / 2) / l.projection.m[5]);
        l.projection.m[0] *= by;
        l.projection.m[5] *= by;
    }

    fn near(l: Lens) f64 {
        return -@as(f64, l.projection.m[14]) / l.projection.m[10];
    }

    fn far(l: Lens) f64 {
        return @as(f64, l.projection.m[14]) / (1 - @as(f64, l.projection.m[10]));
    }
};

// Hooks run with no context, so there's one

var set_camera: W.Detour(SetCamera) = .{ .hook = .none, .original = undefined };
var scene: W.Scene = .none;
var writing: W.ProvidedPhase = .none;
var reading: W.ProvidedPhase = .none;

/// The one that's drawn, whichever that is.
var entity: W.EntityId = undefined;

/// The one being set. Main thread only.
var setting: ?*Lens = null;

/// As it was last set, edits and all. Under `lock`.
var drawn: ?Lens = null;

var lock: std.Io.Mutex = .init;

var reads: Skry.Owned = .none;
var active: Skry.Owned = .none;
var names: W.ComponentMap(W.Name) = .none;
var places: W.ComponentMap(W.Transform) = .none;
var lenses: W.ComponentMap(W.Camera) = .none;

pub fn start(given: W.Api) void {
    scene = given.scene();
    scene.components(W.World).give(W.game_entity, .{ .up = .y, .forward = .z, .leftHanded = true, .unitsPerMetre = 100 }) catch {};
    const table = N.RendererCalls_table();
    if (!sdk.hooks.add(SetCamera, if (table) |t| @ptrCast(t.setCamera) else null, set, &set_camera, "the camera can't be seen or moved", .{ .enabled = false })) return;
    writing = given.phases().provide(N.WriteCamera);
    reading = given.phases().provide(N.ReadScene);
    reads = scene.readIn(N.ReadScene, .on);
    entity = scene.addEntity(.of(.{ .text = .from("camera") }));
    names = scene.components(W.Name).map(.from(readName));
    names.add(entity, .{}) catch {};
    places = scene.components(W.Transform).map(.from(readPlace));
    lenses = scene.components(W.Camera).map(.from(readLens));
    follow() catch given.log().write(.err, "edits to the camera can't be put in the game");
    active = scene.pushActiveCamera(entity);
    set_camera.hook.setEnabled(true);
}

fn follow() W.SceneError.Error!void {
    if (places.table == null or lenses.table == null) return error.Failed;
    try places.apply(N.WriteCamera, .before, .from(writePlace));
    try lenses.apply(N.WriteCamera, .before, .from(writeLens));
    try places.add(entity, .{ .held = .onTop });
    try lenses.add(entity, .{ .held = .onTop });
}

pub fn stop() void {
    sdk.drop(&set_camera.hook);
    sdk.drop(&active);
    sdk.drop(&places);
    sdk.drop(&lenses);
    sdk.drop(&names);
    sdk.drop(&reads);
    sdk.drop(&reading);
    sdk.drop(&writing);
    drawn = null;
}

/// The game's own matrices are its camera's, so ours are given in their place.
fn set(renderer: *anyopaque, view: *Mat4f, projection: *Mat4f) callconv(skry.thiscall) void {
    // Berseria reads them with aligned loads
    var lens: Lens align(16) = .{ .view = view.*, .projection = projection.* };
    write(&lens);
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        drawn = lens;
    }
    reading.begin();
    reading.end();
    set_camera.original(renderer, &lens.view, &lens.projection);
}

/// Puts edits on it, or shows another in its place.
fn write(lens: *Lens) void {
    setting = lens;
    defer setting = null;
    writing.begin();
    defer writing.end();
    const from = scene.drawnFrom(entity);
    if (from == entity) return;
    if (scene.components(W.Transform).raw(from)) |to| lens.put(to);
    if (scene.components(W.Camera).raw(from)) |to| lens.setFov(to.fov);
}

fn now() ?Lens {
    if (setting) |x| return x.*;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return drawn;
}

fn readName(is: W.EntityId, into: *W.Name) bool {
    if (is != entity) return false;
    into.text = .from("Camera");
    return true;
}

fn readPlace(_: W.EntityId, into: *W.Transform) bool {
    into.* = (now() orelse return false).place() orelse return false;
    return true;
}

fn writePlace(_: W.EntityId, to: W.Transform) W.SceneError.Error!void {
    (setting orelse return error.NotFound).put(to);
}

fn readLens(_: W.EntityId, into: *W.Camera) bool {
    const x = now() orelse return false;
    into.* = .{ .view = x.view.cast(f64), .projection = x.projection.cast(f64), .fov = x.fov(), .near = x.near(), .far = x.far() };
    return true;
}

fn writeLens(_: W.EntityId, to: W.Camera) W.SceneError.Error!void {
    (setting orelse return error.NotFound).setFov(to.fov);
}

test Lens {
    const testing = std.testing;
    var x: Lens = .{
        .view = .lookAt(.init(10, 200, -300), .init(0, 100, 0), .unit_y, .left),
        .projection = .perspective(0.8, 16.0 / 9.0, 10, 100000, .left),
    };
    try testing.expectApproxEqAbs(0.8, x.fov(), 1e-5);
    try testing.expectApproxEqAbs(10, x.near(), 0.01);
    try testing.expectApproxEqRel(100000, x.far(), 0.05);
    const place = x.place().?;
    try testing.expect(place.position.approxEql(.init(10, 200, -300), 0.01));

    const shape = x.projection.m[5] / x.projection.m[0];
    x.setFov(1.2);
    try testing.expectApproxEqAbs(1.2, x.fov(), 1e-5);
    try testing.expectApproxEqAbs(shape, x.projection.m[5] / x.projection.m[0], 1e-4);

    const was = x.view;
    x.put(place);
    try testing.expect(x.view.approxEql(was, 0.01));
}
