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
const Vec3 = math.Vec3;
const Vec4 = math.Vec4;
const Quat = math.Quat;

const Steering = @This();

places: *const Places = undefined,
scene: W.Scene = .none,
transforms: W.Components(W.Transform) = .none,
cameras: W.Components(W.Camera) = .none,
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

var original: usize = 0;

/// Without what places it, nothing moves it. Why is in the log.
pub fn start(s: *Steering, given: W.Api, places: *const Places) void {
    if (places.camera == null) return;
    const function = Relink.lookAt_find() orelse return;
    s.places = places;
    s.scene = given.scene();
    s.transforms = s.scene.components(W.Transform);
    s.cameras = s.scene.components(W.Camera);
    steering = s;
    s.hook = given.hooks().add(@intFromPtr(function), @intFromPtr(&placed), .{ .original = &original, .direct = true }).get() catch |err| {
        given.log().write(.err, .from("can't hook the game's camera, so it can't be moved"));
        given.log().write(.err, .from(rt.explanation(given.runtime(), err)));
        return;
    };
}

/// Once nothing calls it, so its field of view can go back.
pub fn stop(s: *Steering) void {
    if (s.hook.table != null) s.hook.drop();
    if (s.zoomed) |x| if (s.places.hasCamera(x.camera)) x.putBack();
    s.* = .{};
}

/// Leaves the game's own vectors alone, so it continues from where it would have been.
fn placed(link: *Relink.CameraLink, eye: ?*const Vec4, target: ?*const Vec4, up: ?*const Vec4, roll: f32, cull: bool, keep: bool) callconv(.c) void {
    const call: Relink.lookAt_fn = @ptrFromInt(original);
    const s = steering;
    if (link.camera) |camera| if (camera == s.places.cameraNow()) if (eye) |e| if (target) |t| if (up) |u| {
        const game = s.places.camera.?;
        const view: View = .{ .eye = e.*, .target = t.*, .up = u.*, .roll = roll };
        const drawn = s.scene.drawnFrom(game);
        const lens: W.Camera = .{ .view = camera.view, .projection = camera.projection, .fov = s.fovOf(camera), .near = camera.near, .far = camera.far };
        const to: ?W.Transform, const fov: ?f32 = if (drawn == game)
            .{ s.transforms.edited(game, .from(placeOf(view))).get(), if (s.cameras.edited(game, .from(lens)).get()) |x| x.fov else null }
        else
            .{ s.transforms.edited(drawn, .none).get() orelse s.transforms.raw(drawn).get(), if (s.cameras.edited(drawn, .none).get() orelse s.cameras.raw(drawn).get()) |x| x.fov else null };
        s.setFov(camera, fov);
        if (to) |x| {
            const moved = seen(view, x);
            return call(link, &moved.eye, &moved.target, &moved.up, moved.roll, cull, keep);
        }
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
    eye: Vec4 align(16),
    target: Vec4 align(16),
    up: Vec4 align(16),

    /// Tipped by this too, in radians.
    roll: f32,
};

/// Where `view` puts the camera, as its `Transform` has it. Unturned, it looks down -Z.
fn placeOf(view: View) W.Transform {
    const back = view.eye.xyz().sub(view.target.xyz()).normalize();
    const right = view.up.xyz().cross(back).normalize();
    const turn = Quat.fromAxes(right, back.cross(right), back);
    return .{ .position = view.eye.xyz(), .rotation = Quat.fromAxisAngle(.init(0, 0, 1), view.roll).mul(turn).normalize() };
}

/// `view` with the camera at `to`, at the game's distance, as it may depend on that.
fn seen(view: View, to: W.Transform) View {
    const ahead = view.target.xyz().sub(view.eye.xyz());
    const away = to.rotation.rotate(.init(0, 0, -1)).scale(@max(ahead.length(), 0.01));
    return .{
        .eye = to.position.withW(view.eye.w),
        .target = to.position.add(away).withW(view.target.w),
        .up = to.rotation.rotate(.init(0, 1, 0)).withW(view.up.w),
        .roll = 0,
    };
}

test "where the game puts its camera comes back as it was" {
    const view: View = .{ .eye = .init(1, 2, 3, 1), .target = .init(1, 2, -1, 1), .up = .init(0, 1, 0, 0), .roll = 0 };
    const same = seen(view, placeOf(view));
    try std.testing.expect(same.eye.approxEql(view.eye, 1e-6) and same.target.approxEql(view.target, 1e-5) and same.up.approxEql(view.up, 1e-5));
    const moved = seen(view, .{ .position = .init(10, 0, 0), .rotation = Quat.fromAxisAngle(.init(0, 1, 0), std.math.pi) });
    try std.testing.expect(moved.eye.approxEql(.init(10, 0, 0, 1), 1e-6) and moved.target.approxEql(.init(10, 0, 4, 1), 1e-5));
}
