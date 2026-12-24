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
        var attached: Skry.Owned = .none;
        var is_solid: bool = false;
        var tweak: Tweak = .{};

        pub fn start(given: W.Api) void {
            pace = sdk.hooks.mid(F.FdkPlugin.Character(tag).updateNearFade_find(), paced, "characters near the camera fade slower as the game's slowed", .{});
            set = sdk.hooks.mid(F.FdkPlugin.nearFadeSet_find(tag), faded, "characters always fade near the camera", .{});
            if (set.table != null) attached = given.tweaks().of(F.FdkPlugin.NoFade).attach(.from(&tweak));
        }

        pub fn stop() void {
            sdk.drop(&attached);
            sdk.drop(&set);
            sdk.drop(&pace);
        }

        const Tweak = struct {
            // Not empty, as a handler needs an address
            is_on: bool = false,

            pub fn start(t: *Tweak, _: F.FdkPlugin.NoFade) W.TweakError.Error!void {
                t.is_on = true;
                @atomicStore(bool, &is_solid, true, .release);
            }

            pub fn stop(t: *Tweak) void {
                t.is_on = false;
                @atomicStore(bool, &is_solid, false, .release);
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
