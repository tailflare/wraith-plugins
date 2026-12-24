//! Four tweaks for Trails beyond the Horizon, as in the other examples.

use core::ffi::c_void;
use core::mem::MaybeUninit;
use core::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use examplerust::ExampleRust as Horizon;
use skry::{Own, Owned};
use std::sync::OnceLock;
use wraith::Wraith::{
    Api, Cpu, Detour, Hook, HookOptions, Level, MidHookOptions, Patch, PatchCode_Value,
    PatchOptions, PatchPlace, PluginMainInterface, StartError, TweakCode, TweakCodeInterface,
    TweakError, Tweaks,
};
use wraith_sdk::Mutex;

type SpendMira =
    skry::Fn<unsafe extern "C" fn(*mut c_void, *mut Horizon::GameStateManager, u32) -> u32>;

struct Example {
    wraith: OnceLock<Api>,

    /// What the tweaks are attached with, dropped first as the plugin stops.
    attached: Mutex<Vec<Own<Owned>>>,

    tailing: Mutex<Option<Own<Patch>>>,

    gauge_hook: Mutex<Option<Own<Hook>>>,

    /// An `f32`'s bits. Set on a task, read on the game's thread.
    gauge_speed: AtomicU32,
}

static EXAMPLE: Example = Example {
    wraith: OnceLock::new(),
    attached: Mutex::new(Vec::new()),
    tailing: Mutex::new(None),
    gauge_hook: Mutex::new(None),
    gauge_speed: AtomicU32::new(0.25f32.to_bits()),
};

// The host writes it as it hooks
static mut SPEND: MaybeUninit<Detour<SpendMira>> = MaybeUninit::uninit();
static SPEND_HOOKED: AtomicBool = AtomicBool::new(false);

fn spend() -> *mut Detour<SpendMira> {
    (&raw mut SPEND).cast()
}

fn wraith() -> Api {
    *EXAMPLE.wraith.get().expect("started")
}

// Free shopping. Shops still take your Mira, just none of it

fn add_free_shopping(tweaks: Tweaks) -> Option<Own<Owned>> {
    let wraith = wraith();
    let detour = SpendMira::boxed(|manager, _| unsafe { ((*spend()).original)(manager, 0) });
    // Off till the tweak's on
    if wraith
        .hooks()
        .add(
            Horizon::GameStateManager::spendMira_find(),
            detour,
            spend(),
            HookOptions {
                enabled: false,
                ..Default::default()
            },
        )
        .is_err()
    {
        wraith.log().failed("can't hook spendMira");
        return None;
    }
    SPEND_HOOKED.store(true, Ordering::Release);
    tweaks
        .of::<Horizon::FreeShopping>()
        .attach(TweakCode::from(&FreeShopping))
}

struct FreeShopping;

impl TweakCodeInterface<Horizon::FreeShopping> for FreeShopping {
    fn start(&self, _: *const Horizon::FreeShopping) -> Result<(), TweakError> {
        unsafe { (*spend()).hook.setEnabled(true) };
        Ok(())
    }

    fn stop(&self) {
        unsafe { (*spend()).hook.setEnabled(false) };
    }
}

// Give Mira, with an amount you choose

struct GiveMira;

impl TweakCodeInterface<Horizon::GiveMira> for GiveMira {
    fn start(&self, values: *const Horizon::GiveMira) -> Result<(), TweakError> {
        let Some(manager) = Horizon::GameStateManager::instance() else {
            wraith().log().write(Level::warn, "Load a save first");
            return Err(TweakError::Failed);
        };
        manager.giveMira(unsafe { (*values).amount });
        Ok(())
    }
}

// Tailing without being seen. `expect` stops it patching a changed game

struct TailingStealth;

impl TweakCodeInterface<Horizon::TailingStealth> for TailingStealth {
    fn start(&self, _: *const Horizon::TailingStealth) -> Result<(), TweakError> {
        // Both go in, or neither
        let places = [
            PatchPlace {
                at: Horizon::tailingSeen_find(),
                code: PatchCode_Value::hex("EB".into()).into(),
                options: PatchOptions {
                    expect: "76".into(),
                    ..Default::default()
                },
            },
            PatchPlace {
                at: Horizon::tailingGauge_find(),
                code: PatchCode_Value::hex("EB 02".into()).into(),
                options: PatchOptions {
                    expect: "F3 0F 5F FE".into(),
                    ..Default::default()
                },
            },
        ];
        match wraith().code().patchAll(&places) {
            Ok(patch) => {
                *EXAMPLE.tailing.lock() = Some(patch);
                Ok(())
            }
            Err(_) => {
                wraith().log().failed("can't patch tailing");
                Err(TweakError::Failed)
            }
        }
    }

    fn stop(&self) {
        *EXAMPLE.tailing.lock() = None;
    }
}

// Or let it fill, slower, with a mid hook on the game's registers

/// Stores only part of the change: xmm7 is the new gauge, and rdi the state it goes in.
fn gauge_store(cpu: *mut Cpu) {
    let speed = f32::from_bits(EXAMPLE.gauge_speed.load(Ordering::Relaxed));
    unsafe {
        let state = (*cpu).rdi as *const Horizon::TailingState;
        let next = (*cpu).xmm7.f32x4[0];
        (*cpu).xmm7.f32x4[0] = (*state).gauge + (next - (*state).gauge) * speed;
    }
}

fn add_slow_tailing_gauge(tweaks: Tweaks) -> Option<Own<Owned>> {
    let wraith = wraith();
    let Ok(hook) = wraith.hooks().mid(
        Horizon::tailingGaugeStore_find(),
        gauge_store,
        MidHookOptions {
            enabled: false,
            ..Default::default()
        },
    ) else {
        wraith
            .log()
            .failed("can't hook where the tailing gauge is stored");
        return None;
    };
    *EXAMPLE.gauge_hook.lock() = Some(hook);
    tweaks
        .of::<Horizon::SlowTailingGauge>()
        .attach(TweakCode::from(&SlowTailingGauge))
}

struct SlowTailingGauge;

impl SlowTailingGauge {
    fn enable(&self, on: bool) {
        if let Some(hook) = EXAMPLE.gauge_hook.lock().as_ref() {
            hook.setEnabled(on);
        }
    }
}

impl TweakCodeInterface<Horizon::SlowTailingGauge> for SlowTailingGauge {
    fn start(&self, values: *const Horizon::SlowTailingGauge) -> Result<(), TweakError> {
        self.changed(values)?;
        self.enable(true);
        Ok(())
    }

    fn changed(&self, values: *const Horizon::SlowTailingGauge) -> Result<(), TweakError> {
        EXAMPLE
            .gauge_speed
            .store(unsafe { (*values).speed }.to_bits(), Ordering::Relaxed);
        Ok(())
    }

    fn stop(&self) {
        self.enable(false);
    }
}

// What Wraith calls

impl PluginMainInterface for Example {
    async fn start(&self, wraith: Api) -> Result<(), StartError> {
        let _ = self.wraith.set(wraith);
        // Each adds what it can, so one the game changed doesn't stop the rest
        let tweaks = wraith.tweaks();
        let mut attached = self.attached.lock();
        attached.extend(add_free_shopping(tweaks));
        attached.extend(
            tweaks
                .of::<Horizon::GiveMira>()
                .attach(TweakCode::from(&GiveMira)),
        );
        attached.extend(
            tweaks
                .of::<Horizon::TailingStealth>()
                .attach(TweakCode::from(&TailingStealth)),
        );
        attached.extend(add_slow_tailing_gauge(tweaks));
        Ok(())
    }

    async fn stop(&self) {
        // The tweaks go off first, so nothing's turned on as the rest goes
        self.attached.lock().clear();
        if SPEND_HOOKED.swap(false, Ordering::AcqRel) {
            unsafe { (*spend()).hook.drop() };
        }
        *self.gauge_hook.lock() = None;
        *self.tailing.lock() = None;
    }
}

wraith_sdk::entry!(EXAMPLE);
