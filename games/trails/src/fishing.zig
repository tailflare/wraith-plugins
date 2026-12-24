//! Picking what bites, in Horizon and Daybreak II.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const game = @import("game.zig");
const tables = @import("tables.zig");
const T = @import("trails").Trails;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub fn Fishing(comptime tag: tables.Tag) type {
    if (tag != .Kai and tag != .Kuro2) return struct {
        pub fn start(_: W.Api) void {}
        pub fn stop() void {}
    };
    return struct {
        const Rows = tables.Rows(T.Fish);
        const Roll = sdk.hooks.FnOf(@TypeOf(T.FishingSpot.roll_find(tag)));

        var api: W.Api = .none;
        var attached: Skry.Owned = .none;
        var roll: W.Detour(Roll) = .{ .hook = .none, .original = undefined };
        var pick: Pick = .{};

        pub fn start(given: W.Api) void {
            api = given;
            if (!sdk.hooks.add(Roll, T.FishingSpot.roll_find(tag), rolled, &roll, "\"Pick the fish\" won't work", .{ .enabled = false })) return;
            attached = given.tweaks().of(T.Fishing.PickFish).attach(.from(&pick));
            _ = given.tasks().spawn(.from(listFish));
        }

        pub fn stop() void {
            sdk.drop(&attached);
            sdk.drop(&roll.hook);
        }

        const Pick = struct {
            fish: u32 = 0,
            biggest: bool = false,

            pub fn start(p: *Pick, values: T.Fishing.PickFish) W.TweakError.Error!void {
                try p.changed(values);
                roll.hook.setEnabled(true);
            }

            pub fn changed(p: *Pick, values: T.Fishing.PickFish) W.TweakError.Error!void {
                @atomicStore(u32, &p.fish, values.fish, .monotonic);
                @atomicStore(bool, &p.biggest, values.biggest, .monotonic);
            }

            pub fn stop(_: *Pick) void {
                roll.hook.setEnabled(false);
            }
        };

        /// The game rolls first, so nothing bites where nothing would.
        fn rolled(spot: *T.FishingSpot, maybe_size: ?*f32) callconv(.c) u32 {
            const id = roll.original(spot, maybe_size);
            const size = maybe_size orelse return id;
            if (id == 0) return id;
            const all = rows() orelse return id;
            const old = all.find(id) orelse return id;
            const picked = @atomicLoad(u32, &pick.fish, .monotonic);
            const new = if (picked == 0) old else all.find(picked) orelse return id;
            size.* = if (@atomicLoad(bool, &pick.biggest, .monotonic)) new.biggest else resized(size.*, old, new);
            return new.id;
        }

        fn rows() ?Rows {
            const all = (T.tables_find(tag) orelse return null).* orelse return null;
            return .in(all.fishing);
        }

        fn listFish() callconv(.c) void {
            game.setChoices(api, T.Fishing.PickFish, "fish", listed);
        }

        fn listed(into: *game.Choices) error{OutOfMemory}!bool {
            const all = rows() orelse return false;
            const items = tables.Items(tag).get() orelse return false;
            try into.add(0, "Any");
            for (0..all.count) |i| {
                const id = all.at(i).id;
                const item = items.find(id) orelse continue;
                try into.add(id, tables.nameOf(tag, item) orelse continue);
            }
            return true;
        }
    };
}

/// As big for `new` as `size` was for `old`.
fn resized(size: f32, old: *const T.Fish, new: *const T.Fish) f32 {
    const span = old.biggest - old.smallest;
    const how = if (span > 0) std.math.clamp((size - old.smallest) / span, 0, 1) else 1;
    return std.math.lerp(new.smallest, new.biggest, how);
}
