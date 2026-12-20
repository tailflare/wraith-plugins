//! Each Unity camera's view, the one on screen as the active camera, and `ActiveCameraOverride`.

const std = @import("std");
const Engine = @import("Engine.zig");
const Scene = @import("Scene.zig");
const log = @import("log.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unity").Unity;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Declared = U.Views;
const Handle = Engine.Handle;
const math = @import("wraith_math").Wraith.Math;
const Mat4f = math.Mat4f;
const Vec3f = math.Vec3f;
const gpa = memory.allocator;
const io = @import("io.zig").io;

var api: W.Api = .none;
var scene: W.Scene = .none;
var map: Skry.Owned = .none;

/// The camera on screen and its push, the main thread's.
var active: Skry.Owned = .none;

var active_id: u64 = 0;

/// What `picks` works in, its memory kept for the next.
var round: std.heap.ArenaAllocator = .init(gpa);

/// The `RawImage` showing the texture the active camera draws to, if it draws to one.
var shown_image: ?Scene.Image = null;

/// Shows another camera over the game's, at the top depth, drawing to the screen.
var switch_applied: Skry.Owned = .none;

var switch_queue: Skry.Queue = .none;
var switch_posted: bool = false;

/// What `ActiveCameraOverride` asks, under `lock`.
var wanted: ?W.EntityId = null;

/// Something's turned. Set on the main thread, read by the hooks.
var switched: bool = false;

/// The camera shown, with whether the game wants it on. Main thread.
var shown: ?Shown = null;

/// What it had before: its depth if it was raised, and the texture it drew to, held meanwhile.
const Shown = struct { handle: Handle, id: u64, on: bool, depth: ?f32 = null, texture: Handle = .none, hold: W.ManagedHold = .none };

var lock: std.Io.Mutex = .init;

pub fn start(given: W.Api) void {
    api = given;
    scene = given.scene();
    if (U.Camera.get_worldToCameraMatrix_find() == null or (U.Camera.get_nonJitteredProjectionMatrix_find() == null and U.Camera.get_projectionMatrix_find() == null)) {
        log.write(.info, "This Unity's cameras can't be read, so there are none", .{});
        return;
    }
    map = scene.components(W.Camera).map(.from(read), if (U.Camera.set_fieldOfView_find() != null) .from(writeFov) else .none, .none);
    if (U.Behaviour.get_enabled_find() == null or U.Behaviour.set_enabled_find() == null)
        return log.write(.info, "This Unity can't turn its cameras on and off, so another can't be shown", .{});
    switch_queue = given.phases().queue(W.Update, .after);
    switch_applied = scene.components(W.ActiveCameraOverride).apply(.from(switchTo));
}

/// What it wrote stays, as games set their cameras every frame.
pub fn stop() void {
    // They post to the queues
    if (switch_applied.table != null) switch_applied.drop();
    switch_applied = .none;
    if (switch_queue.table != null) switch_queue.drop();
    switch_queue = .none;
    @atomicStore(bool, &switch_posted, false, .release);
    if (@atomicLoad(bool, &switched, .acquire)) {
        var nothing: u8 = 0;
        api.tasks().within(W.Update, .after, .init(&nothing, giveBackNow)).check() catch |err|
            log.write(.info, "The game's camera wasn't turned back on, as {t}", .{err});
    }
    for ([_]*Skry.Owned{ &map, &active }) |x| {
        if (x.table != null) x.drop();
        x.* = .none;
    }
    active_id = 0;
    shown_image = null;
    round.deinit();
    round = .init(gpa);
    lock.lockUncancelable(io);
    wanted = null;
    lock.unlock(io);
    @atomicStore(bool, &switched, false, .release);
    shown = null;
    scene = .none;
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
        if (active.table != null) active.drop();
        active = .none;
        active_id = id;
        if (chosen) |c| active = scene.pushActiveCamera(c.entity);
        // The game chose another, which may be over the shown one
        if (shown) |*s| if (Engine.stillIs(s.handle, s.id)) if (raise(s.handle, s.id)) |was| {
            if (s.depth == null) s.depth = was;
        };
    }
    shown_image = null;
    const c = chosen orelse return;
    const texture = targetOf(c.camera);
    if (texture == .none) return;
    const images = Scene.allImages(round.allocator()) catch return;
    for (images) |image| {
        if (!Engine.stillIs(image.image, image.id) or textureOf(image.image) != texture) continue;
        if (!enabled(image.image)) continue;
        shown_image = image;
        break;
    }
}

/// The Camera on screen, as the game chose it. Main thread.
pub fn activeHandle() ?Handle {
    if (active_id == 0) return null;
    const c = Scene.cameraById(active_id) orelse return null;
    return if (Engine.stillIs(c, active_id)) c else null;
}

/// The id of the `RawImage` showing the camera on screen, if it shows one. Main thread.
pub fn shownImage() ?u64 {
    return if (shown_image) |i| i.id else null;
}

/// The game's main camera, else the deepest one drawing the world, as wraith1 picked it.
fn pick(all: []const Scene.Viewer) ?Scene.Viewer {
    if (U.Camera.get_main_find()) |f| {
        const main = Scene.handle(f());
        if (main != .none) for (all) |c| if (c.camera == main) return c;
    }
    return deepest(all, true) orelse deepest(all, false);
}

fn deepest(all: []const Scene.Viewer, screen: bool) ?Scene.Viewer {
    const depth_of = U.Camera.get_depth_find() orelse return null;
    var best: ?Scene.Viewer = null;
    var depth: f32 = 0;
    const over = if (@atomicLoad(bool, &switched, .acquire)) if (shown) |s| s.id else 0 else 0;
    for (all) |c| {
        // The one shown is raised over the game's, which is still the one on screen
        if (c.id == over or !Engine.stillIs(c.camera, c.id) or !seesWorld(c.camera, screen)) continue;
        const d = depth_of(Scene.ptr(U.Camera, c.camera));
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
    return mask_of(Scene.ptr(U.Camera, c));
}

/// Off the screen, it has to draw the Default layer, as other textures are for odd jobs.
fn seesWorld(camera: Handle, screen: bool) bool {
    const clear_of = U.Camera.get_clearFlags_find() orelse return false;
    const mask_of = U.Camera.get_cullingMask_find() orelse return false;
    if (!enabled(camera) or (targetOf(camera) != .none) == screen) return false;
    const at = Scene.ptr(U.Camera, camera);
    const clear = clear_of(at);
    if (clear != .Skybox and clear != .SolidColor) return false;
    const mask = mask_of(at);
    return if (screen) mask & ~ui_layer != 0 else mask & default_layer != 0;
}

/// Enabled, on a GameObject that's active. A turned camera is as the game wants it.
fn enabled(behaviour: Handle) bool {
    if (@atomicLoad(bool, &switched, .acquire)) {
        const id = Engine.idOf(behaviour);
        if (shown) |x| if (x.id == id) return x.on;
    }
    const f = U.Behaviour.get_isActiveAndEnabled_find() orelse return true;
    return f(Scene.ptr(U.Behaviour, behaviour));
}

fn targetOf(camera: Handle) Handle {
    const f = U.Camera.get_targetTexture_find() orelse return .none;
    return Scene.handle(f(Scene.ptr(U.Camera, camera)));
}

// Where its picture lands

/// From `camera`'s clip space to the window's.
fn screenOf(id: u64, camera: Handle) Mat4f {
    var m: Mat4f = .identity;
    // Its part of what it renders to
    if (U.Camera.get_rect_find()) |f| {
        const r = f(Scene.ptr(U.Camera, camera));
        if (valid(r)) m = place(r.x * 2 - 1, r.y * 2 - 1, (r.x + r.width) * 2 - 1, (r.y + r.height) * 2 - 1);
    }
    if (id != active_id) return m;
    const image = shown_image orelse return m;
    // Changed or gone, which the hooks see, but not before this frame's drawn
    const texture = targetOf(camera);
    if (texture == .none or !Engine.stillIs(image.image, image.id) or textureOf(image.image) != texture) return m;
    return m.mul(placed(image) orelse return m);
}

/// A field of an object of Unity's holding another, or none.
fn objectAt(object: Handle, offset: ?*const u32) Handle {
    const o = offset orelse return .none;
    const pinned = Engine.pin(object);
    defer pinned.release();
    if (pinned.at == 0) return .none;
    return Engine.handleOf(api.memory().readPointer(pinned.at + o.*).get() catch return .none);
}

fn textureOf(image: Handle) Handle {
    return objectAt(image, Declared.imageTexture_find());
}

fn uvOf(image: Handle) U.Rect {
    const whole: U.Rect = .{ .x = 0, .y = 0, .width = 1, .height = 1 };
    const offset = Declared.imageUv_find() orelse return whole;
    const pinned = Engine.pin(image);
    defer pinned.release();
    if (pinned.at == 0) return whole;
    var r: U.Rect = whole;
    api.memory().read(pinned.at + offset.*, .from(std.mem.asBytes(&r))).check() catch return whole;
    return if (valid(r)) r else whole;
}

/// The image's corners on screen, in clip space, with only the part of the texture it shows.
fn placed(image: Scene.Image) ?Mat4f {
    const rect_of = Declared.rectOf_find() orelse return null;
    const to_world = U.Transform.get_localToWorldMatrix_find() orelse return null;
    const t = Scene.ptr(U.Transform, image.transform);
    const r = rect_of(t);
    const l2w = to_world(t);
    const lo = l2w.transformPoint(.{ .x = r.x, .y = r.y });
    const hi = l2w.transformPoint(.{ .x = r.x + r.width, .y = r.y + r.height });
    // Through the canvas it's on, which decides what its world is
    var canvas = objectAt(image.image, Declared.imageCanvas_find());
    if (canvas == .none) return null;
    if (Declared.rootCanvas_find()) |f| {
        const root = Scene.handle(f(Scene.ptr(U.Object, canvas)));
        if (root != .none) canvas = root;
    }
    const mode: Declared.RenderMode = if (Declared.renderMode_find()) |f| f(Scene.ptr(U.Object, canvas)) else .ScreenSpaceOverlay;
    const camera: Handle = if (mode != .ScreenSpaceCamera) .none else if (Declared.worldCamera_find()) |f| Scene.handle(f(Scene.ptr(U.Object, canvas))) else .none;
    const a: Vec3f, const b: Vec3f = switch (mode) {
        // Its world is the screen's pixels, as is a camera's canvas without a camera
        .ScreenSpaceCamera, .ScreenSpaceOverlay => if (camera == .none) blk: {
            const w: f32 = @floatFromInt((Declared.screenWidth_find() orelse return null)());
            const h: f32 = @floatFromInt((Declared.screenHeight_find() orelse return null)());
            if (w <= 0 or h <= 0) return null;
            break :blk .{ .{ .x = lo.x / w * 2 - 1, .y = lo.y / h * 2 - 1 }, .{ .x = hi.x / w * 2 - 1, .y = hi.y / h * 2 - 1 } };
        } else blk: {
            const view = (U.Camera.get_worldToCameraMatrix_find() orelse return null)(Scene.ptr(U.Camera, camera));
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
    const at = Scene.ptr(U.Camera, camera);
    if (U.Camera.get_nonJitteredProjectionMatrix_find()) |f| return f(at);
    if (U.Camera.get_projectionMatrix_find()) |f| return f(at);
    return null;
}

/// As Unity's drawing it. Only on the main thread.
fn read(entity: W.EntityId, into: *W.Camera) bool {
    if (std.Thread.getCurrentId() != Scene.main_id) return false;
    const c = Scene.cameraOf(entity) orelse return false;
    if (!Engine.stillIs(c.camera, c.id)) return false;
    const at = Scene.ptr(U.Camera, c.camera);
    into.view = (U.Camera.get_worldToCameraMatrix_find() orelse return false)(at).cast(f64);
    into.projection = (projectionOf(c.camera) orelse return false).cast(f64);
    into.fov = if (U.Camera.get_fieldOfView_find()) |f| std.math.degreesToRadians(f(at)) else 0;
    into.near = if (U.Camera.get_nearClipPlane_find()) |f| f(at) else 0;
    into.far = if (U.Camera.get_farClipPlane_find()) |f| f(at) else 0;
    into.screen = screenOf(c.id, c.camera).cast(f64);
    return true;
}

/// Its field of view, on the main thread, where the scene's written.
fn writeFov(entity: W.EntityId, to: W.Camera) W.SceneError.Error!void {
    if (std.Thread.getCurrentId() != Scene.main_id) return error.Failed;
    const c = Scene.cameraOf(entity) orelse return error.NotFound;
    if (!Engine.stillIs(c.camera, c.id)) return error.NotFound;
    U.Camera.set_fieldOfView_find().?(Scene.ptr(U.Camera, c.camera), @floatCast(std.math.radiansToDegrees(to.fov)));
}

// Showing another

/// Any thread. The game has one screen, so only its own counts.
fn switchTo(entity: W.EntityId, to: skry.Opt(W.ActiveCameraOverride)) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        wanted = if (to.get()) |x| x.camera else null;
    }
    if (@atomicRmw(bool, &switch_posted, .Xchg, true, .acq_rel)) return;
    if (switch_queue.table == null or !switch_queue.post(.init(&switch_queue, rechoose))) @atomicStore(bool, &switch_posted, false, .release);
}

fn wantedNow() ?W.EntityId {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    return wanted;
}

/// After an update, on the main thread.
fn rechoose(_: *Skry.Queue) void {
    @atomicStore(bool, &switch_posted, false, .release);
    if (std.Thread.getCurrentId() != Scene.main_id) return;
    turn(wantedNow());
}

/// Shows `want` over the game's camera, or gives it back. Main thread.
fn turn(want: ?W.EntityId) void {
    const c = if (want) |e| Scene.cameraOf(e) else null;
    if (c) |x| if (shown) |s| if (s.id == x.id) return;
    giveBack();
    const x = c orelse return;
    if (!Engine.stillIs(x.camera, x.id)) return;
    const b = U.Behaviour;
    const at = Scene.ptr(U.Camera, x.camera);
    // Turned before they're tracked, so the hook doesn't count it as the game's
    const on = b.get_enabled(Scene.ptr(U.Behaviour, x.camera));
    var s: Shown = .{ .handle = x.camera, .id = x.id, .on = on };
    // Its texture comes off, so it draws to the screen, held so the collector leaves it be
    const texture = targetOf(x.camera);
    if (texture != .none) if (U.Camera.set_targetTexture_find()) |set| {
        s.hold = Engine.hold(texture);
        if (s.hold.table != null) {
            s.texture = texture;
            set(at, null);
        }
    };
    s.depth = raise(x.camera, x.id);
    if (!on) b.set_enabled(Scene.ptr(U.Behaviour, x.camera), true);
    shown = s;
    @atomicStore(bool, &switched, true, .release);
}

/// Over every other camera, so it draws last and is what's seen. What it had, if it changed.
fn raise(camera: Handle, id: u64) ?f32 {
    const get = U.Camera.get_depth_find() orelse return null;
    const set = U.Camera.set_depth_find() orelse return null;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const all = Scene.allCameras(arena.allocator()) catch return null;
    const was = get(Scene.ptr(U.Camera, camera));
    var top = was;
    for (all) |c| if (c.id != id and Engine.stillIs(c.camera, c.id)) {
        top = @max(top, get(Scene.ptr(U.Camera, c.camera)) + 1);
    };
    if (top == was) return null;
    set(Scene.ptr(U.Camera, camera), top);
    return was;
}

/// The shown one as it was, and as the game last asked. Main thread.
fn giveBack() void {
    // So the hook lets it through
    @atomicStore(bool, &switched, false, .release);
    const s = shown orelse return;
    shown = null;
    defer if (s.hold.table != null) s.hold.drop();
    if (!Engine.stillIs(s.handle, s.id)) return;
    const at = Scene.ptr(U.Camera, s.handle);
    if (s.depth) |d| if (U.Camera.set_depth_find()) |set| set(at, d);
    if (s.texture != .none) if (U.Camera.set_targetTexture_find()) |set| set(at, Scene.ptr(U.RenderTexture, s.texture));
    if (!s.on) U.Behaviour.set_enabled(Scene.ptr(U.Behaviour, s.handle), false);
}

fn giveBackNow(_: *u8) void {
    giveBack();
}

/// For Scene's hooks, so they don't look at objects while nothing's turned.
pub fn switching() bool {
    return @atomicLoad(bool, &switched, .acquire);
}

/// From Scene's hook on `Behaviour.set_enabled`, before the call: the value it gets instead. Main thread.
pub fn enabling(id: u64, value: usize) usize {
    const on = @as(u8, @truncate(value)) != 0;
    if (shown) |*s| if (s.id == id) {
        s.on = on;
        return (value & ~@as(usize, 0xff)) | 1;
    };
    return value;
}
