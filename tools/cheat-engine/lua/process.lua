--- The process, which is always the game's, and what Cheat Engine says of itself.

local define = require("./define")
local addresses = require("./addresses")
local def = define.def

local game = wraith:memory():main().name
local id = addresses.native:processId()

process = game

-- Asked by code that's only being checked, and this never is
syntaxcheck = false

local is_64 = string.packsize("T") == 8

local function answers(value, ...)
    for _, name in ipairs({ ... }) do def(name, "", function() return value end) end
end
answers(is_64, "targetIs64Bit", "cheatEngineIs64Bit")
answers(true, "targetIsX86", "isAdmin")
answers(false, "targetIsArm", "targetIsAndroid", "targetIsRosetta", "darkMode")
answers(is_64 and 8 or 4, "getPointerSize")
-- Windows' number for the process itself
answers(-1, "getOpenedProcessHandle")
answers(id, "getOpenedProcessID", "getCheatEngineProcessID")
answers(0, "getOperatingSystem", "getABI", "getFormCount", "getSystemArchitecture", "getStructureCount")
answers(nil, "getStructure")
TrainerOrigin = ""
answers(7.5, "getCEVersion")
answers("Cheat Engine", "getCEName")

def("getCheatEngineFileVersion", "", function()
    return 0x0007000500000000, { major = 7, minor = 5, release = 0, build = 0 }
end)

local function named(name)
    return (name:lower():gsub("%.exe$", ""))
end

local function is_game(what)
    return what == id or type(what) == "string" and named(what) == named(game)
end

def("getProcessIDFromProcessName", "text name", function(name) return is_game(name) and id or nil end)
def("getForegroundProcess", "", function() return wraith:windows():focused() ~= 0 and id or 0 end)

def("getProcesslist", "any? list", function(list)
    if not list then return { [id] = game } end
    list.add(("%08X-%s"):format(id, game))
end)

local opened = false

--- Tells the table the game's open, once.
local function open()
    if opened or type(onOpenProcess) ~= "function" then return end
    opened = true
    onOpenProcess(id)
end

def("openProcess", "any which", function(which)
    if is_game(which) then open() end
end)

--------------------------------------------------------------------------------------------------
-- Pausing

local function hold(on)
    local debugger = wraith:debugger()
    for _, t in ipairs(debugger:threads()) do
        if not t.wraiths and t.held ~= on then pcall(debugger.hold, debugger, t.id, on) end
    end
end
def("pause", "", function() hold(true) end)
def("unpause", "", function() hold(false) end)

def("isPaused", "", function()
    local any = false
    for _, t in ipairs(wraith:debugger():threads()) do
        if not t.wraiths then
            if not t.held then return false end
            any = true
        end
    end
    return any
end)

def("getThreadlist", "any? list", function(list)
    local out = {}
    for i, t in ipairs(wraith:debugger():threads()) do
        out[i] = t.id
        if list then list.add(("%X"):format(t.id)) end
    end
    return out
end)

return { open = open }
