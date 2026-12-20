//! The game's `Speed`, through `Time.timeScale`, on top of the game's, which it still reads.

const std = @import("std");
const Engine = @import("Engine.zig");
const log = @import("log.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// Unity's calls, with Unity 7's pending exception flag, which those before it don't take.
const Set = fn (value: f32, pending: *u8) callconv(.c) void;

const Get = fn (pending: *u8) callconv(.c) f32;

/// Unity won't go past it.
const max_scale = 100;

/// For `game`, before the main thread's read what the game has.
const unknown = std.math.maxInt(u32);

var set_hook: W.Hook = .none;
var get_hook: W.Hook = .none;
var set_original: usize = 0;
var get_original: usize = 0;

var applied: Skry.Owned = .none;
var range: Skry.Owned = .none;

/// Puts ours on after the next update.
var queue: Skry.Queue = .none;

var posted: bool = false;

/// Ours, from `apply` on any thread.
var ours: f32 = 1;

/// The hooks are on, while there's a speed of ours.
var on: bool = false;

/// What the game last asked for, as f32 bits, or `unknown`.
var game: u32 = unknown;

/// After the loop's started. If this Unity's missing its time scale, the game's speed can't change.
pub fn start(given: W.Api, runtime: W.ManagedRuntime) void {
    const set_at = Engine.addressOf(runtime, "UnityEngine.Time::set_timeScale_Injected") orelse Engine.addressOf(runtime, "UnityEngine.Time::set_timeScale");
    const get_at = Engine.addressOf(runtime, "UnityEngine.Time::get_timeScale_Injected") orelse Engine.addressOf(runtime, "UnityEngine.Time::get_timeScale");
    if (set_at == null or get_at == null) return log.write(.info, "This Unity has no time scale, so the game's speed can't change", .{});
    const hooks = given.hooks();
    set_hook = hooks.add(set_at.?, @intFromPtr(&onSet), .{ .original = &set_original, .direct = true }).get() catch |err|
        return log.write(.warn, "Can't hook Unity's time scale, so the game's speed can't change: {s}", .{log.explain(err)});
    get_hook = hooks.add(get_at.?, @intFromPtr(&onGet), .{ .original = &get_original, .direct = true }).get() catch |err| {
        set_hook.drop();
        set_hook = .none;
        return log.write(.warn, "Can't hook Unity's time scale, so the game's speed can't change: {s}", .{log.explain(err)});
    };
    // Off till there's a speed of ours
    set_hook.setEnabled(false);
    get_hook.setEnabled(false);
    queue = given.phases().queue(W.Update, .after);
    const scene = given.scene();
    range = scene.components(W.SpeedRange).map(.from(readRange), .none, .none);
    _ = scene.components(W.SpeedRange).add(W.game_entity, .{});
    applied = scene.components(W.Speed).apply(.from(apply));
}

/// Puts the game's back, from here, as the plugin's hooks are off while it stops.
pub fn stop() void {
    if (applied.table != null) applied.drop();
    applied = .none;
    if (range.table != null) range.drop();
    range = .none;
    if (queue.table != null) queue.drop();
    queue = .none;
    @atomicStore(bool, &posted, false, .release);
    if (set_hook.table == null) return;
    putBack();
    set_hook.drop();
    get_hook.drop();
    set_hook = .none;
    get_hook = .none;
    @atomicStore(u32, &game, unknown, .release);
    @atomicStore(bool, &on, false, .release);
}

/// From Wraith on any thread, null once it's gone or another plugin applies speed.
fn apply(entity: W.EntityId, value: skry.Opt(W.Speed)) W.SceneError.Error!void {
    if (entity != W.game_entity) return;
    const to = value.get() orelse {
        putBack();
        if (@atomicRmw(bool, &on, .Xchg, false, .acq_rel)) {
            set_hook.setEnabled(false);
            get_hook.setEnabled(false);
        }
        return;
    };
    @atomicStore(f32, &ours, if (to.paused) 0 else @floatCast(@max(to.simulation, 0)), .release);
    if (!@atomicRmw(bool, &on, .Xchg, true, .acq_rel)) {
        // The game may have set it while the hooks were off
        @atomicStore(u32, &game, unknown, .release);
        set_hook.setEnabled(true);
        get_hook.setEnabled(true);
    }
    wake();
}

fn wake() void {
    if (@atomicRmw(bool, &posted, .Xchg, true, .acq_rel)) return;
    if (queue.table == null or !queue.post(.init(&queue, putOn))) @atomicStore(bool, &posted, false, .release);
}

/// After an update, on the main thread.
fn putOn(_: *Skry.Queue) void {
    @atomicStore(bool, &posted, false, .release);
    var pending: u8 = 0;
    // Before it's set, what's there is the game's
    if (@atomicLoad(u32, &game, .acquire) == unknown) @atomicStore(u32, &game, @bitCast(original(Get, get_original)(&pending)), .release);
    original(Set, set_original)(scaled(@bitCast(@atomicLoad(u32, &game, .acquire)), @atomicLoad(f32, &ours, .acquire)), &pending);
}

/// The game's own, if ours was on. A plain value, so any thread.
fn putBack() void {
    const was = @atomicRmw(f32, &ours, .Xchg, 1, .acq_rel);
    const g = @atomicLoad(u32, &game, .acquire);
    if (g == unknown or was == 1) return;
    var pending: u8 = 0;
    original(Set, set_original)(@bitCast(g), &pending);
}

fn original(comptime F: type, at: usize) *const F {
    return @ptrFromInt(at);
}

fn onSet(value: f32, pending: *u8) callconv(.c) void {
    @atomicStore(u32, &game, @bitCast(value), .release);
    original(Set, set_original)(scaled(value, @atomicLoad(f32, &ours, .acquire)), pending);
}

/// The game reading it gets its own.
fn onGet(pending: *u8) callconv(.c) f32 {
    const g = @atomicLoad(u32, &game, .acquire);
    return if (g == unknown) original(Get, get_original)(pending) else @bitCast(g);
}

fn scaled(value: f32, by: f32) f32 {
    if (std.math.isNan(value)) return value;
    return std.math.clamp(value * by, 0, max_scale);
}

fn readRange(_: W.EntityId, into: *W.SpeedRange) bool {
    into.* = .{ .min = 0, .max = max_scale, .pauses = true };
    return true;
}
