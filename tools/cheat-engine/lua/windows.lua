--- Windows and the screen, keys that are sent, and controllers.

local define = require("./define")
local keys = require("./keys")
local memory = require("./memory")
local native = require("./native")
local def = define.def

local windows = wraith:windows()
local input = wraith:input()

--------------------------------------------------------------------------------------------------
-- Sending keys and the mouse

--- What's held down, by its key.
local pressed = {}

local sides = { [VK_CONTROL] = VK_LCONTROL, [VK_SHIFT] = VK_LSHIFT, [VK_MENU] = VK_LMENU }

--- Does nothing while the game isn't in front, as no other program should get it.
local function press(vk)
    vk = sides[vk] or vk
    if pressed[vk] then return end
    local control = keys.control(vk) or error(("Wraith has no name for key %d"):format(vk), 0)
    local ok, held = pcall(input.press, input, control)
    if ok then pressed[vk] = held end
end

local function release(vk)
    vk = sides[vk] or vk
    if pressed[vk] then pressed[vk]:drop() end
    pressed[vk] = nil
end

def("keyDown", "any key", function(key) press(keys.number_of(key)) end)
def("keyUp", "any key", function(key) release(keys.number_of(key)) end)
def("doKeyPress", "any key", function(key)
    local vk = keys.number_of(key)
    press(vk)
    -- Long enough for a game that looks once a frame
    wraith:tasks():delay(50)
    release(vk)
end)

local function set_cursor(x, y)
    if windows:focused() == windows:game() then native.windows("user32.dll", "SetCursorPos", x & 0xFFFFFFFF, y & 0xFFFFFFFF) end
end
def("setMousePos", "int x, int y", set_cursor)

--- What `mouse_event` does by each flag: a button, and whether it goes down.
local clicks = {
    { MOUSEEVENTF_LEFTDOWN, VK_LBUTTON, true }, { MOUSEEVENTF_LEFTUP, VK_LBUTTON }, { MOUSEEVENTF_RIGHTDOWN, VK_RBUTTON, true },
    { MOUSEEVENTF_RIGHTUP, VK_RBUTTON }, { MOUSEEVENTF_MIDDLEDOWN, VK_MBUTTON, true }, { MOUSEEVENTF_MIDDLEUP, VK_MBUTTON },
}

def("mouse_event", "int flags, int? x, int? y, int? data, int? extra", function(flags, x, y, data)
    x, y, data = x or 0, y or 0, data or 0
    local function turn(axis, amount)
        if amount ~= 0 then pcall(input.turn, input, axis, amount) end
    end
    if flags & MOUSEEVENTF_MOVE ~= 0 and flags & MOUSEEVENTF_ABSOLUTE ~= 0 then
        local area = windows:monitors()[1].area
        set_cursor(x * math.floor(area.width) // 65536, y * math.floor(area.height) // 65536)
    elseif flags & MOUSEEVENTF_MOVE ~= 0 then
        turn("moveX", x)
        turn("moveY", y)
    end
    for _, c in ipairs(clicks) do
        if flags & c[1] ~= 0 then (c[3] and press or release)(c[2]) end
    end
    local side = data == 2 and VK_XBUTTON2 or VK_XBUTTON1
    if flags & MOUSEEVENTF_XDOWN ~= 0 then press(side) end
    if flags & MOUSEEVENTF_XUP ~= 0 then release(side) end
    if flags & MOUSEEVENTF_WHEEL ~= 0 then turn("wheelY", data / 120) end
end)

--------------------------------------------------------------------------------------------------
-- Keys as text

local names = {
    [VK_BACK] = "BkSp", [VK_TAB] = "Tab", [VK_RETURN] = "Enter", [VK_ESCAPE] = "Esc", [VK_SPACE] = "Space", [VK_PRIOR] = "PgUp",
    [VK_NEXT] = "PgDn", [VK_END] = "End", [VK_HOME] = "Home", [VK_LEFT] = "Left", [VK_UP] = "Up", [VK_RIGHT] = "Right",
    [VK_DOWN] = "Down", [VK_INSERT] = "Ins", [VK_DELETE] = "Del", [VK_CONTROL] = "Ctrl", [VK_SHIFT] = "Shift", [VK_MENU] = "Alt",
    [VK_MULTIPLY] = "Num *", [VK_ADD] = "Num +", [VK_SUBTRACT] = "Num -", [VK_DECIMAL] = "Num .", [VK_DIVIDE] = "Num /",
    [VK_LBUTTON] = "Left Mouse", [VK_RBUTTON] = "Right Mouse", [VK_MBUTTON] = "Middle Mouse",
}
for i = 0, 9 do
    names[VK_0 + i] = tostring(i)
    names[VK_NUMPAD0 + i] = "Num " .. i
end
for i = 0, 25 do names[VK_A + i] = string.char(65 + i) end
for i = 1, 24 do names[VK_F1 + i - 1] = "F" .. i end

local numbers = {}
for vk, name in pairs(names) do numbers[name:lower()] = vk end

def("convertKeyComboToString", "", function(...)
    local out = {}
    for i, key in ipairs(type(...) == "table" and ... or { ... }) do
        local vk = keys.number_of(key)
        out[i] = names[vk] or ("#%d"):format(vk)
    end
    return table.concat(out, "+")
end)

--- A shortcut is a key's number, with these for what's held.
local held = { { 0x4000, "Ctrl" }, { 0x2000, "Shift" }, { 0x8000, "Alt" } }
def("shortCutToText", "int shortcut", function(shortcut)
    local name = names[shortcut & 0xFF]
    if not name then return "" end
    local out = {}
    for _, h in ipairs(held) do
        if shortcut & h[1] ~= 0 then out[#out + 1] = h[2] end
    end
    out[#out + 1] = name
    return table.concat(out, "+")
end)
def("textToShortCut", "text text", function(text)
    local shortcut, rest = 0, define.trim(text):lower()
    for _ = 1, 3 do
        for _, h in ipairs(held) do
            local start = h[2]:lower() .. "+"
            if rest:sub(1, #start) == start then shortcut, rest = shortcut | h[1], rest:sub(#start + 1) end
        end
    end
    return numbers[rest] and shortcut | numbers[rest] or 0
end)

--- As `createHotkey`, with its keys in a list first.
def("createHotkeyEx", "any keys, call f", function(list, f) return createHotkey(f, list) end)

--------------------------------------------------------------------------------------------------
-- The screen

local function screen() return windows:monitors()[1] end
def("getScreenWidth", "", function() return math.floor(screen().area.width) end)
def("getScreenHeight", "", function() return math.floor(screen().area.height) end)
def("getWorkAreaWidth", "", function() return math.floor(screen().work.width) end)
def("getWorkAreaHeight", "", function() return math.floor(screen().work.height) end)
def("getScreenDPI", "", function() return math.floor(screen().dpiScale * 96 + 0.5) end)
def("getSystemMetrics", "int index", function(index)
    local v = native.windows("user32.dll", "GetSystemMetrics", index) & 0xFFFFFFFF
    return v < 0x80000000 and v or v - 0x100000000
end)

--------------------------------------------------------------------------------------------------
-- Windows

--- Text `name` writes for a window. Neither sends it a message, so neither can wait on the game.
local function text_of(name, window)
    return native.with_memory(1024, function(at)
        writeSmallInteger(at, 0)
        native.windows("user32.dll", name, window, at, 512)
        return readString(at, 2048, true) or ""
    end)
end
def("getWindowCaption", "int window", function(window) return text_of("InternalGetWindowText", window) end)
def("getWindowClassName", "int window", function(window) return text_of("GetClassNameW", window) end)
def("getForegroundWindow", "", function() return windows:focused() end)
def("getWindow", "int window, int which", function(window, which) return native.windows("user32.dll", "GetWindow", window, which) end)

--- Only the game's window.
def("getWindowlist", "any? list", function(list)
    local window = windows:game()
    local caption = window ~= 0 and getWindowCaption(window) or ""
    if list then return list.add(("%X-%s"):format(getOpenedProcessID(), caption)) end
    return window ~= 0 and { [getOpenedProcessID()] = { [window] = caption } } or {}
end)

--------------------------------------------------------------------------------------------------
-- Controllers

local pad_buttons = {
    GAMEPAD_DPAD_UP = "dpadUp", GAMEPAD_DPAD_DOWN = "dpadDown", GAMEPAD_DPAD_LEFT = "dpadLeft", GAMEPAD_DPAD_RIGHT = "dpadRight",
    GAMEPAD_START = "start", GAMEPAD_BACK = "back", GAMEPAD_LEFT_THUMB = "leftStick", GAMEPAD_RIGHT_THUMB = "rightStick",
    GAMEPAD_LEFT_SHOULDER = "leftShoulder", GAMEPAD_RIGHT_SHOULDER = "rightShoulder", GAMEPAD_A = "a", GAMEPAD_B = "b",
    GAMEPAD_X = "x", GAMEPAD_Y = "y",
}

local packet = 0

def("getXBox360ControllerState", "int? pad", function(pad)
    if not pad then
        for i = 0, 3 do
            if not pad and input:padAxes(i) then pad = i end
        end
    end
    local axes = pad and input:padAxes(pad)
    if not axes then return nil end
    packet = packet + 1
    local function stick(v) return math.floor(v < 0 and v * 32768 or v * 32767) end
    local out = {
        ControllerID = pad,
        PacketNumber = packet,
        LeftTrigger = math.floor(axes.leftTrigger * 255),
        RightTrigger = math.floor(axes.rightTrigger * 255),
        ThumbLeftX = stick(axes.leftX),
        ThumbLeftY = stick(axes.leftY),
        ThumbRightX = stick(axes.rightX),
        ThumbRightY = stick(axes.rightY),
    }
    for name, button in pairs(pad_buttons) do out[name] = input:isHeld({ padButton = { pad = pad, button = button } }) end
    return out
end)

--- By controller.
local rumbles = {}

def("setXBox360ControllerVibration", "int pad, int left, int right", function(pad, left, right)
    local before = rumbles[pad]
    rumbles[pad] = nil
    if left ~= 0 or right ~= 0 then
        local ok, held = pcall(input.rumble, input, pad, left / 65535, right / 65535)
        if ok then rumbles[pad] = held end
    end
    if before then before:drop() end
end)
