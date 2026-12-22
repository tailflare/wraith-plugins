--- Addresses as text, symbols and modules.

local define = require("./define")
local def, kinds = define.def, define.kinds

local M = {}

local symbols

--- What turns text to Wraith's, as importing does.
M.native = wraith:plugins():get(CheatEngine.Native) or error("Cheat Engine isn't running, so its Lua can't")

--- Lower case name to `{ name, address }`, or `{ name, location }` for one from the table's scripts.
symbols = {}

--- The game's exe, for text to find and never one the table registered.
local exe = wraith:memory():main()
symbols["$process"] = { name = "$process", location = '"' .. exe.name .. '"', is_ours = true }

--- `symbols` for `Native`, and addresses it's read, till a symbol changes.
local listed, read = nil, {}

local function changed()
    listed, read = nil, {}
end

local function list()
    if listed then return listed end
    listed = {}
    for _, s in pairs(symbols) do
        listed[#listed + 1] = { name = s.name, location = s.location or ("0x%X"):format(s.address) }
    end
    return listed
end

--- `text` as Wraith's location text.
function M.location(text)
    if not read[text] then
        M.native:location(text, list(), function(location) read[text] = location end)
    end
    return read[text]
end

--- Asked, in order, for an address no symbol or module has: `f(text)`. `managed.lua` adds one.
M.lookups = {}

--- Asked for an address's name before anything else: `f(address)`.
M.namers = {}

local function look_up(text)
    for _, f in pairs(M.lookups) do
        local at = f(text)
        if at and at ~= 0 then return at end
    end
end

--- Every symbol `text` has, with its address now, for assembly.
function M.resolved(text)
    local out = {}
    text = text:lower()
    for name, s in pairs(symbols) do
        local at = text:find(name, 1, true) and (s.address or M.find(s.name))
        if at then out[#out + 1] = { name = s.name, location = ("0x%X"):format(at) } end
    end
    return out
end

--- The address `v` means, or nil and why.
function M.find(v)
    if type(v) == "number" then return math.tointeger(v) or math.floor(v) end
    if type(v) ~= "string" then return nil, "it's not text or a number" end
    local text = define.trim(v)
    local s = symbols[text:lower()]
    if s and s.address then return s.address end
    if not s and text:find("^%x+$") and #text <= 16 then return tonumber(text, 16) end
    local ok, at = pcall(function() return wraith:addresses():find(M.location(text), {}) end)
    if ok then return at end
    local found = look_up(text)
    if found then return found end
    return nil, type(at) == "table" and at.message or tostring(at)
end

--- An address, or nil where there's nothing.
function kinds.place(v)
    return (M.find(v))
end

local raises = true

--- An address, or an error, as `errorOnLookupFailure` says.
function kinds.address(v)
    local at = M.find(v)
    if at or not raises then return at or 0 end
    error("an address in the game", 0)
end

def("getAddress", "address address", function(at) return at end)
def("getAddressSafe", "place? address", function(at) return at end)

def("errorOnLookupFailure", "bool on", function(on)
    local before = raises
    raises = on
    return before
end)

def("registerSymbol", "text name, address address", function(name, at)
    symbols[name:lower()] = { name = name, address = at }
    changed()
    -- For the player's list and asm too
    wraith:addresses():add(name, ("0x%X"):format(at))
end)

local function unregister(name)
    local s = symbols[name:lower()]
    if not s then return end
    symbols[name:lower()] = nil
    changed()
    if s.address then wraith:addresses():remove(s.name) end
end

def("unregisterSymbol", "text name", unregister)

def("enumRegisteredSymbols", "", function()
    local out = {}
    for _, s in pairs(symbols) do
        if not s.is_ours then out[#out + 1] = { symbolname = s.name, address = s.address or M.find(s.name) } end
    end
    return out
end)

def("deleteAllRegisteredSymbols", "", function()
    for _, s in pairs(symbols) do
        if s.address then unregister(s.name) end
    end
end)

--- Symbols the table's scripts have, by name: where each is, as location text.
function M.has(places)
    for name, location in pairs(places) do symbols[name:lower()] = { name = name, location = location } end
    changed()
end

--- Its own lookups all go last, wherever they ask to be.
local callbacks = 0
for what, list in pairs({ Symbol = M.lookups, Address = M.namers }) do
    def("register" .. what .. "LookupCallback", "call f", function(f)
        callbacks = callbacks + 1
        list["f" .. callbacks] = f
        return callbacks
    end)
    def("unregister" .. what .. "LookupCallback", "int id", function(id) list["f" .. id] = nil end)
end

--------------------------------------------------------------------------------------------------
-- Modules

local function module_at(at)
    local ok, m = pcall(function() return wraith:memory():moduleAt(at) end)
    return ok and m or nil
end

local function module_named(name)
    local ok, m = pcall(function() return wraith:memory():module(name) end)
    return ok and m or nil
end

def("getNameFromAddress", "address address, bool? modules, bool? symbols", function(at, modules, named)
    for _, f in pairs(M.namers) do
        local name = f(at)
        if name and name ~= "" then return name end
    end
    if named ~= false then
        for _, s in pairs(symbols) do
            if s.address == at then return s.name end
        end
    end
    local m = modules ~= false and module_at(at)
    if not m then return ("%08X"):format(at) end
    return at == m.base and m.name or ("%s+%X"):format(m.name, at - m.base)
end)

def("inModule", "address address", function(at) return module_at(at) ~= nil end)

def("inSystemModule", "address address", function(at)
    local m = module_at(at)
    return m ~= nil and m.path:lower():find("\\windows\\", 1, true) ~= nil
end)

def("getModuleSize", "text name", function(name)
    local m = module_named(name)
    return m and m.size
end)

def("enumModules", "", function()
    local out = {}
    for i, m in ipairs(wraith:memory():modules()) do
        out[i] = { Name = m.name, Address = m.base, Size = m.size, Is64Bit = targetIs64Bit(), PathToFile = m.path }
    end
    return out
end)

def("getSymbolInfo", "text name", function(name)
    local m = module_named(name)
    if m then return { modulename = m.name, searchkey = m.name, address = m.base, size = m.size } end
    local at = M.find(name)
    return at and { modulename = "", searchkey = name, address = at, size = 0 }
end)

return M
