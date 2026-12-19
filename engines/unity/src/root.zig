//! Games made with Unity: finds what plugins declare with `Unity.Unity`, once the game's C# runtime has Unity's engine.

const std = @import("std");
const Added = @import("Added.zig");
const Engine = @import("Engine.zig");
const Finding = @import("Finding.zig");
const Hud = @import("Hud.zig");
const log = @import("log.zig");
const Listing = @import("Listing.zig");
const Loop = @import("Loop.zig");
const memory = @import("memory.zig");
const Posing = @import("Posing.zig");
const Scene = @import("Scene.zig");
const Speed = @import("Speed.zig");
const Textures = @import("Textures.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = std.debug.FullPanic(panicked);

/// A crash whose report says it.
fn panicked(message: []const u8, _: ?usize) noreturn {
    if (log.api.table != null) log.api.panic(.from(message));
    @trap();
}

const Unity = struct {
    api: W.Api = .none,

    /// Waits for the game's C# runtime, then starts the rest.
    finding: W.TaskGroup = .none,

    found: Finding = .{},
    loop: Loop = .{},
    scene: Scene = .{},
    listing: Listing = .{},
    textures: Textures = .{},

    pub fn apiLevel(_: *Unity) u32 {
        return W.api_level;
    }

    pub fn start(u: *Unity, given: W.Api) Skry.Promise(W.StartError) {
        u.api = given;
        memory.heap = .{ .heap = given.heap() };
        @import("io.zig").tasks = .{ .tasks = given.tasks() };
        log.api = given;
        u.finding = given.tasks().group();
        if (u.finding.table != null) _ = u.finding.start(.init(u, find));
        return rt.settled(given.runtime(), Skry.Promise(W.StartError), .from(@as(W.StartError.Error!void, {}))) catch .none;
    }

    pub fn stop(u: *Unity) Skry.Done {
        if (u.finding.table != null) u.finding.drop();
        u.scene.unfollow();
        u.textures.stop();
        u.listing.stop();
        Added.stop();
        Hud.stop();
        Posing.stop();
        Speed.stop();
        u.scene.stop();
        u.loop.stop();
        u.found.stop();
        return rt.settled(u.api.runtime(), Skry.Done, {}) catch .none;
    }

    /// Looks again each time the game's runtime loads more, till Unity's engine is there. A task.
    fn find(u: *Unity) void {
        const tasks = u.api.tasks();
        const managed = u.api.managed();
        var seen: u32 = 0;
        const runtime = while (true) {
            const changes = managed.changes();
            if (changes != seen) {
                seen = changes;
                if (gameRuntime(managed)) |r| if (r.find(.from("UnityEngine.Time")).get()) |_| break r else |_| {};
            }
            if (!tasks.sleep(100 * std.time.ns_per_ms)) return;
        };
        u.found.start(u.api, runtime);
        var missing: []const u8 = "";
        Engine.init(runtime, u.api.memory(), &missing) catch {
            log.write(.err, "This Unity has no {s}, so there's nothing to do", .{missing});
            // So what's declared is missing, not asked for again
            u.found.stop();
            return;
        };
        u.loop.start(u.api);
        u.scene.start(u.api, runtime);
        Speed.start(u.api, runtime);
        Hud.start(u.api);
        Posing.start(u.api);
        Added.start(u.api);
        u.listing.start(u.api, runtime);
        u.textures.start(u.api, runtime);
    }
};

fn gameRuntime(managed: W.ManagedRuntimes) ?W.ManagedRuntime {
    for (managed.all().slice()) |r| if (r.info().game) return r;
    return null;
}

var unity: Unity = .{};

export fn wraith_plugin() callconv(.c) W.PluginMain {
    return .from(&unity);
}

comptime {
    const entry: W.Entry = &wraith_plugin;
    _ = entry;
}
