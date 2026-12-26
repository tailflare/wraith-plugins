// Four tweaks for Trails beyond the Horizon, as in the other examples.

using Skry;
using Wraith;

namespace ExampleCsAot
{
    sealed unsafe class Example : IPluginMain
    {
        Api wraith;

        /// Each tweak's code, attached until it's dropped.
        readonly List<Owned> attached = [];

        readonly Detour<GameStateManager.spendMira_fn> spend = new();
        Hook? gaugeHook;

        /// Set on a task, read on the game's thread.
        static float gaugeSpeed = 0.25f;

        // Free shopping. Shops still take your Mira, just none of it

        void AddFreeShopping(Tweaks tweaks)
        {
            try
            {
                // Off till the tweak's on
                wraith.hooks().add(GameStateManager.spendMira_find(), (manager, _) => spend.original(manager, 0), spend, new() { enabled = false });
            }
            catch (SkryException<HookError>)
            {
                wraith.log().failed("can't hook spendMira");
                return;
            }
            attached.Add(tweaks.of<FreeShopping>().attach(new FreeShoppingCode(spend.hook)));
        }

        sealed class FreeShoppingCode(Hook hook) : ITweakCode<FreeShopping>
        {
            public TweakError start(FreeShopping _)
            {
                hook.setEnabled(true);
                return default;
            }

            public void stop() => hook.setEnabled(false);
        }

        // Give Mira, with an amount you choose

        sealed class GiveMiraCode(Api wraith) : ITweakCode<GiveMira>
        {
            public TweakError start(GiveMira values)
            {
                var manager = GameStateManager.instance();
                if (manager == null)
                {
                    wraith.log().write(Level.warn, "Load a save first");
                    return TweakError.Failed;
                }
                manager->giveMira(values.amount);
                return default;
            }
        }

        // Tailing without being seen. `expect` stops it patching a changed game

        sealed class TailingStealthCode(Api wraith) : ITweakCode<TailingStealth>
        {
            Patch? patch;

            public TweakError start(TailingStealth _)
            {
                // Both go in, or neither
                ReadOnlySpan<PatchPlace> places =
                [
                    new() { at = Globals.tailingSeen_find(), code = PatchCode.of_hex("EB"), options = new() { expect = "76" } },
                    new() { at = Globals.tailingGauge_find(), code = PatchCode.of_hex("EB 02"), options = new() { expect = "F3 0F 5F FE" } },
                ];
                try
                {
                    patch = wraith.code().patchAll(places);
                    return default;
                }
                catch (SkryException<CodeError>)
                {
                    wraith.log().failed("can't patch tailing");
                    return TweakError.Failed;
                }
            }

            public void stop()
            {
                patch?.Dispose();
                patch = null;
            }
        }

        // Or let it fill, slower, with a mid hook on the game's registers

        /// Stores only part of the change: xmm7 is the new gauge, and rdi the state it goes in.
        static void GaugeStore(Cpu* cpu)
        {
            var state = (TailingState*)cpu->rdi;
            var next = cpu->xmm7.f32x4[0];
            cpu->xmm7.f32x4[0] = state->gauge + (next - state->gauge) * Volatile.Read(ref gaugeSpeed);
        }

        void AddSlowTailingGauge(Tweaks tweaks)
        {
            try
            {
                gaugeHook = wraith.hooks().mid(Globals.tailingGaugeStore_find(), GaugeStore, new() { enabled = false });
            }
            catch (SkryException<HookError>)
            {
                wraith.log().failed("can't hook where the tailing gauge is stored");
                return;
            }
            attached.Add(tweaks.of<SlowTailingGauge>().attach(new SlowTailingGaugeCode(gaugeHook.Value)));
        }

        sealed class SlowTailingGaugeCode(Hook hook) : ITweakCode<SlowTailingGauge>
        {
            public TweakError start(SlowTailingGauge values)
            {
                changed(values);
                hook.setEnabled(true);
                return default;
            }

            public TweakError changed(SlowTailingGauge values)
            {
                Volatile.Write(ref gaugeSpeed, values.speed);
                return default;
            }

            public void stop() => hook.setEnabled(false);
        }

        // What Wraith calls

        public Task start(Api wraith)
        {
            this.wraith = wraith;
            // Each adds what it can, so one the game changed doesn't stop the rest
            var tweaks = wraith.tweaks();
            AddFreeShopping(tweaks);
            attached.Add(tweaks.of<GiveMira>().attach(new GiveMiraCode(wraith)));
            attached.Add(tweaks.of<TailingStealth>().attach(new TailingStealthCode(wraith)));
            AddSlowTailingGauge(tweaks);
            return Task.CompletedTask;
        }

        public Task stop()
        {
            // The tweaks go off first, so nothing's turned on as the rest goes
            foreach (var code in attached) code.Dispose();
            attached.Clear();
            spend.hook.Dispose();
            gaugeHook?.Dispose();
            gaugeHook = null;
            return Task.CompletedTask;
        }
    }
}

namespace Wraith
{
    public static partial class Entry
    {
        public static partial IPluginMain entry() => Sdk.Plugin(new ExampleCsAot.Example());
    }
}
