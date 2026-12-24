//! The game's update, and the world's speed. Each screen has its own loop, so `Update` goes by its wait for the frame. Nayuta's steps are locked to frames, so they run more or less often, menus too.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("yamanekoplugin");
const Camera = @import("camera.zig").Camera;
const Hud = @import("hud.zig").Hud;
const Models = @import("models.zig").Models;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Yama = F.YamanekoPlugin;

/// The most steps in place of one of Nayuta's, so a frame can't stall.
const most_steps = 8;

pub fn Time(comptime tag: F.FalcomYamaneko) type {
    return struct {
        const is_nayuta = tag == .Nayuta;
        const World = if (is_nayuta) Yama.Steps else Yama.Scene(tag);

        const Wait = sdk.hooks.FnOf(@TypeOf(Yama.Screen.waitForFrame_find(tag)));
        const Show = sdk.hooks.FnOf(@TypeOf(Yama.Screen.show_find(tag)));
        const Step = sdk.hooks.FnOf(@TypeOf(stepAt()));

        var wait: W.Detour(Wait) = .{ .hook = .none, .original = undefined };
        var show: W.Detour(Show) = .{ .hook = .none, .original = undefined };
        var step: W.Detour(Step) = .{ .hook = .none, .original = undefined };

        var phase: W.ProvidedPhase = .none;
        var reads: Skry.Owned = .none;
        var applied: Skry.Owned = .none;

        /// Of normal, 0 while it's paused. Set on any thread.
        var ours: f32 = 1;

        // Game thread only

        /// The one whose update is going on, 0 for none.
        var updating: std.Thread.Id = 0;

        /// The game's own speed while ours is in the times.
        var own_speed: ?f32 = null;

        /// Steps it's to run, short of a whole one.
        var owed: f32 = 0;

        /// One has run this frame.
        var has_run: bool = false;

        fn stepAt() switch (tag) {
            .Ys8 => @TypeOf(World.step_find()),
            .Ys9 => @TypeOf(World.stepUnless_find()),
            .Nayuta => @TypeOf(World.run_find()),
        } {
            return switch (tag) {
                .Ys8 => World.step_find(),
                .Ys9 => World.stepUnless_find(),
                .Nayuta => World.run_find(),
            };
        }

        pub fn start(given: W.Api) void {
            phase = given.phases().provide(W.Update);
            if (phase.table == null) return;
            reads = given.scene().readIn(Yama.ReadScene, .on);
            const lost = "its updates can't be followed";
            _ = sdk.hooks.add(Show, Yama.Screen.show_find(tag), shown, &show, "what's drawn over it is a frame late", .{});
            _ = sdk.hooks.add(Wait, Yama.Screen.waitForFrame_find(tag), waited, &wait, lost, .{});
            const detour = switch (tag) {
                .Ys8 => stepped,
                .Ys9 => steppedUnless,
                .Nayuta => ran,
            };
            if (!sdk.hooks.add(Step, stepAt(), detour, &step, "its speed can't be changed", .{})) return;
            const scene = given.scene();
            applied = scene.components(W.Speed).apply(.from(apply));
            scene.components(W.SpeedRange).give(W.game_entity, if (is_nayuta) .{ .max = most_steps } else .{}) catch {};
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&step.hook);
            sdk.drop(&wait.hook);
            sdk.drop(&show.hook);
            sdk.drop(&reads);
            sdk.drop(&phase);
            own_speed = null;
            updating = 0;
        }

        /// Whether `Hud` hears of steps.
        pub fn isStepped() bool {
            return step.hook.table != null;
        }

        fn apply(entity: W.EntityId, to: ?W.Speed) W.SceneError.Error!void {
            if (entity != W.game_entity) return error.NotFound;
            const x = to orelse W.Speed{};
            @atomicStore(f32, &ours, if (x.paused) 0 else @floatCast(@max(x.simulation, 0)), .release);
        }

        // Its frames

        fn waited(screen: *Yama.Screen) callconv(.c) i32 {
            endUpdate();
            const goes_on = wait.original(screen);
            phase.begin();
            updating = std.Thread.getCurrentId();
            return goes_on;
        }

        fn shown(screen: *Yama.Screen) callconv(.c) u64 {
            endUpdate();
            return show.original(screen);
        }

        /// Its thread's the window's, and another can show a loading screen.
        fn endUpdate() void {
            if (updating != std.Thread.getCurrentId()) return;
            updating = 0;
            Models(tag).updatedAll();
            phase.end();
        }

        // Ys's times

        fn stepped(world: *World) callconv(.c) void {
            stepWith(world, .{});
        }

        fn steppedUnless(world: *World, paused: bool) callconv(.c) void {
            stepWith(world, .{paused});
        }

        /// The world's speed is ours too for the step, unless the game sets it meanwhile.
        fn stepWith(world: *World, args: anytype) void {
            defer Hud(tag).afterStep(world);
            const to = @atomicLoad(f32, &ours, .acquire);
            own_speed = null;
            if (to == 1) return @call(.auto, step.original, .{world} ++ args);
            const own = world.speed;
            world.speed = own * to;
            @call(.auto, step.original, .{world} ++ args);
            if (world.speed == own * to) world.speed = own;
            own_speed = own;
            if (to > 0) return;
            // They ease to it, and stopped is stopped
            world.time = 0;
            world.slowedTime = 0;
        }

        /// The frame's times without our speed. Null if it's not in them.
        pub fn unslowed(world: *const World) ?struct { time: f32, slowed: f32 } {
            const time = world.realTime * (own_speed orelse return null);
            return .{ .time = time, .slowed = if (world.time > 0) world.slowedTime * (time / world.time) else time };
        }

        // Nayuta's steps

        /// Runs none, one or more in place of it.
        fn ran(steps: *World, last: i32, first: i32) callconv(.c) bool {
            if (first != 0) has_run = false;
            owed += @atomicLoad(f32, &ours, .acquire);
            const whole = @floor(owed);
            owed -= whole;
            const count: u32 = @trunc(@min(whole, most_steps));
            if (count == 0) {
                // The frame counted it
                steps.count -%= 1;
                settle();
                return true;
            }
            for (0..count) |i| {
                if (i > 0) steps.count +%= 1;
                const goes_on = step.original(steps, if (i + 1 == count) last else 0, @intFromBool(!has_run));
                has_run = true;
                if (!goes_on) return false;
            }
            return true;
        }

        /// The camera and models, which only a step would place for the draw.
        fn settle() void {
            const field = (Yama.field_find(tag) orelse return).* orelse return;
            Camera(tag).whilePaused(field);
            if (Yama.Field(tag).placeObjects_find()) |place| _ = place(field);
        }
    };
}
