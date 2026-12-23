//! Hides the game's UI by turning off its canvases, but those in the world or showing the game.

const std = @import("std");
const Camera = @import("Camera.zig");
const Engine = @import("Engine.zig");
const Listing = @import("Listing.zig");
const Scene = @import("Scene.zig");
const log = @import("log.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unityplugin").UnityPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const gpa = memory.allocator;

pub const Canvas = struct { id: u64, handle: Handle };

/// A canvas it turned off, and whether the game wants it on.
const Hidden = struct { handle: Handle, on: bool };

var applied: Skry.Owned = .none;

/// Hides or shows after the next update.
var queue: Skry.Queue = .none;

var posted: bool = false;

/// What `apply` asked, on any thread.
var wanted: bool = false;

/// The canvases are off. Set on the main thread, read by the hook.
var off: bool = false;

/// By id. Main thread only, as Unity's calls are.
var hidden: std.array_hash_map.Auto(u64, Hidden) = .empty;

/// After Scene's started.
pub fn start(given: W.Api) void {
    if (!Scene.following()) return;
    if (U.Behaviour.get_enabled_find() == null or U.Behaviour.set_enabled_find() == null)
        return log.write(.info, "This Unity can't turn its canvases off, so the HUD can't be hidden", .{});
    queue = given.phases().queue(W.Update, .after);
    applied = given.scene().components(W.HideHud).apply(.from(apply));
}

/// Before Scene stops. Unity's main thread shows the canvases again, if it still runs.
pub fn stop() void {
    if (applied.table != null) applied.drop();
    applied = .none;
    if (queue.table != null) queue.drop();
    queue = .none;
    @atomicStore(bool, &posted, false, .release);
    @atomicStore(bool, &wanted, false, .release);
    if (@atomicLoad(bool, &off, .acquire)) {
        var nothing: u8 = 0;
        Listing.onMain(&nothing, showAll) catch |err| log.write(.info, "The hidden canvases weren't shown again, as {s}", .{Listing.whyNot(err)});
    }
    @atomicStore(bool, &off, false, .release);
    hidden.deinit(gpa);
    hidden = .empty;
}

/// The game has one UI, so only its own counts.
fn apply(entity: W.EntityId, to: ?W.HideHud) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    @atomicStore(bool, &wanted, to != null, .release);
    if (@atomicRmw(bool, &posted, .Xchg, true, .acq_rel)) return;
    if (queue.table == null or !queue.post(.init(&queue, change))) @atomicStore(bool, &posted, false, .release);
}

/// After an update, on the main thread.
fn change(_: *Skry.Queue) void {
    @atomicStore(bool, &posted, false, .release);
    const want = @atomicLoad(bool, &wanted, .acquire);
    if (want == @atomicLoad(bool, &off, .acquire)) return;
    var nothing: u8 = 0;
    if (want) hideAll() else showAll(&nothing);
}

fn hideAll() void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const all = Scene.allCanvases(arena.allocator()) catch return log.write(.warn, "Out of memory for the game's canvases", .{});
    @atomicStore(bool, &off, true, .release);
    for (all) |c| if (!hide(c)) say(c);
    log.write(.debug, "Hid {d} of the game's {d} canvases", .{ hidden.count(), all.len });
}

fn showAll(_: *u8) void {
    // So the hook lets these through
    @atomicStore(bool, &off, false, .release);
    for (hidden.keys(), hidden.values()) |id, h| {
        if (h.on and Engine.stillIs(h.handle, id)) U.Behaviour.set_enabled(Scene.ptr(U.Behaviour, h.handle), true);
    }
    hidden.clearRetainingCapacity();
}

/// Turns it off if it's on and part of the UI, and says if it did.
fn hide(c: Canvas) bool {
    if (hidden.contains(c.id)) return true;
    if (!Engine.stillIs(c.handle, c.id) or apart(c)) return false;
    if (!U.Behaviour.get_enabled(Scene.ptr(U.Behaviour, c.handle))) return false;
    hidden.ensureUnusedCapacity(gpa, 1) catch {
        log.write(.warn, "Out of memory for a hidden canvas", .{});
        return false;
    };
    // Before it's tracked, so the hook doesn't count it as the game's
    U.Behaviour.set_enabled(Scene.ptr(U.Behaviour, c.handle), false);
    hidden.putAssumeCapacity(c.id, .{ .handle = c.handle, .on = true });
    return true;
}

/// Why a canvas stays.
fn say(c: Canvas) void {
    const name = if (U.Object.get_name_find()) |f| f(Scene.ptr(U.Object, c.handle)).slice() else "";
    const why = if (!Engine.stillIs(c.handle, c.id)) "it's gone" else keeps(c) orelse "it's off";
    const layer = layerOf(rootOf(c.handle));
    log.write(.debug, "Canvas {s} stays, as {s}. Its layer is {?d}, and the camera draws {?x}", .{ name, why, layer, Camera.activeMask() });
}

fn apart(c: Canvas) bool {
    return keeps(c) != null;
}

/// Why it isn't part of the UI: it's in the world, or shows the game's picture.
fn keeps(c: Canvas) ?[]const u8 {
    const root = rootOf(c.handle);
    if (U.Canvas.get_renderMode_find()) |f| if (f(Scene.ptr(U.Canvas, root)) == .WorldSpace) {
        const layer = layerOf(root) orelse return "it's in the world";
        const mask = Camera.activeMask() orelse return "it's in the world";
        if (mask & (@as(i32, 1) << @intCast(layer & 31)) != 0) return "it's in the world";
    };
    const image = Camera.shownImage() orelse return null;
    return if (Scene.under(image, c.id)) "it shows the game's picture" else null;
}

/// The canvas it's under, or itself.
fn rootOf(canvas: Handle) Handle {
    const f = U.Canvas.get_rootCanvas_find() orelse return canvas;
    const root = Scene.handle(f(Scene.ptr(U.Canvas, canvas)));
    return if (root == .none) canvas else root;
}

fn layerOf(canvas: Handle) ?i32 {
    const layer = U.GameObject.get_layer_find() orelse return null;
    const object = Scene.handle(U.Component.get_gameObject(Scene.ptr(U.Component, canvas)));
    if (object == .none) return null;
    return layer(Scene.ptr(U.GameObject, object));
}

/// For Scene's hook, so it doesn't look at objects while nothing's hidden.
pub fn hiding() bool {
    return @atomicLoad(bool, &off, .acquire);
}

/// From Scene's hook on `Behaviour.set_enabled`, before the call: the value it gets instead. Main thread.
pub fn enabling(id: u64, value: usize) usize {
    const on = @as(u8, @truncate(value)) != 0;
    const as_off = value & ~@as(usize, 0xff);
    if (hidden.getPtr(id)) |h| {
        h.on = on;
        return as_off;
    }
    if (!on) return value;
    const handle = Scene.canvasOf(id) orelse return value;
    if (apart(.{ .id = id, .handle = handle })) return value;
    hidden.put(gpa, id, .{ .handle = handle, .on = true }) catch return value;
    return as_off;
}

/// From Scene, on the main thread.
pub fn found(new: []const Canvas) void {
    if (!hiding()) return;
    for (new) |c| _ = hide(c);
}

pub fn gone(ids: []const u64) void {
    for (ids) |id| _ = hidden.swapRemove(id);
}
