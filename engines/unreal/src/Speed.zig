//! The game's `Speed`, as time dilation over the game's, and pausing the engine's way.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Reflection = @import("Reflection.zig");
const Natives = @import("Natives.zig");
const Loop = @import("Loop.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// `AWorldSettings::SetTimeDilation`, which gives back what it set.
const SetMember = fn (settings: usize, value: f32) callconv(skry.thiscall) f32;

/// `UGameplayStatics::SetGlobalTimeDilation`, with the setter inlined.
const SetStatic = fn (context: usize, value: f32) callconv(.c) void;

/// `UGameplayStatics::GetGlobalTimeDilation`.
const Get = fn (context: usize) callconv(.c) f32;

/// For `game`, before what the game has is read.
const unknown = std.math.maxInt(u32);

var ue: *const Reflection = undefined;

/// Only one of these is hooked, as `set_hook`.
var set_static: W.Detour(SetStatic) = .{ .hook = .none, .original = undefined };

var set_member: W.Detour(SetMember) = .{ .hook = .none, .original = undefined };
var set_hook: W.Hook = .none;
var getter: W.Detour(Get) = .{ .hook = .none, .original = undefined };

var applied: Skry.Owned = .none;
var range: Skry.Owned = .none;

/// The world settings' range, over it.
var on_settings: Skry.Owned = .none;

/// Puts ours on after the next update.
var putting: W.AskedWork = .none;

/// Ours, 0 while paused, and whether there's one, from `apply` on any thread.
var ours: f32 = 1;

var on: bool = false;

/// What the game last asked for, as f32 bits, or `unknown`.
var game: u32 = unknown;

/// The game set its own since ours was last put on.
var fresh: bool = false;

/// The hooks are on. Game thread only, like everything below.
var hooked: bool = false;

/// The world settings ours is on.
var settings: ?*U.WorldSettings = null;

/// The player state we paused with, if it's ours.
var paused_with: ?*U.Object = null;

/// The controller ticking through our pause, and whether it already was.
var ticking: ?*U.PlayerController = null;

var ticking_was: bool = false;

/// After the scene's started, in a task, as it waits for the search.
pub fn start(given: W.Api, reflection: *const Reflection) void {
    ue = reflection;
    const dilation = if (hasAll()) U.WorldSettings.TimeDilation_place_find().?.offset else return sdk.log.write(.err, "Unreal's time dilation isn't there, so the game's speed can't change", .{});
    if (U.GameplayStatics.GetPlayerController_find() == null) return sdk.log.write(.err, "Unreal's GetPlayerController isn't there, so the game's speed can't change", .{});
    hookSetter(dilation);
    hookGetter(dilation);
    putting = given.phases().whenAsked(W.Update, .after, .from(putOn));
    const scene = given.scene();
    range = scene.components(W.SpeedRange).map(.from(readRange)).asOwned();
    on_settings = scene.objects(U.WorldSettings).find(.from(settingsOf));
    scene.components(W.SpeedRange).add(W.game_entity, .{}) catch {};
    applied = scene.components(W.Speed).apply(.from(apply));
}

/// Before the loop stops, as the game's own goes back on the game thread.
pub fn stop() void {
    sdk.drop(&applied);
    sdk.drop(&range);
    sdk.drop(&on_settings);
    @atomicStore(bool, &on, false, .release);
    if (settings != null or hooked) sdk.api.tasks().within(W.Update, .after, .from(putOn)) catch |err|
        sdk.log.write(.warn, "The game's speed is left as it was, as {t}", .{err});
    sdk.drop(&putting);
    sdk.drop(&set_hook);
    sdk.drop(&getter.hook);
    @atomicStore(u32, &game, unknown, .release);
    hooked = false;
    settings = null;
}

/// What writes `TimeDilation`, from `SetGlobalTimeDilation`'s thunk.
fn hookSetter(offset: usize) void {
    const thunk = nativeOf("SetGlobalTimeDilation") orelse return sdk.log.write(.warn, "SetGlobalTimeDilation has no native function, so slow motion the game sets is lost under ours", .{});
    const found = Natives.accessPast(thunk, .{ .offset = @intCast(offset), .size = 4, .vtable = settingsVtable() }) orelse
        return sdk.log.write(.warn, "Nothing from SetGlobalTimeDilation writes the time dilation, so slow motion the game sets is lost under ours", .{});
    if (found.depth == 0) return sdk.log.write(.warn, "SetGlobalTimeDilation's thunk writes the time dilation itself, so slow motion the game sets is lost under ours", .{});
    const without = "slow motion the game sets is lost under ours";
    // Inlined into the static function, or in the world settings' own
    if (found.depth == 1) {
        if (!sdk.hooks.add(SetStatic, @ptrFromInt(found.function), onSetStatic, &set_static, without, .{ .enabled = false })) return;
        set_hook = set_static.hook;
    } else {
        if (!sdk.hooks.add(SetMember, @ptrFromInt(found.function), onSetMember, &set_member, without, .{ .enabled = false })) return;
        set_hook = set_member.hook;
    }
    sdk.log.write(.info, "The time dilation's set at 0x{x}, in 0x{x}, {d} calls from SetGlobalTimeDilation", .{ found.address, found.function, found.depth });
}

/// What reads `TimeDilation` for `GetGlobalTimeDilation`, so it gives the game's own.
fn hookGetter(offset: usize) void {
    const thunk = nativeOf("GetGlobalTimeDilation") orelse return;
    const found = Natives.accessPast(thunk, .{ .offset = @intCast(offset), .size = 4, .reads = true, .writes = false, .vtable = settingsVtable() }) orelse
        return sdk.log.write(.info, "Nothing from GetGlobalTimeDilation reads the time dilation, so the game reads ours on top of its own", .{});
    if (found.depth != 1) return sdk.log.write(.info, "GetGlobalTimeDilation reads the time dilation {d} calls in, so the game reads ours on top of its own", .{found.depth});
    _ = sdk.hooks.add(Get, @ptrFromInt(found.function), onGet, &getter, "the game reads our speed on top of its own", .{ .enabled = false });
}

/// From Wraith on any thread, null once it's gone or another plugin applies speed.
fn apply(entity: W.EntityId, value: ?W.Speed) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    if (value) |to| {
        @atomicStore(f32, &ours, if (to.paused) 0 else @floatCast(@max(to.simulation, 0)), .release);
        @atomicStore(bool, &on, true, .release);
    } else {
        @atomicStore(f32, &ours, 1, .release);
        @atomicStore(bool, &on, false, .release);
    }
    if (putting.table != null) putting.ask();
}

/// Paused the engine's way, by the game's menu or by ours. Game thread only.
pub fn paused() bool {
    const s = Scene.settingsIn(Scene.worldNow()) orelse return false;
    return s.PauserPlayerState() != null;
}

/// After the scene's look, game thread. A new level has new world settings.
pub fn step(world: ?*U.World) void {
    if (putting.table == null or !@atomicLoad(bool, &on, .acquire)) return;
    if (Scene.settingsIn(world) != settings) putOn();
}

/// After an update, on the game thread.
fn putOn() void {
    if (!hasAll()) return;
    const now = Scene.settingsIn(Scene.worldNow());
    const wanted = @atomicLoad(bool, &on, .acquire);
    if (now != settings) {
        // What the game set through the hook is the new world's, else the field
        if (!@atomicRmw(bool, &fresh, .Xchg, false, .acq_rel)) @atomicStore(u32, &game, unknown, .release);
        settings = now;
        sdk.api.scene().components(W.SpeedRange).reread(W.game_entity);
        paused_with = null;
    }
    if (!wanted) return putBack();
    const s = settings orelse return;
    if (!hooked) enableHooks(true);
    if (@atomicLoad(u32, &game, .acquire) == unknown) @atomicStore(u32, &game, @bitCast(s.TimeDilation()), .release);
    @atomicStore(bool, &fresh, false, .release);
    const g: f32 = @bitCast(@atomicLoad(u32, &game, .acquire));
    const lowest = s.MinGlobalTimeDilation();
    const highest = s.MaxGlobalTimeDilation();
    s.TimeDilation_set(std.math.clamp(g * factor(), @min(lowest, highest), @max(lowest, highest)));
    if (@atomicLoad(f32, &ours, .acquire) == 0) pause(s) else unpause();
}

/// The game's own back, our pause off and the hooks too.
fn putBack() void {
    if (hooked) enableHooks(false);
    const s = settings orelse return;
    const g = @atomicRmw(u32, &game, .Xchg, unknown, .acq_rel);
    if (g != unknown) s.TimeDilation_set(@bitCast(g));
    unpause();
    settings = null;
}

fn enableHooks(to: bool) void {
    hooked = to;
    if (set_hook.table != null) set_hook.setEnabled(to);
    if (getter.hook.table != null) getter.hook.setEnabled(to);
}

/// The engine's pause, as the local player, unless someone's paused it already.
fn pause(s: *U.WorldSettings) void {
    const controller = playerController() orelse return sdk.log.write(.warn, "There's no player controller, so the game isn't paused", .{});
    if (s.PauserPlayerState() == null) if (controller.PlayerState()) |state| {
        s.PauserPlayerState_set(state);
        paused_with = state;
    };
    keep(controller);
}

fn unpause() void {
    if (paused_with != null) if (settings) |s| {
        if (s.PauserPlayerState() == paused_with) s.PauserPlayerState_set(null);
    };
    paused_with = null;
    unkeep();
}

/// Keeps the controller, and with it the camera, going through the pause.
fn keep(controller: *U.PlayerController) void {
    if (controller == ticking) return;
    unkeep();
    ticking = controller;
    ticking_was = controller.bShouldPerformFullTickWhenPaused();
    controller.bShouldPerformFullTickWhenPaused_set(true);
}

fn unkeep() void {
    defer ticking = null;
    const controller = ticking orelse return;
    if (!ticking_was and ue.objects.isObjectPlain(@intFromPtr(controller))) controller.bShouldPerformFullTickWhenPaused_set(false);
}

fn playerController() ?*U.PlayerController {
    const world = Scene.worldNow() orelse return null;
    return U.GameplayStatics.GetPlayerController(@ptrCast(world), 0).get() catch null;
}

/// What ours multiplies the dilation by, 1 while paused, as the pause stops it.
fn factor() f32 {
    const s = @atomicLoad(f32, &ours, .acquire);
    return if (s == 0) 1 else s;
}

fn onSetStatic(context: usize, value: f32) callconv(.c) void {
    saw(value);
    set_static.original(context, value * factor());
}

/// Gives back what the game's own would be.
fn onSetMember(world_settings: usize, value: f32) callconv(skry.thiscall) f32 {
    saw(value);
    const by = factor();
    return set_member.original(world_settings, value * by) / by;
}

fn saw(value: f32) void {
    @atomicStore(u32, &game, @bitCast(value), .release);
    @atomicStore(bool, &fresh, true, .release);
}

/// The game reading it gets its own.
fn onGet(context: usize) callconv(.c) f32 {
    const g = @atomicLoad(u32, &game, .acquire);
    return if (g == unknown) getter.original(context) else @bitCast(g);
}

/// The engine's own, over which the world settings' go.
fn readRange(_: W.EntityId, into: *W.SpeedRange) bool {
    into.* = .{ .min = 0.0001, .max = 20, .pauses = true };
    return true;
}

fn settingsOf(entity: W.EntityId) ?*U.WorldSettings {
    if (entity != W.game_entity or !Loop.onGameThread()) return null;
    return Scene.settingsIn(Scene.worldNow());
}

/// What the speed and its pause need.
fn hasAll() bool {
    const w = U.WorldSettings;
    return w.TimeDilation_place_find() != null and w.MinGlobalTimeDilation_place_find() != null and w.MaxGlobalTimeDilation_place_find() != null and
        w.PauserPlayerState_place_find() != null and U.Controller.PlayerState_place_find() != null and
        U.PlayerController.bShouldPerformFullTickWhenPaused_place_find() != null;
}

/// `AWorldSettings`', as its setter's virtual.
fn settingsVtable() usize {
    return Natives.vtableOf(ue, ue.objectIn("/Script/Engine", "WorldSettings"));
}

/// A `GameplayStatics` function's native function.
fn nativeOf(name: []const u8) ?usize {
    const class = ue.objectIn("/Script/Engine", "GameplayStatics");
    if (class == 0) return null;
    return Natives.of(ue, ue.functionNamed(class, name) orelse return null);
}
