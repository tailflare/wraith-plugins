--- A record's hotkeys, which turn it on and off or change its value.

local define = require("./define")
local keys = require("./keys")
local class, new, state = define.class, define.new, define.state

local M = {}

local Hotkey = class("MemoryRecordHotkey", define.classes.object)

--- What each action does to a record.
local actions = {
    [mrhToggleActivation] = function(r) r.Active = not r.Active end,
    [mrhActivate] = function(r) r.Active = true end,
    [mrhDeactivate] = function(r) r.Active = false end,
    [mrhSetValue] = function(r, v) r.Value = v end,
    [mrhIncreaseValue] = function(r, v) r.NumericalValue = r.NumericalValue + (tonumber(v) or 0) end,
    [mrhDecreaseValue] = function(r, v) r.NumericalValue = r.NumericalValue - (tonumber(v) or 0) end,
}
actions[mrhToggleActivationAllowIncrease] = actions[mrhToggleActivation]
actions[mrhToggleActivationAllowDecrease] = actions[mrhToggleActivation]

local function press(o)
    if o.OnHotkey then o.OnHotkey(o) end
    local act = actions[o.Action]
    if act then act(o.Owner, o.Value) end
    if o.OnPostHotkey then o.OnPostHotkey(o) end
end

--- Listens for its keys, unless Wraith has them as its tweak's own.
local function listen(o)
    local s = o[state]
    if s.pressed then s.pressed.destroy() end
    s.pressed = nil
    if s.destroyed or s.is_key or not s.active or #s.keys == 0 then return end
    local ok, made = pcall(createHotkey, function() press(o) end, s.keys)
    if ok then s.pressed = made else wraith:log():write("warn", ("%s's hotkey: %s"):format(o.Owner.Description, made)) end
end

Hotkey:property("Action", "int", { default = mrhToggleActivation })
Hotkey:property("Value", "text", { default = "" })
Hotkey:property("Description", "text", { default = "" })
Hotkey:property("ID", "int", { default = 0 })
Hotkey:property("Active", "bool", { default = true, changed = listen })
Hotkey:property("OnHotkey", "call")
Hotkey:property("OnPostHotkey", "call")
Hotkey:property("ActivateSound", "text", { default = "" })
Hotkey:property("DeactivateSound", "text", { default = "" })
Hotkey:property("Keys", "any", {
    get = function(o) return { table.unpack(o[state].keys) } end,
    set = function(o, list)
        o[state].keys, o[state].is_key = {}, false
        for i, key in ipairs(list) do o[state].keys[i] = keys.number_of(key) end
        listen(o)
    end,
})
Hotkey:property("HotkeyString", "text", { get = function(o) return convertKeyComboToString(o[state].keys) end })
Hotkey:method("doHotkey", "", press)
Hotkey.on_destroy = function(o)
    listen(o)
    local all = o.Owner[state].hotkeys
    for i, h in ipairs(all) do
        if h == o then table.remove(all, i) end
    end
end

--- Adds one to `record`, from `{ keys, action, value, description, id }`.
function M.add(record, given)
    local all = record[state].hotkeys
    given.owner, given.active = record, true
    if not given.id then
        given.id = 0
        for _, h in ipairs(all) do given.id = math.max(given.id, h.ID + 1) end
    end
    local o = new(Hotkey, given)
    all[#all + 1] = o
    listen(o)
    return o
end

--- Stops listening for all of `record`'s.
function M.close(record)
    for _, h in ipairs({ table.unpack(record[state].hotkeys) }) do h.destroy() end
end

return M
