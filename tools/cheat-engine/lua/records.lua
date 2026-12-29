--- The address list. A record is a tweak, a value in memory or a group, from the table or made by its Lua.

local define = require("./define")
local addresses = require("./addresses")
local assembler = require("./assembler")
local memory = require("./memory")
local strings = require("./strings")
local hotkeys = require("./hotkeys")
local customs = require("./types")
local def, class, new, state = define.def, define.class, define.new, define.state

local tasks = wraith:tasks()

local M = {}

--- The records at the top, in order.
local top = {}

--- Every record, each after the one it's in, or nil once that's changed.
local flat

--- The record with each id.
local by_id = {}
local next_id = 1

--- Tasks running a table's own code, which can't wait for the tweak they're in.
local starting = setmetatable({}, { __mode = "k" })

local Record = class("MemoryRecord", define.classes.object)

local function all()
    if flat then return flat end
    flat = {}
    local function add(list)
        for _, r in ipairs(list) do
            flat[#flat + 1] = r
            add(r[state].children)
        end
    end
    add(top)
    return flat
end

--------------------------------------------------------------------------------------------------
-- Records Lua makes, shown in the player's list

local list = wraith:addressList()
local label = nil
local is_waiting = false

local value_kinds = {
    [vtByte] = { "u8", "i8" },
    [vtWord] = { "u16", "i16" },
    [vtDword] = { "u32", "i32" },
    [vtQword] = { "u64", "i64" },
    [vtSingle] = { "f32" },
    [vtDouble] = { "f64" },
    [vtString] = { "text" },
    [vtByteArray] = { "bytes" },
    [vtBinary] = { "u8" },
    [vtPointer] = { string.packsize("T") == 8 and "u64" or "u32" },
    [vtCustom] = { "u32" },
}

--- Takes out what an earlier run left too.
local function clear_shown()
    local ids = {}
    for _, row in ipairs(list:rows()) do
        if row.parent == 0 and row.entry.group and row.entry.label == label then ids[#ids + 1] = row.entry.id end
    end
    if #ids > 0 then list:remove(ids) end
end

--- `r` and what's in it as rows, and whether there are any.
local function rows_of(r, depth, out)
    local s, before = r[state], #out
    local custom = s.type == vtCustom and customs.find(s.custom)
    local big = custom and custom.kind or nil
    local kind = s.address ~= "" and (big or value_kinds[s.type])
    local ok, location = pcall(M.location, r)
    local entry = s.is_made and kind and ok and {
        label = s.description,
        location = location,
        kind = s.type == vtString and s.wide and "utf16" or kind[s.signed and 2 or 1] or kind[1],
        length = s.type == vtString and s.size * (s.wide and 2 or 1) or s.type == vtByteArray and s.size or 0,
        hex = s.hex,
        bigEndian = big ~= nil,
    }
    if #s.children == 0 then
        if entry then
            out[#out + 1] = { entry = entry, parent = 0, depth = depth, fullName = "" }
        elseif s.is_made then
            out[#out + 1] = { entry = { group = true, label = s.description }, parent = 0, depth = depth, fullName = "" }
        end
        return #out > before
    end
    out[#out + 1] = { entry = { group = true, label = s.description, expanded = false }, parent = 0, depth = depth, fullName = "" }
    if entry then out[#out + 1] = { entry = entry, parent = 0, depth = depth + 1, fullName = "" } end
    local has = s.is_made
    for _, child in ipairs(s.children) do has = rows_of(child, depth + 1, out) or has end
    -- The table's own are in the list already
    if not has then table.move(out, #out + 1, #out + #out - before, before + 1) end
    return has
end

local function show()
    is_waiting = false
    if not label then return end
    clear_shown()
    local rows = {}
    for _, r in ipairs(top) do rows_of(r, 0, rows) end
    if #rows > 0 then list:mergeRows(rows, label) end
end

--- Shows what's changed soon, as Lua sets many at once.
local function changed(r)
    if not label or is_waiting or not r[state].is_made then return end
    is_waiting = true
    tasks:spawn(function()
        tasks:delay(100)
        show()
    end)
end

--------------------------------------------------------------------------------------------------
-- Where a record is

local function relative(address)
    return address:find("^%s*[+-]") ~= nil
end

local function plus(location, offset)
    offset = offset == "" and "0" or offset
    local text = addresses.location(offset)
    if text == "0" then return location end
    return location .. (text:find("^[+-]") and "" or "+") .. text
end

--- As location text.
function M.location(r)
    local s = r[state]
    local at
    if relative(s.address) then
        if not s.parent then error("it's relative to a record it isn't in", 0) end
        at = plus(M.location(s.parent), s.address)
    else
        at = addresses.location(s.address)
    end
    -- The last is followed first
    for i = #s.offsets, 1, -1 do at = plus("[" .. at .. "]", s.offsets[i]) end
    return at
end

local function current(r)
    if r[state].address == "" then return nil end
    local ok, at = pcall(function() return wraith:addresses():find(M.location(r), {}) end)
    return ok and at or nil
end

--------------------------------------------------------------------------------------------------
-- Values

--- Each number type's size, and its format, signed and not.
local numbers = {
    [vtByte] = { 1, "<I1", "<i1" },
    [vtWord] = { 2, "<I2", "<i2" },
    [vtDword] = { 4, "<I4", "<i4" },
    [vtQword] = { 8, "<i8", "<i8" },
    [vtSingle] = { 4, "<f", "<f", true },
    [vtDouble] = { 8, "<d", "<d", true },
    [vtPointer] = { string.packsize("T"), string.packsize("T") == 8 and "<i8" or "<I4", string.packsize("T") == 8 and "<i8" or "<I4" },
}

--- `s`'s in `numbers`, or its own type's.
local function number_of(s)
    local custom = s.type == vtCustom and customs.find(s.custom)
    return numbers[s.type] or custom and custom.number, custom
end

--- The number it has, or nil.
local function number(r)
    local s = r[state]
    if s.type == vtBinary then
        local bytes = memory.bytes(current(r), (s.first_bit + s.size + 7) // 8)
        if not bytes then return nil end
        local v = 0
        for i = #bytes, 1, -1 do v = v << 8 | bytes:byte(i) end
        return v >> s.first_bit & (1 << s.size) - 1
    end
    local n, custom = number_of(s)
    local at = current(r)
    if not at or not (n or custom) then return nil end
    local bytes = memory.bytes(at, n and n[1] or custom.size)
    if not bytes then return nil end
    if not n then return custom.read(at, bytes:byte(1, -1)) end
    return (string.unpack(n[s.signed and 3 or 2], bytes))
end

--- A 64-bit number as it is without a sign.
local function unsigned(v)
    if v >= 0 then return tostring(v) end
    local high = (v >> 1) // 5
    return ("%d%d"):format(high, v - high * 10)
end

local function read(r)
    local s = r[state]
    if s.type == vtString then return memory.text(current(r), s.size, s.wide) or "??" end
    if s.type == vtByteArray then
        local at = current(r)
        local bytes = at and memory.bytes(at, s.size)
        return bytes and (bytes:gsub(".", function(b) return ("%02X "):format(b:byte()) end):sub(1, -2)) or "??"
    end
    local v = number(r)
    if v == nil then return "??" end
    if math.type(v) == "float" then return ("%.10g"):format(v) end
    if s.hex then
        local n = number_of(s)
        local size = n and n[1] or 4
        return ("%0" .. size * 2 .. "X"):format(size == 8 and v or v & (1 << size * 8) - 1)
    end
    -- Lua's whole numbers are signed
    return s.type == vtQword and not s.signed and unsigned(v) or tostring(v)
end

--- Typed text as a number, in hex if the record shows it.
local function parsed(r, text)
    text = define.trim(text)
    local n, custom = number_of(r[state])
    local is_float = custom and custom.is_float or n and n[4]
    local digits = text:match("^%$(%x+)$") or text:match("^0[xX](%x+)$") or r[state].hex and not is_float and text:match("^%x+$")
    local v = digits and tonumber(digits, 16) or tonumber((text:gsub(",", ".")))
    if not v then error(('"%s" isn\'t a number'):format(text), 0) end
    return is_float and v + 0.0 or define.kinds.int(v)
end

local function write(r, text)
    local s, at = r[state], current(r)
    if not at then return false end
    if s.type == vtString then
        local bytes = s.wide and memory.utf16(text) or text
        -- An end, where there's room for it
        if #text < s.size then bytes = bytes .. (s.wide and "\0\0" or "\0") end
        return memory.write(at, bytes)
    end
    if s.type == vtByteArray then
        local i = 0
        for byte in text:gmatch("%S+") do
            -- A wildcard leaves its byte
            if byte:find("^%x%x?$") then memory.write(at + i, string.char(tonumber(byte, 16))) end
            i = i + 1
        end
        return true
    end
    local v = parsed(r, text)
    if s.type == vtBinary then
        local count = (s.first_bit + s.size + 7) // 8
        local bytes = memory.bytes(at, count)
        if not bytes then return false end
        local mask, now = (1 << s.size) - 1, 0
        for i = count, 1, -1 do now = now << 8 | bytes:byte(i) end
        now = now & ~(mask << s.first_bit) | (v & mask) << s.first_bit
        local out = {}
        for i = 1, count do out[i] = string.char(now >> (i - 1) * 8 & 0xFF) end
        return memory.write(at, table.concat(out))
    end
    local n, custom = number_of(s)
    if custom and not n then return memory.write(at, string.char(custom.write(v, at))) end
    n = n or error("it has no value to set", 0)
    if n[4] then return memory.write(at, n[2]:pack(v)) end
    return memory.write(at, n[2]:pack(n[1] == 8 and v or v & (1 << n[1] * 8) - 1))
end

--------------------------------------------------------------------------------------------------
-- On and off

--- Holding values, while any are.
local frozen = {}
local is_freezing = false

local function hold_all()
    is_freezing = true
    while next(frozen) do
        for r, held in pairs(frozen) do
            local now = r.Value
            local a, b = tonumber(now), tonumber(held)
            if a and b and (r.AllowIncrease and a > b or r.AllowDecrease and a < b) then
                frozen[r] = now
            elseif now ~= held and now ~= "??" then
                pcall(write, r, held)
            end
        end
        tasks:delay(100)
    end
    is_freezing = false
end

--- The tweak's id, found by its path as the file could be called anything.
local function tweak_of(r)
    local s = r[state]
    if s.id_of_tweak or not s.tweak then return s.id_of_tweak end
    local ending = "/" .. s.tweak
    for _, t in ipairs(wraith:tweaks():list()) do
        if t.id:sub(-#ending) == ending then
            s.id_of_tweak = t.id
            break
        end
    end
    return s.id_of_tweak
end

local function is_on(r)
    local id = tweak_of(r)
    if id then return wraith:tweaks():isOn(id) end
    return frozen[r] ~= nil or r[state].on == true
end

--- What the table asks to hear of, for a record that isn't a tweak. False if it's refused.
local function heard(r, on, before)
    if before and onMemRecPreExecute then onMemRecPreExecute(r, on) end
    local f = on and r.OnActivate or not on and r.OnDeactivate
    local answer = f and f(r, before, not on)
    if not before and onMemRecPostExecute then onMemRecPostExecute(r, on, true) end
    return not (before and f and answer == false)
end

local function wait_for(id)
    while true do
        local now
        for _, t in ipairs(wraith:tweaks():list()) do
            if t.id == id then now = t.state end
        end
        if now ~= "starting" and now ~= "stopping" then return end
        tasks:delay(10)
    end
end

local function set_on(r, on)
    on = on and true or false
    if is_on(r) == on then return end
    local s, id = r[state], tweak_of(r)
    if id and s.is_once then
        if not on or not heard(r, true, true) then return end
        wraith:tweaks():run(id)
        heard(r, true, false)
        return
    end
    if id then
        wraith:tweaks():setOn(id, on)
        if not starting[coroutine.running()] then wait_for(id) end
        return
    end
    if s.type == vtAutoAssembler then
        if not s.script then
            if on then wraith:log():write("warn", ('"%s" couldn\'t be converted, so it can\'t be turned on'):format(s.description)) end
            return
        end
        if not heard(r, on, true) then return end
        local ok, why = pcall(on and assembler.on or assembler.off, r, on and s.script or s.running, r)
        if not ok then wraith:log():write("err", ("%s: %s"):format(s.description, tostring(why))) end
        s.on = on and ok
        s.running = s.on and s.script or nil
        heard(r, on, false)
        return
    end
    if not heard(r, on, true) then return end
    if s.address == "" then
        s.on = on
        local options = s.options
        if on and options:find("moActivateChildrenAsWell") or not on and options:find("moDeactivateChildrenAsWell") then
            for _, child in ipairs(s.children) do set_on(child, on) end
        end
    elseif on then
        frozen[r] = r.Value
        if not is_freezing then tasks:spawn(hold_all) end
    else
        frozen[r] = nil
        s.allowincrease, s.allowdecrease = false, false
    end
    heard(r, on, false)
end

--- Hears each tweak go on and off, once the table asks for it.
local function listen(r)
    local s, id = r[state], tweak_of(r)
    if s.heard or s.is_once or not id or not (onMemRecPreExecute or onMemRecPostExecute or r.OnActivate or r.OnDeactivate) then return end
    -- One that's on already is started at once, which is no news
    local was_on = is_on(r)
    s.heard = wraith:tweaks():attach(id, {
        start = function()
            if not was_on then
                heard(r, true, true)
                heard(r, true, false)
            end
            was_on = false
        end,
        stop = function()
            heard(r, false, true)
            heard(r, false, false)
        end,
    })
end

function M.listen()
    for _, r in ipairs(all()) do listen(r) end
end

--------------------------------------------------------------------------------------------------
-- What a record has

--- A property that's `s[key]`.
local function plain(name, kind, key, after)
    Record:property(name, kind, {
        get = function(o) return o[state][key] end,
        set = function(o, v)
            o[state][key] = v
            changed(o)
            if after then after(o) end
        end,
    })
end

local types = {
    [vtByte] = "vtByte",
    [vtWord] = "vtWord",
    [vtDword] = "vtDword",
    [vtQword] = "vtQword",
    [vtSingle] = "vtSingle",
    [vtDouble] = "vtDouble",
    [vtString] = "vtString",
    [vtUnicodeString] = "vtUnicodeString",
    [vtByteArray] = "vtByteArray",
    [vtBinary] = "vtBinary",
    [vtAutoAssembler] = "vtAutoAssembler",
    [vtPointer] = "vtPointer",
    [vtCustom] = "vtCustom",
    [vtGrouped] = "vtGrouped",
}

function define.kinds.recordtype(v)
    if type(v) == "string" then v = _G[v] end
    if not types[v] then error("a type like vtDword", 0) end
    return v
end

plain("Description", "text", "description")
plain("ShowAsHex", "bool", "hex")
plain("ShowAsSigned", "bool", "signed")
plain("Options", "text", "options")
plain("CustomTypeName", "text", "custom")
Record:property("Script", "text", {
    get = function(o)
        local s = o[state]
        if not s.script and s.tweak then
            wraith:log():write("warn", ('"%s" was converted without its text, so its Script is empty. Importing the table again has it'):format(s.description))
        end
        return s.script or ""
    end,
    set = function(o, v) o[state].script, o[state].is_changed = v, true end,
})
plain("IsGroupHeader", "bool", "is_header")
plain("Type", "recordtype", "type", function(o)
    if o.Type ~= vtUnicodeString then return end
    o[state].type, o[state].wide = vtString, true
end)
Record:property("VarType", "recordtype", { get = function(o) return types[o.Type] end, set = function(o, v) o.Type = v end })
Record:property("ID", "int", {
    get = function(o) return o[state].id end,
    set = function(o, v)
        by_id[o[state].id] = nil
        o[state].id = v
        by_id[v] = o
    end,
})
Record:property("Color", "int", { default = 0 })
Record:property("Collapsed", "bool", { default = false })
Record:property("Selected", "bool", { default = false })
Record:property("DontSave", "bool", { default = false })
Record:property("Async", "bool", { default = false })
Record:property("AsyncProcessing", "bool", { get = function() return false end })
Record:property("AllowIncrease", "bool", { default = false })
Record:property("AllowDecrease", "bool", { default = false })
Record:property("OnActivate", "call", { changed = listen })
Record:property("OnDeactivate", "call", { changed = listen })
Record:property("OnDestroy", "call")
Record:property("IsAddressGroupHeader", "bool", { get = function(o) return o.IsGroupHeader and o[state].address ~= "" end, set = function() end })
Record:property("Active", "bool", { get = is_on, set = set_on })
Record:property("Index", "int", {
    get = function(o)
        for i, r in ipairs(all()) do
            if r == o then return i - 1 end
        end
    end,
})

Record:property("Address", "any", {
    get = function(o) return o[state].address end,
    set = function(o, v)
        o[state].address = type(v) == "number" and ("%X"):format(v) or tostring(v)
        changed(o)
    end,
})
-- Offsets given with it make it a pointer
Record:method("setAddress", "any address, any? offsets", function(o, v, offsets)
    o.Address = v
    if not offsets then return end
    o.OffsetCount = #offsets
    for i, offset in ipairs(offsets) do o.Offset[i - 1] = offset end
end)
Record:property("AddressString", "text", { get = function(o) return current(o) and ("%08X"):format(current(o)) or "??" end })
Record:property("CurrentAddress", "int", { get = function(o) return current(o) or 0 end })
Record:property("OffsetCount", "int", {
    get = function(o) return #o[state].offsets end,
    set = function(o, count)
        local offsets = o[state].offsets
        for i = #offsets + 1, count do offsets[i] = "0" end
        for i = #offsets, count + 1, -1 do offsets[i] = nil end
        changed(o)
    end,
})
local function set_offset(o, i, v)
    if i >= #o[state].offsets then o.OffsetCount = i + 1 end
    o[state].offsets[i + 1] = type(v) == "number" and (v < 0 and "-%X" or "%X"):format(math.abs(v)) or tostring(v)
    changed(o)
end
Record:property("OffsetText", "any", { indexed = true, get = function(o, i) return o[state].offsets[i + 1] end, set = set_offset })
Record:property("Offset", "any", {
    indexed = true,
    get = function(o, i)
        local text = o[state].offsets[i + 1]
        if not text then return nil end
        local sign, digits = define.trim(text):match("^([+-]?)(%x+)$")
        return digits and tonumber(sign .. digits, 16) or addresses.find(text)
    end,
    set = set_offset,
})

Record:property("Value", "text", {
    get = read,
    set = function(o, text)
        -- One of its choices, by what it's called
        for value, called in M.choices(o) do
            if called == text then text = value end
        end
        write(o, text)
        if frozen[o] then frozen[o] = text end
    end,
})
Record:property("NumericalValue", "number", { get = number, set = function(o, v) o.Value = math.type(v) == "float" and v % 1 == 0 and ("%d"):format(v) or tostring(v) end })
Record:property("IsReadable", "bool", { get = function(o) return read(o) ~= "??" end })

--- What a type's own settings are, as `r.String.Size`.
local function part(name, members)
    local c = class("MemoryRecord" .. name)
    for member, by in pairs(members) do
        c:property(member, by[1], {
            get = function(o) return o[state].of[state][by[2]] end,
            set = function(o, v)
                o[state].of[state][by[2]] = v
                changed(o[state].of)
            end,
        })
    end
    Record:property(name, "any", { get = function(o) return new(c, { of = o }) end })
end
part("String", { Size = { "int", "size" }, Unicode = { "bool", "wide" }, Codepage = { "bool", "codepage" } })
part("Binary", { Size = { "int", "size" }, Startbit = { "int", "first_bit" } })
part("Aob", { Size = { "int", "size" } })

--------------------------------------------------------------------------------------------------
-- Hotkeys

Record:property("HotkeyCount", "int", { get = function(o) return #o[state].hotkeys end })
Record:property("Hotkey", "any", { indexed = true, get = function(o, i) return o[state].hotkeys[i + 1] end })
Record:method("getHotkeyByID", "int id", function(o, id)
    for _, h in ipairs(o[state].hotkeys) do
        if h.ID == id then return h end
    end
end)
Record:method("createHotkey", "any keys, int action, text? value, text? description", function(o, list, action, value, description)
    local numbers = {}
    for i, key in ipairs(list) do numbers[i] = define.kinds.int(key) end
    return hotkeys.add(o, { keys = numbers, action = action, value = value, description = description })
end)

--------------------------------------------------------------------------------------------------
-- Choices

--- The lines it picks from: its own, or another's.
local function lines(r)
    local s = r[state]
    if s.link and s.link ~= "" then
        for _, other in ipairs(all()) do
            if other ~= r and other[state].description == s.link then return lines(other) end
        end
    end
    s.lines = s.lines or strings.list()
    return s.lines
end

--- Each value it picks from, and what that's called.
function M.choices(r)
    local all_lines, i = lines(r)[state].lines, 0
    return function()
        i = i + 1
        while all_lines[i] and not all_lines[i]:find(":") do i = i + 1 end
        if all_lines[i] then return all_lines[i]:match("^%s*([^:]-)%s*:"), all_lines[i]:match(":%s*(.-)%s*$") end
    end
end

Record:property("DropDownList", "any", {
    get = lines,
    set = function(o, v)
        local own = strings.list()
        if type(v) == "string" then own.Text = v else own.assign(v) end
        o[state].lines = own
    end,
})
Record:property("DropDownLinked", "bool", { default = false })
Record:property("DropDownLinkedMemrec", "text", {
    get = function(o) return o[state].link or "" end,
    set = function(o, v) o[state].link = v end,
})
Record:property("DropDownReadOnly", "bool", { default = false })
Record:property("DropDownDescriptionOnly", "bool", { default = false })
Record:property("DisplayAsDropDownListItem", "bool", { default = false })
Record:property("DropDownCount", "int", { get = function(o) return lines(o).Count end })
for name, which in pairs({ DropDownValue = 1, DropDownDescription = 2 }) do
    Record:property(name, "text", {
        indexed = true,
        get = function(o, i)
            for value, called in M.choices(o) do
                if i == 0 then return which == 1 and value or called end
                i = i - 1
            end
        end,
    })
end

--------------------------------------------------------------------------------------------------
-- What's in what

Record:property("Count", "int", { get = function(o) return #o[state].children end })
Record:property("Child", "any", { indexed = true, get = function(o, i) return o[state].children[i + 1] end })
Record:property("Parent", "any", { get = function(o) return o[state].parent end, set = function(o, v) o.appendToEntry(v) end })
Record.at = function(o, i) return o[state].children[i + 1] end

local function take_out(r)
    local from = r[state].parent and r[state].parent[state].children or top
    for i, x in ipairs(from) do
        if x == r then
            table.remove(from, i)
            break
        end
    end
    r[state].parent = nil
    flat = nil
end

Record:method("appendToEntry", "any into", function(o, into)
    local up = into
    while up do
        if up == o then error("a record can't be in itself", 0) end
        up = up[state].parent
    end
    take_out(o)
    o[state].parent = into
    table.insert(into and into[state].children or top, o)
    flat = nil
    changed(o)
end)

local function forget(r)
    frozen[r] = nil
    by_id[r[state].id] = nil
    if r[state].heard then r[state].heard:drop() end
    for _, child in ipairs(r[state].children) do
        child[state].destroyed = true
        forget(child)
    end
    if r.OnDestroy then r.OnDestroy(r) end
end

Record.on_destroy = function(r)
    take_out(r)
    forget(r)
    changed(r)
end
Record:method("delete", "", function(o) o.destroy() end)
Record:method("disableWithoutExecute", "", function(o) o.Active = false end)
Record:method("isActive", "", is_on)
Record:method("isSelected", "", function() return false end)
Record:method("freeze", "int? direction", function(o, direction)
    o.Active = true
    o.AllowIncrease, o.AllowDecrease = direction == 1, direction == 2
end)
Record:method("unfreeze", "", function(o) o.Active = false end)
Record:method("reinterpret", "", function() end)
Record:method("beginEdit", "", function() end)
Record:method("endEdit", "", function() end)

--- A record from `given`, in `parent`.
local function make(given, parent)
    local s = given
    s.description = s.description or ""
    s.address = s.address or ""
    s.type = s.type or (s.address == "" and vtGrouped or vtDword)
    s.offsets, s.options, s.custom = s.offsets or {}, s.options or "", s.custom or ""
    s.size, s.first_bit = s.size or 0, s.first_bit or 0
    s.children, s.parent = {}, parent
    local pressed = s.hotkeys or {}
    s.hotkeys = {}
    if s.choices then
        s.lines = strings.list()
        s.lines.Text = s.choices
    end
    while not s.id do
        if not by_id[next_id] then s.id = next_id end
        next_id = next_id + 1
    end
    local r = new(Record, s)
    by_id[s.id] = r
    table.insert(parent and parent[state].children or top, r)
    flat = nil
    for _, h in ipairs(pressed) do hotkeys.add(r, h) end
    return r
end

--- Adds the table's records, as the importer wrote them.
function M.add(records, parent)
    for _, given in ipairs(records) do
        local children = given
        given = {}
        for k, v in pairs(children) do
            if type(k) == "string" then given[k] = v end
        end
        M.add(children, make(given, parent))
    end
end

--------------------------------------------------------------------------------------------------
-- The list

local List = class("AddressList", define.classes.object)

local function described(_, text)
    for _, r in ipairs(all()) do
        if r[state].description == text then return r end
    end
end

List:property("Count", "int", { get = function() return #all() end })
List:property("MemoryRecord", "any", { indexed = true, get = function(_, i) return all()[i + 1] end })
List:property("LoadedTableVersion", "int", { default = 0 })
List:property("SelCount", "int", { get = function() return 0 end })
List:property("SelectedRecord", "any")

-- For what Cheat Engine's own window asks, which there's none of
for _, name in ipairs({ "OnDescriptionChange", "OnAddressChange", "OnTypeChange", "OnValueChange", "OnAutoAssemblerEdit" }) do List:property(name, "call") end
List:property("Control", "any", { indexed = true, get = function() return define.nothing end })
List:method("getSelectedRecords", "", function() return {} end)
List:method("getMemoryRecordByDescription", "text description", described)
List:method("getMemoryRecordByID", "int id", function(_, id) return by_id[id] end)
List:method("getMemoryRecordsWithDescription", "text description", function(_, text)
    local out = {}
    for _, r in ipairs(all()) do
        if r[state].description == text then out[#out + 1] = r end
    end
    return out
end)
List:method("createMemoryRecord", "", function()
    local r = make({ is_made = true, type = vtByte })
    changed(r)
    return r
end)
List:method("disableAllWithoutExecute", "", function()
    for _, r in ipairs(all()) do r.Active = false end
end)
List:method("rebuildDescriptionCache", "", function() end)
List.at = function(_, i) return all()[i + 1] end
List.named = described

AddressList = new(List)
def("getAddressList", "", function() return AddressList end)
def("getTableEntry", "text description", function(text) return described(nil, text) end)
def("createTableEntry", "", function() return AddressList.createMemoryRecord() end)

--------------------------------------------------------------------------------------------------
-- For `tables.lua`

--- Runs `f(...)` as code its tweak or file is waiting for.
function M.start(f, ...)
    local on = coroutine.running()
    local before = starting[on]
    starting[on] = true
    local results = table.pack(pcall(f, ...))
    starting[on] = before
    if not results[1] then error(results[2], 0) end
    return table.unpack(results, 2, results.n)
end

function M.open(name)
    label = name .. " (from its Lua)"
    clear_shown()
    for _, r in ipairs(all()) do
        if r[state].is_made then changed(r) end
    end
end

function M.close()
    frozen = {}
    for _, r in ipairs(all()) do
        if r[state].heard then r[state].heard:drop() end
        hotkeys.close(r)
    end
    if label then clear_shown() end
    label = nil
end

function M.with_id(id) return by_id[id] end

--- The script Lua gave the record with this id in place of its own, or nil.
function M.changed_script(id)
    local r = by_id[id]
    return r and r[state].is_changed and r[state].script or nil
end

return M
