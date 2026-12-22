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

    gauge_hook: W.Hook = .none,
    gauge_speed: f32 = 0.25,

    pub fn start(x: *Example, given: W.Api) Skry.Promise(W.StartError) {
        x.wraith = given;
        // Each adds what it can, so one the game changed doesn't stop the rest
        const tweaks = given.tweaks();
        x.attached[0] = x.addFreeShopping(tweaks);
        x.attached[1] = tweaks.of(Horizon.GiveMira).attach(.from(&give_mira));
        x.attached[2] = tweaks.of(Horizon.TailingStealth).attach(.from(&tailing_stealth));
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
        return tweaks.of(Horizon.FreeShopping).attach(.from(&free_shopping));
    }

    fn spendMira(x: *Example, manager: *Horizon.GameStateManager, amount: u32) u32 {
        _ = amount;
        return x.spend.original(manager, 0);
    }

    const FreeShopping = struct {
        pub fn start(_: *FreeShopping, _: Horizon.FreeShopping) W.TweakError.Error!void {
            example.spend.hook.setEnabled(true);
        }

        pub fn stop(_: *FreeShopping) void {
            example.spend.hook.setEnabled(false);
        }
    };

    // Give Mira, with an amount you choose

    const GiveMira = struct {
        pub fn start(_: *GiveMira, values: Horizon.GiveMira) W.TweakError.Error!void {
            // NotFound before a save's loaded
            _ = (try Horizon.GameStateManager.instanceOrFail()).giveMira(values.amount);
        }
    };

    // Tailing without being seen. `expect` stops it patching a changed game

    const TailingStealth = struct {
        patch: W.Patch = .none,

        pub fn start(t: *TailingStealth, _: Horizon.TailingStealth) W.TweakError.Error!void {
            // Both go in, or neither
            t.patch = example.wraith.code().patchAll(&[_]W.PatchPlace{
                .{ .at = Horizon.tailingSeen_find(), .code = .of(.{ .hex = .from("EB") }), .options = .{ .expect = .from("76") } },
                .{ .at = Horizon.tailingGauge_find(), .code = .of(.{ .hex = .from("EB 02") }), .options = .{ .expect = .from("F3 0F 5F FE") } },
            }) catch {
                example.wraith.log().failed("can't patch tailing");
                return error.Failed;
            };
        }

        pub fn stop(t: *TailingStealth) void {
            t.patch.drop();
        }
    };

    // Or let it fill, slower, with a mid hook on the game's registers

    fn addSlowTailingGauge(x: *Example, tweaks: W.Tweaks) Skry.Owned {
        x.gauge_hook = x.wraith.hooks().mid(Horizon.tailingGaugeStore_find(), .init(x, gaugeStore), .{}) catch {
            x.wraith.log().failed("can't hook where the tailing gauge is stored");
            return .none;
        };
        x.gauge_hook.setEnabled(false);
        return tweaks.of(Horizon.SlowTailingGauge).attach(.from(&slow_tailing_gauge));
    }

    /// xmm7 has the new gauge and rdi what it goes in, so only part of the change is kept.
    fn gaugeStore(x: *Example, cpu: *W.Cpu) void {
        const state: *Horizon.TailingState = @ptrFromInt(cpu.rdi);
        const next = cpu.xmm7.f32x4[0];
        cpu.xmm7.f32x4[0] = state.gauge + (next - state.gauge) * @atomicLoad(f32, &x.gauge_speed, .monotonic);
    }

    const SlowTailingGauge = struct {
        pub fn start(s: *SlowTailingGauge, values: Horizon.SlowTailingGauge) W.TweakError.Error!void {
            try s.changed(values);
            example.gauge_hook.setEnabled(true);
        }

        pub fn changed(_: *SlowTailingGauge, values: Horizon.SlowTailingGauge) W.TweakError.Error!void {
            @atomicStore(f32, &example.gauge_speed, values.speed, .monotonic);
        }

        pub fn stop(_: *SlowTailingGauge) void {
            example.gauge_hook.setEnabled(false);
        }
    };
};

var example: Example = .{};
var free_shopping: Example.FreeShopping = .{};
var give_mira: Example.GiveMira = .{};
var tailing_stealth: Example.TailingStealth = .{};
var slow_tailing_gauge: Example.SlowTailingGauge = .{};

comptime {
    W.entry.give(&example);
}
