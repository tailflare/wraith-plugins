//! Party members fade while they're between the camera and the player. `NoFade` keeps them solid.

const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("yamanekoplugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Yama = F.YamanekoPlugin;

pub fn Fade(comptime tag: F.FalcomYamaneko) type {
    if (tag == .Nayuta) return struct {
        pub fn start(_: W.Api) void {}
        pub fn stop() void {}
    };
    return struct {
        const Object = Yama.Object(tag);
        const Update = fn (*Object) callconv(.c) u64;

        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var states: W.Components(Yama.NoFade) = undefined;
        var applied: Skry.Owned = .none;
        var toggle: Skry.Owned = .none;
        var attached: Skry.Owned = .none;
        var is_solid: bool = false;
        var tweak: Tweak = .{};

        pub fn start(given: W.Api) void {
            const at: ?*const Update = if (Yama.PlayerCalls_table(tag)) |table| @ptrCast(table.fadeForCamera) else null;
            if (!sdk.hooks.add(Update, at, updated, &update, "characters always fade in the camera's way", .{})) return;
            states = given.scene().components(Yama.NoFade);
            applied = states.apply(.from(apply));
            toggle = given.details("studio").addToggle(Yama.NoFade, 0);
            attached = given.tweaks().of(Yama.NoFade).attach(.from(&tweak));
        }

        pub fn stop() void {
            sdk.drop(&attached);
            sdk.drop(&tweak.driving);
            sdk.drop(&toggle);
            sdk.drop(&applied);
            sdk.drop(&update.hook);
        }

        fn apply(entity: W.EntityId, to: ?Yama.NoFade) W.SceneError.Error!void {
            if (entity == W.game_entity) @atomicStore(bool, &is_solid, to != null, .release);
        }

        const Tweak = struct {
            driving: W.Drive(Yama.NoFade) = .none,

            pub fn start(t: *Tweak, on: Yama.NoFade) W.TweakError.Error!void {
                t.driving = states.drive(W.game_entity, "Don't fade characters");
                if (t.driving.table == null) return error.Failed;
                t.driving.set(on);
            }

            pub fn stop(t: *Tweak) void {
                sdk.drop(&t.driving);
            }
        };

        fn updated(who: *Object) callconv(.c) u64 {
            const result = update.original(who);
            if (@atomicLoad(bool, &is_solid, .acquire)) who.opacity = 1;
            return result;
        }
    };
}
