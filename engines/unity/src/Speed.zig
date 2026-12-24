//! The game's `Speed`, through `Time.timeScale`, on top of the game's, which it still reads.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const Declared = @import("unityplugin").UnityPlugin.Speed;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Set = sdk.hooks.FnOf(@TypeOf(Declared.setTimeScale_find()));
const Get = sdk.hooks.FnOf(@TypeOf(Declared.getTimeScale_find()));

/// Unity won't go past it.
const max_scale = 100;

/// For `game`, before the main thread's read what the game has.
const unknown = std.math.maxInt(u32);

var setter: W.Detour(Set) = .{ .hook = .none, .original = undefined };
var getter: W.Detour(Get) = .{ .hook = .none, .original = undefined };

var applied: Skry.Owned = .none;

/// Puts ours on after the next update.
var putting: W.AskedWork = .none;

/// Ours, from `apply` on any thread.
var ours: f32 = 1;

/// The hooks are on, while there's a speed of ours.
var on: bool = false;

/// What the game last asked for, as f32 bits, or `unknown`.
var game: u32 = unknown;

/// After the loop's started. If this Unity's missing its time scale, the game's speed can't change.
pub fn start(given: W.Api) void {
    const set = Declared.setTimeScale_find();
    const get = Declared.getTimeScale_find();
    if (set == null or get == null) return sdk.log.write(.info, "This Unity has no time scale, so the game's speed can't change", .{});
    // Off till there's a speed of ours
    const without = "its speed can't change";
    if (!sdk.hooks.add(Set, set, onSet, &setter, without, .{ .enabled = false })) return;
    if (!sdk.hooks.add(Get, get, onGet, &getter, without, .{ .enabled = false })) return sdk.drop(&setter.hook);
    putting = given.phases().whenAsked(W.Update, .after, .from(putOn));
    const scene = given.scene();
    scene.components(W.SpeedRange).give(W.game_entity, .{ .min = 0, .max = max_scale, .pauses = true }) catch {};
    applied = scene.components(W.Speed).apply(.from(apply));
}

/// Puts the game's back, from here, as the plugin's hooks are off while it stops.
pub fn stop() void {
    sdk.drop(&applied);
    sdk.drop(&putting);
    if (setter.hook.table == null) return;
    putBack();
    sdk.drop(&setter.hook);
    sdk.drop(&getter.hook);
    @atomicStore(u32, &game, unknown, .release);
    @atomicStore(bool, &on, false, .release);
}

/// From Wraith on any thread, null once it's gone or another plugin applies speed.
fn apply(entity: W.EntityId, value: ?W.Speed) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    const to = value orelse {
        putBack();
        if (@atomicRmw(bool, &on, .Xchg, false, .acq_rel)) {
            setter.hook.setEnabled(false);
            getter.hook.setEnabled(false);
        }
        return;
    };
    @atomicStore(f32, &ours, if (to.paused) 0 else @floatCast(@max(to.simulation, 0)), .release);
    if (!@atomicRmw(bool, &on, .Xchg, true, .acq_rel)) {
        // The game may have set it while the hooks were off
        @atomicStore(u32, &game, unknown, .release);
        setter.hook.setEnabled(true);
        getter.hook.setEnabled(true);
    }
    if (putting.table != null) putting.ask();
}

/// After an update, on the main thread.
fn putOn() void {
    var pending: u8 = 0;
    // Before it's set, what's there is the game's
    if (@atomicLoad(u32, &game, .acquire) == unknown) @atomicStore(u32, &game, @bitCast(getter.original(&pending)), .release);
    setter.original(scaled(@bitCast(@atomicLoad(u32, &game, .acquire)), @atomicLoad(f32, &ours, .acquire)), &pending);
}

/// The game's own, if ours was on. A plain value, so any thread.
fn putBack() void {
    const was = @atomicRmw(f32, &ours, .Xchg, 1, .acq_rel);
    const g = @atomicLoad(u32, &game, .acquire);
    if (g == unknown or was == 1) return;
    var pending: u8 = 0;
    setter.original(@bitCast(g), &pending);
}

fn onSet(value: f32, pending: *u8) callconv(.c) void {
    @atomicStore(u32, &game, @bitCast(value), .release);
    setter.original(scaled(value, @atomicLoad(f32, &ours, .acquire)), pending);
}

/// The game reading it gets its own.
fn onGet(pending: *u8) callconv(.c) f32 {
    const g = @atomicLoad(u32, &game, .acquire);
    return if (g == unknown) getter.original(pending) else @bitCast(g);
}

fn scaled(value: f32, by: f32) f32 {
    if (std.math.isNan(value)) return value;
    return std.math.clamp(value * by, 0, max_scale);
}
