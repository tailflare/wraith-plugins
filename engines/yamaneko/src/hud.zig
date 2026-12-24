//! Hides the HUD. In Ys it stays faded out, as the game does for events, and Nayuta's isn't drawn.

const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("yamanekoplugin");
const Time = @import("time.zig").Time;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Yama = F.YamanekoPlugin;

/// The Nox gauge's sparks, which don't fade with it.
const effects_layer = 6;

pub fn Hud(comptime tag: F.FalcomYamaneko) type {
    return struct {
        const Draw = switch (tag) {
            .Nayuta => sdk.hooks.FnOf(@TypeOf(Yama.Steps.drawHud_find())),
            .Ys9 => sdk.hooks.FnOf(@TypeOf(Yama.Effects.draw_find())),
            else => fn () callconv(.c) void,
        };

        var draw: W.Detour(Draw) = .{ .hook = .none, .original = undefined };
        var applied: Skry.Owned = .none;
        var is_hidden: bool = false;

        pub fn start(given: W.Api) void {
            switch (tag) {
                .Nayuta => if (!sdk.hooks.add(Draw, Yama.Steps.drawHud_find(), drawn, &draw, "the HUD can't be hidden", .{})) return,
                .Ys9 => _ = sdk.hooks.add(Draw, Yama.Effects.draw_find(), drawnEffects, &draw, "the Nox gauge's sparks can't be hidden", .{}),
                else => {},
            }
            if (tag == .Nayuta or Time(tag).isStepped()) applied = given.scene().components(W.HideHud).apply(.from(apply));
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&draw.hook);
        }

        /// The game has one HUD, so only its own counts.
        fn apply(entity: W.EntityId, to: ?W.HideHud) W.SceneError.Error!void {
            if (entity == W.game_entity) @atomicStore(bool, &is_hidden, to != null, .release);
        }

        fn isHidden() bool {
            return @atomicLoad(bool, &is_hidden, .acquire);
        }

        /// It eases the fades, back to seen once they're left alone.
        pub fn afterStep(world: *Yama.Scene(tag)) void {
            if (!isHidden()) return;
            world.hudFade = 0;
            if (tag == .Ys9) world.gaugeFade = 0;
        }

        fn drawn(steps: *Yama.Steps, a: i32, field: u64) callconv(.c) u64 {
            return if (isHidden()) 0 else draw.original(steps, a, field);
        }

        fn drawnEffects(effects: *Yama.Effects, a: i32, layer: u32, view: u64, projection: u64, b: u32, c: i32, d: i32, e: i32, f: i32, g: i32, h: i32) callconv(.c) u64 {
            if (layer == effects_layer and isHidden()) return 0;
            return draw.original(effects, a, layer, view, projection, b, c, d, e, f, g, h);
        }
    };
}
