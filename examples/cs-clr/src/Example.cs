// Four tweaks for Trails beyond the Horizon, as in the other examples.

using System.Runtime.InteropServices;
using Skry;
using Wraith;

namespace ExampleCsClr
{
    sealed unsafe class Example : IPluginMain
    {
        Api wraith;

        /// Takes each tweak's code off, first as the plugin stops.
        readonly List<Action> detach = [];

        Hook? gaugeHook;
        bool spendHooked;

        /// Set on a task, read on the game's thread.
        static float gaugeSpeed = 0.25f;

        // The host writes it as it hooks, so it never moves
        static readonly Detour_fn0void* spend = (Detour_fn0void*)NativeMemory.AllocZeroed((nuint)sizeof(Detour_fn0void));

        void Attach<T>(Tweaks tweaks, ITweakCode<T> code) where T : unmanaged
        {
            var given = TweakCode<T>.From(code);
            var attached = tweaks.of<T>().attach(given);
            detach.Add(() =>
            {
                if (!attached.IsNull) attached.Dispose();
                given.Free();
            });
        }

        // Free shopping. Shops still take your Mira, just none of it

        void AddFreeShopping(Tweaks tweaks)
        {
            var detour = Fn_2pGameStateManageru32u32.Owned((manager, _) => ((delegate* unmanaged[Cdecl]<GameStateManager*, uint, uint>)spend->original)(manager, 0));
            try
            {
                // Off till the tweak's on
                wraith.hooks().add(GameStateManager.spendMira_find(), detour, spend, new HookOptions { enabled = false });
            }
            catch (SkryException<HookError>)
            {
                wraith.log().failed("can't hook spendMira");
                return;
            }
            spendHooked = true;
            Attach(tweaks, new FreeShoppingCode());
        }

        sealed class FreeShoppingCode : ITweakCode<FreeShopping>
        {
            public TweakError start(FreeShopping _)
            {
                spend->hook.setEnabled(true);
                return default;
            }

            public void stop() => spend->hook.setEnabled(false);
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
                    new() { at = Globals.tailingSeen_find(), code = PatchCode.of_hex(Str.Of("EB"u8)), options = new() { expect = Str.Of("76"u8) } },
                    new() { at = Globals.tailingGauge_find(), code = PatchCode.of_hex(Str.Of("EB 02"u8)), options = new() { expect = Str.Of("F3 0F 5F FE"u8) } },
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
                gaugeHook = wraith.hooks().mid(Globals.tailingGaugeStore_find(), GaugeStore, new MidHookOptions { enabled = false });
            }
            catch (SkryException<HookError>)
            {
                wraith.log().failed("can't hook where the tailing gauge is stored");
                return;
            }
            Attach(tweaks, new SlowTailingGaugeCode(gaugeHook.Value));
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
            Attach(tweaks, new GiveMiraCode(wraith));
            Attach(tweaks, new TailingStealthCode(wraith));
            AddSlowTailingGauge(tweaks);
            return Task.CompletedTask;
        }

        public Task stop()
        {
            // The tweaks go off first, so nothing's turned on as the rest goes
            foreach (var off in detach) off();
            detach.Clear();
            if (spendHooked) spend->hook.Dispose();
            spendHooked = false;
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
        public static partial IPluginMain entry() => Sdk.Plugin(new ExampleCsClr.Example());
    }
}
