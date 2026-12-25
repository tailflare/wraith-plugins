//! The game's update, and the world's speed through the one scripts set. Menus and the field's camera aren't slowed.

const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const Clips = @import("clips.zig").Clips;
const Models = @import("models.zig").Models;
const F = @import("ed8plugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ed8 = F.Ed8Plugin;

pub fn Time(comptime tag: F.FalcomEd8) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const App = Ed8.App(tag);

        /// The others' only change theirs in scripts, so it's set before the update.
        const eases = switch (base) {
            .Cs1, .Cs2, .TokyoXanadu => false,
            else => true,
        };

        const Update = fn (*App, f32) callconv(skry.thiscall) i32;
        const Walk = if (base == .Cs3) sdk.hooks.FnOf(@TypeOf(Ed8.Walker.update_find())) else fn () callconv(.c) void;

        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var set: W.Hook = .none;
        var walk: W.Detour(Walk) = .{ .hook = .none, .original = undefined };

        var phase: W.ProvidedPhase = .none;
        var reads: Skry.Owned = .none;
        var applied: Skry.Owned = .none;

        /// Of normal, 0 while it's paused. Set on any thread.
        var ours: f32 = 1;

        /// `ours`, for the whole of an update.
        var now: f32 = 1;

        var is_updating: bool = false;

        /// The game's own speed and what's in its place. Game thread only.
        var scaled: ?struct { own: f32, with: f32 } = null;

        pub fn start(given: W.Api) void {
            phase = given.phases().provide(W.Update);
            if (phase.table == null) return;
            reads = given.scene().readIn(Ed8.ReadScene, .on);
            const lost = "its speed can't be changed";
            // First, as it can't be stopped without it
            if (base == .Cs3 and !sdk.hooks.add(Walk, Ed8.Walker.update_find(), walked, &walk, lost, .{})) return;
            if (eases) set = sdk.hooks.mid(Ed8.speedSet_find(tag), paced, "its speed is off while a script changes it", .{});
            if (!sdk.hooks.add(Update, updateOf(), updated, &update, lost, .{})) return;
            const scene = given.scene();
            applied = scene.components(W.Speed).apply(.from(apply));
            scene.components(W.SpeedRange).give(W.game_entity, .{}) catch {};
        }

        pub fn stop() void {
            sdk.drop(&applied);
            sdk.drop(&update.hook);
            sdk.drop(&set);
            sdk.drop(&walk.hook);
            sdk.drop(&reads);
            sdk.drop(&phase);
        }

        fn updateOf() ?*const Update {
            return switch (base) {
                .Cs2, .Cs4, .TokyoXanadu => @ptrCast((Ed8.AppCalls_table(tag) orelse return null).update),
                else => App.update_find(),
            };
        }

        fn apply(entity: W.EntityId, to: ?W.Speed) W.SceneError.Error!void {
            if (entity != W.game_entity) return error.NotFound;
            const x = to orelse W.Speed{};
            @atomicStore(f32, &ours, if (x.paused) 0 else @floatCast(@max(x.simulation, 0)), .release);
        }

        fn updated(app: *App, dt: f32) callconv(skry.thiscall) i32 {
            phase.begin();
            defer phase.end();
            defer Models(tag).updatedAll();
            now = @atomicLoad(f32, &ours, .acquire);
            @atomicStore(bool, &is_updating, true, .release);
            defer @atomicStore(bool, &is_updating, false, .release);
            if (set.table == null) scale(app);
            defer putBack(app);
            Clips(tag).load();
            return update.original(app, dt);
        }

        /// Cold Steel IV gets here several times an update in Turbo Mode.
        fn paced(cpu: *W.Cpu) callconv(.c) void {
            if (eases) scale(@ptrFromInt(cpu.rbx));
        }

        fn scale(app: *App) void {
            if (scaled) |x| if (app.speed == x.with) return;
            const own = app.speed;
            app.speed = own * now;
            scaled = .{ .own = own, .with = app.speed };
        }

        /// The game's again, unless a script set another.
        fn putBack(app: *App) void {
            if (scaled) |x| if (app.speed == x.with) {
                app.speed = x.own;
            };
            scaled = null;
        }

        /// It divides by `dt`, and nobody moves in no time.
        fn walked(walker: *Ed8.Walker, dt: f32) callconv(skry.thiscall) void {
            if (dt != 0) walk.original(walker, dt);
        }

        /// How fast this update goes, of normal.
        pub fn pace() f32 {
            return now;
        }

        pub fn isUpdating() bool {
            return @atomicLoad(bool, &is_updating, .acquire);
        }
    };
}
