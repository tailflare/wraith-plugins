//! Falcom's ED8, on PhyreEngine: Cold Steel I to IV, Reverie and Tokyo Xanadu. The code's shared, and each game's layouts come from its tag.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("ed8plugin");
const assets = @import("assets.zig");
const Camera = @import("camera.zig").Camera;
const Fade = @import("fade.zig").Fade;
const Hud = @import("hud.zig").Hud;
const Models = @import("models.zig").Models;
const Outfits = @import("outfits.zig").Outfits;
const Party = @import("party.zig").Party;
const Time = @import("time.zig").Time;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

/// What it does in one game.
const Game = struct {
    start: *const fn (given: W.Api) void,
    stop: *const fn () void,

    fn of(comptime tag: F.FalcomEd8) Game {
        const all = .{ Camera(tag), Models(tag), Hud(tag), Fade(tag), Time(tag), Party(tag), Outfits(tag) };
        return .{ .start = struct {
            fn start(given: W.Api) void {
                inline for (all) |part| part.start(given);
                assets.start(tag, given);
            }
        }.start, .stop = struct {
            fn stop() void {
                assets.stop(tag);
                inline for (0..all.len) |i| all[all.len - 1 - i].stop();
            }
        }.stop };
    }

    fn named(name: []const u8) ?Game {
        inline for (F.FalcomEd8.here) |tag| if (std.mem.eql(u8, name, @tagName(tag))) return .of(tag);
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
        p.game = .named(given.targets().current("FalcomEd8") orelse "");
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
        _ = assets;
        _ = @import("Bra.zig");
        _ = @import("Package.zig");
        _ = @import("Packages.zig");
        _ = @import("Phyre.zig");
        _ = @import("clips.zig");
        _ = @import("fade.zig");
        _ = @import("names.zig");
        _ = @import("outfits.zig");
        _ = @import("places.zig");
        _ = @import("shape.zig");
        // Every game's code compiles
        inline for (F.FalcomEd8.here) |tag| _ = Game.of(tag);
    }
};

test {
    _ = tests;
}
