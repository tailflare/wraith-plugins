//! Four tweaks for Trails beyond the Horizon, as in the other examples.

const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Horizon = @import("examplezig").ExampleZig;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const SpendMira = @typeInfo(Horizon.GameStateManager.spendMira_fn).pointer.child;

const Example = struct {
    wraith: W.Api = .none,

    /// What the tweaks are attached with, dropped first as the plugin stops.
    attached: [4]Skry.Owned = @splat(.none),

    spend: W.Detour(SpendMira) = .{ .hook = .none, .original = undefined },

    tailing: W.Patch = .none,

    gauge_hook: W.Hook = .none,
    gauge_speed: f32 = 0.25,

    pub fn start(x: *Example, given: W.Api) Skry.Promise(W.StartError) {
        x.wraith = given;
        // Each adds what it can, so one the game changed doesn't stop the rest
        const tweaks = given.tweaks();
        x.attached[0] = x.addFreeShopping(tweaks);
        x.attached[1] = tweaks.action(Horizon.GiveMira).attach(.init(x, giveMira));
        x.attached[2] = tweaks.of(Horizon.TailingStealth).attach(.init(x, tailingStealth));
        x.attached[3] = x.addSlowTailingGauge(tweaks);
        return .ready(given.runtime(), {});
    }

    pub fn stop(x: *Example) Skry.Done {
        // The tweaks go off first, so nothing's turned on as the rest goes
        for (x.attached) |a| if (a.table != null) a.drop();
        for ([_]W.Hook{ x.spend.hook, x.gauge_hook }) |hook| if (hook.table != null) hook.drop();
        const done: Skry.Done = Skry.Done.ready(x.wraith.runtime());
        x.* = .{};
        return done;
    }

    // Free shopping. Shops still take your Mira, just none of it

    fn addFreeShopping(x: *Example, tweaks: W.Tweaks) Skry.Owned {
        const spend = Horizon.GameStateManager.spendMira_find();
        // Off till the tweak's on
        x.wraith.hooks().add(SpendMira, spend, .init(x, spendMira), &x.spend, .{ .enabled = false }) catch {
            x.wraith.log().failed("can't hook spendMira");
            return .none;
        };
        return tweaks.of(Horizon.FreeShopping).attach(.init(x, freeShopping));
    }

    fn spendMira(x: *Example, manager: *Horizon.GameStateManager, amount: u32) u32 {
        _ = amount;
        return x.spend.original(manager, 0);
    }

    fn freeShopping(x: *Example, on: bool, _: Horizon.FreeShopping) W.TweakError.Error!void {
        x.spend.hook.setEnabled(on);
    }

    // Give Mira, with an amount you choose

    fn giveMira(_: *Example, values: Horizon.GiveMira) W.TweakError.Error!void {
        // NotFound before a save's loaded
        _ = (try Horizon.GameStateManager.instanceOrFail()).giveMira(values.amount);
    }

    // Tailing without being seen. `expect` stops it patching a changed game

    fn tailingStealth(x: *Example, on: bool, _: Horizon.TailingStealth) W.TweakError.Error!void {
        if (!on) {
            if (x.tailing.table != null) x.tailing.drop();
            x.tailing = .none;
            return;
        }
        // Both go in, or neither
        x.tailing = x.wraith.code().patchAll(&[_]W.PatchPlace{
            .{ .at = Horizon.tailingSeen_find(), .code = .of(.{ .hex = .from("EB") }), .options = .{ .expect = .from("76") } },
            .{ .at = Horizon.tailingGauge_find(), .code = .of(.{ .hex = .from("EB 02") }), .options = .{ .expect = .from("F3 0F 5F FE") } },
        }) catch {
            x.wraith.log().failed("can't patch tailing");
            return error.Failed;
        };
    }

    // Or let it fill, slower, with a mid hook on the game's registers

    fn addSlowTailingGauge(x: *Example, tweaks: W.Tweaks) Skry.Owned {
        x.gauge_hook = x.wraith.hooks().mid(Horizon.tailingGaugeStore_find(), .init(x, gaugeStore), .{}) catch {
            x.wraith.log().failed("can't hook where the tailing gauge is stored");
            return .none;
        };
        x.gauge_hook.setEnabled(false);
        return tweaks.of(Horizon.SlowTailingGauge).attach(.init(x, slowTailingGauge));
    }

    /// xmm7 has the new gauge and rdi what it goes in, so only part of the change is kept.
    fn gaugeStore(x: *Example, cpu: *W.Cpu) void {
        const state: *Horizon.TailingState = @ptrFromInt(cpu.rdi);
        const next = cpu.xmm7.f32x4[0];
        cpu.xmm7.f32x4[0] = state.gauge + (next - state.gauge) * @atomicLoad(f32, &x.gauge_speed, .monotonic);
    }

    fn slowTailingGauge(x: *Example, on: bool, values: Horizon.SlowTailingGauge) W.TweakError.Error!void {
        @atomicStore(f32, &x.gauge_speed, values.speed, .monotonic);
        x.gauge_hook.setEnabled(on);
    }
};

var example: Example = .{};

comptime {
    W.entry.give(&example);
}
