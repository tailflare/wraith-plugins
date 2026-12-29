//! The game's update, and the world's speed. Its menus and camera go on as it's slowed or stopped.
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const N = @import("ntsplugin");
const camera = @import("camera.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// Too little to move anything, as the game divides by it.
const stopped = 1e-9;

fn factorOf(to: W.Speed) f32 {
    return if (to.paused) stopped else @floatCast(@max(to.simulation, stopped));
}

pub fn Time(comptime tag: N.BandaiNts) type {
    return struct {
        // Hooks run with no context, so there's one

        const Run = if (tag == .Zestiria) fn (bool) callconv(.c) void else fn () callconv(.c) void;

        var run: W.Detour(Run) = .{ .hook = .none, .original = undefined };

        var phase: W.ProvidedPhase = .none;

        /// Of the game's own. Set on any thread.
        var speed: f32 = 1;

        /// The frame's steps at full speed.
        var whole: f32 = 0;

        var applied: Skry.Owned = .none;

        pub fn start(given: W.Api) void {
            phase = given.phases().provide(W.Update);
            if (!sdk.hooks.add(Run, tasks(), if (tag == .Zestiria) ran else ranAll, &run, "its speed can't be changed, and its updates are taken to be between its frames", .{})) return;
            if (N.NtsPlugin.FrameTime(tag).instance() == null) return given.log().write(.err, "its speed can't be changed");
            const scene = given.scene();
            applied = scene.components(W.Speed).apply(.from(apply));
            scene.components(W.SpeedRange).give(W.game_entity, .{}) catch {};
        }

        fn tasks() ?*const Run {
            return if (tag == .Zestiria) N.NtsPlugin.Tasks.run_find() else N.NtsPlugin.Tasks.runAll_find(tag);
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&run.hook);
            sdk.drop(&phase);
        }

        fn apply(entity: W.EntityId, to: ?W.Speed) W.SceneError.Error!void {
            if (entity != W.game_entity) return error.NotFound;
            @atomicStore(f32, &speed, factorOf(to orelse .{}), .release);
        }

        /// How many steps this frame would be at full speed, or 0 if it isn't slowed. For any thread.
        pub fn unslowed() f32 {
            return if (@atomicLoad(f32, &speed, .acquire) < 1) @atomicLoad(f32, &whole, .acquire) else 0;
        }

        fn ran(updates: bool) callconv(.c) void {
            if (!updates) return run.original(updates);
            camera.giveBack();
            scale();
            phase.begin();
            defer phase.end();
            run.original(updates);
        }

        fn ranAll() callconv(.c) void {
            camera.giveBack();
            scale();
            phase.begin();
            defer phase.end();
            run.original();
        }

        /// The frame's time is just worked out, and nothing's read it yet.
        fn scale() void {
            const to = @atomicLoad(f32, &speed, .acquire);
            const time = N.NtsPlugin.FrameTime(tag).instance() orelse return;
            @atomicStore(f32, &whole, time.worldSteps, .release);
            if (to == 1) return;
            inline for (.{ "steps", "worldSteps", "seconds" }) |name| @field(time, name) *= to;
        }
    };
}

const tests = struct {
    const std = @import("std");

    test factorOf {
        try std.testing.expectEqual(1, factorOf(.{}));
        try std.testing.expectEqual(0.5, factorOf(.{ .simulation = 0.5 }));
        // Never 0, which it divides by
        try std.testing.expect(factorOf(.{ .simulation = 0 }) > 0);
        try std.testing.expect(factorOf(.{ .paused = true }) > 0);
        // And 33 ms of it is lost in a second's worth
        try std.testing.expectEqual(1, @as(f32, 1) + 0.033 * factorOf(.{ .paused = true }));
    }
};

test {
    _ = tests;
}
