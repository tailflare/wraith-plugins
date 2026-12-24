//! Enemies that don't notice you, in FDK games. ED8's is a patch.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const switches = @import("switches.zig");
const tables = @import("tables.zig");
const T = @import("trails").Trails;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub fn Enemies(comptime tag: tables.Tag) type {
    if (!tables.isFdk(tag)) return struct {
        pub fn start(_: W.Api) void {}
        pub fn stop() void {}
    };
    return struct {
        const Enemy = T.FieldEnemy(tag);
        const found = if (tag == .Kai) Enemy.update_find else Enemy.updateSenses_find;
        const Update = sdk.hooks.FnOf(@TypeOf(found()));

        var attached: Skry.Owned = .none;
        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var unnoticed: switches.Switch(T.Field.Unnoticed) = .{};

        pub fn start(given: W.Api) void {
            if (!sdk.hooks.add(Update, found(), if (tag == .Kai) updated else sensed, &update, "\"Enemies don't notice you\" won't work", .{ .enabled = false })) return;
            unnoticed.hooks[0] = update.hook;
            attached = given.tweaks().of(T.Field.Unnoticed).attach(.from(&unnoticed));
        }

        pub fn stop() void {
            sdk.drop(&attached);
            sdk.drop(&update.hook);
            unnoticed = .{};
        }

        fn updated(enemy: *Enemy) callconv(.c) void {
            const was = chaserOf(enemy);
            update.original(enemy);
            takeBack(enemy, was);
        }

        fn sensed(enemy: *Enemy, dt: f32) callconv(.c) void {
            const was = chaserOf(enemy);
            update.original(enemy, dt);
            takeBack(enemy, was);
        }

        /// One that was after you already finishes its chase.
        fn takeBack(enemy: *Enemy, was: ?*T.Sense) void {
            const now = chaserOf(enemy) orelse return;
            if (now != was) now.state = .wary;
        }

        /// Its sense in use, if it's after you.
        fn chaserOf(enemy: *Enemy) ?*T.Sense {
            const i = std.math.cast(usize, enemy.sense) orelse return null;
            if (i >= enemy.senses.len) return null;
            return if (isAfterYou(enemy.senses[i].state)) &enemy.senses[i] else null;
        }

        fn isAfterYou(state: T.SenseState) bool {
            if (state == .noticed) return true;
            const is_sky = tag == .Sora1 or tag == .Sora2;
            return is_sky and @backingInt(state) >= @backingInt(T.SenseState.skyChase) and @backingInt(state) <= @backingInt(T.SenseState.skyAttack);
        }
    };
}
