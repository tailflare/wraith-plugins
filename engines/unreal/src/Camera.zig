//! The game's camera, through a camera modifier of ours, which runs last.

const std = @import("std");
const log = @import("log.zig");
const Reflection = @import("Reflection.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const math = @import("wraith_math").Wraith.Math;
const U = @import("unreal").Unreal;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const io = @import("io.zig").io;
const Vec3d = math.Vec3d;
const Quatd = math.Quatd;
const Mat4d = math.Mat4d;

/// Unreal's near plane, and a far one, as its projection has none.
const near = 10;

const far = 1_000_000;

var api: W.Api = .none;
var scene: W.Scene = .none;
var ue: *const Reflection = undefined;
var map: Skry.Owned = .none;

/// The camera's entity and its push, while there's one.
var entity: ?W.EntityId = null;

var active: Skry.Owned = .none;

/// `CameraModifier` and its `BlueprintModifyCamera`, 0 if this Unreal hasn't them.
var modifier_class: usize = 0;

var modify: usize = 0;

/// The camera manager ours is in, and ours. Game thread only.
var manager: usize = 0;

var modifier: usize = 0;

/// What the game had the camera as last, under `lock`.
var seen: ?W.DrawnCamera = null;

var lock: std.Io.Mutex = .init;

/// One of ours, as a number could be the game's.
fn handle() W.GameHandle {
    return .of(.{ .pointer = @ptrCast(&entity) });
}

pub fn start(given: W.Api, reflection: *const Reflection) void {
    api = given;
    scene = given.scene();
    ue = reflection;
    var found: [1]usize = undefined;
    ue.findIn("/Script/Engine", &.{"CameraModifier"}, &found);
    modifier_class = found[0];
    modify = if (modifier_class != 0) ue.functionNamed(modifier_class, "BlueprintModifyCamera") orelse 0 else 0;
    if (modify == 0) return log.write(.err, "Unreal's CameraModifier isn't there, so its camera can't be seen or moved", .{});
    if (offsets() == null or U.GameplayStatics.GetPlayerCameraManager_find() == null or U.PlayerCameraManager.AddNewCameraModifier_find() == null)
        return log.write(.err, "Unreal's camera can't be seen or moved, as what it needs isn't there", .{});
    map = scene.components(W.Camera).map(.from(readCamera), .from(writeCamera), .none);
    const e = scene.addEntity(handle());
    scene.components(W.Name).add(e, .{}) catch {};
    scene.components(W.Camera).add(e, .{ .held = .onTop }) catch {};
    scene.components(W.Transform).add(e, .{ .held = .onTop }) catch {};
    active = scene.pushActiveCamera(e);
    entity = e;
}

/// Before the loop stops, as ours is taken out on the game thread.
pub fn stop() void {
    if (modifier != 0) {
        var nothing: u8 = 0;
        api.tasks().within(W.Update, .after, .init(&nothing, leave)) catch |err|
            log.write(.debug, "Our camera modifier's left in the game, doing nothing, as {t}", .{err});
    }
    if (active.table != null) active.drop();
    active = .none;
    if (map.table != null) map.drop();
    map = .none;
    if (entity != null) scene.removeEntity(handle());
    entity = null;
    modifier_class = 0;
    modify = 0;
    manager = 0;
    modifier = 0;
    lock.lockUncancelable(io);
    seen = null;
    lock.unlock(io);
}

fn leave(_: *u8) void {
    if (ue.objects.isObjectPlain(manager) and ue.objects.isObjectPlain(modifier))
        _ = U.PlayerCameraManager.RemoveCameraModifier(@ptrFromInt(manager), @ptrFromInt(modifier)).get() catch {};
    modifier = 0;
}

pub fn isCamera(e: W.EntityId) bool {
    return entity != null and e == entity.?;
}

/// Puts ours in a new camera manager. Game thread, after a look.
pub fn step(world: usize) void {
    if (entity == null or world == 0) return;
    const got = U.GameplayStatics.GetPlayerCameraManager(@ptrFromInt(world), 0).get() catch return;
    const now = got orelse return;
    // One that wouldn't take ours isn't asked again
    if (@intFromPtr(now) == manager and (modifier == 0 or ue.objects.isObjectPlain(modifier))) return;
    const added = U.PlayerCameraManager.AddNewCameraModifier(now, @ptrFromInt(modifier_class)).get() catch null;
    manager = @intFromPtr(now);
    modifier = if (added) |x| @intFromPtr(x) else 0;
    if (modifier == 0) log.write(.warn, "The camera manager wouldn't take a camera modifier, so its camera can't be seen or moved", .{});
}

/// Whether it's our modifier's `BlueprintModifyCamera`.
pub fn isModifier(object: usize, function: usize) bool {
    return function == modify and object == modifier and object != 0;
}

/// From `ProcessEvent`'s hook, after the call. Game thread only.
pub fn called(object: usize, function: usize, params: ?*anyopaque) void {
    if (function != modify or object != modifier or object == 0) return;
    const at = @intFromPtr(params orelse return);
    const o = offsets() orelse return;
    const rotator = vector(at + o.view_rotation);
    const game: W.Transform = .{ .position = vector(at + o.view_location), .rotation = quatOf(rotator) };
    const shape = shapeOf(constrainedView());
    const lens = lensOf(game, std.math.degreesToRadians(@as(f64, @as(*align(1) const f32, @ptrFromInt(at + o.fov)).*)), shape);
    // As it's drawn, as other engines' cameras are read
    const drawn = scene.drawnAs(entity.?, game, lens) orelse W.DrawnCamera{ .place = game, .lens = lens };
    lock.lockUncancelable(io);
    seen = .{ .place = drawn.place, .lens = lensOf(drawn.place, horizontal(drawn.lens.fov, shape.aspect), shape) };
    lock.unlock(io);
    putVector(at + o.new_view_location, drawn.place.position);
    putVector(at + o.new_view_rotation, rotatorOf(drawn.place.rotation));
    @as(*align(1) f32, @ptrFromInt(at + o.new_fov)).* = @floatCast(std.math.radiansToDegrees(horizontal(drawn.lens.fov, shape.aspect)));
}

const Offsets = struct { view_location: usize, view_rotation: usize, fov: usize, new_view_location: usize, new_view_rotation: usize, new_fov: usize };

fn offsets() ?Offsets {
    return .{
        .view_location = declared(U.Camera.viewLocation_find) orelse return null,
        .view_rotation = declared(U.Camera.viewRotation_find) orelse return null,
        .fov = declared(U.Camera.fov_find) orelse return null,
        .new_view_location = declared(U.Camera.newViewLocation_find) orelse return null,
        .new_view_rotation = declared(U.Camera.newViewRotation_find) orelse return null,
        .new_fov = declared(U.Camera.newFov_find) orelse return null,
    };
}

fn declared(find: anytype) ?usize {
    const o = find() orelse return null;
    return if (o.* == 0) null else o.*;
}

/// Width over height, from the viewport, or 16:9 if it can't be read.
fn aspectNow() f64 {
    const size = U.WidgetLayoutLibrary.GetViewportSize(@ptrFromInt(modifier)).get() catch return 16.0 / 9.0;
    return if (size.x > 0 and size.y > 0) size.x / size.y else 16.0 / 9.0;
}

/// The aspect the view's constrained to. Game thread only.
fn constrainedView() ?f64 {
    if (manager == 0) return null;
    const target = declared(U.Camera.viewTarget_find) orelse return null;
    const view = declared(U.Camera.targetView_find) orelse return null;
    return constrainedAt(manager + target + view, U.Camera.viewAspect_find, U.Camera.viewConstrained_find);
}

/// The aspect at `at`, if its bool says it's constrained to it.
pub fn constrainedAt(at: usize, aspect_find: anytype, bit_find: anytype) ?f64 {
    const bit = (bit_find() orelse return null).*;
    if (bit.mask == 0) return null;
    const flags = ue.mem.read(u8, at + bit.offset) orelse return null;
    if (flags & bit.mask == 0) return null;
    const aspect = ue.mem.read(f32, at + (declared(aspect_find) orelse return null)) orelse return null;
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

/// A vector or rotator in params, in floats before UE5.
fn vector(at: usize) Vec3d {
    if (ue.layout.doubles) return @as(*align(1) const Vec3d, @ptrFromInt(at)).*;
    return @as(*align(1) const math.Vec3f, @ptrFromInt(at)).*.cast(f64);
}

fn putVector(at: usize, v: Vec3d) void {
    if (ue.layout.doubles) @as(*align(1) Vec3d, @ptrFromInt(at)).* = v else @as(*align(1) math.Vec3f, @ptrFromInt(at)).* = v.cast(f32);
}

fn readCamera(e: W.EntityId, into: *W.Camera) bool {
    if (!isCamera(e)) return Scene.readLens(e, into);
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const now = seen orelse return false;
    into.* = now.lens;
    return true;
}

/// The game camera's is put on in `called`, as the camera manager has it.
fn writeCamera(e: W.EntityId, to: W.Camera) !void {
    if (!isCamera(e)) return Scene.writeLens(e, to);
}

/// Scene's `Transform` for the camera.
pub fn readPlace(into: *W.Transform) bool {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    into.* = (seen orelse return false).place;
    return true;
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
