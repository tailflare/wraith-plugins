//! Tokyo Xanadu's own tweaks. What's in every ED8 game is in that plugin.
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const Party = @import("Party.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

const Plugin = struct {
    wraith: W.Api = .none,
    party: Party = .{},

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        sdk.start(given);
        p.party.start(given);
        return .ready(given.runtime(), {});
    }

    pub fn stop(p: *Plugin) Skry.Done {
        p.party.stop();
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
    const std = @import("std");

    test {
        std.testing.refAllDecls(Party);
    }
};

test {
    _ = tests;
}
