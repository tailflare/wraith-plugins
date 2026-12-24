//! Granblue Fantasy: Relink.

const Actors = @import("Actors.zig");
const Assets = @import("Assets.zig");
const Fade = @import("Fade.zig");
const Hud = @import("Hud.zig");
const Packed = @import("Packed.zig");
const Parents = @import("Parents.zig");
const Places = @import("Places.zig");
const Posing = @import("Posing.zig");
const Skeletons = @import("Skeletons.zig");
const Speed = @import("Speed.zig");
const Steering = @import("Steering.zig");
const Ticks = @import("Ticks.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const std = @import("std");
const sdk = @import("wraith_sdk");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

const Granblue = struct {
    wraith: W.Api = .none,
    ticks: Ticks = .{},
    actors: Actors = .{},
    places: Places = .{},
    steering: Steering = .{},
    parents: Parents = .{},
    skeletons: Skeletons = .{},
    posing: Posing = .{},
    speed: Speed = .{},
    hud: Hud = .{},
    fade: Fade = .{},
    assets: Assets = .{},

    /// Its characters have no blend shapes.
    no_shapes: Skry.Owned = .none,

    pub fn start(g: *Granblue, given: W.Api) Skry.Promise(W.StartError) {
        g.wraith = given;
        sdk.start(given);
        return .ready(given.runtime(), g.open());
    }

    fn open(g: *Granblue) W.StartError.Error!void {
        g.ticks.start(g.wraith);
        // Its maps first, as what the game makes is added to them
        g.places.start(g.wraith);
        g.steering.start(g.wraith, &g.places);
        g.parents.start(g.wraith);
        g.skeletons.start(g.wraith, &g.places, &g.posing, &g.parents);
        g.posing.start(g.wraith, &g.places, &g.parents, &g.skeletons);
        g.actors.start(g.wraith, &g.parents, &g.skeletons, &g.posing);
        g.speed.start(g.wraith);
        g.hud.start(g.wraith);
        g.fade.attach(g.wraith);
        g.assets.start(g.wraith);
        g.no_shapes = g.wraith.scene().components(W.BlendShapesOverride).unneeded();
    }

    pub fn stop(g: *Granblue) Skry.Done {
        g.no_shapes.drop();
        g.no_shapes = .none;
        g.assets.stop();
        g.fade.detach();
        g.hud.stop();
        g.speed.stop();
        g.actors.stop();
        g.posing.stop();
        g.skeletons.stop();
        g.parents.stop();
        g.steering.stop();
        g.places.stop();
        g.ticks.stop();
        return .ready(g.wraith.runtime());
    }
};

var granblue: Granblue = .{};

comptime {
    W.entry.give(&granblue);
}

test {
    _ = Assets;
    _ = Packed;
    _ = Parents;
    _ = Places;
    _ = Posing;
    _ = Skeletons;
    _ = Steering;
}
