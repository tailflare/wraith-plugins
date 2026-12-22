// Four tweaks for Trails beyond the Horizon, as in the other examples.

#include <array>
#include <atomic>
#include <expected>
#include <type_traits>
#include <utility>

#include "examplecpp.hpp"
#include "skry_rt.hpp"
#include "wraith.hpp"
#include "wraith_sdk.h"

namespace Horizon = ExampleCpp;

using SpendMira = std::remove_pointer_t<Horizon::GameStateManager::spendMira_fn>;

struct Example : Wraith::PluginMain::Interface {
    Wraith::Api wraith{};

    // What the tweaks are attached with, dropped first as the plugin stops
    std::array<Skry::Own<Skry::Owned>, 4> attached;

    Wraith::Detour<SpendMira> spend{};

    Skry::Own<Wraith::Patch> tailing;

    Skry::Own<Wraith::Hook> gauge_hook;

    // Set on a task, read on the game's thread
    std::atomic<float> gauge_speed = 0.25f;

    Skry::Promise<Wraith::StartError> start(Wraith::Api given) override;
    Skry::Done stop() override;

    Skry::Own<Skry::Owned> addFreeShopping(Wraith::Tweaks tweaks);
    Skry::Own<Skry::Owned> addSlowTailingGauge(Wraith::Tweaks tweaks);
};

static Example example;

// Free shopping. Shops still take your Mira, just none of it

static uint32_t spendMira(Horizon::GameStateManager *manager, uint32_t) {
    return example.spend.original(manager, 0);
}

static struct : Wraith::TweakCode<Horizon::FreeShopping>::Interface {
    std::expected<void, Wraith::TweakError> start(const Horizon::FreeShopping &) override {
        example.spend.hook.setEnabled(true);
        return {};
    }

    void stop() override { example.spend.hook.setEnabled(false); }
} freeShopping;

Skry::Own<Skry::Owned> Example::addFreeShopping(Wraith::Tweaks tweaks) {
    // Off till the tweak's on
    if (!wraith.hooks().add(Horizon::GameStateManager::spendMira_find(), spendMira, &spend, { .enabled = false })) {
        wraith.log().failed("can't hook spendMira");
        return {};
    }
    return tweaks.of<Horizon::FreeShopping>().attach(Wraith::TweakCode<Horizon::FreeShopping>::from(&freeShopping));
}

// Give Mira, with an amount you choose

static struct : Wraith::TweakCode<Horizon::GiveMira>::Interface {
    std::expected<void, Wraith::TweakError> start(const Horizon::GiveMira &values) override {
        Horizon::GameStateManager *manager = Horizon::GameStateManager::instance();
        if (!manager) {
            example.wraith.log().write(Wraith::Level::warn, "Load a save first");
            return std::unexpected(Wraith::TweakError::Failed);
        }
        manager->giveMira(values.amount);
        return {};
    }
} giveMira;

// Tailing without being seen. `expect` stops it patching a changed game

static struct : Wraith::TweakCode<Horizon::TailingStealth>::Interface {
    std::expected<void, Wraith::TweakError> start(const Horizon::TailingStealth &) override {
        // Both go in, or neither
        const Wraith::PatchPlace places[] = {
            { Horizon::tailingSeen_find(), Wraith::PatchCode::of_hex("EB"), { .expect = "76" } },
            { Horizon::tailingGauge_find(), Wraith::PatchCode::of_hex("EB 02"), { .expect = "F3 0F 5F FE" } },
        };
        auto patched = example.wraith.code().patchAll(places);
        if (!patched) {
            example.wraith.log().failed("can't patch tailing");
            return std::unexpected(Wraith::TweakError::Failed);
        }
        example.tailing = std::move(*patched);
        return {};
    }

    void stop() override { example.tailing.reset(); }
} tailingStealth;

// Or let it fill, slower, with a mid hook on the game's registers

// xmm7 has the new gauge and rdi what it goes in, so only part of the change is kept
static void gaugeStore(Wraith::Cpu *cpu) {
    auto state = reinterpret_cast<Horizon::TailingState *>(cpu->rdi);
    float next = cpu->xmm7.f32x4[0];
    cpu->xmm7.f32x4[0] = state->gauge + (next - state->gauge) * example.gauge_speed.load(std::memory_order_relaxed);
}

static struct : Wraith::TweakCode<Horizon::SlowTailingGauge>::Interface {
    std::expected<void, Wraith::TweakError> start(const Horizon::SlowTailingGauge &values) override {
        example.gauge_speed.store(values.speed, std::memory_order_relaxed);
        example.gauge_hook->setEnabled(true);
        return {};
    }

    std::expected<void, Wraith::TweakError> changed(const Horizon::SlowTailingGauge &values) override {
        example.gauge_speed.store(values.speed, std::memory_order_relaxed);
        return {};
    }

    void stop() override { example.gauge_hook->setEnabled(false); }
} slowTailingGauge;

Skry::Own<Skry::Owned> Example::addSlowTailingGauge(Wraith::Tweaks tweaks) {
    auto hooked = wraith.hooks().mid(Horizon::tailingGaugeStore_find(), gaugeStore, {});
    if (!hooked) {
        wraith.log().failed("can't hook where the tailing gauge is stored");
        return {};
    }
    gauge_hook = std::move(*hooked);
    gauge_hook->setEnabled(false);
    return tweaks.of<Horizon::SlowTailingGauge>().attach(Wraith::TweakCode<Horizon::SlowTailingGauge>::from(&slowTailingGauge));
}

// What Wraith calls

Skry::Promise<Wraith::StartError> Example::start(Wraith::Api given) {
    wraith_sdk_start(given);
    wraith = given;
    // Each adds what it can, so one the game changed doesn't stop the rest
    auto tweaks = wraith.tweaks();
    attached[0] = addFreeShopping(tweaks);
    attached[1] = tweaks.of<Horizon::GiveMira>().attach(Wraith::TweakCode<Horizon::GiveMira>::from(&giveMira));
    attached[2] = tweaks.of<Horizon::TailingStealth>().attach(Wraith::TweakCode<Horizon::TailingStealth>::from(&tailingStealth));
    attached[3] = addSlowTailingGauge(tweaks);
    co_return {};
}

Skry::Done Example::stop() {
    // The tweaks go off first, so nothing's turned on as the rest goes
    for (auto &a : attached) a.reset();
    if (spend.hook) spend.hook.drop();
    gauge_hook.reset();
    co_return;
}

WRAITH_ENTRY(example);
