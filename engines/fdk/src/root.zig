//! Falcom's FDK: Daybreak, Horizon, the Sky remakes and Ys X. The code's shared, and each game's layouts come from its tag.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("fdkplugin");
const Assets = @import("assets.zig").Assets;
const Camera = @import("camera.zig").Camera;
const Fade = @import("fade.zig").Fade;
const Hud = @import("hud.zig").Hud;
const Look = @import("look.zig").Look;
const Models = @import("models.zig").Models;
const Time = @import("time.zig").Time;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

/// What it does in one game.
const Game = struct {
    start: *const fn (given: W.Api) void,
    stop: *const fn () void,

    fn of(comptime tag: F.FalcomFdk) Game {
        const all = .{ Look(tag), Camera(tag), Models(tag), Hud(tag), Fade(tag), Time(tag), Assets(tag) };
        return .{ .start = struct {
            fn start(given: W.Api) void {
                inline for (all) |part| part.start(given);
            }
        }.start, .stop = struct {
            fn stop() void {
                inline for (0..all.len) |i| all[all.len - 1 - i].stop();
            }
        }.stop };
    }

    fn named(name: []const u8) ?Game {
        inline for (F.FalcomFdk.here) |tag| if (std.mem.eql(u8, name, @tagName(tag))) return .of(tag);
        return null;
    }
};

const Plugin = struct {
    wraith: W.Api = .none,
    game: ?Game = null,

    /// Its characters have no blend shapes.
    no_shapes: Skry.Owned = .none,

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        sdk.start(given);
        const scene = given.scene();
        scene.components(W.World).give(W.game_entity, .{ .up = .y, .forward = .minusZ, .leftHanded = false, .unitsPerMetre = 1 }) catch {};
        p.no_shapes = scene.components(W.BlendShapesOverride).unneeded();
        p.game = .named(given.targets().current("FalcomFdk") orelse "");
        if (p.game) |g| g.start(given);
        return .ready(given.runtime(), {});
    }

    pub fn stop(p: *Plugin) Skry.Done {
        if (p.game) |g| g.stop();
        sdk.drop(&p.no_shapes);
        const runtime = p.wraith.runtime();
        p.* = .{};
        return .ready(runtime);
    }
};

var plugin: Plugin = .{};

comptime {
    W.entry.give(&plugin);
}

const tests = struct {
    test {
        _ = @import("places.zig");
        _ = @import("Archive.zig");
        _ = @import("assets.zig");
        _ = @import("clips.zig");
        _ = @import("Replaced.zig");
        // Every game's code compiles
        inline for (F.FalcomFdk.here) |tag| _ = Game.of(tag);
    }
};

test {
    _ = tests;
}
