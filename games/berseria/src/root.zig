//! Tales of Berseria: its fixes. The rest is the NTS plugin's.

const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const Pacing = @import("Pacing.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

const Plugin = struct {
    wraith: W.Api = .none,
    pacing: Pacing = .{},

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        sdk.start(given);
        p.pacing.start(given);
        return .ready(given.runtime(), {});
    }

    pub fn stop(p: *Plugin) Skry.Done {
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
}
