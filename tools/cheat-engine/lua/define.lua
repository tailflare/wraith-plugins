--- How Cheat Engine's names are made, in each area's file: `def` for a function, `class` for an object's members.
--- Names ignore case where Cheat Engine's do, and what isn't done raises an error that says why.

local missing = require("./missing")

local type = type

local M = {}

--- Functions and classes by name. Classes are by lower case.
M.functions = {}
M.classes = {}

local function trim(text)
    return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

--- What each kind of argument becomes. `addresses.lua` adds `address` and `place`.
M.kinds = {
    any = function(v) return v end,
    text = function(v) return tostring(v) end,
    bool = function(v) return v ~= false and v ~= 0 end,

    number = function(v)
        return tonumber(v) or error("a number", 0)
    end,

    -- Cut toward 0, as Cheat Engine does
    int = function(v)
        local n = tonumber(v) or error("a whole number", 0)
        if math.type(n) == "integer" then return n end
        return math.tointeger(n < 0 and math.ceil(n) or math.floor(n)) or error("a whole number", 0)
    end,

    call = function(v)
        if type(v) == "string" then return _G[v] or error("a function", 0) end
        if type(v) == "function" then return v end
        error("a function", 0)
    end,
}

local function kind_of(name)
    return M.kinds[name] or error("no kind of argument is called " .. name)
end

--- `v` as `kind`, or an error that says `whose` it was.
local function convert(kind, v, whose)
    local ok, converted = pcall(kind, v)
    if ok then return converted end
    error(("%s should be %s, not %s"):format(whose, tostring(converted), type(v) == "string" and '"' .. v .. '"' or tostring(v)), 0)
end

--- Reads `"place at, bool? signed"`. One with a `?` can be left out, and so can those after it.
local function read_arguments(text)
    local out = {}
    for kind, optional, name in text:gmatch("(%a+)(%??)%s+(%a+)") do
        out[#out + 1] = { kind = kind_of(kind), name = name, optional = optional == "?" }
    end
    return out
end

--- `f` with its arguments converted. More than it names are given as they are.
local function converting(name, arguments, f)
    local wanted = read_arguments(arguments)
    if #wanted == 0 then return f end
    return function(...)
        local given = table.pack(...)
        for i, a in ipairs(wanted) do
            if given[i] ~= nil or not a.optional then
                local ok, v = pcall(convert, a.kind, given[i], name .. "'s " .. a.name)
                if not ok then error(v, 2) end
                given[i] = v
            end
        end
        return f(table.unpack(given, 1, math.max(given.n, #wanted)))
    end
end

--- Makes the function `name`: `def("readInteger", "place at, bool? signed", function(at, signed) ... end)`.
function M.def(name, arguments, f)
    M.functions[name] = converting(name, arguments, f)
    _G[name] = M.functions[name]
end

--- Raises what `name` isn't done for.
local function fail(name, level)
    error(("%s isn't supported: %s"):format(name, missing.reasons[name]), level + 1)
end

--------------------------------------------------------------------------------------------------
-- Objects

--- An object's own state, by a key a table's Lua can't have.
local state = {}
M.state = state

local Class = {}
Class.__index = Class

--- The class `name`, with what `base` has: `class("Timer", M.classes.object)`.
function M.class(name, base)
    local c = setmetatable({ name = name, base = base, properties = {}, methods = {} }, Class)
    for _, part in ipairs({ "properties", "methods" }) do
        for k, v in pairs(base and base[part] or {}) do c[part][k] = v end
    end
    c.on_destroy = base and base.on_destroy
    -- What `o[1]` and `o["a name"]` are, for ones that have them: `at(o, i)`, `set_at(o, i, v)`, `named(o, name)`
    -- and `set_named(o, name, v)`
    for _, k in ipairs({ "at", "set_at", "named", "set_named" }) do c[k] = base and base[k] end
    c.meta = { __name = name, __index = function(o, k) return c:read(o, k) end, __newindex = function(o, k, v) c:write(o, k, v) end }
    c.meta.__tostring = function() return name end
    M.classes[name:lower()] = c
    return c
end

--- Makes a method, whose function gets the object first. Both `o.method(x)` and `o:method(x)` call it.
function Class:method(name, arguments, f)
    local whole = "any self" .. (arguments ~= "" and ", " or "") .. arguments
    self.methods[name:lower()] = converting(self.name .. "." .. name, whole, f)
end

--- Makes a property, with `getName` and `setName`. `how` can have:
---   `get(o)` and `set(o, v)`, or else it's stored, from `default`, and `changed(o)` runs after it's set.
---   `indexed`, for one read as `o.Name[i]`, whose `get(o, i)` and `set(o, i, v)` take which.
function Class:property(name, kind, how)
    how = how or {}
    local key = name:lower()
    local p = { name = name, kind = kind_of(kind), indexed = how.indexed, get = how.get, set = how.set }
    if not how.get then
        p.get = function(o)
            local v = o[state][key]
            if v == nil then return how.default end
            return v
        end
        p.set = function(o, v)
            o[state][key] = v
            if how.changed then how.changed(o) end
        end
    end
    self.properties[key] = p
end

local function set(class, o, p, v, i)
    local whose = class.name .. "." .. p.name
    if not p.set then error(whose .. " can't be set", 0) end
    -- What clears an event
    if v ~= nil then v = convert(p.kind, v, whose) end
    if p.indexed then return p.set(o, i, v) end
    p.set(o, v)
end

local function bound(o, f)
    return function(first, ...)
        if rawequal(first, o) then return f(o, ...) end
        return f(o, first, ...)
    end
end

--- What `o.k` is as a function: a method, or `getName` or `setName` of a property.
function Class:function_named(k)
    k = k:lower()
    if self.methods[k] then return self.methods[k] end
    local verb, name = k:match("^([gs]et)(.+)$")
    local p = verb and self.properties[name]
    if not p then return nil end
    if verb == "get" then return p.get end
    if p.indexed then return function(o, i, v) set(self, o, p, v, i) end end
    return function(o, v) set(self, o, p, v) end
end

function Class:read(o, k)
    if type(k) == "number" then return self.at and self.at(o, k) end
    if type(k) ~= "string" then return nil end
    local p = self.properties[k:lower()]
    if p and not p.indexed then return p.get(o) end
    if p then
        return setmetatable({}, {
            __index = function(_, i) return p.get(o, i) end,
            __newindex = function(_, i, v) set(self, o, p, v, i) end,
        })
    end
    local f = self:function_named(k)
    if f then return bound(o, f) end
    local whole = missing.members[self.name:lower() .. "." .. k:lower()]
    if whole then fail(whole, 3) end
    return self.named and self.named(o, k)
end

function Class:write(o, k, v)
    if type(k) == "number" and self.set_at then return self.set_at(o, k, v) end
    local p = type(k) == "string" and self.properties[k:lower()]
    if p then
        local ok, why = pcall(set, self, o, p, v)
        if not ok then error(why, 3) end
        return
    end
    local whole = type(k) == "string" and missing.members[self.name:lower() .. "." .. k:lower()]
    if whole then fail(whole, 3) end
    if type(k) == "string" and self.set_named then return self.set_named(o, k, v) end
    rawset(o, k, v)
end

--- An object of `class`, starting with `values`.
function M.new(class, values)
    return setmetatable({ [state] = values or {} }, class.meta)
end

function M.is(o, class)
    return type(o) == "table" and getmetatable(o) == class.meta
end

--- Whether it's one of `class`, or of one made from it.
function M.inherits(o, class)
    local c = type(o) == "table" and rawget(o, state) and M.classes[getmetatable(o).__name:lower()]
    while c do
        if c == class then return true end
        c = c.base
    end
    return false
end

--- Calls `f` and gives its first result, logging what's wrong the first time it is.
function M.guarded(o, f, ...)
    local ok, why = pcall(f, ...)
    if ok then return why end
    if o[state].said == tostring(why) then return end
    o[state].said = tostring(why)
    wraith:log():write("err", o.ClassName:sub(2) .. ": " .. tostring(why))
end

local Object = M.class("Object")
Object:property("ClassName", "text", { get = function(o) return "T" .. getmetatable(o).__name end })
Object:property("Name", "text", { default = "" })
Object:property("Tag", "int", { default = 0 })
Object:property("Owner", "any")
Object:method("destroy", "", function(o)
    if o[state].destroyed then return end
    o[state].destroyed = true
    local c = M.classes[getmetatable(o).__name:lower()]
    if c.on_destroy then c.on_destroy(o) end
end)
Object:method("free", "", function(o) o.destroy() end)

--------------------------------------------------------------------------------------------------
-- Names that go by a rule

--- `timer_setInterval` is `Timer`'s `setInterval`, and `timer_onTimer` sets its `OnTimer`.
local function flat(name)
    local class, member = name:match("^(%a+)_(%a+)$")
    local c = class and M.classes[class:lower()]
    if not c then return nil end
    local p = c.properties[member:lower()]
    return c:function_named(member) or p and function(o, v) set(c, o, p, v) end
end

--- What stands in for Cheat Engine's own windows and settings: all in it is it too, and setting any does nothing.
local nothing = setmetatable({}, {
    __index = function(o) return o end,
    __newindex = function() end,
    __call = function(o) return o end,
    __len = function() return 0 end,
    __lt = function() return false end,
    __le = function() return false end,
    __add = function(a, b) return (tonumber(a) or 0) + (tonumber(b) or 0) end,
    __sub = function(a, b) return (tonumber(a) or 0) - (tonumber(b) or 0) end,
    __concat = function(a, b) return (type(a) == "table" and "" or a) .. (type(b) == "table" and "" or b) end,
    __tostring = function() return "" end,
})
M.nothing = nothing
for _, name in ipairs({ "MainForm", "Application" }) do _G[name] = nothing end
for _, name in ipairs({ "getMainForm", "getMemoryViewForm", "getForm", "getSettingsForm", "getApplication", "getLuaEngine", "getSettings" }) do
    M.functions[name] = function() return nothing end
    _G[name] = M.functions[name]
end

local ours = {
    __index = function(_, name)
        if type(name) ~= "string" then return nil end
        local f = flat(name) or M.functions[name:sub(1, 1):lower() .. name:sub(2)]
        if f then return f end
        if missing.ignored[name] then return function() end end
        if missing.reasons[name] then return function() fail(name, 2) end end
        return nil
    end,
}
setmetatable(_G, ours)

--- A table's Lua tells objects from its own tables by this. Ours keep Lua's as a local.
function _G.type(...)
    local v = ...
    local is = type(...)
    if is == "table" and (rawequal(v, nothing) or rawget(v, state)) then return "userdata" end
    return is
end
M.type = type

local set_meta = setmetatable

--- A table's Lua can give `_G` one of its own, which ours goes on after.
function setmetatable(t, meta)
    if not rawequal(t, _G) or not meta then return set_meta(t, meta) end
    local both = {}
    for k, v in pairs(meta) do both[k] = v end
    local theirs = meta.__index
    function both.__index(_, name)
        local v
        if type(theirs) == "function" then v = theirs(t, name) elseif theirs then v = theirs[name] end
        if v ~= nil then return v end
        return ours.__index(t, name)
    end
    return set_meta(t, both)
end

M.trim = trim
return M
