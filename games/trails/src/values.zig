//! What's in the save, to see and change as the live tweaks "Money & points" and "Story".

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const tables = @import("tables.zig");
const skry = @import("skry").skry;
const T = @import("trails").Trails;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub fn Values(comptime tag: tables.Tag) type {
    return struct {
        const has_story = tables.isFdk(tag);

        var scene: W.Scene = .none;
        var parts: [4]Skry.Owned = @splat(.none);

        pub fn start(given: W.Api) void {
            scene = given.scene();
            parts[0] = scene.objects(T.Save(tag)).find(.from(saveOf));
            parts[1] = shown(T.Wallet);
            if (has_story) {
                parts[2] = scene.objects(T.Variables(tag)).find(.from(variablesOf));
                parts[3] = shown(T.Story);
            }
        }

        pub fn stop() void {
            for (&parts) |*x| sdk.drop(x);
        }

        fn saveOf(_: W.EntityId) callconv(.c) ?*T.Save(tag) {
            return tables.saveOf(tag);
        }

        fn variablesOf(_: W.EntityId) callconv(.c) ?*T.Variables(tag) {
            const scripts = (T.scripts_find(tag) orelse return null).* orelse return null;
            return &scripts.variables;
        }

        /// On the game, by its `Maps`.
        fn shown(comptime Component: type) Skry.Owned {
            const map = scene.components(Component).map(.none);
            if (map.table == null) return .none;
            map.apply(W.Update, .after, .none) catch |err| sdk.log.write(.err, "{s} can't be changed: {t}", .{ @typeName(Component), err });
            map.add(W.game_entity, .{}) catch |err| sdk.log.write(.err, "{s} isn't there: {t}", .{ @typeName(Component), err });
            return map.asOwned();
        }
    };
}

const is_number = 1 << 30;

/// Something the scripts haven't set yet is 0.
fn fromScript(value: T.ScriptValue) skry.Opt(i32) {
    const bits = @backingInt(value);
    return switch (bits >> 30) {
        0 => .from(0),
        1 => .from(@as(i30, @bitCast(@as(u30, @truncate(bits))))),
        else => .none,
    };
}

fn toScript(number: i32) T.ScriptValue {
    const short = std.math.lossyCast(i30, number);
    return @fromBackingInt(is_number | @as(u32, @as(u30, @bitCast(short))));
}

comptime {
    T.fromScript.give(fromScript);
    T.toScript.give(toScript);
}

const tests = struct {
    test fromScript {
        try std.testing.expectEqual(0, fromScript(@fromBackingInt(0)).get());
        for ([_]i32{ 0, 7, -3 }) |n| try std.testing.expectEqual(n, fromScript(toScript(n)).get());
        try std.testing.expectEqual(null, fromScript(@fromBackingInt(2 << 30)).get());
    }
};

test {
    _ = tests;
}
