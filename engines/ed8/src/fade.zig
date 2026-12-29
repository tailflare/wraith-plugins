//! The field asks characters near the camera to fade out. `NoFade` has it ask them back in.
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("ed8plugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ed8 = F.Ed8Plugin;

const lost = "some characters still fade near the camera";

pub fn Fade(comptime tag: F.FalcomEd8) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const on_stack = base == .Cs1 or base == .Cs2 or base == .TokyoXanadu;

        var hooks: [2]W.Hook = @splat(.none);

        /// Where each one's flag is from ebp.
        var flags: [2]i8 = @splat(0);

        var states: W.Components(Ed8.NoFade) = undefined;
        var applied: Skry.Owned = .none;
        var toggle: Skry.Owned = .none;
        var attached: Skry.Owned = .none;
        var is_solid: bool = false;
        var tweak: Tweak = .{};

        pub fn start(given: W.Api) void {
            if (base == .Reverie) {
                hooks[0] = sdk.hooks.mid(Ed8.fadesNear_find(), asked, lost, .{});
            } else if (on_stack) {
                hooks[0] = onStack(Ed8.stackHidesNear_find(tag), 0);
                hooks[1] = onStack(Ed8.stackHidesNearToo_find(tag), 1);
            } else {
                hooks[0] = sdk.hooks.mid(Ed8.hidesNear_find(tag), asked, lost, .{});
                hooks[1] = sdk.hooks.mid(Ed8.hidesNearToo_find(tag), asked, lost, .{});
            }
            if (hooks[0].table == null and hooks[1].table == null) return;
            states = given.scene().components(Ed8.NoFade);
            applied = states.apply(.from(apply));
            toggle = given.details("studio").addToggle(Ed8.NoFade, 0);
            attached = given.tweaks().of(Ed8.NoFade).attach(.from(&tweak));
        }

        pub fn stop() void {
            sdk.drop(&attached);
            sdk.drop(&tweak.driving);
            sdk.drop(&toggle);
            sdk.drop(&applied);
            for (&hooks) |*hook| sdk.drop(hook);
        }

        fn apply(entity: W.EntityId, to: ?Ed8.NoFade) W.SceneError.Error!void {
            if (entity == W.game_entity) @atomicStore(bool, &is_solid, to != null, .release);
        }

        const Tweak = struct {
            driving: W.Drive(Ed8.NoFade) = .none,

            pub fn start(t: *Tweak, on: Ed8.NoFade) W.TweakError.Error!void {
                t.driving = states.drive(W.game_entity, "Don't fade characters");
                if (t.driving.table == null) return error.Failed;
                t.driving.set(on);
            }

            pub fn stop(t: *Tweak) void {
                sdk.drop(&t.driving);
            }
        };

        fn onStack(at: ?*const u8, comptime i: usize) W.Hook {
            if (at) |code| flags[i] = localAt(@as([*]const u8, @ptrCast(code))[0..32]) orelse return sdk.hooks.mid(null, askedOnStack(i), lost, .{});
            return sdk.hooks.mid(at, askedOnStack(i), lost, .{});
        }

        fn asked(cpu: *W.Cpu) callconv(.c) void {
            if (on_stack or !@atomicLoad(bool, &is_solid, .acquire)) return;
            const flag = if (base == .Reverie) &cpu.rdx else &cpu.r12;
            flag.* &= ~@as(u64, 0xFF);
        }

        fn askedOnStack(comptime i: usize) *const fn (cpu: *W.Cpu) callconv(.c) void {
            return struct {
                fn asked(cpu: *W.Cpu) callconv(.c) void {
                    if (!on_stack or !@atomicLoad(bool, &is_solid, .acquire)) return;
                    @as(*u8, @ptrFromInt(cpu.ebp +% @as(u32, @bitCast(@as(i32, flags[i]))))).* = 0;
                }
            }.asked;
        }
    };
}

/// From ebp, what the first `push [ebp+x]` or `mov reg, [ebp+x]` takes.
fn localAt(code: *const [32]u8) ?i8 {
    for (0..16) |i| {
        const pushes = code[i] == 0xFF and code[i + 1] == 0x75;
        const moves = code[i] == 0x8B and code[i + 1] & 0xC7 == 0x45;
        if (pushes or moves) return @bitCast(code[i + 2]);
    }
    return null;
}

const tests = struct {
    const std = @import("std");

    test localAt {
        const cs1 = [_]u8{ 0x8B, 0x4D, 0xF3, 0xD9, 0x1C, 0x24, 0x51, 0x8B, 0xCF } ++ @as([23]u8, @splat(0));
        const cs2 = [_]u8{ 0x51, 0x8B, 0xCB, 0xF3, 0x0F, 0x11, 0x04, 0x24, 0xFF, 0x75, 0x0B } ++ @as([21]u8, @splat(0));
        try std.testing.expectEqual(@as(?i8, -13), localAt(&cs1));
        try std.testing.expectEqual(@as(?i8, 11), localAt(&cs2));
        try std.testing.expectEqual(@as(?i8, null), localAt(&@splat(0)));
    }
};

test {
    _ = tests;
}
