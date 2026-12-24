//! Hides the game's HUD and on-screen widgets, and hides again what the game shows meanwhile.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Loop = @import("Loop.zig");
const Natives = @import("Natives.zig");
const Reflection = @import("Reflection.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const gpa = sdk.allocator;
const object = Reflection.object;

/// `ESlateVisibility`.
const Visibility = struct {
    const visible = 0;
    const hidden = 2;
    const hit_test_invisible = 3;
    const self_hit_test_invisible = 4;
};

var ue: *const Reflection = undefined;
var applied: Skry.Owned = .none;

/// The native `SetVisibility`, on only while hidden.
var setter: W.Detour(SetVisibility) = .{ .hook = .none, .original = undefined };

const SetVisibility = fn (widget: usize, visibility: u8) callconv(skry.thiscall) void;

/// Hides or shows after the next update.
var changing: W.AskedWork = .none;

/// What `apply` asked, on any thread.
var wanted: bool = false;

// Game thread only from here down

var off: bool = false;

/// `UserWidget`.
var user_widget: usize = 0;

/// `Construct`'s name, by index.
var construct: u32 = 0;

/// The HUD hidden, and whether it was shown.
var hud: ?*U.HUD = null;

var hud_was: bool = false;

/// Widgets hidden, and how they were.
var hidden: std.ArrayList(Hidden) = .empty;

/// Ours is calling `SetVisibility`, so the hook lets it through.
var setting: bool = false;

const Hidden = struct { widget: usize, slot: u32, visibility: u8 };

/// After the loop's started.
pub fn start(given: W.Api, reflection: *const Reflection) void {
    ue = reflection;
    const class = ue.objectIn("/Script/UMG", "UserWidget");
    if (canWidgets(class)) {
        user_widget = class;
        if (ue.functionNamed(user_widget, "Construct")) |f| construct = (ue.readName(f + object.name) orelse return).index;
        hookSet();
    }
    if (user_widget == 0 and !hasHud()) return sdk.log.write(.info, "Unreal's HUD and widgets aren't there, so the HUD can't be hidden", .{});
    changing = given.phases().whenAsked(W.Update, .after, .from(change));
    applied = given.scene().components(W.HideHud).apply(.from(apply));
}

fn canWidgets(class: usize) bool {
    return class != 0 and U.Widget.GetVisibility_find() != null and U.Widget.SetVisibility_find() != null and U.UserWidget.IsInViewport_find() != null;
}

/// What writes a widget's visibility, from `SetVisibility`'s thunk through the user widget's vtable.
fn hookSet() void {
    const place = U.Widget.Visibility_place_find() orelse return sdk.log.write(.info, "Widget:Visibility isn't there, so widgets the game shows again stay shown", .{});
    const widget = ue.objectIn("/Script/UMG", "Widget");
    const function = if (widget != 0) ue.functionNamed(widget, "SetVisibility") else null;
    const thunk = Natives.of(ue, function orelse return) orelse
        return sdk.log.write(.warn, "SetVisibility has no native function, so widgets the game shows again stay shown", .{});
    const found = Natives.accessFrom(thunk, .{ .offset = @intCast(place.offset), .size = 1, .vtable = Natives.vtableOf(ue, user_widget) }) orelse
        return sdk.log.write(.warn, "Nothing from SetVisibility writes a widget's visibility, so widgets the game shows again stay shown", .{});
    if (found.depth == 0) return sdk.log.write(.warn, "SetVisibility's thunk writes the visibility itself, so widgets the game shows again stay shown", .{});
    if (!sdk.hooks.add(SetVisibility, @ptrFromInt(found.function), onSet, &setter, "widgets the game shows again stay shown", .{ .enabled = false })) return;
    sdk.log.write(.info, "Widgets' visibility is set at 0x{x}, in 0x{x}, {d} calls from SetVisibility", .{ found.address, found.function, found.depth });
}

fn onSet(widget: usize, to: u8) callconv(skry.thiscall) void {
    setter.original(widget, shown(widget, to));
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
    const top = U.Widget.Slot_place_find() != null and U.Widget.Slot(@ptrFromInt(widget)) == null;
    return top or (U.UserWidget.IsInViewport(@ptrFromInt(widget)).get() catch false);
}

fn hasHud() bool {
    return U.PlayerController.MyHUD_place_find() != null and U.HUD.bShowHUD_place_find() != null and U.GameplayStatics.GetPlayerController_find() != null;
}

/// Before the loop stops, as what was hidden is shown on the game thread.
pub fn stop() void {
    sdk.drop(&applied);
    if (off) sdk.api.tasks().within(W.Update, .after, .from(showAll)) catch |err|
        sdk.log.write(.warn, "The game's HUD is left hidden, as {t}", .{err});
    sdk.drop(&changing);
    sdk.drop(&setter.hook);
    @atomicStore(bool, &wanted, false, .release);
    off = false;
    hidden.deinit(gpa);
    hidden = .empty;
    user_widget = 0;
    construct = 0;
}

/// The game has one UI, so only its own counts.
fn apply(entity: W.EntityId, to: ?W.HideHud) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    @atomicStore(bool, &wanted, to != null, .release);
    if (changing.table != null) changing.ask();
}

/// After an update, on the game thread.
fn change() void {
    const want = @atomicLoad(bool, &wanted, .acquire);
    if (want == off) return;
    if (want) hideAll() else showAll();
}

fn hideAll() void {
    off = true;
    if (setter.hook.table != null) setter.hook.setEnabled(true);
    hideHud(Scene.worldNow());
    if (user_widget == 0) return;
    for (0..ue.objects.countPlain()) |i| {
        const obj = ue.objects.getPlain(i);
        if (ue.isLive(obj, user_widget)) hideWidget(obj, @intCast(i));
    }
    sdk.log.write(.debug, "Hid {d} widgets", .{hidden.items.len});
}

fn showAll() void {
    off = false;
    if (setter.hook.table != null) setter.hook.setEnabled(false);
    for (hidden.items) |h| if (ue.objects.isAt(h.widget, h.slot) and ue.isLive(h.widget, user_widget)) set(h.widget, h.visibility);
    hidden.clearRetainingCapacity();
    if (hud) |h| if (controllerHud(Scene.worldNow()) == h) h.bShowHUD_set(hud_was);
    hud = null;
}

/// The player's HUD, unless it's this one already.
fn hideHud(world: ?*U.World) void {
    const now = controllerHud(world) orelse return;
    if (now == hud) return;
    hud = now;
    hud_was = now.bShowHUD();
    now.bShowHUD_set(false);
}

fn controllerHud(world: ?*U.World) ?*U.HUD {
    if (world == null or !hasHud()) return null;
    const controller = U.GameplayStatics.GetPlayerController(@ptrCast(world), 0).get() catch return null;
    return (controller orelse return null).MyHUD();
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
    if (ue.mem.live(u32, function + object.name) != construct) return;
    if (!ue.isLive(obj, user_widget)) return;
    hideWidget(obj, ue.objects.slotOf(obj));
}

/// From the scene after a look, for a new world's HUD. Game thread only.
pub fn step(world: ?*U.World) void {
    if (off) hideHud(world);
}
