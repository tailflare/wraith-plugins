//! The game's `Speed`, as time dilation over the game's, and pausing the engine's way.

const std = @import("std");
const log = @import("log.zig");
const Reflection = @import("Reflection.zig");
const Natives = @import("Natives.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unreal").Unreal;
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

var api: W.Api = .none;
var ue: *const Reflection = undefined;

var set_hook: W.Hook = .none;
var get_hook: W.Hook = .none;
var set_static: W.Detour(SetStatic) = undefined;
var set_member: W.Detour(SetMember) = undefined;
var getter: W.Detour(Get) = undefined;

var applied: Skry.Owned = .none;
var range: Skry.Owned = .none;

/// Puts ours on after the next update.
var queue: Skry.Queue = .none;

var posted: bool = false;

/// Ours, 0 while paused, and whether there's one, from `apply` on any thread.
var ours: f32 = 1;

var on: bool = false;

/// What the game last asked for, as f32 bits, or `unknown`.
var game: u32 = unknown;

/// The game set its own since ours was last put on.
var fresh: bool = false;

/// The hooks are on. Game thread only, like everything below.
var hooked: bool = false;

/// The world settings ours is on, read by `readRange` on any thread.
var settings: usize = 0;

/// The player state we paused with, if it's ours.
var paused_with: usize = 0;

/// The controller ticking through our pause, and whether it already was.
var ticking: usize = 0;

var ticking_was: bool = false;

/// After the scene's started, in a task, as it waits for the search.
pub fn start(given: W.Api, reflection: *const Reflection) void {
    api = given;
    ue = reflection;
    const o = offsets() orelse return log.write(.err, "Unreal's time dilation isn't there, so the game's speed can't change", .{});
    if (U.GameplayStatics.GetPlayerController_find() == null) return log.write(.err, "Unreal's GetPlayerController isn't there, so the game's speed can't change", .{});
    hookSetter(o.time_dilation);
    hookGetter(o.time_dilation);
    queue = given.phases().queue(W.Update, .after);
    const scene = given.scene();
    range = scene.components(W.SpeedRange).map(.from(readRange), .none, .none);
    scene.components(W.SpeedRange).add(W.game_entity, .{}) catch {};
    applied = scene.components(W.Speed).apply(.from(apply));
}

/// Before the loop stops, as the game's own goes back on the game thread.
pub fn stop() void {
    if (applied.table != null) applied.drop();
    applied = .none;
    if (range.table != null) range.drop();
    range = .none;
    @atomicStore(bool, &on, false, .release);
    if (settings != 0 or hooked) {
        var nothing: u8 = 0;
        api.tasks().within(W.Update, .after, .init(&nothing, leave)) catch |err|
            log.write(.warn, "The game's speed is left as it was, as {t}", .{err});
    }
    if (queue.table != null) queue.drop();
    queue = .none;
    @atomicStore(bool, &posted, false, .release);
    if (set_hook.table != null) set_hook.drop();
    if (get_hook.table != null) get_hook.drop();
    set_hook = .none;
    get_hook = .none;
    @atomicStore(u32, &game, unknown, .release);
    hooked = false;
    @atomicStore(usize, &settings, 0, .release);
}

fn leave(_: *u8) void {
    putOn(&queue);
}

/// What writes `TimeDilation`, from `SetGlobalTimeDilation`'s thunk.
fn hookSetter(offset: usize) void {
    const thunk = nativeOf("SetGlobalTimeDilation") orelse return log.write(.warn, "SetGlobalTimeDilation has no native function, so slow motion the game sets is lost under ours", .{});
    const found = Natives.accessPast(api, thunk, .{ .offset = @intCast(offset), .size = 4, .vtable = Natives.vtableOf(ue, settingsClass()) }) orelse
        return log.write(.warn, "Nothing from SetGlobalTimeDilation writes the time dilation, so slow motion the game sets is lost under ours", .{});
    if (found.depth == 0) return log.write(.warn, "SetGlobalTimeDilation's thunk writes the time dilation itself, so slow motion the game sets is lost under ours", .{});
    // Inlined into the static function, or in the world settings' own
    const hooks = api.hooks();
    const off: W.HookOptions = .{ .direct = true, .enabled = false };
    const static = found.depth == 1;
    const added = if (static)
        hooks.add(SetStatic, @ptrFromInt(found.function), .from(onSetStatic), &set_static, off)
    else
        hooks.add(SetMember, @ptrFromInt(found.function), .from(onSetMember), &set_member, off);
    added catch |err|
        return log.write(.warn, "Can't hook the time dilation's setter, so slow motion the game sets is lost under ours: {s}", .{log.explain(err)});
    set_hook = if (static) set_static.hook else set_member.hook;
    log.write(.info, "The time dilation's set at 0x{x}, in 0x{x}, {d} calls from SetGlobalTimeDilation", .{ found.address, found.function, found.depth });
}

/// What reads `TimeDilation` for `GetGlobalTimeDilation`, so it gives the game's own.
fn hookGetter(offset: usize) void {
    const thunk = nativeOf("GetGlobalTimeDilation") orelse return;
    const found = Natives.accessPast(api, thunk, .{ .offset = @intCast(offset), .size = 4, .reads = true, .writes = false, .vtable = Natives.vtableOf(ue, settingsClass()) }) orelse
        return log.write(.info, "Nothing from GetGlobalTimeDilation reads the time dilation, so the game reads ours on top of its own", .{});
    if (found.depth != 1) return log.write(.info, "GetGlobalTimeDilation reads the time dilation {d} calls in, so the game reads ours on top of its own", .{found.depth});
    api.hooks().add(Get, @ptrFromInt(found.function), .from(onGet), &getter, .{ .direct = true, .enabled = false }) catch |err|
        return log.write(.info, "Can't hook GetGlobalTimeDilation, so the game reads ours on top of its own: {s}", .{log.explain(err)});
    get_hook = getter.hook;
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
    wake();
}

fn wake() void {
    if (@atomicRmw(bool, &posted, .Xchg, true, .acq_rel)) return;
    if (queue.table == null or !queue.post(.init(&queue, putOn))) @atomicStore(bool, &posted, false, .release);
}

/// Paused the engine's way, by the game's menu or by ours. Game thread only.
pub fn paused() bool {
    const at = declared(U.Speed.pauser_find) orelse return false;
    const s = Scene.settingsIn(Scene.worldNow());
    return s != 0 and plain(s + at) != 0;
}

/// After the scene's look, game thread. A new level has new world settings.
pub fn step(world: usize) void {
    if (queue.table == null or !@atomicLoad(bool, &on, .acquire)) return;
    if (Scene.settingsIn(world) != settings) putOn(&queue);
}

/// After an update, on the game thread.
fn putOn(_: *Skry.Queue) void {
    @atomicStore(bool, &posted, false, .release);
    const o = offsets() orelse return;
    const now = Scene.settingsIn(Scene.worldNow());
    const wanted = @atomicLoad(bool, &on, .acquire);
    if (now != settings) {
        // What the game set through the hook is the new world's, else the field
        if (!@atomicRmw(bool, &fresh, .Xchg, false, .acq_rel)) @atomicStore(u32, &game, unknown, .release);
        @atomicStore(usize, &settings, now, .release);
        paused_with = 0;
    }
    if (!wanted) return putBack(o);
    if (settings == 0) return;
    if (!hooked) {
        hooked = true;
        if (set_hook.table != null) set_hook.setEnabled(true);
        if (get_hook.table != null) get_hook.setEnabled(true);
    }
    const at = settings + o.time_dilation;
    if (@atomicLoad(u32, &game, .acquire) == unknown) @atomicStore(u32, &game, @bitCast(field(at)), .release);
    @atomicStore(bool, &fresh, false, .release);
    const g: f32 = @bitCast(@atomicLoad(u32, &game, .acquire));
    const lowest = field(settings + o.min_dilation);
    const highest = field(settings + o.max_dilation);
    setField(at, std.math.clamp(g * factor(), @min(lowest, highest), @max(lowest, highest)));
    if (@atomicLoad(f32, &ours, .acquire) == 0) pause(o) else unpause(o);
}

/// The game's own back, our pause off and the hooks too.
fn putBack(o: Offsets) void {
    if (hooked) {
        hooked = false;
        if (set_hook.table != null) set_hook.setEnabled(false);
        if (get_hook.table != null) get_hook.setEnabled(false);
    }
    if (settings == 0) return;
    const g = @atomicRmw(u32, &game, .Xchg, unknown, .acq_rel);
    if (g != unknown) setField(settings + o.time_dilation, @bitCast(g));
    unpause(o);
    @atomicStore(usize, &settings, 0, .release);
}

/// The engine's pause, as the local player, unless someone's paused it already.
fn pause(o: Offsets) void {
    const controller = playerController() orelse return;
    const pauser_at = settings + o.pauser;
    if (plain(pauser_at) == 0) {
        const state = plain(controller + o.player_state);
        if (state != 0) {
            setPlain(pauser_at, state);
            paused_with = state;
        }
    }
    keep(controller, o.full_tick);
}

fn unpause(o: Offsets) void {
    if (paused_with != 0 and plain(settings + o.pauser) == paused_with) setPlain(settings + o.pauser, 0);
    paused_with = 0;
    unkeep(o.full_tick);
}

/// Keeps the controller, and with it the camera, going through the pause.
fn keep(controller: usize, bit: U.UnrealBit) void {
    if (controller == ticking) return;
    unkeep(bit);
    const at: *u8 = @ptrFromInt(controller + bit.offset);
    ticking = controller;
    ticking_was = at.* & bit.mask != 0;
    at.* |= bit.mask;
}

fn unkeep(bit: U.UnrealBit) void {
    defer ticking = 0;
    if (ticking == 0 or ticking_was or !ue.objects.isObjectPlain(ticking)) return;
    const at: *u8 = @ptrFromInt(ticking + bit.offset);
    at.* &= ~bit.mask;
}

fn playerController() ?usize {
    const world = Scene.worldNow();
    if (world == 0) return null;
    const got = U.GameplayStatics.GetPlayerController(@ptrFromInt(world), 0).get() catch return null;
    return @intFromPtr(got orelse return null);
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

/// From the world settings ours is on, read safely, as any thread asks.
fn readRange(_: W.EntityId, into: *W.SpeedRange) bool {
    const o = offsets() orelse return false;
    const s = @atomicLoad(usize, &settings, .acquire);
    const lowest = if (s != 0) ue.mem.read(f32, s + o.min_dilation) orelse 0.0001 else 0.0001;
    const highest = if (s != 0) ue.mem.read(f32, s + o.max_dilation) orelse 20 else 20;
    into.* = .{ .min = lowest, .max = highest, .pauses = true };
    return true;
}

const Offsets = struct { time_dilation: usize, min_dilation: usize, max_dilation: usize, pauser: usize, player_state: usize, full_tick: U.UnrealBit };

fn offsets() ?Offsets {
    const bit = (U.Speed.fullTick_find() orelse return null).*;
    if (bit.mask == 0) return null;
    return .{
        .time_dilation = declared(U.Speed.timeDilation_find) orelse return null,
        .min_dilation = declared(U.Speed.minDilation_find) orelse return null,
        .max_dilation = declared(U.Speed.maxDilation_find) orelse return null,
        .pauser = declared(U.Speed.pauser_find) orelse return null,
        .player_state = declared(U.Speed.playerState_find) orelse return null,
        .full_tick = bit,
    };
}

fn declared(find: anytype) ?usize {
    const o = find() orelse return null;
    return if (o.* == 0) null else o.*;
}

fn field(at: usize) f32 {
    return @as(*align(1) const f32, @ptrFromInt(at)).*;
}

fn setField(at: usize, value: f32) void {
    @as(*align(1) f32, @ptrFromInt(at)).* = value;
}

fn plain(at: usize) usize {
    return @as(*align(1) const usize, @ptrFromInt(at)).*;
}

fn setPlain(at: usize, value: usize) void {
    @as(*align(1) usize, @ptrFromInt(at)).* = value;
}

/// `AWorldSettings`, whose setter's virtual.
fn settingsClass() usize {
    var class: [1]usize = undefined;
    ue.findIn("/Script/Engine", &.{"WorldSettings"}, &class);
    return class[0];
}

/// A `GameplayStatics` function's native function.
fn nativeOf(name: []const u8) ?usize {
    var class: [1]usize = undefined;
    ue.findIn("/Script/Engine", &.{"GameplayStatics"}, &class);
    if (class[0] == 0) return null;
    return Natives.of(api, ue, ue.functionNamed(class[0], name) orelse return null);
}
