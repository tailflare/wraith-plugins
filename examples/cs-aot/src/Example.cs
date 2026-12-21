// Four tweaks for Trails beyond the Horizon, as in the other examples.

using System.Runtime.InteropServices;
using Skry;
using Wraith;

namespace ExampleCsAot
{
    sealed unsafe class Example : IPluginMain
    {
        Api wraith;

        /// What the tweaks are attached with, dropped first as the plugin stops.
        readonly List<Owned> attached = [];

        readonly object changing = new();
        Patch? tailing;
        Hook? gaugeHook;
        bool spendHooked;

        /// Set on a task, read on the game's thread.
        static float gaugeSpeed = 0.25f;

        // The host writes it as it hooks, so it never moves
        static readonly Detour_fn0void* spend = (Detour_fn0void*)NativeMemory.AllocZeroed((nuint)sizeof(Detour_fn0void));

        // Free shopping. Shops still take your Mira, just none of it

        Owned AddFreeShopping(Tweaks tweaks)
        {
            var detour = Fn_2pGameStateManageru32u32.Owned((manager, _) => ((delegate* unmanaged[Cdecl]<GameStateManager*, uint, uint>)spend->original)(manager, 0));
            // Off till the tweak's on
            if (wraith.hooks().add(GameStateManager.spendMira_find(), detour, spend, new HookOptions { enabled = false }) != 0)
            {
                wraith.log().failed("can't hook spendMira");
                return default;
            }
            spendHooked = true;
            return tweaks.of<FreeShopping>().attach(TweakSwitch_fn2boolpc_TrTweakError_void<FreeShopping>.Owned((on, _) =>
            {
                spend->hook.setEnabled(on);
                return default;
            }));
        }

        // Give Mira, with an amount you choose

        TweakError GiveMira(GiveMira values)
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

        // Tailing without being seen. `expect` stops it patching a changed game

        TweakError TailingStealth(bool on, TailingStealth _)
        {
            lock (changing)
            {
                tailing?.Dispose();
                tailing = null;
                if (!on) return default;
                // Both go in, or neither
                ReadOnlySpan<PatchPlace> places =
                [
                    new() { at = Globals.tailingSeen_find(), code = PatchCode.of_hex(Str.Of("EB"u8)), options = new() { expect = Str.Of("76"u8) } },
                    new() { at = Globals.tailingGauge_find(), code = PatchCode.of_hex(Str.Of("EB 02"u8)), options = new() { expect = Str.Of("F3 0F 5F FE"u8) } },
                ];
                try
                {
                    tailing = wraith.code().patchAll(places);
                    return default;
                }
                catch (SkryException<CodeError>)
                {
                    wraith.log().failed("can't patch tailing");
                    return TweakError.Failed;
                }
            }
        }

        // Or let it fill, slower, with a mid hook on the game's registers

        /// xmm7 has the new gauge and rdi what it goes in, so only part of the change is kept.
        static void GaugeStore(Cpu* cpu)
        {
            var state = (TailingState*)cpu->rdi;
            var next = cpu->xmm7.f32x4[0];
            cpu->xmm7.f32x4[0] = state->gauge + (next - state->gauge) * Volatile.Read(ref gaugeSpeed);
        }

        Owned AddSlowTailingGauge(Tweaks tweaks)
        {
            try
            {
                gaugeHook = wraith.hooks().mid(Globals.tailingGaugeStore_find(), GaugeStore, new MidHookOptions());
            }
            catch (SkryException<HookError>)
            {
                wraith.log().failed("can't hook where the tailing gauge is stored");
                return default;
            }
            gaugeHook.Value.setEnabled(false);
            return tweaks.of<SlowTailingGauge>().attach(TweakSwitch_fn2boolpc_TrTweakError_void<SlowTailingGauge>.Owned((on, values) =>
            {
                Volatile.Write(ref gaugeSpeed, values.speed);
                lock (changing) gaugeHook?.setEnabled(on);
                return default;
            }));
        }

        // What Wraith calls

        public Task start(Api wraith)
        {
            this.wraith = wraith;
            // Each adds what it can, so one the game changed doesn't stop the rest
            var tweaks = wraith.tweaks();
            foreach (var added in new[]
            {
                AddFreeShopping(tweaks),
                tweaks.action<GiveMira>().attach(TweakAction_fn1pc_TrTweakError_void<GiveMira>.Owned(GiveMira)),
                tweaks.of<TailingStealth>().attach(TweakSwitch_fn2boolpc_TrTweakError_void<TailingStealth>.Owned(TailingStealth)),
                AddSlowTailingGauge(tweaks),
            }) if (!added.IsNull) attached.Add(added);
            return Task.CompletedTask;
        }

        public Task stop()
        {
            // The tweaks go off first, so nothing's turned on as the rest goes
            foreach (var a in attached) a.Dispose();
            attached.Clear();
            if (spendHooked) spend->hook.Dispose();
            spendHooked = false;
            lock (changing)
            {
                gaugeHook?.Dispose();
                gaugeHook = null;
                tailing?.Dispose();
                tailing = null;
            }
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
