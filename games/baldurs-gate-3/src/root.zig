//! Baldur's Gate 3. Only its files for now. Uses only its generated code and `skry_rt_zig`, as it's moving to its own repo.

const Assets = @import("Assets.zig");
const Pak = @import("Pak.zig");
const Paks = @import("Paks.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const std = @import("std");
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

const BaldursGate = struct {
    wraith: W.Api = .none,
    assets: Assets = .{},

    pub fn start(g: *BaldursGate, given: W.Api) Skry.Promise(W.StartError) {
        g.wraith = given;
        panics_to = given;
        memory.heap = .{ .heap = given.heap() };
        @import("io.zig").tasks = .{ .tasks = given.tasks(), .heap = given.heap() };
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
