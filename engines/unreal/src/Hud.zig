//! Hides the game's HUD and on-screen widgets, kept hidden while it's on. From wraith1's.

const std = @import("std");
const log = @import("log.zig");
const Loop = @import("Loop.zig");
const Natives = @import("Natives.zig");
const memory = @import("memory.zig");
const Reflection = @import("Reflection.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unreal").Unreal;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const gpa = memory.allocator;
const object = Reflection.object;

/// `ESlateVisibility`.
const Visibility = struct {
    const visible = 0;
    const hidden = 2;
    const hit_test_invisible = 3;
    const self_hit_test_invisible = 4;
};

var api: W.Api = .none;
var ue: *const Reflection = undefined;
var applied: Skry.Owned = .none;

/// The native `SetVisibility`, on only while hidden.
var set_hook: W.Hook = .none;

var set_original: usize = 0;

const SetVisibility = fn (widget: usize, visibility: u8) callconv(skry.thiscall) void;

/// Hides or shows after the next update.
var queue: Skry.Queue = .none;

var posted: bool = false;

/// What `apply` asked, on any thread.
var wanted: bool = false;

// Game thread only from here down

var off: bool = false;

/// `UserWidget`.
var user_widget: usize = 0;

/// `Construct`'s name, by index.
var construct: u32 = 0;

/// The HUD hidden, and whether it was shown.
var hud: usize = 0;

var hud_was: bool = false;

/// Widgets hidden, and how they were.
var hidden: std.ArrayList(Hidden) = .empty;

/// Ours is calling `SetVisibility`, so the hook lets it through.
var setting: bool = false;

const Hidden = struct { widget: usize, slot: u32, visibility: u8 };

/// After the loop's started.
pub fn start(given: W.Api, reflection: *const Reflection) void {
    api = given;
    ue = reflection;
    var umg: [1]usize = undefined;
    ue.findIn("/Script/UMG", &.{"UserWidget"}, &umg);
    if (canWidgets(umg[0])) {
        user_widget = umg[0];
        if (ue.functionNamed(user_widget, "Construct")) |f| construct = (ue.readName(f + object.name) orelse return).index;
        hookSet();
    }
    if (user_widget == 0 and hudBit() == null) return log.write(.info, "Unreal's HUD and widgets aren't there, so the HUD can't be hidden", .{});
    queue = given.phases().queue(W.Update, .after);
    applied = given.scene().components(W.HideHud).apply(.from(apply));
}

fn canWidgets(class: usize) bool {
    return class != 0 and U.Widget.GetVisibility_find() != null and U.Widget.SetVisibility_find() != null and U.UserWidget.IsInViewport_find() != null;
}

/// What writes a widget's visibility, from `SetVisibility`'s thunk through the user widget's vtable.
fn hookSet() void {
    const offset = declared(U.Hud.visibility_find) orelse return log.write(.info, "Widget:Visibility isn't there, so widgets the game shows again stay shown", .{});
    var widget: [1]usize = undefined;
    ue.findIn("/Script/UMG", &.{"Widget"}, &widget);
    const function = if (widget[0] != 0) ue.functionNamed(widget[0], "SetVisibility") else null;
    const thunk = Natives.of(api, ue, function orelse return) orelse
        return log.write(.warn, "SetVisibility has no native function, so widgets the game shows again stay shown", .{});
    const found = Natives.accessFrom(api, thunk, .{ .offset = @intCast(offset), .size = 1, .vtable = Natives.vtableOf(ue, user_widget) }) orelse
        return log.write(.warn, "Nothing from SetVisibility writes a widget's visibility, so widgets the game shows again stay shown", .{});
    if (found.depth == 0) return log.write(.warn, "SetVisibility's thunk writes the visibility itself, so widgets the game shows again stay shown", .{});
    set_hook = api.hooks().add(found.function, @intFromPtr(&onSet), .{ .original = &set_original, .direct = true }).get() catch |err|
        return log.write(.warn, "Can't hook SetVisibility, so widgets the game shows again stay shown: {s}", .{log.explain(err)});
    set_hook.setEnabled(false);
    log.write(.info, "Widgets' visibility is set at 0x{x}, in 0x{x}, {d} calls from SetVisibility", .{ found.address, found.function, found.depth });
}

fn onSet(widget: usize, to: u8) callconv(skry.thiscall) void {
    @as(*const SetVisibility, @ptrFromInt(set_original))(widget, shown(widget, to));
}

/// What the game sets, hidden instead while ours hides it.
fn shown(widget: usize, to: u8) u8 {
    if (!off or setting or !Loop.onGameThread()) return to;
    for (hidden.items) |*h| if (h.widget == widget and ue.objects.isAt(widget, h.slot)) {
        h.visibility = to;
        return Visibility.hidden;
    };
    if (!showing(to) or !ue.isLive(widget, user_widget) or !onScreen(widget)) return to;
    hidden.append(gpa, .{ .widget = widget, .slot = ue.objects.slotOf(widget), .visibility = to }) catch return to;
    return Visibility.hidden;
}

/// Ours, let through the hook.
fn set(widget: usize, to: u8) void {
    setting = true;
    defer setting = false;
    U.Widget.SetVisibility(@ptrFromInt(widget), to).check() catch {};
}

fn showing(visibility: u8) bool {
    return visibility == Visibility.visible or visibility == Visibility.hit_test_invisible or visibility == Visibility.self_hit_test_invisible;
}

/// In the viewport, or at the top, as `IsInViewport` misses some.
fn onScreen(widget: usize) bool {
    const top = if (declared(U.Hud.slot_find)) |at| ue.mem.live(usize, widget + at) == 0 else false;
    return top or (U.UserWidget.IsInViewport(@ptrFromInt(widget)).get() catch false);
}

fn hudBit() ?U.UnrealBit {
    if (declared(U.Hud.myHud_find) == null or U.GameplayStatics.GetPlayerController_find() == null) return null;
    const bit = (U.Hud.showHud_find() orelse return null).*;
    return if (bit.mask == 0) null else bit;
}

/// Before the loop stops, as what was hidden is shown on the game thread.
pub fn stop() void {
    if (applied.table != null) applied.drop();
    applied = .none;
    if (off) {
        var nothing: u8 = 0;
        api.tasks().within(W.Update, .after, .init(&nothing, showAll)).check() catch |err|
            log.write(.warn, "The game's HUD is left hidden, as {t}", .{err});
    }
    if (queue.table != null) queue.drop();
    queue = .none;
    if (set_hook.table != null) set_hook.drop();
    set_hook = .none;
    @atomicStore(bool, &posted, false, .release);
    @atomicStore(bool, &wanted, false, .release);
    off = false;
    hidden.deinit(gpa);
    hidden = .empty;
    user_widget = 0;
    construct = 0;
}

/// The game has one UI, so only its own counts.
fn apply(entity: W.EntityId, to: skry.Opt(W.HideHud)) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    @atomicStore(bool, &wanted, to.get() != null, .release);
    if (@atomicRmw(bool, &posted, .Xchg, true, .acq_rel)) return;
    if (queue.table == null or !queue.post(.init(&queue, change))) @atomicStore(bool, &posted, false, .release);
}

/// After an update, on the game thread.
fn change(_: *Skry.Queue) void {
    @atomicStore(bool, &posted, false, .release);
    const want = @atomicLoad(bool, &wanted, .acquire);
    if (want == off) return;
    var nothing: u8 = 0;
    if (want) hideAll() else showAll(&nothing);
}

fn hideAll() void {
    off = true;
    if (set_hook.table != null) set_hook.setEnabled(true);
    hideHud(Scene.worldNow());
    if (user_widget == 0) return;
    for (0..ue.objects.countPlain()) |i| {
        const obj = ue.objects.getPlain(i);
        if (ue.isLive(obj, user_widget)) hideWidget(obj, @intCast(i));
    }
    log.write(.debug, "Hid {d} widgets", .{hidden.items.len});
}

fn showAll(_: *u8) void {
    off = false;
    if (set_hook.table != null) set_hook.setEnabled(false);
    for (hidden.items) |h| if (ue.objects.isAt(h.widget, h.slot) and ue.isLive(h.widget, user_widget)) set(h.widget, h.visibility);
    hidden.clearRetainingCapacity();
    if (hud != 0) if (hudBit()) |bit| if (controllerHud(Scene.worldNow()) == hud) {
        _ = setBit(hud, bit, hud_was);
    };
    hud = 0;
}

/// The player's HUD, unless it's this one already.
fn hideHud(world: usize) void {
    const bit = hudBit() orelse return;
    const now = controllerHud(world);
    if (now == 0 or now == hud) return;
    hud = now;
    hud_was = setBit(now, bit, false);
}

fn controllerHud(world: usize) usize {
    if (world == 0) return 0;
    const got = U.GameplayStatics.GetPlayerController(@ptrFromInt(world), 0).get() catch return 0;
    const controller = @intFromPtr(got orelse return 0);
    return ue.mem.live(usize, controller + declared(U.Hud.myHud_find).?);
}

/// Whether it was set.
fn setBit(at: usize, bit: U.UnrealBit, on: bool) bool {
    const byte: *u8 = @ptrFromInt(at + bit.offset);
    const was = byte.* & bit.mask != 0;
    if (on) byte.* |= bit.mask else byte.* &= ~bit.mask;
    return was;
}

/// One on screen.
fn hideWidget(widget: usize, slot: u32) void {
    // Shown again by the game, or one at a freed one's address
    for (hidden.items, 0..) |h, i| if (h.widget == widget) {
        if (h.slot == slot) return set(widget, Visibility.hidden);
        _ = hidden.swapRemove(i);
        break;
    };
    if (!onScreen(widget)) return;
    const was = U.Widget.GetVisibility(@ptrFromInt(widget)).get() catch return;
    if (!showing(was)) return;
    hidden.append(gpa, .{ .widget = widget, .slot = slot, .visibility = was }) catch return;
    set(widget, Visibility.hidden);
}

/// From `ProcessEvent`'s hook, after the call. Game thread only.
pub fn called(obj: usize, function: usize) void {
    if (!off or construct == 0 or obj == 0) return;
    if (@as(*align(1) const u32, @ptrFromInt(function + object.name)).* != construct) return;
    if (!ue.isLive(obj, user_widget)) return;
    hideWidget(obj, ue.objects.slotOf(obj));
}

/// From the scene after a look, for a new world's HUD. Game thread only.
pub fn step(world: usize) void {
    if (off) hideHud(world);
}

fn declared(find: anytype) ?usize {
    const o = find() orelse return null;
    return if (o.* == 0) null else o.*;
}
