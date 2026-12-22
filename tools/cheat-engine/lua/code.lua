--- Disassembling.

local define = require("./define")
local addresses = require("./addresses")
local def, class, new, state = define.def, define.class, define.new, define.state

local code = wraith:code()

--- The instruction at `at`, or nil.
local function read(at)
    local ok, all = pcall(function() return code:disassemble(at, 1, "live") end)
    return ok and all[1] or nil
end

local function bytes_of(x)
    local out = {}
    for i = 1, #x.bytes do out[i] = ("%02X"):format(x.bytes:byte(i)) end
    return table.concat(out, " ")
end

--- As Cheat Engine has numbers: without `0x`.
local function text_of(x)
    return (x.text:gsub("0x(%x+)", function(digits) return digits:upper() end))
end

local function line(x)
    return ("%08X - %s - %s"):format(x.address, bytes_of(x), text_of(x))
end

local function shown(at)
    local x = read(at)
    return x and line(x) or ("%08X - ?? - ??"):format(at)
end

def("disassemble", "address address", shown)

def("disassembleBytes", "any bytes, address? address", function(bytes, at)
    local text = type(bytes) == "table" and string.char(table.unpack(bytes)) or bytes:gsub("%s", ""):gsub("%x%x", function(b)
        return string.char(tonumber(b, 16))
    end)
    local x = code:decode(text, at or 0)[1]
    return x and line(x)
end)

--- Its last part first: what it's about, the instruction, its bytes and its address.
def("splitDisassembledString", "text line", function(text)
    local at, bytes, rest = text:match("^(%S+) %- ([^-]-) %- (.*)$")
    if not at then return "", "", "", "" end
    local instruction, about = rest:match("^(.-) : (.*)$")
    return about or "", instruction or rest, bytes, at
end)

def("getInstructionSize", "address address", function(at)
    local x = read(at)
    return x and #x.bytes or 1
end)

def("getFunctionRange", "address address", function(at)
    local ok, start = pcall(function() return code:functionStart(at) end)
    if not ok then return nil end
    local last = start
    while true do
        local x = read(last)
        if not x then return start, last end
        last = last + #x.bytes
        if last > at and (x.flow == "ret" or x.flow == "trap") then return start, last end
    end
end)

--- From its function's start, or a guess where that isn't known.
def("getPreviousOpcode", "address address", function(at)
    local ok, start = pcall(function() return code:functionStart(at) end)
    for from = ok and start < at and at - start < 0x10000 and start or at - 32, at - 1 do
        local here, before = from, nil
        while here < at do
            local x = read(here)
            if not x then break end
            here, before = here + #x.bytes, here
        end
        if here == at and before then return before end
    end
    return at - 1
end)

--- The bytes of a line of assembly, as they'd be at `at`. Nil if it isn't one.
def("assemble", "text line, address? at", function(line, at)
    local ok, bytes = pcall(function()
        local asm
        addresses.native:instruction(line, addresses.resolved(line), function(text) asm = text end)
        return code:assemble(asm, at or 0)
    end)
    return ok and { bytes:byte(1, -1) } or nil
end)

--------------------------------------------------------------------------------------------------
-- Notes on code, which only the table sees

for _, what in ipairs({ "Comment", "Header" }) do
    local notes = {}
    def("get" .. what, "address address", function(at) return notes[at] or "" end)
    def("set" .. what, "address address, text? text", function(at, text) notes[at] = text end)
end

--------------------------------------------------------------------------------------------------
-- The disassembler, as an object

local Disassembler = class("Disassembler", define.classes.object)
Disassembler:property("LastDisassembleData", "any")
Disassembler:method("getLastDisassembleData", "", function(o) return o.LastDisassembleData end)
Disassembler:method("disassemble", "address address", function(o, at)
    local x = read(at)
    if not x then return shown(at) end
    local text = text_of(x)
    local opcode, parameters = text:match("^(%S+)%s*(.*)$")
    local bytes = {}
    for i = 1, #x.bytes do bytes[i] = x.bytes:byte(i) end
    -- The last number it's written with, as an address or a value
    local value = x.branch or tonumber(text:match("(%x+)$") or "", 16)
    o[state].lastdisassembledata = {
        address = at,
        opcode = opcode,
        parameters = parameters,
        description = "",
        bytes = bytes,
        modrmValueType = x.reference and dvtAddress or dvtNone,
        modrmValue = x.reference or 0,
        parameterValueType = x.branch and dvtAddress or value and dvtValue or dvtNone,
        parameterValue = value or 0,
        isJump = x.flow == "jump" or x.flow == "conditional" or x.flow == "call",
        isCall = x.flow == "call",
        isRet = x.flow == "ret",
        isRep = text:find("^rep") ~= nil,
        isConditionalJump = x.flow == "conditional",
    }
    return line(x)
end)

def("createDisassembler", "", function() return new(Disassembler) end)
local default
def("getDefaultDisassembler", "", function()
    default = default or new(Disassembler)
    return default
end)
