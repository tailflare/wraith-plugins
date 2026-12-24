//! Baldur's Gate 3. Only its files for now.

const Assets = @import("Assets.zig");
const Pak = @import("Pak.zig");
const Paks = @import("Paks.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const std = @import("std");
const sdk = @import("wraith_sdk");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

const BaldursGate = struct {
    wraith: W.Api = .none,
    assets: Assets = .{},

    pub fn start(g: *BaldursGate, given: W.Api) Skry.Promise(W.StartError) {
        g.wraith = given;
        sdk.start(given);
        g.assets.start(given);
        return .ready(given.runtime(), {});
    }

    pub fn stop(g: *BaldursGate) Skry.Done {
        g.assets.stop();
        return .ready(g.wraith.runtime());
    }
};

var game: BaldursGate = .{};

comptime {
    W.entry.give(&game);
}

test {
    _ = Assets;
    _ = Pak;
    _ = Paks;
}
