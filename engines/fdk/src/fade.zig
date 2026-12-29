//! Characters' fade near the camera, which isn't slowed with the world. `NoFade` keeps them solid.

const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("fdkplugin");
const Time = @import("time.zig").Time;
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// Hooks inside the code, as the game's callers count on registers a detour would change.
pub fn Fade(comptime tag: F.FalcomFdk) type {
    if (tag == .YsX) return struct {
        pub fn start(_: W.Api) void {}
        pub fn stop() void {}
    };
    return struct {
        const Self = @This();

        var pace: W.Hook = .none;
        var set: W.Hook = .none;
        var states: W.Components(F.FdkPlugin.NoFade) = undefined;
        var applied: Skry.Owned = .none;
        var toggle: Skry.Owned = .none;
        var attached: Skry.Owned = .none;
        var is_solid: bool = false;
        var tweak: Tweak = .{};

        pub fn start(given: W.Api) void {
            pace = sdk.hooks.mid(F.FdkPlugin.Character(tag).updateNearFade_find(), paced, "characters near the camera fade slower as the game's slowed", .{});
            set = sdk.hooks.mid(F.FdkPlugin.nearFadeSet_find(tag), faded, "characters always fade near the camera", .{});
            if (set.table == null) return;
            states = given.scene().components(F.FdkPlugin.NoFade);
            applied = states.apply(.from(apply));
            toggle = given.details("studio").addToggle(F.FdkPlugin.NoFade, 0);
            attached = given.tweaks().of(F.FdkPlugin.NoFade).attach(.from(&tweak));
        }

        pub fn stop() void {
            sdk.drop(&attached);
            sdk.drop(&tweak.driving);
            sdk.drop(&toggle);
            sdk.drop(&applied);
            sdk.drop(&set);
            sdk.drop(&pace);
        }

        fn apply(entity: W.EntityId, to: ?F.FdkPlugin.NoFade) W.SceneError.Error!void {
            if (entity == W.game_entity) @atomicStore(bool, &is_solid, to != null, .release);
        }

        const Tweak = struct {
            driving: W.Drive(F.FdkPlugin.NoFade) = .none,

            pub fn start(t: *Tweak, on: F.FdkPlugin.NoFade) W.TweakError.Error!void {
                t.driving = states.drive(W.game_entity, "Don't fade characters");
                if (t.driving.table == null) return error.Failed;
                t.driving.set(on);
            }

            pub fn stop(t: *Tweak) void {
                sdk.drop(&t.driving);
            }
        };

        fn paced(cpu: *W.Cpu) callconv(.c) void {
            cpu.xmm1.f32x4[0] = Time(tag).unslowed(cpu.xmm1.f32x4[0]);
        }

        fn faded(cpu: *W.Cpu) callconv(.c) void {
            if (!@atomicLoad(bool, &is_solid, .acquire)) return;
            const who: *F.FdkPlugin.Character(tag) = @ptrFromInt(switch (tag) {
                .Kuro2, .Sora2 => cpu.rdi,
                else => cpu.rbx,
            });
            who.nearFade = 1;
        }
    };
}
