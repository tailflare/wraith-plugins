-- Four tweaks for Trails beyond the Horizon, as in the other examples.

local Game = ExampleLua

---@class ExampleLua.Plugin : Wraith.PluginMain
local Example = {}

-- Free shopping. Shops still take your Mira, just none of it

function Example:addFreeShopping()
    -- Off till the tweak's on
    self.spend = self.wraith:hooks():hook(Game.GameStateManager.spendMira, function(hook, manager)
        return hook.original(manager, 0)
    end, { disabled = true })
    return self.wraith:tweaks():of(Game.FreeShopping):attach({
        start = function() self.spend:enable() end,
        stop = function() self.spend:disable() end,
    })
end

-- Give Mira, with an amount you choose

function Example:addGiveMira()
    return self.wraith:tweaks():of(Game.GiveMira):attach({
        start = function(_, values)
            local manager = Game.GameStateManager.instance
            if not manager then error("Load a save first") end
            manager:giveMira(values.amount)
        end,
    })
end

-- Tailing without being seen. `expect` stops it patching a changed game

function Example:addTailingStealth()
    return self.wraith:tweaks():of(Game.TailingStealth):attach({
        start = function()
            -- Both go in, or neither
            self.tailing = self.wraith:code():patchAll({
                { at = Game.addresses.tailingSeen(), code = { hex = "EB" }, options = { expect = "76" } },
                { at = Game.addresses.tailingGauge(), code = { hex = "EB 02" }, options = { expect = "F3 0F 5F FE" } },
            })
        end,
        stop = function()
            self.tailing:drop()
            self.tailing = nil
        end,
    })
end

-- Or let it fill, slower, with a mid hook on the game's registers

function Example:addSlowTailingGauge()
    local speed = 0.25
    -- xmm7 has the new gauge and rdi what it goes in, so only part of the change is kept
    self.gauge = self.wraith:hooks():mid(Game.addresses.tailingGaugeStore(), function(cpu)
        local before = Game.TailingState.at(cpu.rdi).gauge
        local lanes = cpu.xmm7.f32x4
        lanes[1] = before + (lanes[1] - before) * speed
        cpu.xmm7.f32x4 = lanes
    end, {})
    self.gauge:setEnabled(false)
    return self.wraith:tweaks():of(Game.SlowTailingGauge):attach({
        start = function(_, values)
            speed = values.speed
            self.gauge:setEnabled(true)
        end,
        changed = function(_, values) speed = values.speed end,
        stop = function() self.gauge:setEnabled(false) end,
    })
end

-- What Wraith calls

---@param wraith Wraith.Api
function Example:start(wraith)
    self.wraith = wraith
    self.attached = {}
    -- Each adds what it can, so one the game changed doesn't stop the rest
    for _, add in ipairs({ self.addFreeShopping, self.addGiveMira, self.addTailingStealth, self.addSlowTailingGauge }) do
        local ok, added = pcall(add, self)
        if ok then table.insert(self.attached, added) else wraith:log():write("err", tostring(added)) end
    end
end

function Example:stop()
    -- The tweaks go off first, so nothing's turned on as the rest goes
    for _, attached in ipairs(self.attached) do attached:drop() end
    if self.spend then self.spend:remove() end
    if self.gauge then self.gauge:drop() end
    if self.tailing then self.tailing:drop() end
end

return Example
