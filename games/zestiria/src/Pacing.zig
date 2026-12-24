//! The game's frame rate, and even frames: Wraith's limit in place of the game's, and a main thread that sleeps as it waits.
//! Cutscenes and movies run at 30, and loading as fast as it can.

const wraith = @import("wraith");
const Z = @import("zestiria").Zestiria;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Pacing = @This();

const SlowScene = @import("SlowScene.zig");

/// Its own step, for 30 frames a second.
const normal = 2;

api: W.Api = .none,
changes: Skry.Owned = .none,
disabled: [2]Skry.Owned = @splat(.none),
patch: W.Patch = .none,
limit: Skry.Owned = .none,

/// What `limit` is, or 0 for none.
limited: f64 = 0,

/// `check`, each update.
checks: Skry.Owned = .none,
scene: SlowScene = .{},
picked: Z.Pacing = .{},

/// The step's held at 1, for 60 frames a second.
is_held: bool = false,

pub fn start(p: *Pacing, given: W.Api) void {
    p.api = given;
    p.scene.start(given);
    for ([_][]const u8{ "frameLimit", "backgroundLimit" }, &p.disabled) |setting, *to| {
        to.* = given.settings().disable(.{ .plugin = .from("wraith.shell"), .group = .from("Wraith.Shell.Display"), .setting = .from(setting) }, "Tales of Zestiria would run slower with fewer frames. Its own settings have its frame rate.");
    }
    const settings = given.settings().of(Z.Pacing);
    p.follow(settings.get());
    p.changes = settings.changed(.init(p, follow));
}

pub fn stop(p: *Pacing) void {
    p.changes.drop();
    p.changes = .none;
    for (&p.disabled) |*x| {
        x.drop();
        x.* = .none;
    }
    p.end();
    p.scene.stop();
}

fn follow(p: *Pacing, to: Z.Pacing) void {
    p.end();
    p.picked = to;
    if (!to.even and to.rate == .fps30) return;
    if (Z.GameStep.instance() == null or Z.LoopStep.instance() == null) {
        p.api.log().failed("can't find the game's frame step, so its frame rate stays as it is");
        return;
    }
    if (to.even and !p.even()) return;
    p.checks = p.api.phases().before(W.Update, .init(p, check));
}

/// Loading its settings and ending some events set the step, so each update checks.
fn check(p: *Pacing) void {
    const at_60 = p.picked.rate == .fps60 and !p.isSlow();
    if (at_60) step(1) else if (p.is_held) step(normal);
    p.is_held = at_60;
    if (p.patch.table != null) p.limitTo(if (isLoading()) 0 else rateOf(gameStep()));
}

/// Something that has to run at 30 frames a second is on.
fn isSlow(p: *const Pacing) bool {
    if (p.scene.isOn()) return true;
    // A movie's subtitles go by the game's frames
    if (Z.movie_find()) |movie| if (volatileOf(movie).* != 0) return true;
    if (p.picked.cutscenes == .fps60) return false;
    const state = Z.GameState.instance() orelse return false;
    return volatileOf(&state.cutscene).*;
}

fn isLoading() bool {
    const state = Z.GameState.instance() orelse return false;
    return volatileOf(&state.loading).* or volatileOf(&state.loading_too).*;
}

fn gameStep() u32 {
    const game = Z.GameStep.instance() orelse return normal;
    return volatileOf(&game.game).*;
}

/// Some events ask for a longer step than usual.
fn rateOf(steps: u32) f64 {
    return 60 / @as(f64, @floatFromInt(@max(steps, 1)));
}

/// 0 for no limit.
fn limitTo(p: *Pacing, fps: f64) void {
    if (fps == p.limited) return;
    // The new one first, as the game runs too fast without any
    const new: Skry.Owned = if (fps == 0) .none else p.api.time().pacing().limit(fps);
    if (fps != 0 and new.table == null) return;
    p.limit.drop();
    p.limit = new;
    p.limited = fps;
}

/// Something the game's other threads use.
fn volatileOf(at: anytype) *volatile @typeInfo(@TypeOf(at)).pointer.child {
    return @constCast(at);
}

/// Takes the game's own limit away. False if it can't, with nothing changed.
fn even(p: *Pacing) bool {
    // First, as the game runs too fast without either
    p.limitTo(rateOf(if (p.picked.rate == .fps60) 1 else gameStep()));
    if (p.limited == 0) return false;
    p.patch = p.api.code().patchAll(&[_]W.PatchPlace{
        // `ret`
        .{ .at = Z.limitFrame_find(), .code = .of(.{ .hex = .from("C3") }), .options = .{ .expect = .from("55") } },
        // `Sleep(1)`
        .{ .at = Z.spin_find(), .code = .of(.{ .hex = .from("6A 01") }), .options = .{ .expect = .from("6A 00") } },
    }) catch {
        p.api.log().failed("can't patch the game's frame limit");
        p.end();
        return false;
    };
    return true;
}

fn step(to: u32) void {
    const game = Z.GameStep.instance() orelse return;
    const loop = Z.LoopStep.instance() orelse return;
    for ([_]*u32{ &game.loop, &game.game, &loop.update, &loop.queued, &loop.limit }) |at| {
        if (volatileOf(at).* != to) volatileOf(at).* = to;
    }
}

/// Back to the game's own.
fn end(p: *Pacing) void {
    p.checks.drop();
    p.checks = .none;
    if (p.is_held) step(normal);
    p.is_held = false;
    p.patch.drop();
    p.patch = .none;
    p.limitTo(0);
}

test "the limit's what the step is worth" {
    const testing = @import("std").testing;
    try testing.expectEqual(60, rateOf(1));
    try testing.expectEqual(30, rateOf(2));
    try testing.expectEqual(20, rateOf(3));
    // Not set yet, as the game starts
    try testing.expectEqual(60, rateOf(0));
}
