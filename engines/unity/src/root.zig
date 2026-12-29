//! Games made with Unity: finds what plugins declare with `UnityPlugin.Unity`, once the game's C# runtime has Unity's engine.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Added = @import("Added.zig");
const Camera = @import("Camera.zig");
const CameraLook = @import("CameraLook.zig");
const Engine = @import("Engine.zig");
const Finding = @import("Finding.zig");
const Hud = @import("Hud.zig");
const Listing = @import("Listing.zig");
const Loop = @import("Loop.zig");
const Pictures = @import("Pictures.zig");
const Posing = @import("Posing.zig");
const Scene = @import("Scene.zig");
const Speed = @import("Speed.zig");
const Textures = @import("Textures.zig");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

const Unity = struct {
    api: W.Api = .none,

    /// Waits for the game's C# runtime, then starts the rest.
    finding: W.TaskGroup = .none,

    found: Finding = .{},
    loop: Loop = .{},
    scene: Scene = .{},
    listing: Listing = .{},
    textures: Textures = .{},

    pub fn start(u: *Unity, given: W.Api) Skry.Promise(W.StartError) {
        u.api = given;
        sdk.start(given);
        u.finding = given.tasks().group();
        if (u.finding.table != null) _ = u.finding.start(.init(u, find));
        return .ready(given.runtime(), {});
    }

    pub fn stop(u: *Unity) Skry.Done {
        sdk.drop(&u.finding);
        u.scene.unfollow();
        u.textures.stop();
        u.listing.stop();
        Pictures.stop();
        CameraLook.stop();
        // First, so Wraith doesn't add them itself in between
        Camera.stop();
        Added.stop();
        Hud.stop();
        Posing.stop();
        Speed.stop();
        u.scene.stop();
        u.loop.stop();
        u.found.stop();
        return .ready(u.api.runtime());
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
                if (gameRuntime(managed)) |r| if (r.find("UnityEngine.Time")) |_| break r else |_| {};
            }
            if (!tasks.sleep(100 * std.time.ns_per_ms)) return;
        };
        u.found.start(u.api, runtime);
        var missing: []const u8 = "";
        Engine.init(runtime, u.api.memory(), &missing) catch {
            sdk.log.write(.err, "This Unity has no {s}, so there's nothing to do", .{missing});
            // So what's declared is missing, not asked for again
            u.found.stop();
            return;
        };
        u.loop.start(u.api);
        u.scene.start(u.api, runtime);
        Speed.start(u.api);
        Hud.start(u.api);
        Posing.start(u.api);
        Added.start(u.api);
        CameraLook.start(u.api);
        Pictures.start(u.api);
        u.listing.start(u.api, runtime);
        u.textures.start(u.api, runtime);
    }
};

fn gameRuntime(managed: W.ManagedRuntimes) ?W.ManagedRuntime {
    for (managed.all()) |r| if (r.info().game) return r;
    return null;
}

var unity: Unity = .{};

comptime {
    W.entry.give(&unity);
}
