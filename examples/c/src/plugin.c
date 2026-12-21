/* Four tweaks for Trails beyond the Horizon, as in the other examples. */

#include "examplec.h"
#include "wraith.h"
#include "wraith_sdk.h"

static Wraith_Api api;

/* What the tweaks are attached with, dropped first as the plugin stops. */
static Skry_Owned attached[4];

/* Says what didn't work, and why, in Wraith's log. */
static void failed(const char *what) {
    Wraith_Log_failed(Wraith_Api_log(api), Skry_String_from(what));
}

/* Free shopping. Shops still take your Mira, just none of it */

static Wraith_Detour_fn0void spend;

static uint32_t spend_mira(void *self, ExampleC_GameStateManager *manager, uint32_t amount) {
    (void)self, (void)amount;
    return ((ExampleC_GameStateManager_spendMira_fn)spend.original)(manager, 0);
}

static const Skry_Fn_0void_Table spend_mira_table = { .call = (void (*)(void *))(void (*)(void))spend_mira };

static Wraith_TweakError free_shopping(void *self, bool on, const Skry_AnyValue *values) {
    (void)self, (void)values;
    Wraith_Hook_setEnabled(spend.hook, on);
    return 0;
}

static const Skry_Fn_2boolpcSkry_AnyValuerWraith_TweakError_void_Table free_shopping_table = { .call = free_shopping };

static Skry_Owned add_free_shopping(Wraith_Tweaks tweaks) {
    ExampleC_GameStateManager_spendMira_fn at = ExampleC_GameStateManager_spendMira_find();
    // Off till the tweak's on
    Wraith_HookOptions off = { .enabled = false };
    Skry_Fn_0void detour = { NULL, &spend_mira_table };
    Wraith_HookError hooked = Wraith_Hooks_add(Wraith_Api_hooks(api), &ExampleC_GameStateManager_spendMira_shape, (void (*)(void))at, detour, &spend, off);
    if (hooked) {
        failed("can't hook spendMira");
        return (Skry_Owned){ 0 };
    }
    Skry_Fn_2boolpcSkry_AnyValuerWraith_TweakError_void heard = { NULL, &free_shopping_table };
    return Wraith_TweakSwitch_Skry_AnyValue_attach(Wraith_Tweaks_of(tweaks, ExampleC_FreeShopping_skry_type), heard);
}

/* Give Mira, with an amount you choose */

static Wraith_TweakError give_mira(void *self, const Skry_AnyValue *values) {
    (void)self;
    const ExampleC_GiveMira *give = (const ExampleC_GiveMira *)values;
    ExampleC_GameStateManager *manager = ExampleC_GameStateManager_instance();
    if (!manager) {
        Wraith_Log_write(Wraith_Api_log(api), Wraith_Level_warn, Skry_String_from("Load a save first"));
        return Wraith_TweakError_Failed;
    }
    ExampleC_GameStateManager_giveMira(manager, give->amount);
    return 0;
}

static const Skry_Fn_1pcSkry_AnyValuerWraith_TweakError_void_Table give_mira_table = { .call = give_mira };

/* Tailing without being seen. `expect` stops it patching a changed game */

static Wraith_Patch tailing;

static Wraith_TweakError tailing_stealth(void *self, bool on, const Skry_AnyValue *values) {
    (void)self, (void)values;
    if (!on) {
        if (tailing.table) Wraith_Patch_drop(tailing);
        tailing = (Wraith_Patch){ 0 };
        return 0;
    }
    /* Both go in, or neither */
    const Wraith_PatchPlace places[] = {
        { ExampleC_tailingSeen_find(), { Wraith_PatchCodeKind_hex, { .hex = Skry_String_from("EB") } }, { .expect = Skry_String_from("76") } },
        { ExampleC_tailingGauge_find(), { Wraith_PatchCodeKind_hex, { .hex = Skry_String_from("EB 02") } }, { .expect = Skry_String_from("F3 0F 5F FE") } },
    };
    Skry_Result_Wraith_CodeError_Wraith_Patch patched = Wraith_Code_patchAll(Wraith_Api_code(api), (Skry_Slice_cWraith_PatchPlace){ places, 2 });
    if (patched.error) {
        failed("can't patch tailing");
        return Wraith_TweakError_Failed;
    }
    tailing = patched.value;
    return 0;
}

static const Skry_Fn_2boolpcSkry_AnyValuerWraith_TweakError_void_Table tailing_stealth_table = { .call = tailing_stealth };

/* Or let it fill, slower, with a mid hook on the game's registers */

static Wraith_Hook gauge_hook;

/* Set on a task, read on the game's thread. */
static volatile float gauge_speed = 0.25f;

/* xmm7 has the new gauge and rdi what it goes in, so only part of the change is kept. */
static void gauge_store(void *self, Wraith_Cpu *cpu) {
    (void)self;
    ExampleC_TailingState *state = (ExampleC_TailingState *)(uintptr_t)cpu->rdi;
    float next = cpu->xmm7.f32x4[0];
    cpu->xmm7.f32x4[0] = state->gauge + (next - state->gauge) * gauge_speed;
}

static const Skry_Fn_1pWraith_Cpuvoid_Table gauge_store_table = { .call = gauge_store };

static Wraith_TweakError slow_tailing_gauge(void *self, bool on, const Skry_AnyValue *values) {
    (void)self;
    gauge_speed = ((const ExampleC_SlowTailingGauge *)values)->speed;
    Wraith_Hook_setEnabled(gauge_hook, on);
    return 0;
}

static const Skry_Fn_2boolpcSkry_AnyValuerWraith_TweakError_void_Table slow_tailing_gauge_table = { .call = slow_tailing_gauge };

static Skry_Owned add_slow_tailing_gauge(Wraith_Tweaks tweaks) {
    Skry_Fn_1pWraith_Cpuvoid callback = { NULL, &gauge_store_table };
    Wraith_MidHookOptions options = { 0 };
    Skry_Result_Wraith_HookError_Wraith_Hook hooked = Wraith_Hooks_mid(Wraith_Api_hooks(api), ExampleC_tailingGaugeStore_find(), callback, options);
    if (hooked.error) {
        failed("can't hook where the tailing gauge is stored");
        return (Skry_Owned){ 0 };
    }
    gauge_hook = hooked.value;
    Wraith_Hook_setEnabled(gauge_hook, false);
    Skry_Fn_2boolpcSkry_AnyValuerWraith_TweakError_void heard = { NULL, &slow_tailing_gauge_table };
    return Wraith_TweakSwitch_Skry_AnyValue_attach(Wraith_Tweaks_of(tweaks, ExampleC_SlowTailingGauge_skry_type), heard);
}

/* What Wraith calls */

static Skry_Promise_rWraith_StartError_void start(void *self, Wraith_Api given) {
    (void)self;
    wraith_sdk_start(given);
    api = given;
    // Each adds what it can, so one the game changed doesn't stop the rest
    Wraith_Tweaks tweaks = Wraith_Api_tweaks(api);
    attached[0] = add_free_shopping(tweaks);
    Skry_Fn_1pcSkry_AnyValuerWraith_TweakError_void run = { NULL, &give_mira_table };
    attached[1] = Wraith_TweakAction_Skry_AnyValue_attach(Wraith_Tweaks_action(tweaks, ExampleC_GiveMira_skry_type), run);
    Skry_Fn_2boolpcSkry_AnyValuerWraith_TweakError_void heard = { NULL, &tailing_stealth_table };
    attached[2] = Wraith_TweakSwitch_Skry_AnyValue_attach(Wraith_Tweaks_of(tweaks, ExampleC_TailingStealth_skry_type), heard);
    attached[3] = add_slow_tailing_gauge(tweaks);

    SkryRt_Resolver resolver;
    Skry_Promise_u8 made = SkryRt_Runtime_promise(Wraith_Api_runtime(api), sizeof(Wraith_StartError), &resolver);
    Skry_Promise_rWraith_StartError_void started = { made.self, (const Skry_Promise_rWraith_StartError_void_Table *)made.table };
    Wraith_StartError none = 0;
    SkryRt_Resolver_resolve(resolver, &none);
    return started;
}

static Skry_Done stop(void *self) {
    (void)self;
    // The tweaks go off first, so nothing's turned on as the rest goes
    for (int i = 0; i < 4; i++)
        if (attached[i].table) Skry_Owned_drop(attached[i]);
    if (spend.hook.table) Wraith_Hook_drop(spend.hook);
    if (gauge_hook.table) Wraith_Hook_drop(gauge_hook);
    SkryRt_Resolver resolver;
    Skry_Done stopped = SkryRt_Runtime_done(Wraith_Api_runtime(api), &resolver);
    uint8_t done = 0;
    SkryRt_Resolver_resolve(resolver, &done);
    return stopped;
}

static const Wraith_PluginMain_Table table = { .start = start, .stop = stop };

WRAITH_ENTRY(NULL, &table)
