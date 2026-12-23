//! Puts edits to the camera the game's drawn from on as the game places it, or shows another in its place.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Relink = @import("granbluerelink").GranblueRelink;
const math = @import("wraith_math").Wraith.Math;
const Places = @import("Places.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const Vec3f = math.Vec3f;
const Vec4f = math.Vec4f;
const Quatd = math.Quatd;

const io = @import("io.zig").io;

const Steering = @This();

places: *const Places = undefined,
scene: W.Scene = .none,
hook: W.Hook = .none,
writing: W.ProvidedPhase = .none,
spots: W.ComponentMap(W.Transform) = .none,
lenses: W.ComponentMap(W.Camera) = .none,

/// What the game's placing the camera as, with edits on during `WriteCamera`. Null in between. Under `lock`.
placing: ?W.DrawnCamera = null,

lock: std.Io.Mutex = .init,

/// The camera whose field of view we changed. Only used by the hook's caller.
zoomed: ?Zoomed = null,

const Zoomed = struct {
    camera: *Relink.RenderCamera,
    was: f32,
    now: f32,

    /// The game's again, unless it's given it another since.
    fn putBack(x: Zoomed) void {
        if (x.camera.fov == x.now) zoom(x.camera, x.was);
    }
};

/// There before the detour's first call.
var steering: *Steering = undefined;

const LookAt = @typeInfo(Relink.lookAt_fn).pointer.child;
var hooked: W.Detour(LookAt) = undefined;

/// Without what places it, nothing moves it. Why is in the log.
pub fn start(s: *Steering, given: W.Api, places: *const Places) void {
    if (places.camera == null) return;
    const function = Relink.lookAt_find() orelse return;
    s.places = places;
    s.scene = given.scene();
    steering = s;
    s.writing = given.phases().provide(Relink.WriteCamera);
    s.spots = s.scene.components(W.Transform).map(.init(s, readPlace));
    s.lenses = s.scene.components(W.Camera).map(.init(s, readLens));
    s.follow() catch |err| given.log().write(.warn, rt.explanation(given.runtime(), err));
    given.hooks().add(LookAt, function, .from(placed), &hooked, .{ .direct = true }) catch |err| {
        given.log().write(.err, "can't hook the game's camera, so it can't be moved");
        given.log().write(.err, rt.explanation(given.runtime(), err));
        return;
    };
    s.hook = hooked.hook;
}

/// Has edits to it on while it's placed.
fn follow(s: *Steering) W.SceneError.Error!void {
    if (s.spots.table == null or s.lenses.table == null) return;
    try s.spots.apply(Relink.WriteCamera, .before, .init(s, writePlace));
    try s.spots.rollback(Relink.WriteCamera, .after, .init(s, writePlace));
    try s.lenses.apply(Relink.WriteCamera, .before, .init(s, writeLens));
    try s.lenses.rollback(Relink.WriteCamera, .after, .init(s, writeLens));
    const camera = s.places.camera.?;
    try s.spots.add(camera, .{ .held = .onTop });
    try s.lenses.add(camera, .{ .held = .onTop });
}

fn readPlace(s: *Steering, _: W.EntityId, into: *W.Transform) bool {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    if (s.placing) |x| into.* = x.place else into.* = Places.placeOfCamera(s.places.cameraNow() orelse return false) orelse return false;
    return true;
}

fn writePlace(s: *Steering, _: W.EntityId, to: W.Transform) W.SceneError.Error!void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    if (s.placing) |*x| x.place = to else return error.NotFound;
}

fn readLens(s: *Steering, _: W.EntityId, into: *W.Camera) bool {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    const x = s.placing orelse {
        into.* = lensOf(s.places.cameraNow() orelse return false);
        return true;
    };
    into.* = x.lens;
    into.view = math.Mat4d.transform(x.place.position, x.place.rotation, .one).inverse() orelse return false;
    return true;
}

fn writeLens(s: *Steering, _: W.EntityId, to: W.Camera) W.SceneError.Error!void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    if (s.placing) |*x| x.lens.fov = to.fov else return error.NotFound;
}

/// Once nothing calls it, so its field of view can go back.
pub fn stop(s: *Steering) void {
    if (s.spots.table != null) s.spots.drop();
    if (s.lenses.table != null) s.lenses.drop();
    if (s.hook.table != null) s.hook.drop();
    if (s.writing.table != null) s.writing.drop();
    if (s.zoomed) |x| if (s.places.hasCamera(x.camera)) x.putBack();
    s.* = .{};
}

/// Leaves the game's own vectors alone, so it continues from where it would have been.
fn placed(link: *Relink.CameraLink, eye: ?*const Vec4f, target: ?*const Vec4f, up: ?*const Vec4f, roll: f32, cull: bool, keep: bool) callconv(.c) void {
    const call = hooked.original;
    const s = steering;
    if (link.camera) |camera| if (camera == s.places.cameraNow()) if (eye) |e| if (target) |t| if (up) |u| {
        const view: View = .{ .eye = e.*, .target = t.*, .up = u.*, .roll = roll };
        var lens = lensOf(camera);
        lens.fov = s.fovOf(camera);
        const drawn = s.write(.{ .place = placeOf(view), .lens = lens });
        s.setFov(camera, if (drawn.lens.fov == lens.fov) null else @floatCast(drawn.lens.fov));
        if (std.meta.eql(drawn.place, placeOf(view))) return call(link, eye, target, up, roll, cull, keep);
        const moved = movedTo(view, drawn.place);
        return call(link, &moved.eye, &moved.target, &moved.up, moved.roll, cull, keep);
    };
    call(link, eye, target, up, roll, cull, keep);
}

/// `now` with the edits on, or the camera that's shown in its place. On the hook's caller.
fn write(s: *Steering, now: W.DrawnCamera) W.DrawnCamera {
    s.place(now);
    // Once its edits are off, it's read from the game
    defer s.place(null);
    s.writing.begin();
    defer s.writing.end();
    const camera = s.places.camera.?;
    const from = s.scene.drawnFrom(camera);
    if (from != camera) return .{ .place = s.scene.components(W.Transform).raw(from) orelse now.place, .lens = s.scene.components(W.Camera).raw(from) orelse now.lens };
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    return s.placing.?;
}

fn place(s: *Steering, now: ?W.DrawnCamera) void {
    s.lock.lockUncancelable(io);
    defer s.lock.unlock(io);
    s.placing = now;
}

fn lensOf(camera: *const Relink.RenderCamera) W.Camera {
    return .{ .view = camera.view.cast(f64), .projection = camera.projection.cast(f64), .fov = camera.fov, .near = camera.near, .far = camera.far };
}

/// The game's own, not the one we gave it.
fn fovOf(s: *const Steering, camera: *Relink.RenderCamera) f32 {
    if (s.zoomed) |x| if (x.camera == camera and camera.fov == x.now) return x.was;
    return camera.fov;
}

fn setFov(s: *Steering, camera: *Relink.RenderCamera, to: ?f32) void {
    if (s.zoomed) |x| if (x.camera != camera or to == null) {
        if (s.places.hasCamera(x.camera)) x.putBack();
        s.zoomed = null;
    };
    const fov = to orelse return;
    const was = s.fovOf(camera);
    if (camera.fov != fov) zoom(camera, fov);
    s.zoomed = .{ .camera = camera, .was = was, .now = fov };
}

fn zoom(camera: *Relink.RenderCamera, fov: f32) void {
    camera.fov = fov;
    camera.projectionDirty = true;
}

/// What the game places it with, each aligned to 16 bytes.
const View = struct {
    eye: Vec4f align(16),
    target: Vec4f align(16),
    up: Vec4f align(16),

    /// Tipped by this too, in radians.
    roll: f32,
};

/// Where `view` puts the camera, as its `Transform` has it. Unturned, it looks down -Z.
fn placeOf(view: View) W.Transform {
    const eye = view.eye.xyz().cast(f64);
    const back = eye.sub(view.target.xyz().cast(f64)).normalize();
    const right = view.up.xyz().cast(f64).cross(back).normalize();
    const turn = Quatd.fromAxes(right, back.cross(right), back);
    return .{ .position = eye, .rotation = Quatd.fromAxisAngle(.init(0, 0, 1), view.roll).mul(turn).normalize() };
}

/// `view` with the camera at `to`, at the game's distance, as it may depend on that.
fn movedTo(view: View, to: W.Transform) View {
    const ahead = view.target.xyz().sub(view.eye.xyz()).cast(f64);
    const away = to.rotation.rotate(.init(0, 0, -1)).scale(@max(ahead.length(), 0.01));
    return .{
        .eye = to.position.withW(view.eye.w).cast(f32),
        .target = to.position.add(away).withW(view.target.w).cast(f32),
        .up = to.rotation.rotate(.init(0, 1, 0)).withW(view.up.w).cast(f32),
        .roll = 0,
    };
}

test "where the game puts its camera comes back as it was" {
    const view: View = .{ .eye = .init(1, 2, 3, 1), .target = .init(1, 2, -1, 1), .up = .init(0, 1, 0, 0), .roll = 0 };
    const same = movedTo(view, placeOf(view));
    try std.testing.expect(same.eye.approxEql(view.eye, 1e-6) and same.target.approxEql(view.target, 1e-5) and same.up.approxEql(view.up, 1e-5));
    const moved = movedTo(view, .{ .position = .init(10, 0, 0), .rotation = Quatd.fromAxisAngle(.init(0, 1, 0), std.math.pi) });
    try std.testing.expect(moved.eye.approxEql(.init(10, 0, 0, 1), 1e-6) and moved.target.approxEql(.init(10, 0, 4, 1), 1e-5));
}
