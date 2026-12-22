--- The row of an old trainer: a cheat's hotkey, what it does and a value, lit while it's on.

local define = require("./define")
local graphics = require("./graphics")
local controls = require("./controls")
local widgets = require("./widgets")
local class, state = define.class, define.state
local touch, with = controls.touch, controls.with

local Cheat = class("Cheat", controls.WinControl)
define.classes.cheatcomponent = Cheat

for name, default in pairs({ Hotkey = "", Description = "", EditValue = "" }) do
    Cheat:property(name, "text", { default = default, changed = touch })
end
for name, default in pairs({ HotkeyLeft = 0, DescriptionLeft = 100, EditLeft = 300, EditWidth = 60, TextColor = clDefault, ActivationColor = clRed }) do
    Cheat:property(name, "int", { default = default, changed = touch })
end
for name, default in pairs({ ShowHotkey = true, HasEditBox = false, HasCheckbox = false }) do
    Cheat:property(name, "bool", { default = default, changed = touch })
end

--- Which `setActive` is the last, so an older one's time doesn't turn it off.
local function set(o, on, wait)
    local s = o[state]
    s.active, s.turn = on, (s.turn or 0) + 1
    touch(o)
    if not wait or wait <= 0 then return end
    local turn = s.turn
    wraith:tasks():spawn(function()
        wraith:tasks():delay(wait)
        if s.turn == turn and not s.destroyed then set(o, not on) end
    end)
end
local function get(o) return o[state].active == true end
Cheat:property("Active", "bool", { get = get, set = set })
Cheat:property("Activated", "bool", { get = get, set = set })
Cheat:method("setActive", "bool on, int? wait", set)

--- What the box says, as `widgets.field` has it.
Cheat:property("Text", "text", { get = function(o) return o.EditValue end, set = function(o, v) o.EditValue = v end })

local function part(o, left, width, more)
    local how = with(o, more)
    how.at = { x = how.at.x + left, y = how.at.y, width = math.max(width, 1), height = how.at.height }
    return how
end

function Cheat.build(o, ui)
    if o.HasCheckbox then
        ui:with(part(o, 0, o.Height, { key = with(o).key .. "on", size = "small" })):toggle("", get(o), function(on) set(o, on) end)
    end
    if o.HasEditBox then widgets.field(o, ui, part(o, o.EditLeft, o.EditWidth)) end
end

function Cheat.paint(o, d, at, size)
    local color = graphics.rgba(get(o) and o.ActivationColor or o.TextColor)
    local function write(text, left, right)
        local style = graphics.style(o.Font, color or d:colors().text, { room = math.max(right - left, 1) })
        d:text({ x = at.x + left, y = at.y + (size.y - d:measure(text, style).y) / 2 }, text, style)
    end
    if o.ShowHotkey then write(o.Hotkey, o.HotkeyLeft + (o.HasCheckbox and o.Height or 0), o.DescriptionLeft) end
    write(o.Description, o.DescriptionLeft, o.HasEditBox and o.EditLeft or size.x)
end

controls.creates("Cheat", Cheat, { Width = 400, Height = 25 })
