--- Lists of bytes to values and back, and bits.

local define = require("./define")
local memory = require("./memory")
local def = define.def

local function list(text)
    local out = {}
    for i = 1, #text do out[i] = text:byte(i) end
    return out
end

--- The bytes of `bytes` from `first`, `count` of them with 0 for ones it lacks, or all there are.
local function text(bytes, first, count)
    local out = {}
    for i = first or 1, count and (first or 1) + count - 1 or #bytes do
        out[#out + 1] = string.char((bytes[i] or 0) & 0xFF)
    end
    return table.concat(out)
end

--- Each type's names: its format, its mask, and its format when signed.
local whole = {
    { "word", "Word", "<I2", 0xFFFF, "<i2" },
    { "dword", "Dword", "<I4", 0xFFFFFFFF, "<i4" },
}
for _, t in ipairs(whole) do
    def(t[1] .. "ToByteTable", "int value", function(v) return list(t[3]:pack(v & t[4])) end)
    def("byteTableTo" .. t[2], "any bytes, bool? signed, int? first", function(bytes, signed, first)
        return (string.unpack(signed and t[5] or t[3], text(bytes, first, t[3]:packsize())))
    end)
end

local plain = { { "qword", "Qword", "<i8", "int" }, { "float", "Float", "<f", "number" }, { "double", "Double", "<d", "number" } }
for _, t in ipairs(plain) do
    def(t[1] .. "ToByteTable", t[4] .. " value", function(v) return list(t[3]:pack(v)) end)
    def("byteTableTo" .. t[2], "any bytes, int? first", function(bytes, first)
        return (t[3]:unpack(text(bytes, first, t[3]:packsize())))
    end)
end

def("stringToByteTable", "text text", list)
def("wideStringToByteTable", "text text", function(s) return list(memory.utf16(s)) end)
def("byteTableToString", "any bytes, int? first", function(bytes, first) return text(bytes, first) end)

def("byteTableToWideString", "any bytes, int? first", function(bytes, first)
    local s, out, at = text(bytes, first), {}, 1
    while at < #s do
        local c
        c, at = ("<I2"):unpack(s, at)
        if c >= 0xD800 and c < 0xDC00 and at < #s then
            local low
            low, at = ("<I2"):unpack(s, at)
            c = 0x10000 + ((c - 0xD800) << 10) + (low - 0xDC00)
        end
        out[#out + 1] = utf8.char(c)
    end
    return table.concat(out)
end)

def("bOr", "int a, int b", function(a, b) return a | b end)
def("bXor", "int a, int b", function(a, b) return a ~ b end)
def("bAnd", "int a, int b", function(a, b) return a & b end)
def("bShl", "int a, int b", function(a, b) return a << b end)
def("bShr", "int a, int b", function(a, b) return a >> b end)
def("bNot", "int a", function(a) return ~a end)

def("signExtend", "int value, int bit", function(v, bit)
    if v & (1 << bit) ~= 0 then return v | (-1 << bit) end
    return v & ((1 << bit) - 1)
end)

--------------------------------------------------------------------------------------------------
-- Objects as numbers, which tables use as keys

local numbers, objects = setmetatable({}, { __mode = "k" }), setmetatable({}, { __mode = "v" })
local last = 0

def("userDataToInteger", "any object", function(object)
    if object == nil then return 0 end
    if not numbers[object] then
        last = last + 16
        numbers[object], objects[last] = last, object
    end
    return numbers[object]
end)
def("integerToUserData", "int number", function(number) return objects[number] end)
