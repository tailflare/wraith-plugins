//! The game's matrices as places, and back.

const std = @import("std");
const math = @import("wraith_math").Wraith.Math;
const W = @import("wraith").Wraith;
const Mat4d = math.Mat4d;

pub fn placeOf(world: Mat4d) W.Transform {
    return .{
        .position = world.getTranslation(),
        .rotation = world.rotation(),
        .scale = world.scale(),
    };
}

pub fn matrixOf(place: W.Transform) Mat4d {
    return .transform(place.position, place.rotation.normalize(), place.scale);
}

/// Fields of `T` as they were before edits, and after.
pub fn Saved(comptime T: type, comptime names: []const []const u8) type {
    return struct {
        const Self = @This();

        at: *T,
        was: T,
        now: T,

        pub fn init(at: *T) Self {
            return .{ .at = at, .was = at.*, .now = at.* };
        }

        /// The game's again, but for what it's changed since.
        pub fn putBack(x: *const Self) void {
            inline for (names) |name| {
                const now = &@field(x.at, name);
                if (std.meta.eql(now.*, @field(x.now, name))) now.* = @field(x.was, name);
            }
        }
    };
}

const tests = struct {
    test placeOf {
        const place: W.Transform = .{ .position = .init(1, 2, 3), .rotation = .fromAxisAngle(.init(0, 1, 0), 0.7), .scale = .init(2, 2, 2) };
        const same = placeOf(matrixOf(place));
        try std.testing.expect(same.position.approxEql(place.position, 1e-9) and same.scale.approxEql(place.scale, 1e-9) and matrixOf(same).approxEql(matrixOf(place), 1e-9));
    }

    test Saved {
        const T = struct { a: f32, b: f32, c: f32 };
        var x: T = .{ .a = 1, .b = 2, .c = 3 };
        var saved: Saved(T, &.{ "a", "b" }) = .init(&x);
        x = .{ .a = 5, .b = 6, .c = 7 };
        saved.now = x;
        // The game's changed this one since
        x.b = 9;
        saved.putBack();
        try std.testing.expectEqual(T{ .a = 1, .b = 9, .c = 7 }, x);
    }
};

test {
    _ = tests;
}
