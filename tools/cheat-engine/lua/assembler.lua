--- Auto Assembler scripts run as text: memory, scans and names first, then code where it goes, then writing it.
--- Imported scripts are mostly `.wrs` instead, as `table/` converts them.

local define = require("./define")
local addresses = require("./addresses")
local files = require("./files")
local memory = require("./memory")
local scans = require("./scans")
local def = define.def

local M = {}
local code, tasks = wraith:code(), wraith:tasks()

--- Commands the table made, by name in lower case: `f(arguments, checking)`, which can give lines in its place.
local commands = {}
def("registerAutoAssemblerCommand", "text name, call f", function(name, f) commands[name:lower()] = f end)
def("unregisterAutoAssemblerCommand", "text name", function(name) commands[name:lower()] = nil end)

--- What each script turned on by its table left, till it's turned off.
local shared = {}

local function wrong(format, ...) error(format:format(...), 0) end

--------------------------------------------------------------------------------------------------
-- The script's text

--- What's in a section, with what's before both, for games of this one's size. All of it if it has none.
local function section(text, enabling)
    local out, now, is_other = {}, nil, false
    local other = string.packsize("T") == 8 and "32-BIT]" or "64-BIT]"
    for line in (text .. "\n"):gmatch("([^\n]*)\r?\n") do
        local name = define.trim(line):upper()
        if name == "[ENABLE]" or name == "[DISABLE]" then
            now, is_other = name == "[ENABLE]", false
        elseif name:find("^%[/?[36][24]%-BIT%]$") then
            if name:sub(-7) == other then is_other = name:sub(2, 2) ~= "/" end
        elseif not is_other and (now == nil or now == enabling) then
            out[#out + 1] = line
        end
    end
    return table.concat(out, "\n")
end

--- Runs its Lua, which can give lines in its place.
local function run_lua(text, checking, record)
    local f, why = load("local syntaxcheck, memrec = ...\n" .. text, "=script", "t", _G)
    if not f then wrong("%s", why) end
    local given = f(checking, record)
    return type(given) == "string" and given or ""
end

--- `{$lua}` to `{$asm}`, with whatever case.
local function with_lua(text, checking, record)
    local out, from = {}, 1
    local lower = text:lower()
    while true do
        local start, after = lower:find("{$lua}", from, true)
        if not start then break end
        local stop, past = lower:find("{$asm}", after, true)
        out[#out + 1] = text:sub(from, start - 1)
        out[#out + 1] = run_lua(text:sub(after + 1, (stop or #text + 1) - 1), checking, record)
        from = (past or #text) + 1
    end
    out[#out + 1] = text:sub(from)
    return table.concat(out)
end

--- With files it includes, and what the table's own commands give.
local function expanded(text, checking, depth)
    if depth > 16 then wrong("its commands go on for ever") end
    return (text:gsub("[^\n]+", function(line)
        local name, inner = line:match("^%s*([%w_]+)%s*%((.*)%)%s*;?%s*$")
        name = name and name:lower()
        local given
        if name == "include" then
            local data, why = files.read(define.trim(inner):gsub('^"(.*)"$', "%1"))
            given = data or wrong("%s", why)
        elseif name and commands[name] then
            local why
            given, why = commands[name](inner, checking)
            if given == nil and why then wrong("%s: %s", name, why) end
            given = type(given) == "string" and given or ""
        end
        return given and expanded(given, checking, depth + 1)
    end))
end

local function statements(text)
    local out = {}
    addresses.native:script(text, function(kind, words, args)
        local copy = {}
        for i, a in ipairs(args) do copy[i] = a end
        out[#out + 1] = { kind = kind, text = words, args = copy }
    end)
    return out
end

--- Puts what each `define` says in place of its name, but in quotes.
local function with_defines(all)
    local values = {}
    for _, s in ipairs(all) do
        if s.kind == "call" and s.text == "define" then values[s.args[1]:lower()] = table.concat(s.args, ",", 2) end
    end
    if not next(values) then return end
    local function put(text)
        for _ = 1, 4 do
            local changed = false
            text = (text .. '""'):gsub('([^"]*)(".-")', function(plain, quoted)
                return plain:gsub("[%w_@$.?]+", function(word)
                    local value = values[word:lower()]
                    changed = changed or value ~= nil and value ~= word
                    return value
                end) .. quoted
            end)
            text = text:sub(1, -3)
            if not changed then break end
        end
        return text
    end
    for _, s in ipairs(all) do
        if s.kind == "place" or s.kind == "code" then
            s.text = put(s.text)
        elseif s.kind == "call" and s.text ~= "define" then
            for i, a in ipairs(s.args) do s.args[i] = put(a) end
        end
    end
end

--------------------------------------------------------------------------------------------------
-- Names and addresses

local Script = {}
Script.__index = Script

--- The script's names over the table's.
function Script:symbols(text)
    local out = {}
    for name, at in pairs(self.names) do out[#out + 1] = { name = name, location = ("0x%X"):format(at) } end
    for _, s in ipairs(self.outer) do out[#out + 1] = s end
    return out
end

function Script:address(text)
    text = text:gsub('^%s*"(.*)"%s*$', "%1")
    local own = self.names[text:lower()]
    if own then return own end
    local location
    addresses.native:location(text, self:symbols(), function(found) location = found end)
    local ok, at = pcall(function() return wraith:addresses():find(location, {}) end)
    return ok and at or addresses.find(text) or wrong("there's no %s", text)
end

local function number(text, usual)
    if not text or text == "" then return usual end
    local decimal = text:match("^#(%d+)$")
    return decimal and tonumber(decimal) or tonumber((text:gsub("^[$]", ""):gsub("^0[xX]", "")), 16) or wrong("%s isn't a number", text)
end

local function unquoted(text) return (define.trim(text):gsub('^"(.*)"$', "%1")) end

--- Each name in `args`, which can also be split by spaces.
local function each(args, f)
    for _, a in ipairs(args) do
        for name in a:gmatch("%S+") do f(name) end
    end
end

--------------------------------------------------------------------------------------------------
-- Commands

local before, after = {}, {}

--- Given an address by `reserve`.
function before.alloc(s, name, size, near)
    local bytes = math.max(number(size, 0x1000), 1)
    local one = { name = name, address = s.fake, size = bytes, near = near, prefered = 0 }
    s.fake = s.fake + bytes
    s.names[name:lower()], s.allocs[name:lower()] = one.address, one
    s.wanted[#s.wanted + 1] = one
end
before.kalloc, before.sharedalloc = before.alloc, before.alloc

--- One for every script, which stays.
local global = {}
function before.globalalloc(s, name, size, near)
    local key = name:lower()
    if not global[key] then
        if s.checking then return before.alloc(s, name, size, near) end
        global[key] = code:alloc(math.max(number(size, 0x1000), 1), near and s:address(near) or s.base)
        registerSymbol(name, global[key])
    end
    s.names[key] = global[key]
end

local function found(s, name, at)
    if s.checking then at = at or s.fake end
    s.names[name:lower()] = at or wrong("%s's bytes aren't in the game", name)
end
function before.aobscan(s, name, ...) found(s, name, not s.checking and scans.first(table.concat({ ... }, " "))) end
before.aobscanex = before.aobscan
function before.aobscanmodule(s, name, module, ...)
    if s.checking then return found(s, name) end
    local ok, m = pcall(function() return wraith:memory():module(unquoted(module):gsub("^%$process$", wraith:memory():main().name)) end)
    if not ok or not m then wrong("%s isn't loaded", module) end
    found(s, name, scans.first(table.concat({ ... }, " "), m.base, m.base + m.size))
end
function before.aobscanregion(s, name, from, to, ...)
    found(s, name, not s.checking and scans.first(table.concat({ ... }, " "), s:address(from), s:address(to)))
end
function before.loadlibrary(s, path)
    if not s.checking and not injectDLL(unquoted(path)) then wrong("%s can't be loaded", path) end
end
function before.assert(s, at, ...)
    if s.checking then return end
    local where, i = s:address(at), 0
    for want in table.concat({ ... }, " "):gsub("%s", ""):gmatch("..") do
        local got = memory.bytes(where + i, 1)
        i = i + 1
        if not got then wrong("%s can't be read", at) end
        local digits = ("%02X"):format(got:byte())
        for n = 1, 2 do
            local digit = want:sub(n, n):upper()
            if digit:find("%x") and digit ~= digits:sub(n, n) then wrong("the bytes at %s aren't what it expects", at) end
        end
    end
end

function after.registersymbol(s, ...)
    each({ ... }, function(name)
        registerSymbol(name, s:address(name))
        s.registered[#s.registered + 1] = name
    end)
end
after.registerlabel = after.registersymbol
function after.unregistersymbol(_, ...) each({ ... }, unregisterSymbol) end
function after.fullaccess(s, at, size) fullAccess(s:address(at), number(size, 0x1000)) end
function after.createthread(s, at)
    local target = s:address(at)
    tasks:spawn(function() executeCodeEx(0, nil, target) end)
end
function after.createthreadandwait(s, at) executeCodeEx(0, nil, s:address(at)) end
--- All of a script's go as it's turned off.
function after.dealloc() end

function before.findmonomethod(s, name, method)
    found(s, name, not s.checking and addresses.find((unquoted(method):gsub("^:", ""))))
end

local known = { usemono = true, define = true, label = true, readmem = true, reassemble = true, loadbinary = true, luacall = true }

--------------------------------------------------------------------------------------------------
-- Code

--- `@@` is a name of its own each time, and `@f` and `@b` are the next and the last.
local function with_anonymous(all)
    local count = 0
    for _, s in ipairs(all) do
        if s.kind == "place" and s.text == "@@" then
            count = count + 1
            s.text = "anonymous_" .. count
        elseif s.kind == "code" then
            s.text = s.text:gsub("@([fFbB])%f[^%w_]", function(way) return "anonymous_" .. (way:lower() == "f" and count + 1 or count) end)
        end
    end
end

--- Whether a place is a label in what's being written, not somewhere else.
local function is_label(s, text, has_block)
    local key = text:lower()
    if s.labels[key] then return true end
    return has_block and key:find("^[%a_][%w_]*$") ~= nil and not s.names[key] and not s.outer_names[key] and not key:find("^%x+$")
end

--- The code by where it goes: `{ at, lines }`.
local function blocks(s, all)
    local out, now = {}, nil
    for _, one in ipairs(all) do
        if one.kind == "place" then
            if is_label(s, one.text, now ~= nil) then
                if not now then wrong("%s is before anywhere to put it", one.text) end
                s.labels[one.text:lower()] = true
                now.lines[#now.lines + 1] = { label = one.text:lower() }
            else
                now = { at = one.text, lines = {} }
                out[#out + 1] = now
            end
        elseif one.kind == "code" or one.kind == "call" and (one.text == "readmem" or one.text == "reassemble" or one.text == "loadbinary") then
            if one.text == "loadbinary" then
                out[#out + 1] = { at = one.args[1], lines = { one } }
            elseif now then
                now.lines[#now.lines + 1] = one
            elseif not one.text:lower():find("^nop") then
                wrong("%s doesn't say where it goes", one.text)
            end
        end
    end
    return out
end

--- With where C# methods are, and what's at pointers in pointers, as numbers.
function Script:solved(text)
    local function method(name)
        local at = not name:find("^%a%a:") and addresses.find(name)
        return at and ("0%X"):format(at)
    end
    if text:find(":", 1, true) then
        text = text:gsub('"([^"]*:[^"]*)"', method):gsub("[%a_][%w_.<>`]*::?[%a_][%w_.<>`:]*", method)
    end
    return (text:gsub("%b[]", function(whole)
        local inner = whole:sub(2, -2)
        if not inner:find("[", 1, true) then return nil end
        return "[" .. inner:gsub("%b[]", function(pointer)
            return ("0%X"):format((self.checking or self.sizing) and self.fake or self:address(pointer))
        end) .. "]"
    end))
end

--- Memory of the script's that `at` is in.
local function alloc_at(s, at)
    for _, one in pairs(s.allocs) do
        if at >= one.address and at < one.address + one.size then return one end
    end
end

local made_kinds = { memory = true, code = true, cave = true }

--- Whether a script or plugin made the memory at `at`, rather than the game.
local function is_made(at)
    for _, claim in ipairs(wraith:claims():at(at, 1)) do
        if made_kinds[claim.kind] then return true end
    end
    return false
end

--- A jump from the game's code to the script's takes 5 or 6 bytes, however near or far it goes.
local function game_jump(s, asm, made, at)
    local word = asm:match("^%s*(%a+)")
    local op = made:byte()
    if #made == 2 and (op == 0xEB or op >> 4 == 7) and not alloc_at(s, at) then
        local to = at + 2 + ("<i1"):unpack(made, 2)
        if not alloc_at(s, to) then return made end
        local long = op == 0xEB and "\xE9" or string.char(0x0F, op + 0x10)
        return long .. ("<i4"):pack(to - at - #long - 4)
    end
    if not word or #made < 14 or not (word:lower() == "call" or word:lower():find("^j")) or alloc_at(s, at) then return made end
    local to = ("<I8"):unpack(made, #made - 7)
    if not s.reserved then return made end
    local ok, relay = pcall(s.reserved.relay, s.reserved, at, to)
    if ok then return code:assemble(("%s 0x%X"):format(word, relay), at) end
    -- Memory far from any module has no room near it for one, nor code of the game's to fit in
    return is_made(at) and made or error(relay, 0)
end

--- What a line that isn't a label is at `at`.
local function bytes_of(s, line, at)
    if line.fixed then return line.fixed end
    if line.kind == "call" then
        if line.text == "loadbinary" then
            local data, why = files.read(unquoted(line.args[2]))
            line.fixed = data or wrong("%s", why)
            return line.fixed
        end
        local from = s:address(line.args[1])
        if line.text == "readmem" then
            local size = number(line.args[2])
            if s.sizing and alloc_at(s, from) then return ("\0"):rep(size) end
            line.fixed = memory.bytes(from, size) or wrong("%s can't be read", line.args[1])
            return line.fixed
        end
        line.asm = line.asm or code:disassemble(from, 1, "live")[1].text
        return code:assemble(line.asm, at)
    end
    local by, with = line.text:match("^[aA][lL][iI][gG][nN]%s+(%S+)%s*(%S*)")
    if by then
        by = number(by)
        return string.char(number(with, 0) & 0xFF):rep(-at % by)
    end
    local symbols, out, text = s:symbols(), nil, s:solved(line.text)
    if addresses.native:data(text, symbols, function(bytes) out = bytes end) then return out end
    addresses.native:instruction(text, symbols, function(asm) out = asm end)
    local ok, made = pcall(code.assemble, code, out, at)
    if ok then ok, made = pcall(game_jump, s, out, made, at) end
    if not ok then wrong("%s: %s", line.text, type(made) == "table" and made.message or tostring(made)) end
    return made
end

--- Gives each block its address and bytes. A jump's size depends on where its label is, so it's done till none move.
local function lay_out(s, all)
    for round = 1, 12 do
        local moved = false
        local function name(label, at)
            moved = moved or s.names[label] ~= at
            s.names[label] = at
        end
        if round == 1 then
            for label in pairs(s.labels) do s.names[label] = s.names[label] or s.start end
        end
        for _, b in ipairs(all) do
            b.address = s:address(b.at)
            local at, out = b.address, {}
            for _, line in ipairs(b.lines) do
                if line.label then
                    name(line.label, at)
                else
                    local bytes = bytes_of(s, line, at)
                    out[#out + 1] = bytes
                    at = at + #bytes
                end
            end
            b.bytes = table.concat(out)
        end
        if not moved then return end
    end
    wrong("its labels don't settle")
end

--- Every script's that's on, as nothing else holds one whose table was let go.
local reserved = {}

--- Frees its memory and jumps, and drops its claims.
local function let_go(one)
    if not one then return end
    reserved[one] = nil
    one:drop()
end

--- Lays it out and claims all it writes to in the game, with its allocations.
local function reserve(s, all)
    s.sizing = true
    lay_out(s, all)
    s.sizing = false
    for _ = 1, 4 do
        local places, buffers, sizes = {}, {}, {}
        for _, b in ipairs(all) do
            if #b.bytes > 0 and not alloc_at(s, b.address) then
                places[#places + 1] = { address = b.address, size = #b.bytes }
                sizes[b] = #b.bytes
            end
        end
        for i, one in ipairs(s.wanted) do buffers[i] = { size = one.size, near = one.near and s:address(one.near) or s.base } end
        s.reserved = code:reserve(places, buffers)
        reserved[s.reserved] = true
        for i, at in ipairs(s.reserved:buffers()) do
            s.wanted[i].address = at
            s.names[s.wanted[i].name:lower()] = at
        end
        s.start = s.wanted[1] and s.wanted[1].address or s.start
        for label in pairs(s.labels) do s.names[label] = nil end
        lay_out(s, all)
        local fits = true
        for b, size in pairs(sizes) do fits = fits and #b.bytes <= size end
        if fits then return end
        let_go(s.reserved)
        s.reserved = nil
    end
    wrong("its code's size doesn't settle")
end

--- Writes the script's memory, then the game's code, as that leads to the rest.
local function write(s, all)
    for _, in_game in ipairs({ false, true }) do
        for _, b in ipairs(all) do
            if (alloc_at(s, b.address) == nil) == in_game then
                if in_game then s.was[#s.was + 1] = { b.address, memory.bytes(b.address, #b.bytes) or "" } end
                if not memory.write(b.address, b.bytes) then wrong("%s can't be written", b.at) end
            end
        end
    end
end

--------------------------------------------------------------------------------------------------
-- Running one

--- Runs a section of `text`. `left` is what turning it on gave. Gives what's needed to turn it off.
local function run(text, enabling, checking, left, record)
    text = expanded(with_lua(section(text, enabling), checking, record), checking, 0)
    local all = statements(text)
    with_defines(all)
    with_anonymous(all)
    local main = wraith:memory():main()
    local base = main.base
    local s = setmetatable({
        checking = checking,
        names = {},
        labels = {},
        allocs = left and left.allocs or {},
        registered = {},
        outer = addresses.resolved(text),
        outer_names = {},
        wanted = {},
        was = {},
        fake = base + main.size + 0x10000,
        base = base,
        start = base,
    }, Script)
    for _, x in ipairs(s.outer) do s.outer_names[x.name:lower()] = true end
    for key, one in pairs(s.allocs) do s.names[key] = one.address end
    local ok, why = pcall(function()
        for _, one in ipairs(all) do
            if one.kind == "call" then
                if one.text == "label" or one.text == "registerlabel" then
                    each(one.args, function(name) s.labels[name:lower()] = true end)
                elseif before[one.text] then
                    before[one.text](s, table.unpack(one.args))
                elseif not after[one.text] and not known[one.text] then
                    wrong("%s isn't supported", one.text)
                end
            end
        end
        local _, first = next(s.allocs)
        s.start = first and first.address or base
        local placed = blocks(s, all)
        if checking then return lay_out(s, placed) end
        if enabling or #s.wanted > 0 then reserve(s, placed) else lay_out(s, placed) end
        write(s, placed)
        for _, one in ipairs(all) do
            if one.kind == "call" and after[one.text] then
                after[one.text](s, table.unpack(one.args))
            elseif one.kind == "lua" then
                run_lua(one.text, false, record)
            end
        end
    end)
    if not ok then
        -- The game mustn't go to memory that's let go
        for i = #s.was, 1, -1 do memory.write(table.unpack(s.was[i])) end
        let_go(s.reserved)
        error(why, 0)
    end
    if not enabling then
        -- The game can still be in it for a moment
        tasks:spawn(function()
            tasks:delay(1000)
            let_go(s.reserved)
            let_go(left and left.reserved)
        end)
    end
    return { allocs = s.allocs, registeredsymbols = s.registered, reserved = s.reserved }
end

local function said(why) return type(why) == "table" and (why.message or why.name) or tostring(why) end

--- Gives whether it worked, then what turns it off again, or why not. `left` is that, and turns it off.
def("autoAssemble", "text script", function(text, _, left)
    if type(_) == "table" then left = _ end
    local ok, made = pcall(run, text, left == nil, false, left)
    if ok then return true, made end
    return false, said(made)
end)

def("autoAssembleCheck", "text script, bool? enable", function(text, enabling)
    local ok, why = pcall(run, text, enabling ~= false, true)
    if ok then return true end
    return false, said(why)
end)

--- Runs a script with no sections, and gives what it left.
function M.run(text) return run(text, true, false) end

--- Turns an imported script on, by its record's id. Raises if it can't.
function M.on(id, text, record) shared[id] = run(text, true, false, nil, record) end

--- Turns it off as it says to.
function M.off(id, text, record)
    local left = shared[id]
    shared[id] = nil
    run(text, false, false, left or { allocs = {} }, record)
end

return M
