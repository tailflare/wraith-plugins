--- Finding bytes and values, with Wraith's searches.

local define = require("./define")
local addresses = require("./addresses")
local memory = require("./memory")
local strings = require("./strings")
local def, class, new, state = define.def, define.class, define.new, define.state

local M = {}
local page = 4096

--- `+X-W`, for memory that runs and can't be written. Copy on write isn't told apart.
local function wanted(flags)
    local out = {}
    for sign, letter in (flags or ""):upper():gmatch("([+-])([XW])") do out[letter] = sign == "+" end
    return out
end

--- The regions `flags` lets through, in order. Nil for all.
local function allowed(flags)
    local want = wanted(flags)
    if want.X == nil and want.W == nil then return nil end
    local out = {}
    for _, r in ipairs(wraith:memory():regions("", false)) do
        if (want.X == nil or r.executable == want.X) and (want.W == nil or r.writable == want.W) then out[#out + 1] = r end
    end
    return out
end

--- Whether one of `regions` has `at`.
local function within(regions, at)
    local low, high = 1, #regions
    while low <= high do
        local i = (low + high) // 2
        local r = regions[i]
        if at < r.start then high = i - 1 elseif at >= r.start + r.size then low = i + 1 else return true end
    end
    return false
end

--- As Cheat Engine asks for alignment: `kind` 1 for multiples of `by`, 2 for ones ending with it.
local function aligned(kind, by)
    by = by and tostring(by)
    if not by or by == "" or kind == 0 or not kind then return nil end
    local n = tonumber(by, 16) or error("a hex number for the alignment", 0)
    if kind == 1 then return n > 1 and function(at) return at % n == 0 end or nil end
    local size = 16 ^ #by // 1 | 0
    return function(at) return at % size == n end
end

--- Whether an address is one that's asked for. Nil if all are.
local function filter(from, to, flags, kind, by)
    local regions, fits = allowed(flags), aligned(kind, by)
    if not from and not to and not regions and not fits then return nil end
    return function(at)
        return (not from or not math.ult(at, from)) and (not to or math.ult(at, to)) and (not regions or within(regions, at)) and (not fits or fits(at))
    end
end

--- Every address `search` has that `keep` lets through, or the first `most`.
local function addresses_of(search, keep, most)
    local out, from = {}, 0
    while not most or #out < most do
        local hits = search:hits(from, page)
        if #hits == 0 then break end
        for _, h in ipairs(hits) do
            if not keep or keep(h.address) then out[#out + 1] = h.address end
        end
        from = from + #hits
    end
    return out
end

--- Bytes as Wraith's pattern.
local function pattern(text)
    local out
    addresses.native:pattern(text, function(found) out = found end)
    return out
end

--------------------------------------------------------------------------------------------------
-- Bytes

--- Where a search starts and stops. A stop past half of memory is its end.
local function span(from, to) return from or 0, to and to > 0 and to or 0 end

local function find(text, keep, most, from, to)
    from, to = span(from, to)
    local search <close> = wraith:searches():open({ kind = "bytes", aligned = false, writable = false, from = from, to = to })
    search:first("equal", pattern(text), "")
    return addresses_of(search, keep, most)
end

--- The first match in `from` to `to`, or nil.
function M.first(text, from, to) return find(text, filter(from, to), 1, from, to)[1] end

local function hex(at) return ("%08X"):format(at) end

--- Takes text, then which memory and alignment, or each byte as an argument. Nil if there are none.
def("AOBScan", "", function(first, flags, kind, by, ...)
    local keep
    if type(first) == "number" then
        local bytes = {}
        for i, b in ipairs({ first, flags, kind, by, ... }) do
            bytes[i] = math.type(b) == "integer" and b >= 0 and b < 256 and ("%02X"):format(b) or "??"
        end
        first = table.concat(bytes, " ")
    else
        keep = filter(nil, nil, flags, kind, by)
    end
    local lines = find(first, keep)
    if #lines == 0 then return nil end
    for i, at in ipairs(lines) do lines[i] = hex(at) end
    return strings.list(lines)
end)

def("AOBScanUnique", "text bytes, text? flags, int? kind, any? by", function(text, flags, kind, by)
    return find(text, filter(nil, nil, flags, kind, by), 1)[1]
end)

local function module(name)
    local ok, m = pcall(function() return wraith:memory():module(name) end)
    return ok and m or nil
end

def("AOBScanModule", "text module, text bytes, text? flags, int? kind, any? by", function(name, text, flags, kind, by)
    local m = module(name)
    local lines = m and find(text, filter(m.base, m.base + m.size, flags, kind, by), nil, m.base, m.base + m.size) or {}
    if #lines == 0 then return nil end
    for i, at in ipairs(lines) do lines[i] = hex(at) end
    return strings.list(lines)
end)

def("AOBScanModuleUnique", "text module, text bytes, text? flags, int? kind, any? by", function(name, text, flags, kind, by)
    local m = module(name)
    return m and find(text, filter(m.base, m.base + m.size, flags, kind, by), 1, m.base, m.base + m.size)[1]
end)

--------------------------------------------------------------------------------------------------
-- Values

local compares = {
    [soUnknownValue] = "unknown",
    [soExactValue] = "equal",
    [soValueBetween] = "between",
    [soBiggerThan] = "bigger",
    [soSmallerThan] = "smaller",
    [soIncreasedValue] = "increased",
    [soIncreasedValueBy] = "increasedBy",
    [soDecreasedValue] = "decreased",
    [soDecreasedValueBy] = "decreasedBy",
    [soChanged] = "changed",
    [soUnchanged] = "unchanged",
}

--- Each type as a search's, and signed.
local kinds = {
    [vtByte] = { "u8", "i8" },
    [vtWord] = { "u16", "i16" },
    [vtDword] = { "u32", "i32" },
    [vtQword] = { "u64", "i64" },
    [vtSingle] = { "f32" },
    [vtDouble] = { "f64" },
    [vtString] = { "text" },
    [vtUnicodeString] = { "utf16" },
    [vtByteArray] = { "bytes" },
}

local MemScan = class("MemScan", define.classes.object)
MemScan:property("OnScanDone", "call")
MemScan:property("OnlyOneResult", "bool", { default = false })
MemScan:property("Result", "int")
MemScan:property("FoundList", "any")
MemScan.on_destroy = function(o)
    if o[state].search then o[state].search:drop() end
end

--- A value as Wraith's searches take it.
local function typed(s, value, is_hex)
    if value == nil then return "" end
    value = tostring(value)
    if s.kind == "bytes" then return pattern(value) end
    if is_hex and s.whole then return tostring(tonumber(value, 16) or error("a hex number to look for", 0)) end
    return value
end

local function done(o)
    local s = o[state]
    -- Only counted through what's asked for
    s.found = s.keep and addresses_of(s.search, s.keep)
    s.result = o.OnlyOneResult and (s.found and s.found[1] or not s.found and (s.search:hits(0, 1)[1] or {}).address) or nil
    if o.OnScanDone then o.OnScanDone(o) end
end

local function compare_of(option)
    return compares[option] or error("There's no scan option " .. tostring(option), 0)
end

MemScan:method("newScan", "", function(o)
    local s = o[state]
    if s.search then s.search:drop() end
    s.search, s.found = nil, nil
end)

MemScan:method(
    "firstScan",
    "int option, int type, any? rounding, any? value, any? to, place? from, place? stop, text? flags, int? alignment, any? by, bool? hex, bool? binary, bool? wide, bool? cased",
    function(o, option, type, _, value, to, from, stop, flags, alignment, by, is_hex, _, wide, cased)
        o.newScan()
        local s = o[state]
        local names = kinds[type] or error("Scans can't look for this type", 0)
        local negative = tostring(value or ""):find("^%s*-") or tostring(to or ""):find("^%s*-")
        s.kind = wide and type == vtString and "utf16" or negative and names[2] or names[1]
        s.whole = names[2] ~= nil
        s.keep = filter(from, stop, flags, alignment, by)
        from, stop = span(from, stop)
        s.search = wraith:searches():open({
            from = from,
            to = stop,
            kind = s.kind,
            aligned = false,
            writable = wanted(flags).W == true,
            ignoreCase = not cased,
        })
        s.search:first(compare_of(option), typed(s, value, is_hex), typed(s, to, is_hex))
        done(o)
    end
)

MemScan:method("nextScan", "int option, any? rounding, any? value, any? to, bool? hex", function(o, option, _, value, to, is_hex)
    local s = o[state]
    if not s.search then error("nextScan needs a firstScan before it", 0) end
    s.search:next(compare_of(option), typed(s, value, is_hex), typed(s, to, is_hex))
    done(o)
end)

-- A scan is over when it returns
MemScan:method("waitTillDone", "", function() end)
MemScan:method("getAttachedFoundlist", "", function(o) return o.FoundList end)
MemScan:method("returnOnlyOneResult", "bool on", function(o, on) o.OnlyOneResult = on end)
MemScan:method("getOnlyResult", "", function(o) return o.Result end)

def("createMemScan", "", function() return new(MemScan) end)

--------------------------------------------------------------------------------------------------
-- What was found

local FoundList = class("FoundList", define.classes.object)

local function count(o)
    local s = o[state].scan[state]
    if s.found then return #s.found end
    return s.search and s.search:state().count or 0
end

local function address(o, i)
    local s = o[state].scan[state]
    if s.found then return s.found[i + 1] end
    local hit = s.search and s.search:hits(i, 1)[1]
    return hit and hit.address
end

FoundList:property("Count", "int", { get = count })
FoundList:property("Address", "text", {
    indexed = true,
    get = function(o, i)
        local at = address(o, i)
        return at and hex(at)
    end,
})
FoundList:property("Value", "text", {
    indexed = true,
    get = function(o, i)
        local at, s = address(o, i), o[state].scan[state]
        local bytes = at and memory.bytes(at, s.search:state().size)
        return bytes and wraith:searches():show(s.kind, bytes, false) or "??"
    end,
})
FoundList:method("initialize", "", function() end)
FoundList:method("deinitialize", "", function() end)
FoundList.at = function(o, i) return o.Address[i] end

def("createFoundList", "any scan", function(scan)
    local list = new(FoundList, { scan = scan })
    scan.FoundList = list
    return list
end)

return M
