//! How much the game's cameras see: a wider view as you play, and the right shape on screens that aren't 16:9.

const std = @import("std");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const Z = @import("zestiria").Zestiria;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const View = @This();

const Project = fn (*Z.Camera) callconv(skry.thiscall) void;

/// The shape the game makes all its cameras for.
const made_for = 16.0 / 9.0;

/// The widest a camera gets, in radians.
const widest = 2.6;

/// Runs with no context, so there's one.
var project: W.Detour(Project) = .{ .hook = .none, .original = undefined };

/// How many percent of its own a camera's field of view is.
var percent: u32 = 100;

changes: Skry.Owned = .none,

pub fn start(v: *View, given: W.Api) void {
    const settings = given.settings().of(Z.View);
    v.follow(settings.get());
    v.changes = settings.changed(.init(v, follow));
    const table = Z.CameraCalls_table() orelse {
        given.log().failed("can't find the game's cameras, so their field of view stays as it is");
        return;
    };
    given.hooks().add(Project, @ptrCast(table.project), .from(projected), &project, .{ .direct = true }) catch
        given.log().failed("can't hook the game's cameras, so their field of view stays as it is");
}

pub fn stop(v: *View) void {
    v.changes.drop();
    v.changes = .none;
    project.hook.drop();
    project.hook = .none;
}

fn follow(_: *View, to: Z.View) void {
    @atomicStore(u32, &percent, to.field_of_view, .monotonic);
}

/// Its own values are only changed for the call, as the game reads and copies them.
fn projected(camera: *Z.Camera) callconv(skry.thiscall) void {
    const fov = camera.fov;
    const aspect = camera.aspect;
    defer {
        camera.fov = fov;
        camera.aspect = aspect;
    }
    if (isPlaying()) camera.fov = widened(fov, @atomicLoad(u32, &percent, .monotonic));
    if (Z.Screen.instance()) |screen| camera.aspect = shaped(aspect, screen.width, screen.height);
    project.original(camera);
}

fn isPlaying() bool {
    const state = Z.GameState.instance() orelse return true;
    return !volatileOf(&state.cutscene).* and !volatileOf(&state.menu).*;
}

fn widened(fov: f32, by: u32) f32 {
    if (by == 100) return fov;
    const wider = fov * @as(f32, @floatFromInt(by)) / 100;
    return @min(wider, @max(fov, widest));
}

/// Cameras that draw something of another shape, like a portrait, stay as they are.
fn shaped(aspect: f32, width: u32, height: u32) f32 {
    if (width == 0 or height == 0 or @abs(aspect - made_for) > 0.001) return aspect;
    return @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
}

/// Something the game's other threads use.
fn volatileOf(at: anytype) *volatile @typeInfo(@TypeOf(at)).pointer.child {
    return @constCast(at);
}

test "a view's widened, but never inside out" {
    try std.testing.expectApproxEqAbs(1.2, widened(0.8, 150), 0.0001);
    try std.testing.expectApproxEqAbs(0.4, widened(0.5, 80), 0.0001);
    try std.testing.expectEqual(0.8, widened(0.8, 100));
    try std.testing.expectEqual(widest, widened(2, 160));
    try std.testing.expectEqual(3, widened(3, 160));
}

test "only a 16:9 camera takes the screen's shape" {
    try std.testing.expectApproxEqAbs(21.0 / 9.0, shaped(1.7778, 2100, 900), 0.0001);
    try std.testing.expectEqual(1, shaped(1, 2100, 900));
    try std.testing.expectEqual(1.7778, shaped(1.7778, 0, 0));
}
