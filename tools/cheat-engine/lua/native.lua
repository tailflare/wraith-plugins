--- Calling the game's and Windows' own code.

local define = require("./define")
local addresses = require("./addresses")
local memory = require("./memory")
local def, class, new, state = define.def, define.class, define.new, define.state

local M = {}
local code = wraith:code()
local is_64 = string.packsize("T") == 8

--- Runs `f` with `size` bytes of memory that's freed after.
function M.with_memory(size, f)
    local at = code:alloc(size, 0)
    local got = table.pack(pcall(f, at))
    code:free(at)
    if not got[1] then error(got[2], 0) end
    return table.unpack(got, 2, got.n)
end

local callers = {}

--- Calls `target`. `types` are its arguments', as Skry's, and `values` their bytes.
local function call(target, types, values, convention)
    local key = convention .. " " .. table.concat(types, " ")
    local caller = callers[key]
    if not caller then
        caller = code:caller({ params = types, result = is_64 and "i64" or "u32", convention = convention })
        callers[key] = caller
    end
    local all = { ("\0"):rep(8) }
    for i, bytes in ipairs(values) do all[i + 1] = bytes .. ("\0"):rep(8 - #bytes) end
    return M.with_memory(8 * #all, function(at)
        memory.write(at, table.concat(all))
        local args = {}
        for i = 1, #types do args[i] = at + 8 * i end
        caller:call(target, args, at)
        return (("<i8"):unpack(memory.bytes(at, 8)))
    end)
end

--- A whole number's bytes.
local function word(v) return is_64 and ("<i8"):pack(v) or ("<I4"):pack(v & 0xFFFFFFFF) end

local exports = {}

--- Calls `name` of Windows' DLL `module` with whole numbers.
function M.windows(module, name, ...)
    local key = module .. name
    exports[key] = exports[key] or wraith:memory():exported(module, name)
    local types, values = {}, {}
    for i, v in ipairs({ ... }) do types[i], values[i] = "usize", word(v) end
    return call(exports[key], types, values, "system")
end

--------------------------------------------------------------------------------------------------
-- Any function, with what Cheat Engine's kinds of argument are

local kind = { whole = 0, float = 1, double = 2, text = 3, wide = 4 }

local function guess(v)
    if type(v) == "string" then return kind.text end
    return math.type(v) == "float" and (is_64 and kind.double or kind.float) or kind.whole
end

--- The types and bytes of `given`. `keep` gets the memory of any text.
local function arguments(given, count, keep)
    local types, values = {}, {}
    for i = 1, count do
        local a = given[i]
        if type(a) ~= "table" then a = { type = guess(a), value = a } end
        local t, v = a.type, a.value
        if t == kind.float then
            types[i], values[i] = "f32", ("<f"):pack(v)
        elseif t == kind.double then
            types[i], values[i] = "f64", ("<d"):pack(v)
        elseif t == kind.text or t == kind.wide then
            local text = t == kind.wide and memory.utf16(v) .. "\0\0" or tostring(v) .. "\0"
            local at = code:alloc(#text, 0)
            keep[#keep + 1] = at
            memory.write(at, text)
            types[i], values[i] = "usize", word(at)
        else
            types[i], values[i] = "usize", word(type(v) == "boolean" and (v and 1 or 0) or v == nil and 0 or define.kinds.address(v))
        end
    end
    return types, values
end

--- Calls `target`, on `object` if there is one, which goes in `register`.
local function run(target, given, count, object, register)
    if object and register and register ~= 1 then
        error(("only a method that takes its object in %s can be called"):format(is_64 and "RCX" or "ECX"), 0)
    end
    local keep = {}
    local types, values = arguments(given, count, keep)
    if object then
        table.insert(types, 1, "usize")
        table.insert(values, 1, word(object))
    end
    local result = call(target, types, values, object and "thiscall" or "system")
    for _, at in ipairs(keep) do code:free(at) end
    return result
end

def("executeCode", "address target, any? parameter", function(target, parameter) return run(target, { parameter }, 1) end)
def("executeCodeLocal", "address target, any? parameter", function(target, parameter) return run(target, { parameter }, 1) end)

--- A call takes as long as it does, so how long to wait isn't used.
def("executeCodeEx", "any how, any wait, address target", function(_, _, target, ...)
    return run(target, { ... }, select("#", ...))
end)
def("executeCodeLocalEx", "address target", function(target, ...) return run(target, { ... }, select("#", ...)) end)

--- An object, or `{ regnr = ..., classinstance = ... }`.
local function object_of(v)
    if type(v) == "table" then return define.kinds.address(v.classinstance), v.regnr end
    return v and define.kinds.address(v)
end

def("executeMethod", "any how, any wait, address target, any? object", function(_, _, target, object, ...)
    local at, register = object_of(object)
    return run(target, { ... }, select("#", ...), at, register)
end)

local Remote = class("RemoteThread", define.classes.object)
Remote:property("Result", "any")
Remote:method("waitForThread", "int? wait", function(o)
    while not o[state].finished do wraith:tasks():delay(1) end
    return 0
end)
--- Runs `f` as a thread of its own, whose `Result` is what it gives.
local function in_background(f)
    return function(...)
        local o, given = new(Remote), table.pack(...)
        wraith:tasks():spawn(function()
            local ok, result = pcall(f, table.unpack(given, 1, given.n))
            o[state].result, o[state].finished = ok and result or nil, true
        end)
        return o
    end
end
def("createRemoteThread", "address target, any? parameter", function(target, parameter)
    return in_background(run)(target, { parameter }, 1)
end)

def("executeCodeExThread", "", in_background(executeCodeEx))
def("executeMethodThread", "", in_background(executeMethod))

--------------------------------------------------------------------------------------------------
-- What Windows does

local function inject(path)
    return M.with_memory(2 * #path + 2, function(at)
        memory.write(at, memory.utf16(path) .. "\0\0")
        return M.windows("kernel32.dll", "LoadLibraryW", at) ~= 0
    end)
end
def("injectDLL", "text path", inject)
def("injectLibrary", "text path", inject)

local function protect(at, size, protection)
    return M.with_memory(8, function(old)
        return M.windows("kernel32.dll", "VirtualProtect", at, size, protection, old) & 0xFFFFFFFF ~= 0
    end)
end
def("fullAccess", "address address, int size", function(at, size) return protect(at, size, PAGE_EXECUTE_READWRITE) end)
def("setMemoryProtection", "address address, int size, any access", function(at, size, access)
    local x, w, r = access.X, access.W, access.R
    local protection = x and (w and PAGE_EXECUTE_READWRITE or r and PAGE_EXECUTE_READ or PAGE_EXECUTE)
        or w and PAGE_READWRITE or r and PAGE_READONLY or 1
    return protect(at, size, protection)
end)

--- `text` from one of Windows' numbered encodings to another.
local function encoded(text, from, to)
    if text == "" then return "" end
    return M.with_memory(#text * 8, function(at)
        memory.write(at, text)
        local wide = at + #text * 2
        local count = M.windows("kernel32.dll", "MultiByteToWideChar", from, 0, at, #text, wide, #text) & 0xFFFFFFFF
        local out = M.with_memory(#text * 4, function(into)
            local size = M.windows("kernel32.dll", "WideCharToMultiByte", to, 0, wide, count, into, #text * 4, 0, 0) & 0xFFFFFFFF
            return memory.bytes(into, size)
        end)
        return out
    end)
end
local utf8_page = 65001
local function text_in(v) return type(v) == "table" and string.char(table.unpack(v)) or tostring(v) end
def("convertToUTF8", "any text, int page", function(text, page) return encoded(text_in(text), page, utf8_page) end)
def("convertFromUTF8", "any text, int page", function(text, page) return encoded(text_in(text), utf8_page, page) end)

def("getCurrentThreadID", "", function() return M.windows("kernel32.dll", "GetCurrentThreadId") & 0xFFFFFFFF end)
def("getCPUCount", "", function() return M.windows("kernel32.dll", "GetActiveProcessorCount", 0xFFFF) & 0xFFFFFFFF end)

return M
