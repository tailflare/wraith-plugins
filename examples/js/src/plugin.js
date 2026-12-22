// Four tweaks for Trails beyond the Horizon, as in the other examples.

const Game = ExampleJs;

/** @implements {Wraith.PluginMain} */
class Example {
    /** @type {Wraith.Api} */
    wraith = /** @type {any} */ (null);

    /** @type {(Skry.Owned | null)[]} */
    attached = [];

    /** @type {Wraith.Script.Hook<typeof Game.GameStateManager.spendMira> | null} */
    spend = null;

    /** @type {Wraith.Hook | null} */
    gauge = null;

    /** @type {Wraith.Patch | null} */
    tailing = null;

    // Free shopping. Shops still take your Mira, just none of it

    addFreeShopping() {
        // Off till the tweak's on
        const spend = this.wraith.hooks().hook(Game.GameStateManager.spendMira, (hook, manager) => hook.original(manager, 0), { disabled: true });
        this.spend = spend;
        return this.wraith.tweaks().of(Game.FreeShopping).attach({
            start() { spend.enable(); },
            stop() { spend.disable(); },
        });
    }

    // Give Mira, with an amount you choose

    addGiveMira() {
        return this.wraith.tweaks().of(Game.GiveMira).attach({
            start(values) {
                const manager = Game.GameStateManager.instance;
                if (!manager) throw new Error('Load a save first');
                manager.giveMira(values.amount);
            },
        });
    }

    // Tailing without being seen. `expect` stops it patching a changed game

    addTailingStealth() {
        return this.wraith.tweaks().of(Game.TailingStealth).attach({
            start: () => {
                // Both go in, or neither
                this.tailing = this.wraith.code().patchAll([
                    { at: Game.addresses.tailingSeen(), code: { hex: 'EB' }, options: { expect: '76' } },
                    { at: Game.addresses.tailingGauge(), code: { hex: 'EB 02' }, options: { expect: 'F3 0F 5F FE' } },
                ]);
            },
            stop: () => {
                this.tailing?.drop();
                this.tailing = null;
            },
        });
    }

    // Or let it fill, slower, with a mid hook on the game's registers

    addSlowTailingGauge() {
        let speed = 0.25;
        // xmm7 has the new gauge and rdi what it goes in, so only part of the change is kept
        const gauge = this.wraith.hooks().mid(Game.addresses.tailingGaugeStore(), (cpu) => {
            const state = Game.TailingState.at(cpu.rdi);
            if (!state) return;
            const lanes = cpu.xmm7.f32x4;
            lanes[0] = state.gauge + (lanes[0] - state.gauge) * speed;
            cpu.xmm7.f32x4 = lanes;
        }, {});
        this.gauge = gauge;
        gauge.setEnabled(false);
        return this.wraith.tweaks().of(Game.SlowTailingGauge).attach({
            start(values) {
                speed = values.speed;
                gauge.setEnabled(true);
            },
            changed(values) { speed = values.speed; },
            stop() { gauge.setEnabled(false); },
        });
    }

    // What Wraith calls

    /** @param {Wraith.Api} wraith */
    async start(wraith) {
        this.wraith = wraith;
        // Each adds what it can, so one the game changed doesn't stop the rest
        for (const add of [this.addFreeShopping, this.addGiveMira, this.addTailingStealth, this.addSlowTailingGauge]) {
            try {
                this.attached.push(add.call(this));
            } catch (e) {
                wraith.log().write('err', String(e));
            }
        }
    }

    async stop() {
        // The tweaks go off first, so nothing's turned on as the rest goes
        for (const attached of this.attached) attached?.drop();
        this.spend?.remove();
        this.gauge?.drop();
        this.tailing?.drop();
    }
}

export default new Example();
