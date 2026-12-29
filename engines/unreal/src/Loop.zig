//! Provides `Update` on the game thread, between our camera modifier's calls.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Assets = @import("Assets.zig");
const Camera = @import("Camera.zig");
const Hud = @import("Hud.zig");
const Posing = @import("Posing.zig");
const Scene = @import("Scene.zig");
const W = @import("wraith").Wraith;
const Skry = @import("wraith").Skry;
const U = @import("unrealplugin").UnrealPlugin;

const ProcessEventFn = @import("process_event.zig").ProcessEventFn;

const io = sdk.io;

const Loop = @This();

phase: W.ProvidedPhase = .none,

/// Has the scene read in `ReadScene`.
reads: Skry.Owned = .none,

/// There before the detour's first call.
var provided: W.ProvidedPhase = .none;

/// `Update`'s begun and not yet ended. Game thread only.
var open = false;

var phases: W.Phases = .none;
var process_event_hook: W.Detour(ProcessEventFn) = .{ .hook = .none, .original = undefined };

/// Whether `ProcessEvent`'s hooked.
var hooked = false;

/// The thread calling `ProcessEvent` most, 0 till it's picked.
var game_thread: std.Thread.Id = 0;

/// Under `voting`.
var votes: Votes = .{};

var voting: std.Io.Mutex = .init;

/// `Render`'s rounds at the last update. Game thread only.
var last_round: u64 = 0;

/// Our modifier's run, so the next call begins `Update`. Game thread only.
var frame_done = false;

/// `Render`'s rounds at the modifier's last call.
var driven_round: u64 = 0;

/// Frames shown without the modifier before they begin updates instead.
const fallback_after = 2;

/// In an update, so calls from it don't start another. Game thread only.
var ticking = false;

/// Whether `Update`'s begun since the loop started.
var began = false;

/// Hooks `process_event`, and provides `Update` from it if no other plugin does.
pub fn start(l: *Loop, api: W.Api, process_event: usize) void {
    phases = api.phases();
    l.phase = phases.provide(W.Update);
    provided = l.phase;
    l.reads = api.scene().readIn(U.ReadScene, .on);
    if (!sdk.hooks.add(ProcessEventFn, @ptrFromInt(process_event), detour, &process_event_hook, "Unreal's functions can't be called", .{})) return l.stop();
    @atomicStore(bool, &hooked, true, .release);
    sdk.log.write(.info, "Hooked ProcessEvent at 0x{x}", .{process_event});
}

/// Waits for the current calls.
pub fn stop(l: *Loop) void {
    sdk.drop(&process_event_hook.hook);
    sdk.drop(&l.reads);
    sdk.drop(&l.phase);
    provided = .none;
    began = false;
    @atomicStore(bool, &hooked, false, .release);
}

/// Whether `ProcessEvent`'s hooked, so calls can be made.
pub fn running() bool {
    return @atomicLoad(bool, &hooked, .acquire);
}

pub fn onGameThread() bool {
    const id = @atomicLoad(std.Thread.Id, &game_thread, .acquire);
    return id != 0 and id == std.Thread.getCurrentId();
}

/// Calls a UFunction. Game thread only.
pub fn call(object: usize, function: usize, params: ?*anyopaque) void {
    process_event_hook.original(object, function, params);
}

fn detour(object: usize, function: usize, params: ?*anyopaque) callconv(@import("skry").skry.thiscall) void {
    maybeUpdate();
    Scene.saw(function);
    call(object, function, params);
    Camera.called(object, function, params);
    if (Camera.isModifier(object, function)) endUpdate();
    Posing.called(object, function);
    Hud.called(object, function);
}

fn maybeUpdate() void {
    const id = std.Thread.getCurrentId();
    const game = @atomicLoad(std.Thread.Id, &game_thread, .acquire);
    if (game == 0) return vote(id);
    if (id != game or ticking or provided.table == null) return;
    const round = phases.rounds(W.Render);
    if (frame_done) {
        frame_done = false;
    } else if (round == last_round or round -% driven_round <= fallback_after) return;
    last_round = round;
    ticking = true;
    defer ticking = false;
    if (open) provided.end();
    provided.begin();
    open = true;
    if (!began) {
        began = true;
        Assets.updating();
    }
}

fn endUpdate() void {
    if (ticking) return;
    frame_done = true;
    driven_round = phases.rounds(W.Render);
    if (!open or provided.table == null) return;
    ticking = true;
    defer ticking = false;
    open = false;
    provided.end();
}

fn vote(id: std.Thread.Id) void {
    voting.lockUncancelable(io);
    defer voting.unlock(io);
    if (@atomicLoad(std.Thread.Id, &game_thread, .acquire) != 0) return;
    const picked = votes.add(id) orelse return;
    @atomicStore(std.Thread.Id, &game_thread, picked, .release);
    sdk.log.write(.info, "The game thread is {d}, where plugins' updates run", .{picked});
}

/// Calls to vote on before picking the busiest thread.
const vote_calls = 512;

const Votes = struct {
    ids: [8]std.Thread.Id = @splat(0),
    counts: [8]u32 = @splat(0),
    total: u32 = 0,

    /// The busiest thread once there've been enough calls.
    fn add(v: *Votes, id: std.Thread.Id) ?std.Thread.Id {
        for (&v.ids, &v.counts) |*i, *c| {
            if (i.* == id or i.* == 0) {
                i.* = id;
                c.* += 1;
                break;
            }
        }
        v.total += 1;
        if (v.total < vote_calls) return null;
        return v.ids[std.mem.indexOfMax(u32, &v.counts)];
    }
};

const tests = struct {
    test "the busiest thread wins" {
        var v: Votes = .{};
        var picked: ?std.Thread.Id = null;
        for (0..vote_calls) |i| picked = v.add(if (i % 4 == 0) 7 else 3);
        try std.testing.expectEqual(3, picked.?);
    }
};

test {
    _ = tests;
}
