--- Reading and writing memory. A read of what isn't there gives nil, and a write false.

local define = require("./define")
local def = define.def

local M = {}
local memory = wraith:memory()

--- What `memory[name]` gives, or nil if it fails.
local function try(name, ...)
    local ok, v = pcall(memory[name], memory, ...)
    if ok then return v end
end

--- Cheat Engine's own memory is the game's here, so what's `Local` is the same.
local function both(name, arguments, f)
    def(name, arguments, f)
    def(name .. "Local", arguments, f)
end

--------------------------------------------------------------------------------------------------
-- Reading

local readers = {
    readByte = { "readU8", "readI8" },
    readShortInteger = { "readU8", "readI8" },
    readSmallInteger = { "readU16", "readI16" },
    readInteger = { "readU32", "readI32" },
    readQword = { "readI64", "readI64" },
    readPointer = { "readPointer", "readPointer" },
    readFloat = { "readF32", "readF32" },
    readDouble = { "readF64", "readF64" },
}
for name, by in pairs(readers) do
    both(name, "place? address, bool? signed", function(at, signed) return at and try(by[signed and 2 or 1], at) end)
end

--- `count` bytes as text, or nil if some can't be read.
function M.bytes(at, count)
    local text = memory:readAvailable(at, count, "live")
    return #text == count and text or nil
end

both("readBytes", "place? address, int? count, bool? list", function(at, count, list)
    local text = at and M.bytes(at, count or 1)
    if not text then return nil end
    local bytes = {}
    for i = 1, #text do bytes[i] = text:byte(i) end
    if list then return bytes end
    return table.unpack(bytes)
end)

--- Up to `most` characters.
function M.text(at, most, wide)
    return at and try(wide and "readText16" or "readText", at, most)
end

--- With `wide` given, even false, it's a byte more. `most` is in bytes for both.
both("readString", "place? address, int? most, bool? wide", function(at, most, wide)
    most = (most or 50) + (wide == nil and 0 or 1)
    return M.text(at, wide and most // 2 or most, wide)
end)

--------------------------------------------------------------------------------------------------
-- Writing

--- Code changed by a write, by address: `Memory` won't write it.
local patches = {}

local function patch(at, text)
    local before = patches[at]
    patches[at] = nil
    if before then before:drop() end
    -- Often what was there, put back
    if M.bytes(at, #text) == text then return true end
    local ok, made = pcall(function() return wraith:code():patchBytes(at, text, {}) end)
    if ok then patches[at] = made end
    return ok
end

--- Writes `text`'s bytes. False if it can't.
function M.write(at, text)
    if not at then return false end
    if #text == 0 or pcall(memory.write, memory, at, text) then return true end
    return patch(at, text)
end

local packed = {
    writeByte = { "<I1", 0xFF },
    writeShortInteger = { "<I1", 0xFF },
    writeSmallInteger = { "<I2", 0xFFFF },
    writeInteger = { "<I4", 0xFFFFFFFF },
    writeQword = { "<i8", -1 },
    writePointer = { "T", string.packsize("T") == 8 and -1 or 0xFFFFFFFF },
}
for name, by in pairs(packed) do
    both(name, "place? address, int value", function(at, v) return M.write(at, by[1]:pack(v & by[2])) end)
end
both("writeFloat", "place? address, number value", function(at, v) return M.write(at, ("<f"):pack(v)) end)
both("writeDouble", "place? address, number value", function(at, v) return M.write(at, ("<d"):pack(v)) end)

--- Takes bytes, or a list of them and how many.
both("writeBytes", "place? address", function(at, first, ...)
    local bytes = type(first) == "table" and table.move(first, 1, ... or #first, 1, {}) or { first, ... }
    for i, b in ipairs(bytes) do bytes[i] = string.char(define.kinds.int(b) & 0xFF) end
    return M.write(at, table.concat(bytes))
end)

--- With no 0 after it.
both("writeString", "place? address, text text, bool? wide", function(at, text, wide)
    return M.write(at, wide and M.utf16(text) or text)
end)

function M.utf16(text)
    local out = {}
    for _, c in utf8.codes(text) do
        out[#out + 1] = c < 0x10000 and ("<I2"):pack(c) or ("<I2I2"):pack(0xD7C0 + (c >> 10), 0xDC00 | (c & 0x3FF))
    end
    return table.concat(out)
end

--------------------------------------------------------------------------------------------------
-- Copying, and memory of its own

def("copyMemory", "address from, int size, address? to", function(from, size, to)
    local text = M.bytes(from, size)
    to = to or wraith:code():alloc(size, 0)
    return text and M.write(to, text) and to or nil
end)

def("compareMemory", "address first, address second, int size", function(first, second, size)
    local a, b = M.bytes(first, size), M.bytes(second, size)
    if a and a == b then return true end
    for i = 1, size do
        if not a or not b or a:byte(i) ~= b:byte(i) then return false, i - 1 end
    end
end)

--- Exactly at `at` if that's free, else near it.
def("allocateMemory", "int size, address? at", function(size, at)
    local code = wraith:code()
    if not at or at == 0 then return code:alloc(size, 0) end
    local ok, got = pcall(code.allocAt, code, at, size)
    return ok and got or code:alloc(size, at)
end)
both("deAlloc", "address address", function(at) wraith:code():free(at) end)

def("enumMemoryRegions", "", function()
    local out, last, free, at = {}, 0, memory:freeRanges(), 1
    local function add(start, stop, is_free)
        if start >= stop then return end
        out[#out + 1] = {
            BaseAddress = start,
            AllocationBase = is_free and 0 or start,
            AllocationProtect = is_free and 0 or 1,
            RegionSize = stop - start,
            State = is_free and 0x10000 or 0x2000,
            Protect = is_free and 1 or 0,
            Type = is_free and 0 or 0x20000,
        }
    end
    --- What's between two is free, or only reserved.
    local function up_to(stop)
        while free[at] and free[at].start < stop do
            local f = free[at]
            add(last, f.start, false)
            last = math.max(last, f.start)
            local over = math.min(f.start + f.size, stop)
            add(last, over, true)
            last = math.max(last, over)
            if f.start + f.size > stop then break end
            at = at + 1
        end
        add(last, stop, false)
    end
    for _, r in ipairs(memory:regions("", true)) do
        up_to(r.start)
        last = r.start + r.size
        local protect = r.executable and (r.writable and 0x40 or 0x20) or r.writable and 4 or r.readable and 2 or 1
        out[#out + 1] = {
            BaseAddress = r.start,
            AllocationBase = r.start,
            AllocationProtect = protect,
            RegionSize = r.size,
            State = 0x1000,
            Protect = protect,
            Type = r.module ~= "" and 0x1000000 or 0x20000,
        }
    end
    local final = free[#free]
    if final then up_to(final.start + final.size) end
    return out
end)

return M
