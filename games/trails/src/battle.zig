//! One-hit kills, no damage, not dying, and restoring everyone.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const skry = @import("skry").skry;
const game = @import("game.zig");
const tables = @import("tables.zig");
const io = sdk.io;
const T = @import("trails").Trails;
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// What's on, read as the game changes someone's HP.
const Rules = struct {
    one_hit: bool = false,
    no_damage: bool = false,
    no_dying: bool = false,

    fn now(r: *const Rules) Rules {
        return .{
            .one_hit = @atomicLoad(bool, &r.one_hit, .monotonic),
            .no_damage = @atomicLoad(bool, &r.no_damage, .monotonic),
            .no_dying = @atomicLoad(bool, &r.no_dying, .monotonic),
        };
    }

    /// The HP someone's left with, of `hp`, once hit for `amount`.
    fn left(r: Rules, is_party: bool, hp: i32, amount: i32) i32 {
        const after = hp -| amount;
        if (after >= hp) return after;
        if (!is_party) return if (r.one_hit) 0 else after;
        if (r.no_damage) return hp;
        return if (r.no_dying) @max(after, @min(hp, 1)) else after;
    }
};

pub fn Battle(comptime tag: tables.Tag) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const is_fdk = tables.isFdk(tag);
        const Status = T.Status(tag);
        const Fighter = T.Fighter(tag);
        const hitFound = if (is_fdk) Status.change_find else Fighter.damage_find;
        const Hit = sdk.hooks.FnOf(@TypeOf(hitFound()));

        var api: W.Api = .none;
        var attached: [4]Skry.Owned = @splat(.none);
        var hit: W.Detour(Hit) = .{ .hook = .none, .original = undefined };
        var lock: std.Io.Mutex = .init;
        var rules: Rules = .{};
        var one_hit: Rule(T.Combat.OneHitKills, "one_hit") = .{};
        var no_damage: Rule(T.Combat.NoDamage, "no_damage") = .{};
        var no_dying: Rule(T.Combat.NoDying, "no_dying") = .{};
        var restore: Restore = .{};

        pub fn start(given: W.Api) void {
            api = given;
            const tweaks = given.tweaks();
            attached[3] = tweaks.of(T.Combat.Restore).attach(.from(&restore));
            if (!sdk.hooks.add(Hit, hitFound(), if (is_fdk) changed else damaged, &hit, "\"One-hit kills, no damage or not dying\" won't work", .{ .enabled = false })) return;
            attached[0] = tweaks.of(T.Combat.OneHitKills).attach(.from(&one_hit));
            attached[1] = tweaks.of(T.Combat.NoDamage).attach(.from(&no_damage));
            attached[2] = tweaks.of(T.Combat.NoDying).attach(.from(&no_dying));
        }

        pub fn stop() void {
            for (&attached) |*x| sdk.drop(x);
            sdk.drop(&hit.hook);
            rules = .{};
        }

        /// A tweak that's one of `rules`. They share a hook.
        fn Rule(comptime Values: type, comptime name: []const u8) type {
            return struct {
                // Not empty, as a handler needs an address
                is_on: bool = false,

                pub fn start(r: *@This(), _: Values) W.TweakError.Error!void {
                    r.set(true);
                }

                pub fn stop(r: *@This()) void {
                    r.set(false);
                }

                fn set(r: *@This(), on: bool) void {
                    lock.lockUncancelable(io);
                    defer lock.unlock(io);
                    r.is_on = on;
                    @atomicStore(bool, &@field(rules, name), on, .monotonic);
                    hit.hook.setEnabled(rules.one_hit or rules.no_damage or rules.no_dying);
                }
            };
        }

        fn changed(who: *Status, what: T.Change, by: i32) callconv(.c) void {
            const hp = who.hp;
            hit.original(who, what, switch (what) {
                .addHp => if (by < 0) rules.now().left(isParty(who), hp, 0 -| by) - hp else by,
                .setHp => if (base == .Sora2 and by < hp) rules.now().left(isParty(who), hp, hp -| by) else by,
                else => by,
            });
        }

        fn damaged(who: *Fighter, amount: i32) callconv(skry.thiscall) u64 {
            const by = if (amount > 0) who.hp -| rules.now().left(!who.flags.enemy, who.hp, amount) else amount;
            return hit.original(who, by);
        }

        fn isParty(who: *const Status) bool {
            if (base != .Sora2) return who.side == .party;
            const save = tables.saveOf(tag) orelse return false;
            const at = @intFromPtr(who);
            const first = @intFromPtr(&save.roster);
            return at >= first and at < first + @sizeOf(@TypeOf(save.roster));
        }

        const Restore = struct {
            // Not empty, as a handler needs an address
            runs: u32 = 0,

            pub fn start(r: *Restore, _: T.Combat.Restore) W.TweakError.Error!void {
                r.runs +%= 1;
                return game.run(api.tasks(), r, all);
            }

            fn all(_: *Restore) W.TweakError.Error!void {
                const save = tables.saveOf(tag) orelse return rt.explain(api.runtime(), error.NotFound, "The game hasn't loaded yet", .{});
                if (is_fdk) {
                    for (&save.roster) |*who| if (who.maxHp > 0) fill(who);
                    return;
                }
                const everyone: [*]T.Stats(tag) = @ptrCast(&save.stats);
                for (everyone[0..if (base == .Cs1) 32 else 64]) |*who| if (who.maxHp > 0) fill(who);
            }

            fn fill(who: anytype) void {
                who.hp = who.maxHp;
                who.ep = who.maxEp;
                who.cp = who.maxCp;
            }
        };
    };
}

const tests = struct {
    test Rules {
        const none: Rules = .{};
        try std.testing.expectEqual(70, none.left(true, 100, 30));
        try std.testing.expectEqual(130, none.left(true, 100, -30));
        const all: Rules = .{ .one_hit = true, .no_damage = true, .no_dying = true };
        try std.testing.expectEqual(100, all.left(true, 100, 30));
        try std.testing.expectEqual(0, all.left(false, 100, 30));
        try std.testing.expectEqual(130, all.left(false, 100, -30));
        const alive: Rules = .{ .no_dying = true };
        try std.testing.expectEqual(1, alive.left(true, 100, 500));
        try std.testing.expectEqual(70, alive.left(true, 100, 30));
        try std.testing.expectEqual(0, alive.left(true, 0, 30));
    }
};

test {
    _ = tests;
}
