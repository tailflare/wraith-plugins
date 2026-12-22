--- Lists of symbols, sections, class names and what memory allows.

local define = require("./define")
local addresses = require("./addresses")
local memory = require("./memory")
local strings = require("./strings")
local def, class, new, state = define.def, define.class, define.new, define.state

local is_64 = string.packsize("T") == 8

--------------------------------------------------------------------------------------------------
-- Symbol lists

--- Lists registered with the rest, and what looks in each.
local registered = {}

local List = class("SymbolList", define.classes.object)

local function has(s, at) return at >= s.address and at < s.address + math.max(s.symbolsize, 1) end

local function named(o, name) return o[state].symbols[name:lower()] end

local function removed(all, wanted)
    for key, x in pairs(all) do
        if wanted(x) then all[key] = nil end
    end
end

List:property("PID", "int", { get = function() return addresses.native:processId() end })
List:method("clear", "", function(o) o[state].symbols, o[state].modules = {}, {} end)
List:method("addSymbol", "text module, text name, address at, int? size, any? skip, any? extra", function(o, module, name, at, size, _, extra)
    local s = { modulename = module, searchkey = name, address = at, symbolsize = size or 1 }
    for k, v in pairs(type(extra) == "table" and extra or {}) do s[k] = v end
    o[state].symbols[name:lower()] = s
    return s
end)
List:method("deleteSymbol", "any which", function(o, which)
    removed(o[state].symbols, function(s)
        if type(which) == "number" then return has(s, which) end
        return s.searchkey:lower() == which:lower()
    end)
end)
List:method("addModule", "text name, text path, address at, int size, bool? wide", function(o, name, path, at, size, wide)
    o[state].modules[name:lower()] = { modulename = name, modulepath = path, baseaddress = at, modulesize = size, is64bit = wide }
end)
List:method("deleteModule", "any which", function(o, which)
    removed(o[state].modules, function(m)
        if type(which) == "number" then return which >= m.baseaddress and which < m.baseaddress + m.modulesize end
        return m.modulename:lower() == which:lower()
    end)
end)
List:method("getSymbolFromString", "text name", named)
List:method("getSymbolFromAddress", "address at", function(o, at)
    for _, s in pairs(o[state].symbols) do
        if has(s, at) then return s end
    end
end)
List:method("getSymbolList", "", function(o)
    local out = {}
    for _, s in pairs(o[state].symbols) do out[s.searchkey] = s.address end
    return out
end)
List:method("getModuleList", "", function(o)
    local out = {}
    for _, m in pairs(o[state].modules) do out[#out + 1] = m end
    return out
end)

local function unregister(o)
    for i, x in ipairs(registered) do
        if x == o then table.remove(registered, i) end
    end
end
List:method("register", "", function(o)
    unregister(o)
    registered[#registered + 1] = o
end)
List:method("unregister", "", unregister)
List.on_destroy = unregister

def("createSymbolList", "any? start, text? name", function(start, name)
    local o = new(List, { symbols = {}, modules = {}, name = name })
    for k, v in pairs(start or {}) do o.addSymbol("", k, v) end
    return o
end)
def("enumRegisteredSymbolLists", "", function() return { table.unpack(registered) } end)

--- What `registerSymbol` has, as it is now.
def("getMainSymbolList", "", function()
    local o = createSymbolList()
    for _, s in ipairs(enumRegisteredSymbols()) do
        if s.address then o.addSymbol("", s.symbolname, s.address) end
    end
    return o
end)

addresses.lookups[#addresses.lookups + 1] = function(text)
    for _, o in ipairs(registered) do
        local s = named(o, text)
        if s then return s.address end
    end
end
addresses.namers[#addresses.namers + 1] = function(at)
    for _, o in ipairs(registered) do
        local s = o.getSymbolFromAddress(at)
        if s then return at == s.address and s.searchkey or ("%s+%X"):format(s.searchkey, at - s.address) end
    end
end

--------------------------------------------------------------------------------------------------
-- Modules

local common = {
    "ntdll.dll", "kernel32.dll", "kernelbase.dll", "user32.dll", "gdi32.dll", "gdi32full.dll", "win32u.dll", "advapi32.dll",
    "msvcrt.dll", "ucrtbase.dll", "combase.dll", "ole32.dll", "oleaut32.dll", "shell32.dll", "shlwapi.dll", "sechost.dll",
    "rpcrt4.dll", "ws2_32.dll", "imm32.dll", "comctl32.dll", "d3d9.dll", "d3d11.dll", "d3d12.dll", "dxgi.dll", "opengl32.dll",
}
local shared
def("getCommonModuleList", "", function()
    shared = shared or strings.list({ table.unpack(common) })
    return shared
end)

--- The sections of the module at `base`, or called that.
def("enumSectionsOfModule", "address base", function(base)
    local at = base + readInteger(base + 0x3C)
    local first = at + 24 + readSmallInteger(at + 20)
    local out = {}
    for i = 1, readSmallInteger(at + 6) do
        local s = first + (i - 1) * 40
        out[i] = {
            Name = readString(s, 8),
            Size = readInteger(s + 8),
            Address = base + readInteger(s + 12),
            FileSize = readInteger(s + 16),
            FileAddress = readInteger(s + 20),
        }
    end
    return out
end)

--------------------------------------------------------------------------------------------------
-- What an object is, from what C++ compilers leave before its table of functions

--- `.?AVPlayer@Game@@` as `Game::Player`.
local function class_name(text)
    local names = text:match("^%.%?A[VU](.-)@@")
    if not names or names:find("[?$]") then return text end
    local out = {}
    for part in names:gmatch("[^@]+") do table.insert(out, 1, part) end
    return table.concat(out, "::")
end

def("getRTTIClassName", "place? object", function(object)
    local functions = object and readPointer(object)
    local locator = functions and readPointer(functions - (is_64 and 8 or 4))
    if not locator then return nil end
    local at = readInteger(locator + 12)
    if not at or readInteger(locator) ~= (is_64 and 1 or 0) then return nil end
    if is_64 then at = locator - (readInteger(locator + 20) or 0) + at end
    local text = readString(at + (is_64 and 16 or 8), 1000)
    return text and text:find("^%.%?A") and class_name(text) or nil
end)

--------------------------------------------------------------------------------------------------
-- Memory

local function region_at(at)
    for _, r in ipairs(enumMemoryRegions()) do
        if at >= r.BaseAddress and at < r.BaseAddress + r.RegionSize then return r end
    end
end
def("getMemoryRegionInfo", "address address", region_at)

def("getMemoryProtection", "address address", function(at)
    local ok, r = pcall(function() return wraith:memory():regionAt(at) end)
    if not ok then return nil end
    return { R = r.readable, W = r.writable, X = r.executable }
end)

--- Bytes only the code at `at` has, and how far from it they start. Takes seconds in a big module.
def("getUniqueAOB", "address address", function(at)
    local found = wraith:code():signature(at)
    -- One for code that points at it is no use here
    if not found or found.location:find("Rip", 1, true) then return nil end
    return (found.pattern:gsub("%?%??", "*")), at - found.at
end)
