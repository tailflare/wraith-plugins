--- A table's saved settings, and Cheat Engine's own additions to Lua.

local define = require("./define")
local files = require("./files")
local messages = require("./messages")
local def, class, new, state = define.def, define.class, define.new, define.state

--------------------------------------------------------------------------------------------------
-- Settings, each path a file in the plugin's data folder

local function file_for(folder, name)
    return ("%s/%s.txt"):format(folder, (name:gsub("[^%w _.-]", "_")))
end

local Settings = class("Settings", define.classes.object)

local function open(o, path) o[state].path, o[state].saved = path, files.saved(file_for("settings", path)) end
local function get(o, name)
    local v = o[state].saved.get(tostring(name))
    return v or ""
end
local function set(o, name, v) o[state].saved.set(tostring(name), v) end

Settings:property("Path", "text", { get = function(o) return o[state].path end, set = open })
Settings:property("Value", "any", { indexed = true, get = get, set = set })
Settings:method("getBinaryValue", "text name, any? to", function(o, name, to)
    local text = get(o, name):gsub("%x%x", function(b) return string.char(tonumber(b, 16)) end)
    local bytes = { text:byte(1, -1) }
    if not to then return bytes end
    to.write(bytes)
end)
Settings:method("setBinaryValue", "text name, any from, int? size", function(o, name, from, size)
    if define.is(from, define.classes.stream) then
        if not size or size == 0 then
            from.Position = 0
            size = from.Size
        end
        from = from.read(size)
    end
    local text = {}
    for i, b in ipairs(from) do text[i] = ("%02X"):format(b & 0xFF) end
    set(o, name, table.concat(text))
end)
Settings.named, Settings.set_named = get, set

--- One for the table's own, or what stands in for Cheat Engine's.
def("getSettings", "text? path", function(path)
    if not path or path == "" then return define.nothing end
    local o = new(Settings)
    open(o, path)
    return o
end)
def("reloadSettingsFromRegistry", "", function() end)

--------------------------------------------------------------------------------------------------
-- A table's options

local options
local function saved()
    options = options or files.saved(file_for("options", messages.title))
    return options
end
def("createTableOption", "text name, any? start", function(name, start)
    if saved().get(name) == nil then saved().set(name, start or "") end
end)
def("getTableOption", "text name", function(name) return saved().get(name) end)
def("setTableOption", "text name, any? value", function(name, v) saved().set(name, v) end)
def("deleteTableOption", "text name", function(name) saved().set(name, nil) end)

--------------------------------------------------------------------------------------------------
-- Lua

--- Values by number, for what can only hold those.
local refs, next_ref = {}, 1
def("createRef", "", function(...)
    refs[next_ref] = table.pack(...)
    next_ref = next_ref + 1
    return next_ref - 1
end)
def("getRef", "int ref", function(ref)
    local all = refs[ref]
    if all then return table.unpack(all, 1, all.n) end
end)
def("destroyRef", "int ref", function(ref) refs[ref] = nil end)

--- A copy of a table and those in it.
local function clone(v, copies)
    if type(v) ~= "table" or getmetatable(v) then return v end
    if copies[v] then return copies[v] end
    local out = {}
    copies[v] = out
    for k, x in pairs(v) do out[clone(k, copies)] = clone(x, copies) end
    return out
end
def("clone", "any value", function(v) return clone(v, {}) end)

def("try", "call f", function(f, ...) return pcall(f, ...) end)

function math.pow(a, b) return a ^ b end
function math.ldexp(m, e) return m * 2.0 ^ e end
function math.log10(x) return math.log(x, 10) end
function math.cosh(x) return (math.exp(x) + math.exp(-x)) / 2 end
function math.sinh(x) return (math.exp(x) - math.exp(-x)) / 2 end
function math.tanh(x) return math.sinh(x) / math.cosh(x) end

--------------------------------------------------------------------------------------------------
-- Numbers of 80 bits

def("extendedToByteTable", "number value", function(v)
    local bits = ("<i8"):unpack(("<d"):pack(v))
    local sign, exponent, fraction = bits >> 63, bits >> 52 & 0x7FF, bits & 0xFFFFFFFFFFFFF
    if exponent == 0 and fraction ~= 0 then
        -- Its first bit is always there in 80
        exponent = 1
        while fraction & 0x10000000000000 == 0 do fraction, exponent = fraction << 1, exponent - 1 end
        fraction = fraction & 0xFFFFFFFFFFFFF
    end
    local whole = v ~= 0 and (1 << 63 | fraction << 11) or 0
    exponent = v == 0 and 0 or exponent == 0x7FF and 0x7FFF or exponent - 1023 + 16383
    return { ("<i8I2"):pack(whole, sign << 15 | exponent):byte(1, -1) }
end)

def("byteTableToExtended", "any bytes, int? first", function(bytes, first)
    local text = string.char(table.unpack(bytes, first or 1, (first or 1) + 9))
    local whole, top = ("<i8I2"):unpack(text)
    local exponent = top & 0x7FFF
    local v = ((whole >> 1) * 2.0 + (whole & 1)) * 2.0 ^ (exponent - 16383 - 63)
    if exponent == 0x7FFF then v = whole << 1 == 0 and math.huge or 0 / 0 end
    return top >> 15 == 1 and -v or v
end)
