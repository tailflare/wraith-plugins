//! Giving Mira and items, not using them up, and full stacks.

const std = @import("std");
const sdk = @import("wraith_sdk");
const rt = @import("skry_rt_zig");
const skry = @import("skry").skry;
const wraith = @import("wraith");
const switches = @import("switches.zig");
const game = @import("game.zig");
const tables = @import("tables.zig");
const T = @import("trails").Trails;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub fn Items(comptime tag: tables.Tag) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const Save = T.Save(tag);
        const List = T.ItemList(tag);
        const is_fdk = tables.isFdk(tag);

        const addFound = switch (base) {
            .Cs1, .Cs2 => Save.addTidyTo_find,
            .Cs3, .Cs4, .Reverie => Save.addTo_find,
            else => Save.addItem_find,
        };
        const takeFound = if (is_fdk) Save.takeItem_find else Save.takeFrom_find;
        const Add = sdk.hooks.FnOf(@TypeOf(addFound()));
        const Take = sdk.hooks.FnOf(@TypeOf(takeFound()));

        /// Cold Steel III and IV mostly take with this instead.
        const takes_owned = base == .Cs3 or base == .Cs4;
        const TakeOwned = if (takes_owned) sdk.hooks.FnOf(@TypeOf(Save.takeOwned_find())) else fn () callconv(.c) void;

        var api: W.Api = .none;
        var attached: [4]Skry.Owned = @splat(.none);
        var add: W.Detour(Add) = .{ .hook = .none, .original = undefined };
        var take: W.Detour(Take) = .{ .hook = .none, .original = undefined };
        var take_owned: W.Detour(TakeOwned) = .{ .hook = .none, .original = undefined };
        var give_mira: GiveMira = .{};
        var spawn: Spawn = .{};
        var keep: switches.Switch(T.Items.KeepItems) = .{};
        var fill: switches.Switch(T.Items.FullStacks) = .{};

        pub fn start(given: W.Api) void {
            api = given;
            const tweaks = given.tweaks();
            attached[0] = tweaks.of(T.Money.GiveMira).attach(.from(&give_mira));
            attached[1] = tweaks.of(T.Items.SpawnItem).attach(.from(&spawn));
            _ = given.tasks().spawn(.from(listItems));
            var keeps = sdk.hooks.add(Take, takeFound(), if (is_fdk) took else tookFrom, &take, "\"Items aren't used up\" won't work", .{ .enabled = false });
            if (takes_owned) keeps = sdk.hooks.add(TakeOwned, Save.takeOwned_find(), tookOwned, &take_owned, "\"Items aren't used up\" won't work", .{ .enabled = false }) and keeps;
            if (keeps) {
                keep.hooks = .{ take.hook, take_owned.hook };
                attached[2] = tweaks.of(T.Items.KeepItems).attach(.from(&keep));
            }
            const added = switch (base) {
                .Cs1, .Cs2 => addedTidyTo,
                .Cs3, .Cs4, .Reverie => addedTo,
                else => addedItem,
            };
            if (sdk.hooks.add(Add, addFound(), added, &add, "\"Full stacks\" won't work", .{ .enabled = false })) {
                fill.hooks[0] = add.hook;
                attached[3] = tweaks.of(T.Items.FullStacks).attach(.from(&fill));
            }
        }

        pub fn stop() void {
            for (&attached) |*x| sdk.drop(x);
            for ([_]*W.Hook{ &add.hook, &take.hook, &take_owned.hook }) |x| sdk.drop(x);
            keep = .{};
            fill = .{};
        }

        const GiveMira = struct {
            // Not empty, as a handler needs an address
            amount: u32 = 0,

            pub fn start(g: *GiveMira, values: T.Money.GiveMira) W.TweakError.Error!void {
                g.amount = values.amount;
                return game.run(api.tasks(), g, give);
            }

            fn give(g: *GiveMira) W.TweakError.Error!void {
                _ = (try loaded()).giveMira(g.amount);
            }
        };

        const Spawn = struct {
            item: u32 = 0,
            count: u32 = 0,

            pub fn start(s: *Spawn, values: T.Items.SpawnItem) W.TweakError.Error!void {
                s.* = .{ .item = values.item, .count = values.count };
                return game.run(api.tasks(), s, give);
            }

            fn give(s: *Spawn) W.TweakError.Error!void {
                const save = try loaded();
                const all = tables.Items(tag).get() orelse return notLoaded();
                if (all.find(s.item) == null) return rt.explain(api.runtime(), error.NotFound, "Pick an item first", .{});
                switch (base) {
                    .Cs1, .Cs2 => save.addTidyTo(@intCast(s.item), s.count, &save.owned, false, true),
                    .Cs3, .Cs4, .Reverie => _ = save.addTo(@intCast(s.item), s.count, &save.owned, false, true, true),
                    else => _ = save.addItem(s.item, s.count),
                }
            }
        };

        fn loaded() W.TweakError.Error!*Save {
            return tables.saveOf(tag) orelse notLoaded();
        }

        fn notLoaded() W.TweakError.Error {
            return rt.explain(api.runtime(), error.NotFound, "The game hasn't loaded yet", .{});
        }

        fn listItems() callconv(.c) void {
            game.setChoices(api, T.Items.SpawnItem, "item", listed);
        }

        fn listed(into: *game.Choices) error{OutOfMemory}!bool {
            const all = tables.Items(tag).get() orelse return false;
            for (0..all.len()) |i| {
                const item = all.at(i) orelse continue;
                try into.add(all.idAt(i), tables.nameOf(tag, item) orelse continue);
            }
            return true;
        }

        // FDK games

        /// Sepith is still spent.
        fn took(save: *Save, id: u32, count: u32) callconv(.c) bool {
            return if (tables.isItem(tag, id)) true else take.original(save, id, count);
        }

        fn addedItem(save: *Save, id: u32, count: u32) callconv(.c) bool {
            const was_added = add.original(save, id, count);
            if (was_added and tables.isItem(tag, id)) fillUp(save, id);
            return was_added;
        }

        // ED8 games. Battles and shops have lists too, which are left alone

        fn tookFrom(save: *Save, id: u16, count: i32, list: ?*List, tidy: bool) callconv(skry.thiscall) void {
            if (ownerOf(list) == null) take.original(save, id, count, list, tidy);
        }

        fn tookOwned(_: *Save, _: u16, _: u16, _: bool) callconv(.c) void {}

        fn addedTidyTo(save: *Save, id: u16, count: u32, list: ?*List, tidy: bool, refresh: bool) callconv(skry.thiscall) void {
            add.original(save, id, count, list, tidy, refresh);
            if (ownerOf(list)) |owner| fillUp(owner, id);
        }

        fn addedTo(save: *Save, id: u16, count: u32, list: ?*List, check_only: bool, refresh: bool, unknown: bool) callconv(.c) u32 {
            const added = add.original(save, id, count, list, check_only, refresh, unknown);
            if (!check_only) if (ownerOf(list)) |owner| fillUp(owner, id);
            return added;
        }

        /// The save, if `list` is what you have.
        fn ownerOf(list: ?*List) ?*Save {
            const save = tables.saveOf(tag) orelse return null;
            return if (list == &save.owned) save else null;
        }

        fn fillUp(save: *Save, id: u32) void {
            const all = tables.Items(tag).get() orelse return;
            const most = tables.mostOf(tag, all.find(id) orelse return);
            const full: u16 = @intCast(@min(fullOf(most), std.math.maxInt(u16)));
            if (is_fdk) {
                if (id < save.inventory.len) save.inventory[id].count = full;
                return;
            }
            const entries: [*]T.ItemEntry(tag) = @ptrCast(save.owned.entries orelse return);
            for (entries[0..tables.count(save.owned.count)]) |*entry| {
                if (entry.id == id) entry.count = full;
            }
        }
    };
}

/// Under the most, so more can still be picked up.
fn fullOf(most: u32) u32 {
    return most - @as(u32, if (most > 101) 21 else if (most > 20) 10 else 0);
}

const tests = struct {
    test fullOf {
        try std.testing.expectEqual(5, fullOf(5));
        try std.testing.expectEqual(89, fullOf(99));
        try std.testing.expectEqual(978, fullOf(999));
    }
};

test {
    _ = tests;
}
