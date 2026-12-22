--- Keys, the mouse, the clipboard, windows and sound.

local define = require("./define")
local def, class, new, state = define.def, define.class, define.new, define.state

local M = {}
local input = wraith:input()

--------------------------------------------------------------------------------------------------
-- Keys

local buttons = { [VK_LBUTTON] = "left", [VK_RBUTTON] = "right", [VK_MBUTTON] = "middle", [VK_XBUTTON1] = "x1", [VK_XBUTTON2] = "x2" }

--- Wraith's name for each of Windows' keys.
local keys = {
    [VK_BACK] = "backspace", [VK_TAB] = "tab", [VK_RETURN] = "enter", [VK_PAUSE] = "pause", [VK_CAPITAL] = "capsLock",
    [VK_ESCAPE] = "escape", [VK_SPACE] = "space", [VK_PRIOR] = "pageUp", [VK_NEXT] = "pageDown", [VK_END] = "end",
    [VK_HOME] = "home", [VK_LEFT] = "left", [VK_UP] = "up", [VK_RIGHT] = "right", [VK_DOWN] = "down",
    [VK_SNAPSHOT] = "printScreen", [VK_INSERT] = "insert", [VK_DELETE] = "delete", [VK_LWIN] = "leftSuper",
    [VK_RWIN] = "rightSuper", [VK_APPS] = "menu", [VK_MULTIPLY] = "keypadMultiply", [VK_ADD] = "keypadAdd",
    [VK_SUBTRACT] = "keypadSubtract", [VK_DECIMAL] = "keypadDecimal", [VK_DIVIDE] = "keypadDivide", [VK_NUMLOCK] = "numLock",
    [VK_SCROLL] = "scrollLock", [VK_LSHIFT] = "leftShift", [VK_RSHIFT] = "rightShift", [VK_LCONTROL] = "leftCtrl",
    [VK_RCONTROL] = "rightCtrl", [VK_LMENU] = "leftAlt", [VK_RMENU] = "rightAlt", [186] = "semicolon", [187] = "equal",
    [188] = "comma", [189] = "minus", [190] = "period", [191] = "slash", [192] = "grave", [219] = "leftBracket",
    [220] = "backslash", [221] = "rightBracket", [222] = "apostrophe", [226] = "oem102",
}
for i = 0, 9 do
    keys[VK_0 + i] = "digit" .. i
    keys[VK_NUMPAD0 + i] = "keypad" .. i
end
for i = 0, 25 do keys[VK_A + i] = string.char(97 + i) end
for i = 1, 24 do keys[VK_F1 + i - 1] = "f" .. i end

local mods = { [VK_CONTROL] = "ctrl", [VK_SHIFT] = "shift", [VK_MENU] = "alt" }

--- Windows' number for a key, given that or its character.
local function number_of(key)
    if type(key) == "string" and #key == 1 then return key:upper():byte() end
    return define.kinds.int(key)
end

local function control(vk)
    if buttons[vk] then return { mouseButton = buttons[vk] } end
    return keys[vk] and { key = keys[vk] }
end

def("isKeyPressed", "any key", function(key)
    local vk = number_of(key)
    if mods[vk] then return input:mods()[mods[vk]] end
    local held = control(vk)
    return held ~= nil and input:isHeld(held)
end)

--- Made as the first hotkey is.
local context

M.number_of = number_of
M.buttons = buttons
M.control = control

local Hotkey = class("GenericHotkey", define.classes.object)
Hotkey:property("OnHotkey", "call")
Hotkey:property("DelayBetweenActivate", "int", { default = 0 })
Hotkey:property("Keys", "any", {
    get = function(o) return { table.unpack(o[state].keys) } end,
    set = function(o, list) o.setKeys(list) end,
})
Hotkey.on_destroy = function(o)
    if o[state].binding then o[state].binding:drop() end
    o[state].binding = nil
end
Hotkey:method("getKeys", "", function(o) return table.unpack(o[state].keys) end)
Hotkey:method("setKeys", "", function(o, ...)
    Hotkey.on_destroy(o)
    local list = type(...) == "table" and ... or { ... }
    local chord, main = { mods = {} }, nil
    for i, key in ipairs(list) do
        list[i] = number_of(key)
        if mods[list[i]] then chord.mods[mods[list[i]]] = true else main = list[i] end
    end
    o[state].keys = list
    chord.control = main and control(main) or error("a hotkey needs a key Wraith knows that isn't Ctrl, Shift or Alt", 0)
    if not context then
        context = wraith:input():context(false)
        context:enable(true)
    end
    o[state].binding = context:bind(chord, { passthrough = true }, function(event)
        local now, s = getTickCount(), o[state]
        if not event.what.press or s.last and now - s.last < o.DelayBetweenActivate then return end
        s.last = now
        wraith:tasks():spawn(function() o.OnHotkey(o) end)
    end)
end)

def("createHotkey", "call f", function(f, ...)
    local o = new(Hotkey, { onhotkey = f })
    o.setKeys(...)
    return o
end)

--------------------------------------------------------------------------------------------------
-- Windows

--- Where the cursor is on the screen.
def("getMousePos", "", function()
    local at, client = input:mousePos(), wraith:windows():clientRect(wraith:windows():game())
    if not at then return 0, 0 end
    return at.x + client.x, at.y + client.y
end)

--- The game's window, whatever is asked for, as it's the only one.
def("findWindow", "any? class, any? title", function() return wraith:windows():game() end)

def("getWindowProcessID", "any window", function(window)
    if window ~= nil and window == wraith:windows():game() then return getOpenedProcessID() end
end)

def("invertColor", "int color", function(color) return ~color & 0xFFFFFF end)

def("writeToClipboard", "text text", function(text) wraith:clipboard():setText(text) end)
def("readFromClipboard", "", function() return wraith:clipboard():text() end)
def("beep", "", function() wraith:audio():playSystem("default") end)

--- Only opens web pages, as Wraith runs no programs.
def("shellExecute", "text what", function(what)
    if not what:find("^https?://") then error("shellExecute can only open web pages, not " .. what, 0) end
    wraith:openLink((what:gsub("^http://", "https://")))
end)

return M
