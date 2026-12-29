--- The table's own types, by name in lower case: `{ size, is_float, read(address, bytes...), write(value, address) }`, where `write` gives bytes.

local define = require("./define")
local assembler = require("./assembler")
local memory = require("./memory")
local def, class, new, state = define.def, define.class, define.new, define.state

local M = {}

local CustomType = class("CustomType", define.classes.object)
for name, key in pairs({ name = "name", functiontypename = "name", script = "script", scriptUsesFloat = "is_float" }) do
    CustomType:property(name, "any", { get = function(o) return o[state][key] end })
end
CustomType:method("byteTableToValue", "any bytes, address? address", function(o, bytes, at)
    return o[state].read(at or 0, table.unpack(bytes, 1, o[state].size))
end)
CustomType:method("valueToByteTable", "any value, address? address", function(o, value, at)
    return { o[state].write(value, at or 0) }
end)

local all = {}

local function add(t)
    local o = new(CustomType, t)
    all[t.name:lower()] = o
    return o
end

--- The ones that are always there. `number` and `kind` are as `records` has them.
for name, t in pairs({
    ["2 Byte Big Endian"] = { number = { 2, ">I2", ">i2" }, kind = { "u16", "i16" } },
    ["4 Byte Big Endian"] = { number = { 4, ">I4", ">i4" }, kind = { "u32", "i32" } },
    ["Float Big Endian"] = { number = { 4, ">f", ">f", true }, kind = { "f32" } },
}) do
    local size, format, _, is_float = table.unpack(t.number, 1, 4)
    t.name, t.script, t.size, t.is_float = name, "", size, is_float == true
    t.read = function(_, ...) return (format:unpack(string.char(...))) end
    t.write = function(value)
        if not is_float then value = define.kinds.int(value) & (1 << size * 8) - 1 end
        return format:pack(value):byte(1, -1)
    end
    add(t)
end

--- What `name` is, or nil.
function M.find(name)
    local o = all[name:lower()]
    return o and o[state]
end

def("getCustomType", "text name", function(name) return all[name:lower()] end)

def("registerCustomTypeLua", "text name, int size, call read, call write, bool? float", function(name, size, from_bytes, to_bytes, is_float)
    return add({
        name = name,
        script = "",
        size = size,
        is_float = is_float == true,
        read = function(_, ...) return from_bytes(...) end,
        write = to_bytes,
    })
end)

--- Its routines are given a value as a whole number, a float as its bits.
def("registerCustomTypeAutoAssembler", "text script", function(text)
    local places = assembler.run(text).allocs
    local function place(name)
        local one = places[name]
        return one and one.address
    end
    local function needed(name) return place(name) or error(("the type's script has no %s"):format(name), 0) end
    local name = readString(needed("typename"), 256)
    local size = readInteger(needed("bytesize"))
    local is_float = place("usesfloat") ~= nil and readBytes(place("usesfloat"), 1) ~= 0
    local convert, back = needed("convertroutine"), needed("convertbackroutine")
    -- Room for what a wrong one writes past its end
    local room = size + 16

    local function with_room(bytes, f)
        local at = allocateMemory(room)
        local ok, given = pcall(function()
            memory.write(at, bytes .. ("\0"):rep(room - #bytes))
            return f(at)
        end)
        deAlloc(at)
        if not ok then error(given, 0) end
        return given
    end

    return add({
        name = name,
        script = text,
        size = size,
        is_float = is_float,
        read = function(_, ...)
            local bits = with_room(string.char(...), function(at) return executeCodeEx(0, nil, convert, at) end)
            if is_float then return (("<f"):unpack(("<I4"):pack(bits & 0xFFFFFFFF))) end
            return size > 4 and bits or (("<i4"):unpack(("<I4"):pack(bits & 0xFFFFFFFF)))
        end,
        write = function(value)
            local bits = is_float and ("<I4"):unpack(("<f"):pack(value)) or define.kinds.int(value)
            local bytes = with_room("", function(at)
                executeCodeEx(0, nil, back, bits, at)
                return memory.bytes(at, size)
            end)
            return bytes:byte(1, -1)
        end,
    })
end)

return M
