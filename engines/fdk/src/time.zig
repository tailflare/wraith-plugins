//! The game's update, and the world's speed through High Speed Mode's scale. The UI and camera aren't slowed. Stopped, only the camera and poses are worked out, once any load is over.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("fdkplugin");
const Camera = @import("camera.zig").Camera;
const Look = @import("look.zig").Look;
const Models = @import("models.zig").Models;
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// The slowest it goes short of stopping, as Daybreak II divides by it.
const least = 1e-4;

/// Updates after a load, so what's new is placed and animated.
const after_loading = 3;

/// How far into the update its call of the scale can be.
const most_before_scale = 0x100;

pub fn Time(comptime tag: F.FalcomFdk) type {
    return struct {
        const Application = F.FdkPlugin.Application(tag);
        const HighSpeed = F.FdkPlugin.HighSpeed;
        const has_whole = tag != .YsX;
        const has_ui = switch (tag) {
            .Kai, .Kuro, .Kuro2 => true,
            else => false,
        };

        /// Sky takes the scale back out itself, so only the update's own call of it counts.
        const scales_once = tag == .Sora1 or tag == .Sora2;

        /// Ys X's update has both the real time and the scaled one.
        const has_both_times = tag == .YsX;

        const Update = fn (*Application, f32) callconv(.c) void;
        const Scale = sdk.hooks.FnOf(@TypeOf(HighSpeed.scale_find(tag)));
        const Ui = if (has_ui) sdk.hooks.FnOf(@TypeOf(F.FdkPlugin.UiManager.update_find(tag))) else fn () callconv(.c) void;
        const Unscaled = if (tag == .Kai) sdk.hooks.FnOf(@TypeOf(Application.unscaled_find())) else fn () callconv(.c) void;

        var whole: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var world: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var scale: W.Detour(Scale) = .{ .hook = .none, .original = undefined };
        var scale_once: W.Hook = .none;
        var ui: W.Detour(Ui) = .{ .hook = .none, .original = undefined };
        var unscaled: W.Detour(Unscaled) = .{ .hook = .none, .original = undefined };

        var phase: W.ProvidedPhase = .none;
        var reads: Skry.Owned = .none;
        var applied: Skry.Owned = .none;

        /// Of normal, 0 while it's paused. Set on any thread.
        var ours: f32 = 1;

        /// The world's being updated, at `now` of normal. Read by the game's workers too.
        var is_updating: bool = false;

        var now: f32 = 1;

        /// Of `after_loading`. Only on the game's thread.
        var left: u32 = 0;

        pub fn start(given: W.Api) void {
            phase = given.phases().provide(W.Update);
            if (phase.table == null) return;
            reads = given.scene().readIn(F.FdkPlugin.ReadScene, .on);
            if (has_whole) _ = sdk.hooks.add(Update, wholeUpdate(), updatedGame, &whole, "its updates are only seen while playing", .{});
            if (!sdk.hooks.add(Update, worldUpdate(), updated, &world, "its speed can't be changed", .{})) return;
            const lost = "its speed can't be changed";
            if (scales_once) {
                scale_once = sdk.hooks.mid(afterScale(), scaledOnce, lost, .{});
                if (scale_once.table == null) return;
            } else if (!sdk.hooks.add(Scale, HighSpeed.scale_find(tag), scaled, &scale, lost, .{})) return;
            if (tag == .Kai) _ = sdk.hooks.add(Unscaled, Application.unscaled_find(), withoutScale, &unscaled, "some timers go at the world's speed", .{});
            if (has_ui) _ = sdk.hooks.add(Ui, F.FdkPlugin.UiManager.update_find(tag), updatedUi, &ui, "menus go at the world's speed", .{});
            const scene = given.scene();
            applied = scene.components(W.Speed).apply(.from(apply));
            scene.components(W.SpeedRange).give(W.game_entity, .{}) catch {};
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&whole.hook);
            sdk.drop(&world.hook);
            sdk.drop(&scale.hook);
            sdk.drop(&scale_once);
            sdk.drop(&ui.hook);
            sdk.drop(&unscaled.hook);
            sdk.drop(&reads);
            sdk.drop(&phase);
        }

        fn wholeUpdate() ?*const Update {
            const table = F.FdkPlugin.ApplicationCalls_table(tag) orelse return null;
            return @ptrCast(table.update);
        }

        fn worldUpdate() ?*const Update {
            if (has_whole) return Application.updateWorld_find();
            const table = F.FdkPlugin.ApplicationCalls_table(tag) orelse return null;
            return @ptrCast(table.updateWorld);
        }

        fn apply(entity: W.EntityId, to: ?W.Speed) W.SceneError.Error!void {
            if (entity != W.game_entity) return error.NotFound;
            const x = to orelse W.Speed{};
            @atomicStore(f32, &ours, if (x.paused) 0 else @floatCast(@max(x.simulation, 0)), .release);
        }

        fn updatedGame(app: *Application, dt: f32) callconv(.c) void {
            phase.begin();
            defer phase.end();
            whole.original(app, dt);
        }

        fn updated(app: *Application, dt: f32) callconv(.c) void {
            if (whole.hook.table != null) return updateWorld(app, dt);
            phase.begin();
            defer phase.end();
            updateWorld(app, dt);
        }

        fn updateWorld(app: *Application, dt: f32) void {
            defer Models(tag).updatedAll();
            // Its effects ease on from where it had them
            Look(tag).putBack();
            Models(tag).loadClips();
            const to = @atomicLoad(f32, &ours, .acquire);
            if (to == 0 and !needsUpdate()) {
                Camera(tag).whilePaused(dt);
                Models(tag).whilePaused();
                return;
            }
            @atomicStore(f32, &now, @max(to, least), .release);
            @atomicStore(bool, &is_updating, true, .release);
            defer @atomicStore(bool, &is_updating, false, .release);
            world.original(app, dt);
        }

        /// The screen's black till the field has loaded, which only its updates do.
        fn needsUpdate() bool {
            if (isLoading()) {
                left = after_loading;
                return true;
            }
            if (left == 0) return false;
            left -= 1;
            return true;
        }

        fn isLoading() bool {
            if (tag == .YsX) return false;
            const field = (F.FdkPlugin.field_find(tag) orelse return false).* orelse return false;
            return if (tag == .Kuro) field.isLoading else field.loading != 0;
        }

        fn part() f32 {
            return if (@atomicLoad(bool, &is_updating, .acquire)) @atomicLoad(f32, &now, .acquire) else 1;
        }

        /// The world's `dt` without ours, for what keeps its own pace.
        pub fn unslowed(dt: f32) f32 {
            return dt / part();
        }

        /// As `unslowed`, for what the update may give the real time.
        pub fn unslowedCamera(dt: f32) f32 {
            return if (has_both_times) dt else unslowed(dt);
        }

        fn scaled(mode: *HighSpeed) callconv(.c) f32 {
            return scale.original(mode) * part();
        }

        /// Right after the call, whose result is in xmm0.
        fn scaledOnce(cpu: *W.Cpu) callconv(.c) void {
            cpu.xmm0.f32x4[0] *= part();
        }

        /// Where the update's first call of the scale returns to.
        fn afterScale() ?*const anyopaque {
            const update = worldUpdate() orelse return null;
            const to = @intFromPtr(HighSpeed.scale_find(tag) orelse return null);
            // Before it's hooked, `updateWorld` starts as the game has it, and the call's further in
            const code: [*]const u8 = @ptrCast(update);
            for (0..most_before_scale) |i| {
                if (code[i] != 0xE8) continue;
                const next = @intFromPtr(code) + i + 5;
                if (next +% @as(usize, @bitCast(@as(isize, std.mem.readInt(i32, code[i + 1 ..][0..4], .little)))) == to) return @ptrFromInt(next);
            }
            return null;
        }

        /// The game divides by the scale here, which ours would be in.
        fn withoutScale(app: *Application, time: f32) callconv(.c) f32 {
            const own = scale.original(app.highSpeed orelse return time);
            return if (own > 0) time / own else time;
        }

        fn updatedUi(manager: *F.FdkPlugin.UiManager, dt: f32) callconv(.c) void {
            ui.original(manager, unslowed(dt));
        }
    };
}
