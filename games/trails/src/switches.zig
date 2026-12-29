//! Tweaks that turn hooks on.

const std = @import("std");
const W = @import("wraith").Wraith;

/// A tweak that's only its hooks being on.
pub fn Switch(comptime Values: type) type {
    return struct {
        hooks: [2]W.Hook = @splat(.none),

        pub fn start(s: *@This(), _: Values) W.TweakError.Error!void {
            for (s.hooks) |hook| if (hook.table != null) hook.setEnabled(true);
        }

        pub fn stop(s: *@This()) void {
            for (s.hooks) |hook| if (hook.table != null) hook.setEnabled(false);
        }
    };
}

/// A tweak whose hook multiplies by `times`.
pub fn Times(comptime Values: type) type {
    return struct {
        hook: W.Hook = .none,
        times: u32 = 1,

        pub fn start(t: *@This(), values: Values) W.TweakError.Error!void {
            try t.changed(values);
            t.hook.setEnabled(true);
        }

        pub fn changed(t: *@This(), values: Values) W.TweakError.Error!void {
            @atomicStore(u32, &t.times, values.times, .monotonic);
        }

        pub fn stop(t: *@This()) void {
            t.hook.setEnabled(false);
        }

        pub fn of(t: *const @This(), value: i32) i32 {
            return std.math.lossyCast(i32, @as(i64, value) * @atomicLoad(u32, &t.times, .monotonic));
        }
    };
}

const tests = struct {
    test Times {
        var t: Times(struct { times: u32 }) = .{ .times = 10 };
        try std.testing.expectEqual(70, t.of(7));
        try std.testing.expectEqual(std.math.maxInt(i32), t.of(std.math.maxInt(i32)));
    }
};

test {
    _ = tests;
}
