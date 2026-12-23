//! Final Fantasy VII Remake Intergrade and Rebirth's camera settings. The Unreal plugin does the rest.

const std = @import("std");
const wraith = @import("wraith");
const looks = @import("Look.zig");
const Exposure = @import("Exposure.zig");
const memory = @import("memory.zig");
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// Wraith, for panics, once it starts the plugin.
var panics_to: W.Api = .none;

pub const panic = std.debug.FullPanic(panicked);

/// A crash whose report says it.
fn panicked(message: []const u8, _: ?usize) noreturn {
    if (panics_to.table != null) panics_to.panic(message);
    @trap();
}

const Plugin = struct {
    wraith: W.Api = .none,
    remake: looks.Remake = .{},
    rebirth: looks.Rebirth = .{},

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        panics_to = given;
        memory.heap = .{ .heap = given.heap() };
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
