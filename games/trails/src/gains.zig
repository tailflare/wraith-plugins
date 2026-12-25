//! More experience and gourmet points.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const switches = @import("switches.zig");
const tables = @import("tables.zig");
const T = @import("trails").Trails;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub fn Gains(comptime tag: tables.Tag) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const Save = T.Save(tag);

        const Exp = sdk.hooks.FnOf(@TypeOf(expFound()));

        fn expFound() switch (base) {
            .Cs1 => @TypeOf(Save.expForLevel_find()),
            .Cs2, .Cs3 => @TypeOf(Save.expFor_find()),
            .Cs4, .Reverie => @TypeOf(T.Battle.giveExp_find(tag)),
            else => @TypeOf(T.ResultMenu.expFor_find(tag)),
        } {
            return switch (base) {
                .Cs1 => Save.expForLevel_find(),
                .Cs2, .Cs3 => Save.expFor_find(),
                .Cs4, .Reverie => T.Battle.giveExp_find(tag),
                else => T.ResultMenu.expFor_find(tag),
            };
        }

        /// Horizon and Daybreak have cores and recipes.
        const has_more = switch (base) {
            .Kai, .Kuro, .Kuro2 => true,
            else => false,
        };
        const None = fn () callconv(.c) void;
        const Core = if (has_more) sdk.hooks.FnOf(@TypeOf(T.ResultMenu.hollowCoreExpFor_find())) else None;
        const Recipe = if (has_more) sdk.hooks.FnOf(@TypeOf(Save.learnRecipe_find())) else None;

        var attached: [3]Skry.Owned = @splat(.none);
        var exp: W.Detour(Exp) = .{ .hook = .none, .original = undefined };
        var core: W.Detour(Core) = .{ .hook = .none, .original = undefined };
        var recipe: W.Detour(Recipe) = .{ .hook = .none, .original = undefined };
        var more_exp: switches.Times(T.Experience.MoreExp) = .{};
        var more_core: if (has_more) switches.Times(T.Experience.MoreHollowCoreExp) else void = undefined;
        var more_points: if (has_more) switches.Times(T.Experience.MoreGourmetPoints) else void = undefined;

        pub fn start(given: W.Api) void {
            const tweaks = given.tweaks();
            const detour = switch (base) {
                .Cs1 => expForLevel,
                .Cs2, .Cs3 => expFor,
                .Cs4, .Reverie => giveExp,
                else => menuExp,
            };
            if (sdk.hooks.add(Exp, expFound(), detour, &exp, "\"More experience\" won't work", .{ .enabled = false })) {
                more_exp = .{ .hook = exp.hook };
                attached[0] = tweaks.of(T.Experience.MoreExp).attach(.from(&more_exp));
            }
            if (!has_more) return;
            if (sdk.hooks.add(Core, T.ResultMenu.hollowCoreExpFor_find(), coreExp, &core, "\"More hollow core experience\" won't work", .{ .enabled = false })) {
                more_core = .{ .hook = core.hook };
                attached[1] = tweaks.of(T.Experience.MoreHollowCoreExp).attach(.from(&more_core));
            }
            if (sdk.hooks.add(Recipe, Save.learnRecipe_find(), learned, &recipe, "\"More gourmet points\" won't work", .{ .enabled = false })) {
                more_points = .{ .hook = recipe.hook };
                attached[2] = tweaks.of(T.Experience.MoreGourmetPoints).attach(.from(&more_points));
            }
        }

        pub fn stop() void {
            for (&attached) |*x| sdk.drop(x);
            for ([_]*W.Hook{ &exp.hook, &core.hook, &recipe.hook }) |x| sdk.drop(x);
        }

        fn menuExp(menu: *T.ResultMenu, who: usize, label: usize) callconv(.c) i32 {
            return more_exp.of(exp.original(menu, who, label));
        }

        fn giveExp(battle: *T.Battle, rate: f32) callconv(.c) void {
            exp.original(battle, rate * @as(f32, @floatFromInt(@atomicLoad(u32, &more_exp.times, .monotonic))));
        }

        fn expFor(save: *Save, level: u16, enemies: usize, each: u16) callconv(skry.thiscall) i32 {
            return more_exp.of(exp.original(save, level, enemies, each));
        }

        fn expForLevel(save: *Save, level: u16, enemies: usize) callconv(skry.thiscall) i32 {
            return more_exp.of(exp.original(save, level, enemies));
        }

        fn coreExp(menu: *T.ResultMenu, who: usize) callconv(.c) i32 {
            return more_core.of(core.original(menu, who));
        }

        fn learned(save: *Save, id: u32) callconv(.c) bool {
            const before = save.gourmetPoints;
            const is_new = recipe.original(save, id);
            const got = save.gourmetPoints -| before;
            save.gourmetPoints = before +| got *| @atomicLoad(u32, &more_points.times, .monotonic);
            return is_new;
        }
    };
}
