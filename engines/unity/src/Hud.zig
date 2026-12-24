//! Hides the game's UI by turning off its canvases, but those in the world or showing the game.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Camera = @import("Camera.zig");
const Engine = @import("Engine.zig");
const Listing = @import("Listing.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const U = @import("unityplugin").UnityPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const gpa = sdk.allocator;

const Canvas = Engine.Object;

/// A canvas it turned off, and whether the game wants it on.
const Hidden = struct { handle: Handle, on: bool };

var applied: Skry.Owned = .none;

/// Hides or shows after the next update.
var changing: W.AskedWork = .none;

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
        return sdk.log.write(.info, "This Unity can't turn its canvases off, so the HUD can't be hidden", .{});
    changing = given.phases().whenAsked(W.Update, .after, .from(change));
    applied = given.scene().components(W.HideHud).apply(.from(apply));
}

/// Before Scene stops. Unity's main thread shows the canvases again, if it still runs.
pub fn stop() void {
    sdk.drop(&applied);
    sdk.drop(&changing);
    @atomicStore(bool, &wanted, false, .release);
    if (@atomicLoad(bool, &off, .acquire)) sdk.api.tasks().within(W.Update, .after, .from(showAll)) catch |err|
        sdk.log.write(.info, "The hidden canvases weren't shown again, as {s}", .{Listing.whyNot(err)});
    @atomicStore(bool, &off, false, .release);
    hidden.deinit(gpa);
    hidden = .empty;
}

/// The game has one UI, so only its own counts.
fn apply(entity: W.EntityId, to: ?W.HideHud) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    @atomicStore(bool, &wanted, to != null, .release);
    if (changing.table != null) changing.ask();
}

/// After an update, on the main thread.
fn change() void {
    const want = @atomicLoad(bool, &wanted, .acquire);
    if (want == @atomicLoad(bool, &off, .acquire)) return;
    if (want) hideAll() else showAll();
}

fn hideAll() void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const all = Scene.allCanvases(arena.allocator()) catch return sdk.log.write(.warn, "Out of memory for the game's canvases", .{});
    @atomicStore(bool, &off, true, .release);
    for (all) |c| if (!hide(c)) say(c);
    sdk.log.write(.debug, "Hid {d} of the game's {d} canvases", .{ hidden.count(), all.len });
}

fn showAll() void {
    // So the hook lets these through
    @atomicStore(bool, &off, false, .release);
    for (hidden.keys(), hidden.values()) |id, h| {
        if (h.on and h.handle.stillIs(id)) h.handle.as(U.Behaviour).set_enabled(true);
    }
    hidden.clearRetainingCapacity();
}

/// Turns it off if it's on and part of the UI, and says if it did.
fn hide(c: Canvas) bool {
    if (hidden.contains(c.id)) return true;
    if (!c.isThere() or keeps(c) != null) return false;
    if (!c.handle.as(U.Behaviour).get_enabled()) return false;
    hidden.ensureUnusedCapacity(gpa, 1) catch {
        sdk.log.write(.warn, "Out of memory for a hidden canvas", .{});
        return false;
    };
    // Before it's tracked, so the hook doesn't count it as the game's
    c.handle.as(U.Behaviour).set_enabled(false);
    hidden.putAssumeCapacity(c.id, .{ .handle = c.handle, .on = true });
    return true;
}

/// Why a canvas stays.
fn say(c: Canvas) void {
    const name = if (U.Object.get_name_find()) |f| f(c.handle.as(U.Object)).slice() else "";
    const why = if (!c.isThere()) "it's gone" else keeps(c) orelse "it's off";
    const layer = layerOf(rootOf(c.handle));
    sdk.log.write(.debug, "Canvas {s} stays, as {s}. Its layer is {?d}, and the camera draws {?x}", .{ name, why, layer, Camera.activeMask() });
}

/// Why it isn't part of the UI: it's in the world, or shows the game's picture.
fn keeps(c: Canvas) ?[]const u8 {
    const root = rootOf(c.handle);
    if (U.Canvas.get_renderMode_find()) |f| if (f(root.as(U.Canvas)) == .WorldSpace) {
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
    const root = Handle.of(f(canvas.as(U.Canvas)));
    return if (root == .none) canvas else root;
}

fn layerOf(canvas: Handle) ?i32 {
    const layer = U.GameObject.get_layer_find() orelse return null;
    const object = Handle.of(canvas.as(U.Component).get_gameObject());
    if (object == .none) return null;
    return layer(object.as(U.GameObject));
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
    if (keeps(.{ .id = id, .handle = handle }) != null) return value;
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
