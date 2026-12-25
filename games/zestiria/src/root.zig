//! Tales of Zestiria: its fixes. The rest is the NTS plugin's.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const Pacing = @import("Pacing.zig");
const Rendering = @import("Rendering.zig");
const View = @import("View.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

const Plugin = struct {
    wraith: W.Api = .none,
    pacing: Pacing = .{},
    rendering: Rendering = .{},
    view: View = .{},

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        sdk.start(given);
        p.pacing.start(given);
        p.rendering.start(given);
        p.view.start(given);
        return .ready(given.runtime(), {});
    }

    pub fn stop(p: *Plugin) Skry.Done {
        p.view.stop();
        p.rendering.stop();
        p.pacing.stop();
        return .ready(p.wraith.runtime());
    }
};

var plugin: Plugin = .{};

comptime {
    W.entry.give(&plugin);
}

test {
    _ = @import("Pacing.zig");
    _ = @import("Rendering.zig");
    _ = @import("View.zig");
    _ = @import("SlowScene.zig");
}
