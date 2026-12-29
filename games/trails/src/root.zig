//! The Trails games. The code's shared, and each game's layouts come from its tag.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("trails");
const Battle = @import("battle.zig").Battle;
const Enemies = @import("enemies.zig").Enemies;
const Fishing = @import("fishing.zig").Fishing;
const Gains = @import("gains.zig").Gains;
const Items = @import("items.zig").Items;
const outfits = @import("outfits.zig");
const tables = @import("tables.zig");
const ed8 = @import("ed8.zig");
const Party = @import("party.zig").Party;
const StandIns = @import("standins.zig").StandIns;
const Values = @import("values.zig").Values;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

/// What it does in one game.
const Game = struct {
    start: *const fn (given: W.Api) void,
    stop: *const fn () void,

    fn of(comptime tag: F.TrailsGames) Game {
        const all = .{ Values(tag), Items(tag), Gains(tag), Battle(tag), Enemies(tag), Fishing(tag), if (comptime tables.isFdk(tag)) outfits.Outfits(tag) else ed8.Outfits, Party(tag), StandIns(tag) };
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
        inline for (F.TrailsGames.here) |tag| if (std.mem.eql(u8, name, @tagName(tag))) return .of(tag);
        return null;
    }
};

const Plugin = struct {
    wraith: W.Api = .none,
    game: ?Game = null,

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        sdk.start(given);
        p.game = .named(given.targets().current("TrailsGames") orelse "");
        if (p.game) |g| g.start(given);
        return .ready(given.runtime(), {});
    }

    pub fn stop(p: *Plugin) Skry.Done {
        if (p.game) |g| g.stop();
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
        _ = @import("battle.zig");
        _ = @import("switches.zig");
        _ = @import("items.zig");
        _ = @import("outfits.zig");
        _ = @import("standins.zig");
        _ = @import("values.zig");
        // Every game's code compiles
        inline for (F.TrailsGames.here) |tag| _ = Game.of(tag);
    }
};

test {
    _ = tests;
}
