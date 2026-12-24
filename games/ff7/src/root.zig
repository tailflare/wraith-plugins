//! Final Fantasy VII Remake Intergrade and Rebirth's camera settings. The Unreal plugin does the rest.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const looks = @import("Look.zig");
const Exposure = @import("Exposure.zig");
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = sdk.panic;

const Plugin = struct {
    wraith: W.Api = .none,
    remake: looks.Remake = .{},
    rebirth: looks.Rebirth = .{},

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        sdk.start(given);
        const unreal = given.plugins().get(U.Api);
        if (unreal.table == null) {
            given.log().write(.err, "the Unreal plugin isn't one this can use, so there's nothing to do");
            return .ready(given.runtime(), {});
        }
        const is_rebirth = std.mem.eql(u8, given.targets().current("FinalFantasy7") orelse "", "Rebirth");
        (if (is_rebirth) p.rebirth.start(given, unreal) else p.remake.start(given, unreal)) catch
            given.log().write(.warn, "the camera's post-processing can't be changed");
        return .ready(given.runtime(), {});
    }

    pub fn stop(p: *Plugin) Skry.Done {
        p.remake.stop();
        p.rebirth.stop();
        Exposure.stop();
        return .ready(p.wraith.runtime());
    }
};

var plugin: Plugin = .{};

comptime {
    W.entry.give(&plugin);
}

test {
    _ = Exposure;
}
