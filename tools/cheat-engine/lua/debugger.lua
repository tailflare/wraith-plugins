--- Breakpoints on code, as hooks. The game waits only while the breakpoint's function runs.

local define = require("./define")
local def = define.def

local code, debugger, tasks = wraith:code(), wraith:debugger(), wraith:tasks()
local is_64 = string.packsize("T") == 8

--- Cheat Engine's name of each register to `Cpu`'s.
local registers = {}
for _, name in ipairs({ "AX", "BX", "CX", "DX", "DI", "SI", "BP", "SP", "IP" }) do
    registers[(is_64 and "R" or "E") .. name] = (is_64 and "r" or "e") .. name:lower()
end
if is_64 then
    for i = 8, 15 do registers["R" .. i] = "r" .. i end
end
local flags = is_64 and "rflags" or "eflags"

--- By address: `{ hook, f }`.
local breakpoints = {}

--- What's hit now: its `cpu`, and the registers as the table was given them.
local broken
local is_started = false

local function fill(extra)
    local cpu, given = broken.cpu, broken.given
    local function put(name, v) _G[name], given[name] = v, v end
    for name, field in pairs(registers) do
        put(name, cpu[field])
        if is_64 and #name == 3 and name:sub(1, 1) == "R" and not name:find("%d") then put("E" .. name:sub(2), cpu[field] & 0xFFFFFFFF) end
    end
    put("EFLAGS", cpu[flags])
    if not extra then return end
    for i = 0, is_64 and 15 or 7 do
        local lanes = cpu["xmm" .. i].u32x4
        _G["XMM" .. i] = { ("<I4I4I4I4"):pack(lanes[1], lanes[2], lanes[3], lanes[4]):byte(1, -1) }
    end
end

--- Writes back those the table changed.
local function apply(extra)
    local cpu, given = broken.cpu, broken.given
    local function changed(name)
        local v = _G[name]
        if v == given[name] then return nil end
        given[name] = v
        return define.kinds.int(v)
    end
    for name, field in pairs(registers) do
        local v = changed(name)
        -- Half a register clears the rest, as code does
        local half = is_64 and given["E" .. name:sub(2)] and changed("E" .. name:sub(2))
        if not v and half then v = half & 0xFFFFFFFF end
        if v then cpu[field] = is_64 and v or v & 0xFFFFFFFF end
    end
    local v = changed("EFLAGS")
    if v then cpu[flags] = v end
    if not extra then return end
    for i = 0, is_64 and 15 or 7 do
        local bytes = _G["XMM" .. i]
        if type(bytes) == "table" and #bytes == 16 then
            local lanes = cpu["xmm" .. i].u32x4
            for n = 1, 4 do lanes[n] = ("<I4"):unpack(string.char(table.unpack(bytes, n * 4 - 3, n * 4))) end
        end
    end
end

local function hit(b, cpu)
    -- One thread at a time, as the registers are globals
    while broken do tasks:delay(1) end
    local f = b.f or rawget(_G, "debugger_onBreakpoint")
    if b.is_removed or not f then return end
    broken = { cpu = cpu, given = {} }
    local ok, why = pcall(function()
        fill(false)
        f()
        apply(false)
    end)
    broken = nil
    if not ok then wraith:log():write("err", "A breakpoint: " .. tostring(why)) end
end

local function remove(at)
    local b = breakpoints[at]
    if not b then return false end
    breakpoints[at], b.is_removed = nil, true
    -- Dropping waits for hits, so never from inside one
    tasks:spawn(function() b.hook:drop() end)
    return true
end

--- `...` can be a size, a trigger, a method and a function, or fewer, with the function last.
local function set(at, ...)
    local given = table.pack(...)
    local f
    if type(given[given.n]) == "function" then
        f = given[given.n]
        given[given.n] = nil
    end
    if (given[2] or bptExecute) ~= bptExecute then error("only code can have a breakpoint", 0) end
    remove(at)
    local b = { f = f }
    b.hook = wraith:hooks():mid(at, function(cpu) hit(b, cpu) end, {})
    breakpoints[at], is_started = b, true
    return true
end

def("debugProcess", "", function() is_started = true end)
def("debug_isDebugging", "", function() return is_started or #debugger:breakpoints() > 0 end)
def("debug_canBreak", "", function() return true end)
def("debug_isBroken", "", function() return broken ~= nil end)
def("debug_isStepping", "", function() return false end)
def("debug_setBreakpoint", "address address", set)
def("debug_removeBreakpoint", "address address", remove)
def("debug_getBreakpointList", "", function()
    local out = {}
    for at in pairs(breakpoints) do out[#out + 1] = at end
    table.sort(out)
    return out
end)

--- It goes on once its function ends, so this only says how.
def("debug_continueFromBreakpoint", "int? how", function(how)
    if how and how ~= co_run then error("the game can't be stepped from a table", 0) end
end)

local function while_broken(f)
    return function(extra)
        if not broken then error("nothing is stopped at a breakpoint", 0) end
        f(extra)
    end
end
def("debug_getContext", "bool? extra", while_broken(fill))
def("debug_setContext", "bool? extra", while_broken(apply))

local M = {}

function M.close()
    for at in pairs(breakpoints) do remove(at) end
end

return M
