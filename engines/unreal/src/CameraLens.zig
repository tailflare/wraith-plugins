//! `CameraLens`: how the camera that's drawn sees, in the view the engine's making.

const std = @import("std");
const log = @import("log.zig");
const memory = @import("memory.zig");
const Loop = @import("Loop.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const gpa = memory.allocator;
const View = U.MinimalViewInfo;
const Lens = U.CameraLens;

/// Unreal's near plane, unless the camera has its own.
const engine_near = 10;

/// As the view has it. The engine's own near plane is under 0.
const Seen = struct {
    projection: u8 = 0,
    width: f32 = 0,
    near: f32 = -1,

    fn nearNow(x: Seen) f32 {
        return if (x.near > 0) x.near else engine_near;
    }

    fn lens(x: Seen) Lens {
        return .{ .orthographic = x.projection == 1, .width = x.width, .nearClip = x.nearNow() };
    }
};

var map: W.ComponentMap(Lens) = .none;
var lacking: Skry.Owned = .none;
var has_ortho: bool = false;
var has_near: bool = false;

/// Cameras have it. Read on any thread.
var ready: bool = false;

// Game thread only, like everything below

/// The last one drawn.
var drawn: ?W.EntityId = null;

/// The view's as the game has it, and as we left it if it's changed.
var game: Seen = .{};

var put: ?Seen = null;

/// Cameras' with their edits on.
var edits: std.AutoHashMapUnmanaged(W.EntityId, Lens) = .empty;

pub fn start(scene: W.Scene) void {
    has_ortho = View.ProjectionMode_place_find() != null and View.OrthoWidth_place_find() != null;
    has_near = View.PerspectiveNearClipPlane_place_find() != null;
    if (!has_ortho and !has_near) return;
    const lenses = scene.components(Lens);
    map = lenses.map(.from(read));
    if (map.table == null) return;
    follow() catch |err| log.write(.warn, "The camera's lens can't be changed: {s}", .{log.explain(err)});
    if (!has_ortho) lacking = lenses.lacks(&.{ .from("orthographic"), .from("width") });
    if (!has_near) lacking = lenses.lacks(&.{skry.String.from("nearClip")});
    @atomicStore(bool, &ready, true, .release);
}

fn follow() W.SceneError.Error!void {
    try map.apply(U.WriteCamera, .on, .from(apply));
    try map.rollback(U.WriteCamera, .before, .from(rollback));
}

pub fn add(entity: W.EntityId) void {
    if (@atomicLoad(bool, &ready, .acquire)) map.add(entity, .{ .held = .onTop }) catch {};
}

pub fn stop() void {
    @atomicStore(bool, &ready, false, .release);
    if (map.table != null) map.drop();
    map = .none;
    if (lacking.table != null) lacking.drop();
    lacking = .none;
    edits.clearAndFree(gpa);
    drawn = null;
    put = null;
}

/// `camera` is about to be drawn, with its view at `view`. Game thread only.
pub fn prepare(camera: W.EntityId, view: ?*View) void {
    if (!@atomicLoad(bool, &ready, .acquire)) return;
    const now = seenIn(view orelse return);
    if (put == null or !std.meta.eql(now, put.?)) game = now;
    drawn = camera;
}

/// What the camera's drawn with now. No width with perspective.
pub const Drawn = struct { near: f64, width: ?f64 };

/// Changes `view`'s, once the edits are on. Game thread only.
pub fn draw(view: ?*View) ?Drawn {
    if (!@atomicLoad(bool, &ready, .acquire)) return null;
    const at = view orelse return null;
    var to = game;
    if (edits.get(drawn orelse return null)) |x| {
        const was = game.lens();
        if (x.orthographic != was.orthographic) to.projection = @intFromBool(x.orthographic);
        if (x.width != was.width) to.width = x.width;
        if (x.nearClip != was.nearClip) to.near = x.nearClip;
    }
    put = if (std.meta.eql(to, game)) null else to;
    if (!std.meta.eql(to, seenIn(at))) {
        if (has_ortho) {
            at.ProjectionMode_set(to.projection);
            at.OrthoWidth_set(to.width);
        }
        if (has_near) at.PerspectiveNearClipPlane_set(to.near);
    }
    return .{ .near = to.nearNow(), .width = if (to.projection == 1) to.width else null };
}

fn seenIn(view: *View) Seen {
    var out: Seen = .{};
    if (has_ortho) {
        out.projection = view.ProjectionMode();
        out.width = view.OrthoWidth();
    }
    if (has_near) out.near = view.PerspectiveNearClipPlane();
    return out;
}

/// Any camera has the drawn one's but for its edits.
fn read(camera: W.EntityId, into: *Lens) bool {
    if (!Loop.onGameThread() or drawn == null) return false;
    into.* = edits.get(camera) orelse game.lens();
    return true;
}

fn apply(camera: W.EntityId, to: Lens) W.SceneError.Error!void {
    edits.put(gpa, camera, to) catch return error.Failed;
}

fn rollback(camera: W.EntityId, _: Lens) W.SceneError.Error!void {
    _ = edits.remove(camera);
}
