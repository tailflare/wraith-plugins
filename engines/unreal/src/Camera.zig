//! The game's camera, through a camera modifier of ours, which runs last.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Reflection = @import("Reflection.zig");
const Scene = @import("Scene.zig");
const CameraLens = @import("CameraLens.zig");
const PostProcess = @import("PostProcess.zig");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const io = sdk.io;
const Vec3d = math.Vec3d;
const Quatd = math.Quatd;
const Mat4d = math.Mat4d;

/// Unreal's near plane, and a far one, as its projection has none.
const near = 10;

const far = 1_000_000;

var api: W.Api = .none;
var scene: W.Scene = .none;
var ue: *const Reflection = undefined;
var map: W.ComponentMap(W.Camera) = .none;
var places: W.ComponentMap(W.Transform) = .none;
var writing: W.ProvidedPhase = .none;

/// Held for each round of `writing`.
var round: std.Io.Mutex = .init;

/// Works out what's drawn, once the camera's edits are on.
var follows: Skry.Owned = .none;

/// The camera's entity and its push, while there's one.
var entity: ?W.EntityId = null;

var active: Skry.Owned = .none;

/// `CameraModifier` and its `BlueprintModifyCamera`, 0 if this Unreal hasn't them.
var modifier_class: usize = 0;

var modify: usize = 0;

/// The camera manager ours is in, and ours. Game thread only.
var manager: ?*U.PlayerCameraManager = null;

var modifier: ?*U.Object = null;

/// What the game had the camera as last, with edits on during `WriteCamera`. Under `lock`.
var seen: ?Seen = null;

/// What's drawn, and the camera it's from. Game thread only.
var drawn: Seen = undefined;

var drawn_from: W.EntityId = undefined;

const Seen = struct {
    place: W.Transform,

    /// From top to bottom, in radians.
    fov: f64,

    shape: Shape,
    near: f64 = near,

    /// How wide its picture is, if it's without perspective.
    width: ?f64 = null,

    fn lens(x: Seen) W.Camera {
        var out = lensOf(x.place, horizontal(x.fov, x.shape.aspect), x.shape);
        out.near = x.near;
        out.projection = if (x.width) |w| Mat4d.orthographic(w, w / x.shape.aspect, x.near, far, .left) else Mat4d.perspective(out.fov, x.shape.aspect, x.near, far, .left);
        return out;
    }
};

var lock: std.Io.Mutex = .init;

/// One of ours, as a number could be the game's.
fn handle() W.GameHandle {
    return .of(.{ .pointer = @ptrCast(&entity) });
}

pub fn start(given: W.Api, reflection: *const Reflection) void {
    api = given;
    scene = given.scene();
    ue = reflection;
    modifier_class = ue.objectIn("/Script/Engine", "CameraModifier");
    modify = if (modifier_class != 0) ue.functionNamed(modifier_class, "BlueprintModifyCamera") orelse 0 else 0;
    if (modify == 0) return sdk.log.write(.err, "Unreal's CameraModifier isn't there, so its camera can't be seen or moved", .{});
    if (!canModify() or U.GameplayStatics.GetPlayerCameraManager_find() == null or U.PlayerCameraManager.AddNewCameraModifier_find() == null)
        return sdk.log.write(.err, "Unreal's camera can't be seen or moved, as what it needs isn't there", .{});
    map = scene.components(W.Camera).map(.from(readCamera));
    places = scene.components(W.Transform).map(.from(readPlace));
    if (map.table == null or places.table == null) return;
    writing = given.phases().provide(U.WriteCamera);
    follows = given.phases().before(U.WriteCamera, .from(placed));
    onWhileWritten(map, writeFov) catch |err| sdk.log.write(.warn, "The camera can't be zoomed: {s}", .{sdk.log.explain(err)});
    onWhileWritten(places, writePlace) catch |err| sdk.log.write(.warn, "The camera can't be moved: {s}", .{sdk.log.explain(err)});
    const e = scene.addEntity(handle());
    scene.components(W.Name).give(e, .{ .text = .from("Camera") }) catch {};
    map.add(e, .{ .held = .onTop }) catch {};
    places.add(e, .{ .held = .onTop }) catch {};
    active = scene.pushActiveCamera(e);
    entity = e;
    CameraLens.start(scene);
    PostProcess.start(given, reflection, modifier_class);
    addSettings(e);
}

/// Has `camera` show its lens and post-processing.
pub fn addSettings(camera: W.EntityId) void {
    CameraLens.add(camera);
    PostProcess.add(camera);
}

fn onWhileWritten(of: anytype, comptime write: anytype) W.SceneError.Error!void {
    try of.apply(U.WriteCamera, .before, .from(write));
    try of.rollback(U.WriteCamera, .after, .from(write));
}

/// Before the loop stops, as ours is taken out on the game thread.
pub fn stop() void {
    CameraLens.stop();
    PostProcess.stop(api);
    if (modifier != null) api.tasks().within(W.Update, .after, .from(leave)) catch |err|
        sdk.log.write(.debug, "Our camera modifier's left in the game, doing nothing, as {t}", .{err});
    sdk.drop(&active);
    sdk.drop(&follows);
    sdk.drop(&map);
    sdk.drop(&places);
    {
        // `ProcessEvent`'s hook is still in, and could be between its begin and end
        round.lockUncancelable(io);
        defer round.unlock(io);
        sdk.drop(&writing);
    }
    if (entity != null) scene.removeEntity(handle());
    entity = null;
    modifier_class = 0;
    modify = 0;
    manager = null;
    modifier = null;
    lock.lockUncancelable(io);
    seen = null;
    lock.unlock(io);
}

fn leave() void {
    if (manager) |x| if (isThere(x) and isThere(modifier)) {
        _ = x.RemoveCameraModifier(modifier).get() catch {};
    };
    modifier = null;
}

pub fn isCamera(e: W.EntityId) bool {
    return entity != null and e == entity.?;
}

/// Puts ours in a new camera manager. Game thread, after a look.
pub fn step(in: ?*U.World) void {
    const world = in orelse return;
    if (entity == null) return;
    const got = U.GameplayStatics.GetPlayerCameraManager(@ptrCast(world), 0).get() catch return;
    PostProcess.step(world);
    const now = got orelse return;
    // One that wouldn't take ours isn't asked again
    if (now == manager and (modifier == null or isThere(modifier))) return;
    manager = now;
    modifier = now.AddNewCameraModifier(@ptrFromInt(modifier_class)).get() catch null;
    if (modifier == null) sdk.log.write(.warn, "The camera manager wouldn't take a camera modifier, so its camera can't be seen or moved", .{});
}

fn isThere(object: ?*const anyopaque) bool {
    return ue.objects.isObjectPlain(@intFromPtr(object));
}

/// Whether it's our modifier's `BlueprintModifyCamera`.
pub fn isModifier(object: usize, function: usize) bool {
    return function == modify and object == @intFromPtr(modifier) and object != 0;
}

/// From `ProcessEvent`'s hook, after the call. Game thread only.
pub fn called(object: usize, function: usize, params: ?*anyopaque) void {
    if (object != @intFromPtr(modifier) or object == 0) return;
    if (function != modify) return PostProcess.called(function, params);
    const at: *U.Camera.ModifyCamera = @ptrCast(params orelse return);
    const rotator = vector(at.ViewRotation());
    const game: W.Transform = .{ .position = vector(at.ViewLocation()), .rotation = quatOf(rotator) };
    const shape = shapeOf(constrainedView());
    put(.{ .place = game, .fov = lensOf(game, std.math.degreesToRadians(@as(f64, at.FOV())), shape).fov, .shape = shape });
    drawn = seen.?;
    {
        round.lockUncancelable(io);
        defer round.unlock(io);
        if (writing.table == null) return;
        writing.begin();
        writing.end();
    }
    if (CameraLens.draw(viewNow())) |x| {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        seen.?.near = x.near;
        seen.?.width = x.width;
    }
    const place, const turn = .{ drawn.place.position, rotatorOf(drawn.place.rotation) };
    ue.setVector(3, at.NewViewLocation(), .{ place.x, place.y, place.z });
    ue.setVector(3, at.NewViewRotation(), .{ turn.x, turn.y, turn.z });
    at.NewFOV_set(@floatCast(std.math.radiansToDegrees(horizontal(drawn.fov, shape.aspect))));
}

fn placed() void {
    const camera = entity orelse return;
    drawn = seen orelse return;
    drawn_from = scene.drawnFrom(camera);
    // Another's shown in its place
    if (drawn_from != camera) {
        if (scene.components(W.Transform).raw(drawn_from)) |x| drawn.place = x;
        if (scene.components(W.Camera).raw(drawn_from)) |x| drawn.fov = x.fov;
    }
    CameraLens.prepare(drawn_from, viewNow());
    PostProcess.prepare(drawn_from, drawn.place.position);
}

/// What the game has now, with the near plane and width it was last drawn with.
fn put(now: Seen) void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    var to = now;
    if (seen) |was| {
        to.near = was.near;
        to.width = was.width;
    }
    seen = to;
}

fn canModify() bool {
    const M = U.Camera.ModifyCamera;
    return M.ViewLocation_place_find() != null and M.ViewRotation_place_find() != null and M.FOV_place_find() != null and
        M.NewViewLocation_place_find() != null and M.NewViewRotation_place_find() != null and M.NewFOV_place_find() != null;
}

/// Width over height, from the viewport, or 16:9 if it can't be read.
fn aspectNow() f64 {
    const size = U.WidgetLayoutLibrary.GetViewportSize(modifier).get() catch return 16.0 / 9.0;
    return if (size.x > 0 and size.y > 0) size.x / size.y else 16.0 / 9.0;
}

/// The view the camera manager is making. Game thread only.
pub fn viewNow() ?*U.MinimalViewInfo {
    const of = manager orelse return null;
    if (!isThere(of)) return null;
    if (U.PlayerCameraManager.ViewTarget_place_find() == null or U.TViewTarget.POV_place_find() == null) return null;
    return of.ViewTarget().POV();
}

/// The aspect the view's constrained to. Game thread only.
fn constrainedView() ?f64 {
    return constrainedOf(viewNow() orelse return null);
}

/// The aspect of `of`, a view or a `CameraComponent`, if it's constrained to it.
pub fn constrainedOf(of: anytype) ?f64 {
    const T = @typeInfo(@TypeOf(of)).pointer.child;
    if (T.bConstrainAspectRatio_place_find() == null or T.AspectRatio_place_find() == null or !of.bConstrainAspectRatio()) return null;
    const aspect = of.AspectRatio();
    return if (aspect > 0) aspect else null;
}

/// A camera's picture shape: the viewport's, or letterboxed.
const Shape = struct { aspect: f64, screen: Mat4d = .identity };

fn shapeOf(constrained: ?f64) Shape {
    return shapeIn(aspectNow(), constrained);
}

fn shapeIn(viewport: f64, constrained: ?f64) Shape {
    const aspect = constrained orelse return .{ .aspect = viewport };
    // Bars at the sides if the viewport's wider, else above and below
    const scale: Vec3d = if (viewport > aspect) .init(aspect / viewport, 1, 1) else .init(1, viewport / aspect, 1);
    return .{ .aspect = aspect, .screen = .scaling(scale) };
}

/// As Wraith has a camera, from Unreal's horizontal field of view.
fn lensOf(place: W.Transform, fov_x: f64, shape: Shape) W.Camera {
    const fov = 2 * std.math.atan(@tan(std.math.clamp(fov_x, 0.01, 3.1) / 2) / shape.aspect);
    return .{
        // Along its axes, not to a point ahead, which rounds far from the origin
        .view = Mat4d.lookTo(place.position, place.rotation.rotate(.init(1, 0, 0)), place.rotation.rotate(.init(0, 0, 1)), .left),
        .projection = Mat4d.perspective(fov, shape.aspect, near, far, .left),
        .fov = fov,
        .near = near,
        .far = far,
        .screen = shape.screen,
    };
}

/// A camera at `place` with Unreal's horizontal field of view.
pub fn lensAt(place: W.Transform, fov_x: f64, constrained: ?f64) W.Camera {
    return lensOf(place, fov_x, shapeOf(constrained));
}

/// Unreal's horizontal field of view for `lens`, in the viewport or constrained.
pub fn horizontalOf(lens: W.Camera, constrained: ?f64) f64 {
    return horizontal(lens.fov, shapeOf(constrained).aspect);
}

fn horizontal(fov_y: f64, aspect: f64) f64 {
    return 2 * std.math.atan(@tan(fov_y / 2) * aspect);
}

fn vector(at: *const U.Vector) Vec3d {
    const v = ue.vector(3, at);
    return .init(v[0], v[1], v[2]);
}

fn readCamera(e: W.EntityId, into: *W.Camera) bool {
    if (!isCamera(e)) return false;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const now = seen orelse return false;
    into.* = now.lens();
    return true;
}

fn writeFov(_: W.EntityId, to: W.Camera) W.SceneError.Error!void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (seen) |*x| x.fov = to.fov else return error.NotFound;
}

fn readPlace(e: W.EntityId, into: *W.Transform) bool {
    if (!isCamera(e)) return false;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    into.* = (seen orelse return false).place;
    return true;
}

fn writePlace(_: W.EntityId, to: W.Transform) W.SceneError.Error!void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (seen) |*x| x.place = to else return error.NotFound;
}

/// `FRotator`'s pitch, yaw and roll in degrees, as `FRotator::Quaternion` turns them.
fn quatOf(r: Vec3d) Quatd {
    const half = std.math.pi / 360.0;
    const sp, const cp = .{ @sin(r.x * half), @cos(r.x * half) };
    const sy, const cy = .{ @sin(r.y * half), @cos(r.y * half) };
    const sr, const cr = .{ @sin(r.z * half), @cos(r.z * half) };
    return .{
        .x = cr * sp * sy - sr * cp * cy,
        .y = -cr * sp * cy - sr * cp * sy,
        .z = cr * cp * sy - sr * sp * cy,
        .w = cr * cp * cy + sr * sp * sy,
    };
}

/// Back to pitch, yaw and roll, as `FQuat::Rotator` does.
fn rotatorOf(q: Quatd) Vec3d {
    const to_deg = 180.0 / std.math.pi;
    const singularity = q.z * q.x - q.w * q.y;
    const yaw = std.math.atan2(2 * (q.w * q.z + q.x * q.y), 1 - 2 * (q.y * q.y + q.z * q.z)) * to_deg;
    const threshold = 0.4999995;
    if (singularity < -threshold) return .init(-90, yaw, normalized(-yaw - 2 * std.math.atan2(q.x, q.w) * to_deg));
    if (singularity > threshold) return .init(90, yaw, normalized(yaw - 2 * std.math.atan2(q.x, q.w) * to_deg));
    const pitch = std.math.asin(2 * singularity) * to_deg;
    const roll = std.math.atan2(-2 * (q.w * q.x + q.y * q.z), 1 - 2 * (q.x * q.x + q.y * q.y)) * to_deg;
    return .init(pitch, yaw, roll);
}

fn normalized(angle: f64) f64 {
    const a = @mod(angle, 360);
    return if (a > 180) a - 360 else a;
}

const tests = struct {
    test "rotators turn as Unreal's do, and back" {
        // Yaw turns from +x, ahead, toward +y, right, and pitch looks up
        try std.testing.expect(quatOf(.init(0, 90, 0)).rotate(.init(1, 0, 0)).approxEql(.init(0, 1, 0), 1e-9));
        try std.testing.expect(quatOf(.init(30, 0, 0)).rotate(.init(1, 0, 0)).approxEql(.init(@cos(std.math.pi / 6.0), 0, 0.5), 1e-9));
        for ([_]Vec3d{ .init(20, -135, 10), .init(-45, 60, 0), .init(0, 179, -30) }) |r| try std.testing.expect(rotatorOf(quatOf(r)).approxEql(r, 1e-6));
    }

    test "a field of view goes to vertical and back" {
        const lens = lensOf(.{ .position = .init(0, 0, 0), .rotation = .identity }, 1.5, .{ .aspect = 16.0 / 9.0 });
        try std.testing.expectApproxEqAbs(1.5, horizontal(lens.fov, 16.0 / 9.0), 1e-9);
    }

    test "a constrained picture is letterboxed in the viewport" {
        const wide = shapeIn(21.0 / 9.0, 16.0 / 9.0);
        try std.testing.expectApproxEqAbs(16.0 / 21.0, wide.screen.transformPoint(.init(1, 1, 0)).x, 1e-9);
        try std.testing.expectApproxEqAbs(1, wide.screen.transformPoint(.init(1, 1, 0)).y, 1e-9);
        const tall = shapeIn(4.0 / 3.0, 16.0 / 9.0);
        try std.testing.expectApproxEqAbs(0.75, tall.screen.transformPoint(.init(1, 1, 0)).y, 1e-9);
        try std.testing.expectEqual(16.0 / 9.0, tall.aspect);
        try std.testing.expectEqual(1.5, shapeIn(1.5, null).aspect);
    }
};

test {
    _ = tests;
}
