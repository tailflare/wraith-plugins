//! Bandai Namco's NTS: Zestiria, Berseria and its remaster. The code's shared, and each game's layouts come from its tag.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const N = @import("ntsplugin");
const Camera = @import("camera.zig").Camera;
const Hud = @import("hud.zig").Hud;
const Models = @import("models.zig").Models;
const Particles = @import("particles.zig").Particles;
const Time = @import("time.zig").Time;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

/// What it does in one game.
const Game = struct {
    /// The DLL the engine's in, if it isn't in the exe.
    module: ?[]const u8,

    start: *const fn (given: W.Api) void,
    stop: *const fn () void,

    fn of(comptime tag: N.BandaiNts) Game {
        const shared = .{ Camera(tag), Models(tag), Hud(tag), Time(tag) };
        const all = if (tag == .Zestiria) shared ++ .{Particles(tag)} else shared;
        return .{ .module = if (tag == .BerseriaRemastered) "TLSampleViewerTO12.dll" else null, .start = struct {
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
        inline for (N.BandaiNts.here) |tag| if (std.mem.eql(u8, name, @tagName(tag))) return .of(tag);
        return null;
    }
};

const Plugin = struct {
    wraith: W.Api = .none,
    game: ?Game = null,

    /// Starts it once the engine's loaded.
    waiting: W.TaskGroup = .none,

    /// Faces are bones here.
    no_shapes: Skry.Owned = .none,

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        sdk.start(given);
        p.no_shapes = given.scene().components(W.BlendShapesOverride).unneeded();
        const game = Game.named(given.targets().current("BandaiNts") orelse "") orelse return .ready(given.runtime(), {});
        if (game.module == null) {
            game.start(given);
            p.game = game;
            return .ready(given.runtime(), {});
        }
        p.waiting = given.tasks().group();
        const going = p.waiting.table != null and p.waiting.start(.init(p, wait));
        return .ready(given.runtime(), if (going) {} else @as(W.StartError.Error!void, error.Failed));
    }

    fn wait(p: *Plugin) void {
        const game = Game.named(p.wraith.targets().current("BandaiNts") orelse "") orelse return;
        if (game.module) |name| _ = p.wraith.memory().awaitModule(&.{.from(name)}) orelse return;
        game.start(p.wraith);
        p.game = game;
    }

    pub fn stop(p: *Plugin) Skry.Done {
        sdk.drop(&p.waiting);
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
        _ = @import("bones.zig");
        _ = @import("camera.zig");
        _ = @import("models.zig");
        _ = @import("particles.zig");
        _ = @import("places.zig");
        _ = @import("time.zig");
        // Every game's code compiles
        inline for (N.BandaiNts.here) |tag| _ = Game.of(tag);
    }
};

test {
    _ = tests;
}
