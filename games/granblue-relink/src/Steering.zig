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

const Steering = @This();

places: *const Places = undefined,
scene: W.Scene = .none,
hook: W.Hook = .none,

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
    given.hooks().add(LookAt, function, .from(placed), &hooked, .{ .direct = true }) catch |err| {
        given.log().write(.err, "can't hook the game's camera, so it can't be moved");
        given.log().write(.err, rt.explanation(given.runtime(), err));
        return;
    };
    s.hook = hooked.hook;
}

/// Once nothing calls it, so its field of view can go back.
pub fn stop(s: *Steering) void {
    if (s.hook.table != null) s.hook.drop();
    if (s.zoomed) |x| if (s.places.hasCamera(x.camera)) x.putBack();
    s.* = .{};
}

/// Leaves the game's own vectors alone, so it continues from where it would have been.
fn placed(link: *Relink.CameraLink, eye: ?*const Vec4f, target: ?*const Vec4f, up: ?*const Vec4f, roll: f32, cull: bool, keep: bool) callconv(.c) void {
    const call = hooked.original;
    const s = steering;
    if (link.camera) |camera| if (camera == s.places.cameraNow()) if (eye) |e| if (target) |t| if (up) |u| {
        const view: View = .{ .eye = e.*, .target = t.*, .up = u.*, .roll = roll };
        const lens: W.Camera = .{ .view = camera.view.cast(f64), .projection = camera.projection.cast(f64), .fov = s.fovOf(camera), .near = camera.near, .far = camera.far };
        const drawn = s.scene.drawnAs(s.places.camera.?, placeOf(view), lens) orelse {
            s.setFov(camera, null);
            return call(link, eye, target, up, roll, cull, keep);
        };
        s.setFov(camera, @floatCast(drawn.lens.fov));
        const moved = seen(view, drawn.place);
        return call(link, &moved.eye, &moved.target, &moved.up, moved.roll, cull, keep);
    };
    call(link, eye, target, up, roll, cull, keep);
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
fn seen(view: View, to: W.Transform) View {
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
    const same = seen(view, placeOf(view));
    try std.testing.expect(same.eye.approxEql(view.eye, 1e-6) and same.target.approxEql(view.target, 1e-5) and same.up.approxEql(view.up, 1e-5));
    const moved = seen(view, .{ .position = .init(10, 0, 0), .rotation = Quatd.fromAxisAngle(.init(0, 1, 0), std.math.pi) });
    try std.testing.expect(moved.eye.approxEql(.init(10, 0, 0, 1), 1e-6) and moved.target.approxEql(.init(10, 0, 4, 1), 1e-5));
}
