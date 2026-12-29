//! The camera. Edits go in the game's own once it's done with it, so what's culled follows, and are out before its next update.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const math = @import("wraith_math").Wraith.Math;
const N = @import("ntsplugin").NtsPlugin;
const B = @import("ntsplugin").BandaiNts;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Mat4f = math.Mat4f;
const Vec3f = math.Vec3f;
const io = sdk.io;

const SetCamera = fn (*anyopaque, *Mat4f, *Mat4f) callconv(skry.thiscall) void;
const Shake = fn (*anyopaque) callconv(skry.thiscall) void;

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

    /// Where the game's camera is, with the picture's shape and depth from `l`.
    fn of(l: Lens, shot: Shot) Lens {
        var x: Lens = .{ .view = .lookAt(shot.eye, shot.target, shot.up, .left), .projection = l.projection };
        x.setFov(shot.fov);
        return x;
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

/// What the game makes its matrices from.
const Shot = struct {
    eye: Vec3f,
    target: Vec3f,
    up: Vec3f,
    fov: f32,

    fn from(camera: *const N.GameCamera) Shot {
        return .{ .eye = camera.eye, .target = camera.target, .up = camera.up, .fov = camera.fov };
    }

    fn put(s: Shot, camera: *N.GameCamera) void {
        camera.eye = s.eye;
        camera.target = s.target;
        camera.up = s.up;
        camera.fov = s.fov;
        camera.stale = true;
    }

    /// As `lens` has it, looking as far ahead as `s` does.
    fn seen(s: Shot, lens: Lens) ?Shot {
        const world = lens.view.cast(f64).inverse() orelse return null;
        const eye = world.getTranslation();
        const m = world.m;
        const ahead = s.target.sub(s.eye).cast(f64).length();
        return .{
            .eye = eye.cast(f32),
            .target = eye.add(math.Vec3d.init(m[8], m[9], m[10]).scale(ahead)).cast(f32),
            .up = .init(@floatCast(m[4]), @floatCast(m[5]), @floatCast(m[6])),
            .fov = @floatCast(lens.fov()),
        };
    }
};

/// The game's camera as it was, while edits are in it.
const Edited = struct {
    handle: N.CameraHandle,
    was: Shot,
};

// Hooks run with no context, so there's one

var shake: W.Detour(Shake) = .{ .hook = .none, .original = undefined };
var set_camera: W.Detour(SetCamera) = .{ .hook = .none, .original = undefined };
var scene: W.Scene = .none;
var writing: W.ProvidedPhase = .none;
var reading: W.ProvidedPhase = .none;

/// The one that's drawn, whichever that is.
var entity: W.EntityId = undefined;

/// The one being edited, by the thread that is. Under `lock`.
var setting: ?struct { lens: Lens, thread: std.Thread.Id } = null;

/// Only touched while the game's tasks run or between them, never both.
var edited: ?Edited = null;

/// As it was last set, edits and all. Under `lock`.
var drawn: ?Lens = null;

var lock: std.Io.Mutex = .init;

var reads: Skry.Owned = .none;
var active: Skry.Owned = .none;
var names: W.ComponentMap(W.Name) = .none;
var places: W.ComponentMap(W.Transform) = .none;
var lenses: W.ComponentMap(W.Camera) = .none;

pub fn Camera(comptime tag: B) type {
    return struct {
        pub fn start(given: W.Api) void {
            begin(given, N.RendererCalls_table(tag), N.CameraShake_table(tag), shaken);
        }

        pub const stop = end;

        fn shaken(task: *anyopaque) callconv(skry.thiscall) void {
            shake.original(task);
            const handle = if (tag == .Zestiria) N.worldCamera_find() else if (N.cameras_find(tag)) |all| if (all.*) |x| &x.world else null else null;
            if (handle) |x| edit(x.*);
        }
    };
}

fn begin(given: W.Api, table: ?*const N.RendererCalls.VTable, shakes: ?*const N.CameraShake.VTable, comptime shaken: *const Shake) void {
    scene = given.scene();
    scene.components(W.World).give(W.game_entity, .{ .up = .y, .forward = .z, .leftHanded = true, .unitsPerMetre = 100 }) catch {};
    if (!sdk.hooks.add(SetCamera, if (table) |t| @ptrCast(t.setCamera) else null, set, &set_camera, "the camera can't be seen or moved", .{ .enabled = false })) return;
    _ = sdk.hooks.add(Shake, if (shakes) |t| @ptrCast(t.update) else null, shaken, &shake, "the camera can't be moved", .{ .enabled = false });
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
    if (shake.hook.table != null) shake.hook.setEnabled(true);
}

fn follow() W.SceneError.Error!void {
    if (places.table == null or lenses.table == null) return error.Failed;
    try places.apply(N.WriteCamera, .before, .from(writePlace));
    try lenses.apply(N.WriteCamera, .before, .from(writeLens));
    try places.add(entity, .{ .held = .onTop });
    try lenses.add(entity, .{ .held = .onTop });
}

fn end() void {
    sdk.drop(&shake.hook);
    giveBack();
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

fn set(renderer: *anyopaque, view: *Mat4f, projection: *Mat4f) callconv(skry.thiscall) void {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        drawn = .{ .view = view.*, .projection = projection.* };
    }
    reading.begin();
    reading.end();
    set_camera.original(renderer, view, projection);
}

/// Puts edits in the game's camera, on whichever of its threads shook it.
fn edit(handle: N.CameraHandle) void {
    const camera = cameraOf(handle) orelse return;
    const was: Shot = .from(camera);
    // What it's drawn with is only known once it has been
    const before = (now() orelse return).of(was);
    const after = write(before);
    if (std.meta.eql(before, after)) return;
    edited = .{ .handle = handle, .was = was };
    (was.seen(after) orelse return).put(camera);
}

/// Puts the game's camera back as it was. Before its tasks run.
pub fn giveBack() void {
    const x = edited orelse return;
    edited = null;
    x.was.put(cameraOf(x.handle) orelse return);
}

/// Null once it's gone, or if it isn't a perspective one.
fn cameraOf(handle: N.CameraHandle) ?*N.GameCamera {
    const current = handle.current orelse return null;
    const camera = handle.camera orelse return null;
    return if (current.* == handle.id and camera.kind == 1) camera else null;
}

/// `lens` with edits on it, or another's in its place.
fn write(lens: Lens) Lens {
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        setting = .{ .lens = lens, .thread = std.Thread.getCurrentId() };
    }
    writing.begin();
    const from = scene.drawnFrom(entity);
    const place = if (from == entity) null else scene.components(W.Transform).raw(from);
    const shown = if (from == entity) null else scene.components(W.Camera).raw(from);
    writing.end();
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    var x = setting.?.lens;
    setting = null;
    if (place) |to| x.put(to);
    if (shown) |to| x.setFov(to.fov);
    return x;
}

/// As it's being edited, on the thread that is, and as it was last drawn anywhere else.
fn now() ?Lens {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return if (editing()) |lens| lens.* else drawn;
}

/// Holds `lock`.
fn editing() ?*Lens {
    if (setting) |*x| if (x.thread == std.Thread.getCurrentId()) return &x.lens;
    return null;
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
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    (editing() orelse return error.NotFound).put(to);
}

fn readLens(_: W.EntityId, into: *W.Camera) bool {
    const x = now() orelse return false;
    into.* = .{ .view = x.view.cast(f64), .projection = x.projection.cast(f64), .fov = x.fov(), .near = x.near(), .far = x.far() };
    return true;
}

fn writeLens(_: W.EntityId, to: W.Camera) W.SceneError.Error!void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    (editing() orelse return error.NotFound).setFov(to.fov);
}

const tests = struct {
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

    test Shot {
        const testing = std.testing;
        const lens: Lens = .{ .view = .identity, .projection = .perspective(0.8, 16.0 / 9.0, 10, 100000, .left) };
        const shot: Shot = .{ .eye = .init(10, 200, -300), .target = .init(0, 100, 0), .up = .unit_y, .fov = 0.7 };
        const seen = lens.of(shot);
        const back = shot.seen(seen).?;
        try testing.expect(back.eye.approxEql(shot.eye, 0.01));
        try testing.expect(back.target.approxEql(shot.target, 0.01));
        try testing.expectApproxEqAbs(0.7, back.fov, 1e-5);
        // Its up needn't be square to where it looks, and makes the same view
        try testing.expect(lens.of(back).view.approxEql(seen.view, 0.01));

        var turned = seen;
        turned.put(.{ .position = .init(1, 2, 3), .rotation = .identity, .scale = .one });
        const there = shot.seen(turned).?;
        try testing.expect(there.eye.approxEql(.init(1, 2, 3), 0.001));
        try testing.expect(there.target.approxEql(.init(1, 2, 3 + shot.target.sub(shot.eye).length()), 0.01));
    }
};

test {
    _ = tests;
}
