//! Exposure as stops brighter or darker than the game has it, as its own differs by scene. Game thread only.

const std = @import("std");
const sdk = @import("wraith_sdk");
const FF7 = @import("ff7").FF7;
const skry = @import("skry").skry;

const Change = struct {
    /// The game's bias, and what it's been set to.
    game: f32,
    set: f32,

    /// How much brighter that is.
    by: f32,
};

/// Which way a game's bias goes.
const Higher = enum { brighter, darker };

/// Those changed, by where their bias is.
var changed: std.AutoHashMapUnmanaged(*f32, Change) = .empty;

pub fn stop() void {
    changed.deinit(sdk.allocator);
    changed = .empty;
}

fn brighterBy(bias: *f32) f32 {
    const x = changed.get(bias) orelse return 0;
    // Otherwise the game's set it since
    return if (bias.* == x.set) x.by else 0;
}

fn brighten(a: std.mem.Allocator, bias: *f32, higher: Higher, by: f32) void {
    if (changed.get(bias)) |x| if (bias.* == x.set) {
        bias.* = x.game;
    };
    if (by == 0) {
        _ = changed.remove(bias);
        return;
    }
    const x: Change = .{ .game = bias.*, .set = if (higher == .brighter) bias.* + by else bias.* - by, .by = by };
    changed.put(a, bias, x) catch return;
    bias.* = x.set;
}

/// `Settings`' functions, for its bias `field`.
fn Of(comptime Settings: type, comptime field: []const u8, comptime higher: Higher) type {
    return struct {
        fn at(s: *Settings) ?*f32 {
            const place = @field(Settings, field ++ "_place_find")() orelse return null;
            return @ptrFromInt(@intFromPtr(s) + place.offset);
        }

        fn get(s: *Settings) skry.Opt(f32) {
            return .from(brighterBy(at(s) orelse return .none));
        }

        fn set(s: *Settings, to: f32) void {
            brighten(sdk.allocator, at(s) orelse return, higher, to);
        }
    };
}

comptime {
    for (.{ FF7.RemakeSettings, FF7.RebirthSettings }, .{ "CameraExposureBias", "ExposureBias" }, .{ .darker, .brighter }) |Settings, field, higher| {
        const These = Of(Settings, field, higher);
        Settings.exposure.give(These.get);
        Settings.setExposure.give(These.set);
    }
}

const tests = struct {
    test "exposure goes over the game's, and back" {
        const a = std.testing.allocator;
        defer {
            changed.deinit(a);
            changed = .empty;
        }
        var bias: f32 = -13;
        try std.testing.expectEqual(0, brighterBy(&bias));
        brighten(a, &bias, .brighter, 0.35);
        try std.testing.expectEqual(-12.65, bias);
        try std.testing.expectEqual(0.35, brighterBy(&bias));
        // Again without going back first
        brighten(a, &bias, .brighter, 2);
        try std.testing.expectEqual(-11, bias);
        brighten(a, &bias, .brighter, 0);
        try std.testing.expectEqual(-13, bias);
        brighten(a, &bias, .brighter, 2);
        // The game moves to another scene
        bias = -8;
        try std.testing.expectEqual(0, brighterBy(&bias));
        brighten(a, &bias, .brighter, 2);
        try std.testing.expectEqual(-6, bias);
        brighten(a, &bias, .darker, 2);
        try std.testing.expectEqual(-10, bias);
        try std.testing.expectEqual(2, brighterBy(&bias));
    }
};

test {
    _ = tests;
}
