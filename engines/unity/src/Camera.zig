//! Each Unity camera's view and place, the one on screen as the active camera, and `ActiveCameraOverride`.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Engine = @import("Engine.zig");
const Loop = @import("Loop.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const U = @import("unityplugin").UnityPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const math = @import("wraith_math").Wraith.Math;
const Mat4f = math.Mat4f;
const Vec3f = math.Vec3f;
const gpa = sdk.allocator;
const io = sdk.io;

var api: W.Api = .none;
var scene: W.Scene = .none;

/// Each camera's view, and its place, whose edits are only on as it's drawn.
var map: W.ComponentMap(W.Camera) = .none;

var places: W.ComponentMap(W.Transform) = .none;

/// The camera on screen and its push, the main thread's.
var active: Skry.Owned = .none;

var active_id: u64 = 0;

/// What `picks` works in, its memory reused.
var round: std.heap.ArenaAllocator = .init(gpa);

/// The `RawImage` showing the texture the active camera draws to, if it draws to one.
var shown_image: ?Scene.Image = null;

/// Applies `ActiveCameraOverride`, and shows that camera only as cameras are drawn.
var showing: [3]Skry.Owned = @splat(.none);

/// The camera to show, under `wanted_lock`.
var wanted: ?W.EntityId = null;

var wanted_lock: std.Io.Mutex = .init;

/// The main thread's.
var shown: ?Shown = null;

/// What it had before.
const Shown = struct { handle: Handle, id: u64, on: bool, depth: f32, texture: Handle = .none, hold: W.ManagedHold = .none };

/// Over any game's.
const top_depth = 1_000_000;

pub fn start(given: W.Api) void {
    api = given;
    scene = given.scene();
    if (U.Camera.get_worldToCameraMatrix_find() == null or (U.Camera.get_nonJitteredProjectionMatrix_find() == null and U.Camera.get_projectionMatrix_find() == null)) {
        sdk.log.write(.info, "This Unity's cameras can't be read, so there are none", .{});
        return;
    }
    map = scene.components(W.Camera).map(.from(read));
    if (map.table == null) return;
    if (U.Camera.set_fieldOfView_find() != null) Loop.applyDrawn(map, writeFov) catch |err| sdk.log.write(.warn, "Cameras can't be zoomed: {s}", .{sdk.log.explain(err)});
    places = scene.components(W.Transform).map(.none);
    if (places.table != null) Loop.applyDrawn(places, null) catch |err| sdk.log.write(.warn, "Cameras can't be moved: {s}", .{sdk.log.explain(err)});
    if (U.Behaviour.get_enabled_find() == null or U.Behaviour.set_enabled_find() == null or U.Camera.get_depth_find() == null or U.Camera.set_depth_find() == null)
        return sdk.log.write(.info, "This Unity can't turn its cameras on and off, so another can't be shown", .{});
    const around = Loop.aroundDrawn(given.phases(), show, hide);
    showing = .{ scene.components(W.ActiveCameraOverride).apply(.from(switchTo)), around[0], around[1] };
}

pub fn stop() void {
    for (&showing) |*x| sdk.drop(x);
    // Stopped as it's drawn, or without a `WriteCamera`
    if (shown != null) api.tasks().within(W.Update, .after, .from(hide)) catch |err|
        sdk.log.write(.info, "The game's camera wasn't turned back on, as {t}", .{err});
    sdk.drop(&places);
    sdk.drop(&map);
    sdk.drop(&active);
    active_id = 0;
    shown_image = null;
    round.deinit();
    round = .init(gpa);
    want(null);
    shown = null;
    scene = .none;
}

/// `entity` has a Camera. On the main thread.
pub fn add(entity: W.EntityId) void {
    if (map.table != null) map.add(entity, .{ .held = .onTop }) catch {};
    if (places.table != null) places.add(entity, .{ .held = .onTop }) catch {};
}

/// It has none now.
pub fn remove(entity: W.EntityId) void {
    scene.components(W.Camera).remove(entity) catch {};
    scene.components(W.Transform).add(entity, .{}) catch {};
}

// The one on screen

/// Picks which is on screen again, after the scene saw what may change it. On the main thread.
pub fn picks() void {
    if (map.table == null) return;
    defer _ = round.reset(.{ .retain_with_limit = Scene.round_room });
    const all = Scene.allCameras(round.allocator()) catch return;
    const chosen = pick(all);
    const id = if (chosen) |c| c.id else 0;
    if (id != active_id) {
        sdk.drop(&active);
        active_id = id;
        if (chosen) |c| active = scene.pushActiveCamera(c.entity);
    }
    shown_image = null;
    const c = chosen orelse return;
    const texture = targetOf(c.camera);
    if (texture == .none) return;
    const images = Scene.allImages(round.allocator()) catch return;
    for (images) |image| {
        if (!image.image.stillIs(image.id) or textureOf(image.image) != texture) continue;
        if (!enabled(image.image)) continue;
        shown_image = image;
        break;
    }
}

/// The Camera that's drawn, the game's or one shown over it. Main thread.
pub fn drawn() ?Engine.Object {
    if (wantedNow()) |x| return .{ .id = x.id, .handle = x.camera };
    return .{ .id = active_id, .handle = activeHandle() orelse return null };
}

/// The Camera on screen, as the game chose it. Main thread.
pub fn activeHandle() ?Handle {
    if (active_id == 0) return null;
    const c = Scene.cameraById(active_id) orelse return null;
    return if (c.stillIs(active_id)) c else null;
}

/// The id of the `RawImage` showing the camera on screen, if it shows one. Main thread.
pub fn shownImage() ?u64 {
    return if (shown_image) |i| i.id else null;
}

/// The game's main camera, else the deepest one drawing the world.
fn pick(all: []const Scene.Viewer) ?Scene.Viewer {
    if (U.Camera.get_main_find()) |f| {
        const main = Handle.of(f());
        if (main != .none) for (all) |c| if (c.camera == main) return c;
    }
    return deepest(all, true) orelse deepest(all, false);
}

fn deepest(all: []const Scene.Viewer, screen: bool) ?Scene.Viewer {
    const depth_of = U.Camera.get_depth_find() orelse return null;
    var best: ?Scene.Viewer = null;
    var depth: f32 = 0;
    for (all) |c| {
        if (!c.camera.stillIs(c.id) or !seesWorld(c.camera, screen)) continue;
        const d = depth_of(c.camera.as(U.Camera));
        if (best != null and d < depth) continue;
        best = c;
        depth = d;
    }
    return best;
}

/// The layer Unity puts UI on, and its default one.
const ui_layer: i32 = 1 << 5;

const default_layer: i32 = 1;

/// The layers the camera on screen draws. Main thread.
pub fn activeMask() ?i32 {
    const mask_of = U.Camera.get_cullingMask_find() orelse return null;
    if (active_id == 0) return null;
    const c = Scene.cameraById(active_id) orelse return null;
    return mask_of(c.as(U.Camera));
}

/// Off the screen, it has to draw the Default layer, as other textures are for odd jobs.
fn seesWorld(camera: Handle, screen: bool) bool {
    const clear_of = U.Camera.get_clearFlags_find() orelse return false;
    const mask_of = U.Camera.get_cullingMask_find() orelse return false;
    if (!enabled(camera) or (targetOf(camera) != .none) == screen) return false;
    const at = camera.as(U.Camera);
    const clear = clear_of(at);
    if (clear != .Skybox and clear != .SolidColor) return false;
    const mask = mask_of(at);
    return if (screen) mask & ~ui_layer != 0 else mask & default_layer != 0;
}

/// Enabled, on a GameObject that's active.
fn enabled(behaviour: Handle) bool {
    const f = U.Behaviour.get_isActiveAndEnabled_find() orelse return true;
    return f(behaviour.as(U.Behaviour));
}

fn targetOf(camera: Handle) Handle {
    const f = U.Camera.get_targetTexture_find() orelse return .none;
    return Handle.of(f(camera.as(U.Camera)));
}

// Where its picture lands

/// From `camera`'s clip space to the window's.
fn screenOf(id: u64, camera: Handle) Mat4f {
    var m: Mat4f = .identity;
    // Its part of what it renders to
    if (U.Camera.get_rect_find()) |f| {
        const r = f(camera.as(U.Camera));
        if (valid(r)) m = place(r.x * 2 - 1, r.y * 2 - 1, (r.x + r.width) * 2 - 1, (r.y + r.height) * 2 - 1);
    }
    if (id != active_id) return m;
    const image = shown_image orelse return m;
    // Changed or gone, which the hooks see, but not before this frame's drawn
    const texture = targetOf(camera);
    if (texture == .none or !image.image.stillIs(image.id) or textureOf(image.image) != texture) return m;
    return m.mul(placed(image) orelse return m);
}

const Image = U.Engine.ManagedRawImage;

fn textureOf(image: Handle) Handle {
    const pinned = image.pin();
    defer pinned.release();
    return if (pinned.at == 0) .none else Handle.ofObject(@intFromPtr(Image.m_Texture(@ptrFromInt(pinned.at))));
}

fn canvasOf(image: Handle) Handle {
    const pinned = image.pin();
    defer pinned.release();
    return if (pinned.at == 0) .none else Handle.ofObject(@intFromPtr(Image.m_Canvas(@ptrFromInt(pinned.at))));
}

fn uvOf(image: Handle) U.Rect {
    const whole: U.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    if (Image.m_UVRect_place_find() == null) return whole;
    const pinned = image.pin();
    defer pinned.release();
    if (pinned.at == 0) return whole;
    const r = Image.m_UVRect(@ptrFromInt(pinned.at));
    return if (valid(r)) r else whole;
}

/// The image's corners on screen, in clip space, with only the part of the texture it shows.
fn placed(image: Scene.Image) ?Mat4f {
    const rect_of = U.RectTransform.get_rect_find() orelse return null;
    const to_world = U.Transform.get_localToWorldMatrix_find() orelse return null;
    const r = rect_of(image.transform.as(U.RectTransform));
    const l2w = to_world(image.transform.as(U.Transform));
    const lo = l2w.transformPoint(.{ .x = r.x, .y = r.y });
    const hi = l2w.transformPoint(.{ .x = r.x + r.width, .y = r.y + r.height });
    // Through the canvas it's on, which decides what its world is
    var canvas = canvasOf(image.image);
    if (canvas == .none) return null;
    if (U.Canvas.get_rootCanvas_find()) |f| {
        const root = Handle.of(f(canvas.as(U.Canvas)));
        if (root != .none) canvas = root;
    }
    const mode: U.RenderMode = if (U.Canvas.get_renderMode_find()) |f| f(canvas.as(U.Canvas)) else .ScreenSpaceOverlay;
    const camera: Handle = if (mode != .ScreenSpaceCamera) .none else if (U.Canvas.get_worldCamera_find()) |f| Handle.of(f(canvas.as(U.Canvas))) else .none;
    const a: Vec3f, const b: Vec3f = switch (mode) {
        // Its world is the screen's pixels, as is a camera's canvas without a camera
        .ScreenSpaceCamera, .ScreenSpaceOverlay => if (camera == .none) blk: {
            const w: f32 = @floatFromInt((U.Screen.get_width_find() orelse return null)());
            const h: f32 = @floatFromInt((U.Screen.get_height_find() orelse return null)());
            if (w <= 0 or h <= 0) return null;
            break :blk .{ .{ .x = lo.x / w * 2 - 1, .y = lo.y / h * 2 - 1 }, .{ .x = hi.x / w * 2 - 1, .y = hi.y / h * 2 - 1 } };
        } else blk: {
            const view = (U.Camera.get_worldToCameraMatrix_find() orelse return null)(camera.as(U.Camera));
            const vp = view.mul(projectionOf(camera) orelse return null);
            break :blk .{ vp.transformPoint(lo), vp.transformPoint(hi) };
        },
        else => return null,
    };
    // Only the part of the texture its uvRect says
    const uv = uvOf(image.image);
    const x0 = a.x - (b.x - a.x) * uv.x / uv.width;
    const y0 = a.y - (b.y - a.y) * uv.y / uv.height;
    return place(x0, y0, x0 + (b.x - a.x) / uv.width, y0 + (b.y - a.y) / uv.height);
}

fn valid(r: U.Rect) bool {
    return r.width > 0 and r.height > 0 and std.math.isFinite(r.x + r.y + r.width + r.height);
}

/// From clip space's -1 to 1 to `x0`..`x1` and `y0`..`y1`.
fn place(x0: f32, y0: f32, x1: f32, y1: f32) Mat4f {
    var m: Mat4f = .identity;
    m.m[0] = (x1 - x0) / 2;
    m.m[12] = (x1 + x0) / 2;
    m.m[5] = (y1 - y0) / 2;
    m.m[13] = (y1 + y0) / 2;
    return m;
}

// Reading

fn projectionOf(camera: Handle) ?Mat4f {
    const at = camera.as(U.Camera);
    if (U.Camera.get_nonJitteredProjectionMatrix_find()) |f| return f(at);
    if (U.Camera.get_projectionMatrix_find()) |f| return f(at);
    return null;
}

/// By its lens again, as a copy has the other's, which may be set for its shape.
pub fn resetProjection(at: *U.Camera) void {
    (U.Camera.ResetProjectionMatrix_find() orelse return)(at);
    const get = U.Camera.get_projectionMatrix_find() orelse return;
    if (U.Camera.set_nonJitteredProjectionMatrix_find()) |set| set(at, get(at));
}

/// Only on the main thread.
fn read(entity: W.EntityId, into: *W.Camera) bool {
    if (!Scene.isMain()) return false;
    const c = Scene.liveCamera(entity) orelse return false;
    into.* = lensOf(c.id, c.camera) orelse return false;
    return true;
}

/// As Unity has it now. Main thread.
pub fn lensOf(id: u64, camera: Handle) ?W.Camera {
    const at = camera.as(U.Camera);
    var into = std.mem.zeroes(W.Camera);
    into.view = (U.Camera.get_worldToCameraMatrix_find() orelse return null)(at).cast(f64);
    into.projection = (projectionOf(camera) orelse return null).cast(f64);
    into.fov = if (U.Camera.get_fieldOfView_find()) |f| std.math.degreesToRadians(f(at)) else 0;
    into.near = if (U.Camera.get_nearClipPlane_find()) |f| f(at) else 0;
    into.far = if (U.Camera.get_farClipPlane_find()) |f| f(at) else 0;
    into.screen = screenOf(id, camera).cast(f64);
    return into;
}

/// Its field of view, on the main thread, where the scene's written.
fn writeFov(entity: W.EntityId, to: W.Camera) W.SceneError.Error!void {
    if (!Scene.isMain()) return error.Failed;
    const c = Scene.liveCamera(entity) orelse return error.NotFound;
    c.camera.as(U.Camera).set_fieldOfView(@floatCast(std.math.radiansToDegrees(to.fov)));
}

// Showing another

/// Any thread. The game has one screen, so only its own counts.
fn switchTo(entity: W.EntityId, to: ?W.ActiveCameraOverride) W.SceneError.Error!void {
    if (entity == W.game_entity) want(if (to) |x| x.camera else null);
}

fn want(camera: ?W.EntityId) void {
    wanted_lock.lockUncancelable(io);
    defer wanted_lock.unlock(io);
    wanted = camera;
}

/// The Camera asked for, while it's there. Main thread.
fn wantedNow() ?Scene.Viewer {
    wanted_lock.lockUncancelable(io);
    const camera = wanted;
    wanted_lock.unlock(io);
    return Scene.liveCamera(camera orelse return null);
}

/// Whether what's turned now is by this, which Scene's hooks pass over. Main thread.
pub fn isTurning() bool {
    return turning;
}

var turning: bool = false;

/// Draws the one asked for last, to the screen.
fn show() void {
    if (!Scene.isMain()) return;
    hide();
    const c = wantedNow() orelse return;
    turning = true;
    defer turning = false;
    const at = c.camera.as(U.Camera);
    const switch_ = c.camera.as(U.Behaviour);
    var s: Shown = .{ .handle = c.camera, .id = c.id, .on = switch_.get_enabled(), .depth = at.get_depth() };
    // Its texture comes off, held so the collector leaves it be
    const texture = targetOf(c.camera);
    if (texture != .none) if (U.Camera.set_targetTexture_find()) |set| {
        s.hold = texture.hold();
        if (s.hold.table != null) {
            s.texture = texture;
            set(at, null);
        }
    };
    at.set_depth(top_depth);
    if (!s.on) switch_.set_enabled(true);
    shown = s;
}

/// It's as the game has it again.
fn hide() void {
    const s = shown orelse return;
    if (!Scene.isMain()) return;
    shown = null;
    defer s.hold.drop();
    if (!s.handle.stillIs(s.id)) return;
    turning = true;
    defer turning = false;
    const at = s.handle.as(U.Camera);
    at.set_depth(s.depth);
    if (s.texture != .none) if (U.Camera.set_targetTexture_find()) |set| set(at, s.texture.as(U.RenderTexture));
    if (!s.on) s.handle.as(U.Behaviour).set_enabled(false);
}
