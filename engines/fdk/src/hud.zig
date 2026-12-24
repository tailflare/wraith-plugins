//! Hides the HUD and menus, by leaving out the layers they're drawn on.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("fdkplugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub fn Hud(comptime tag: F.FalcomFdk) type {
    return struct {
        /// The screen's, without the ones it fades with in Ys X.
        const layers: []const i32 = switch (tag) {
            .Kai, .Kuro, .Kuro2 => &.{ 0, 5, 10, 15, 19, 20, 21, 85, 90, 95, 96, 100 },
            .Sora1, .Sora2 => &.{ 0, 5, 15, 19, 20, 21, 85, 90, 95, 96, 100 },
            .YsX => &.{ 0, 2, 4, 5, 8, 9, 10, 15 },
        };

        const Draw = sdk.hooks.FnOf(@TypeOf(F.FdkPlugin.UiLayers.draw_find(tag)));
        var draw: W.Detour(Draw) = undefined;
        var applied: Skry.Owned = .none;
        var is_hidden: bool = false;

        pub fn start(given: W.Api) void {
            if (sdk.hooks.add(Draw, F.FdkPlugin.UiLayers.draw_find(tag), drawn, &draw, "the HUD can't be hidden", .{}))
                applied = given.scene().components(W.HideHud).apply(.from(apply));
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&draw.hook);
        }

        /// The game has one HUD, so only its own counts.
        fn apply(entity: W.EntityId, to: ?W.HideHud) W.SceneError.Error!void {
            if (entity == W.game_entity) @atomicStore(bool, &is_hidden, to != null, .release);
        }

        fn drawn(ui: *F.FdkPlugin.UiLayers, commands: u64, layer: i32) callconv(.c) void {
            if (@atomicLoad(bool, &is_hidden, .acquire) and std.mem.findScalar(i32, layers, layer) != null) return;
            draw.original(ui, commands, layer);
        }
    };
}
