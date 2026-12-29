//! Even frames: Wraith's limit in place of the game's, and a main thread that sleeps as it waits.
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const B = @import("berseria").Berseria;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Pacing = @This();

const Rest = sdk.hooks.FnOf(@TypeOf(B.rest_find()));

api: W.Api = .none,
changes: Skry.Owned = .none,
disabled: [2]Skry.Owned = @splat(.none),
patch: W.Patch = .none,
limit: Skry.Owned = .none,

/// What `limit` is, or 0 for none.
limited: f64 = 0,

/// `check`, each update.
checks: Skry.Owned = .none,

// Hooks run with no context, so there's one

var resting: W.Detour(Rest) = .{ .hook = .none, .original = undefined };

pub fn start(p: *Pacing, given: W.Api) void {
    p.api = given;
    for ([_][]const u8{ "frameLimit", "backgroundLimit" }, &p.disabled) |setting, *to| {
        to.* = given.settings().disable(.{ .plugin = .from("wraith.shell"), .group = .from("Wraith.Shell.Display"), .setting = .from(setting) }, "Tales of Berseria would run slower with fewer frames.");
    }
    const settings = given.settings().of(B.Pacing);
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
}

fn follow(p: *Pacing, to: B.Pacing) void {
    p.end();
    if (!to.even) return;
    p.setUp();
    p.checks = p.api.phases().before(W.Update, .init(p, check));
}

/// The step changes as the game goes between 30 and 60.
fn check(p: *Pacing) void {
    if (p.patch.table != null) p.limitTo(rateOf(stepNow()));
}

/// Takes the game's own limit away, or changes nothing if it can't.
fn setUp(p: *Pacing) void {
    if (B.step_find() == null) return p.api.log().failed("can't find the game's frame step, so its frames stay uneven");
    // First, as the game runs too fast without either
    p.limitTo(rateOf(stepNow()));
    p.patch = p.api.code().patchAll(&[_]W.PatchPlace{
        // `ret`
        .{ .at = B.limitFrame_find(), .code = .of(.{ .hex = .from("C3") }), .options = .{ .expect = .from("48") } },
    }) catch {
        p.api.log().failed("can't patch the game's frame limit");
        return p.limitTo(0);
    };
    _ = sdk.hooks.add(Rest, B.rest_find(), rested, &resting, "the game uses a whole core to wait", .{});
}

fn rested() callconv(.c) void {
    B.sleep(1);
}

fn stepNow() u32 {
    return @atomicLoad(u32, B.step_find() orelse return 1, .monotonic);
}

/// 0 for no limit, as the game has it while its step is 0.
fn rateOf(steps: u32) f64 {
    return if (steps == 0) 0 else 60 / @as(f64, @floatFromInt(steps));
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

/// Back to the game's own.
fn end(p: *Pacing) void {
    p.checks.drop();
    p.checks = .none;
    sdk.drop(&resting.hook);
    p.patch.drop();
    p.patch = .none;
    p.limitTo(0);
}

const tests = struct {
    const std = @import("std");

    test rateOf {
        try std.testing.expectEqual(60, rateOf(1));
        try std.testing.expectEqual(30, rateOf(2));
        try std.testing.expectEqual(0, rateOf(0));
    }
};

test {
    _ = tests;
}
