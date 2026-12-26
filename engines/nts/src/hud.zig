//! Hides the HUD and menus, by leaving out the world's 2D passes. Movies and loading screens are in them too, so they stay.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const N = @import("ntsplugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// Drawn by the 2D camera, before and after the picture's effects.
const passes = [_]u32{ 15, 14 };

/// One nothing's in.
const none = 31;

pub fn Hud(comptime tag: N.BandaiNts) type {
    return struct {
        // Hooks run with no context, so there's one

        var is_hidden: bool = false;

        var hook: W.Hook = .none;
        var applied: Skry.Owned = .none;

        pub fn start(given: W.Api) void {
            hook = sdk.hooks.mid(N.NtsPlugin.World.drawPass_find(tag), drawing, "the HUD can't be hidden", .{});
            if (hook.table != null) applied = given.scene().components(W.HideHud).apply(.from(apply));
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&hook);
        }

        /// The game has one HUD, so only its own counts.
        fn apply(entity: W.EntityId, to: ?W.HideHud) W.SceneError.Error!void {
            if (entity == W.game_entity) @atomicStore(bool, &is_hidden, to != null, .release);
        }

        fn drawing(cpu: *W.Cpu) callconv(.c) void {
            if (!@atomicLoad(bool, &is_hidden, .acquire)) return;
            const pass = if (tag == .Zestiria) &cpu.edi else &cpu.rcx;
            if (std.mem.findScalar(u32, &passes, @truncate(pass.*)) == null) return;
            if (!isLoading() and !isMovieOn()) pass.* = none;
        }

        fn isLoading() bool {
            if (tag != .Zestiria) return false;
            const state = N.NtsPlugin.GameState.instance() orelse return false;
            return @atomicLoad(bool, &state.loading, .monotonic) or @atomicLoad(bool, &state.loading_too, .monotonic);
        }

        fn isMovieOn() bool {
            if (tag != .Zestiria) return false;
            const movie = N.NtsPlugin.movie_find() orelse return false;
            return @atomicLoad(u32, movie, .monotonic) != 0;
        }
    };
}
