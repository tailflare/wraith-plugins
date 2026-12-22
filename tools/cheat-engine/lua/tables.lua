--- What an imported file calls, as the importer writes it: `cheatTable.open`, `on`, `off`, `assemble`, `disassemble`
--- and `close`.

local addresses = require("./addresses")
local assembler = require("./assembler")
local designs = require("./designs")
local messages = require("./messages")
local process = require("./process")
local debugger = require("./debugger")
local records = require("./records")
local streams = require("./streams")

cheatTable = {}

--- Adds the table's records and symbols, then runs its Lua. `table` has `name`, and any of `records`, `symbols`, `files`, `forms` and `run`.
function cheatTable.open(table)
    messages.title = table.name
    if table.symbols then addresses.has(table.symbols) end
    if table.records then records.add(table.records) end
    records.open(table.name)
    if table.files then streams.has(table.files) end
    for _, path in ipairs(table.forms or {}) do designs.make(wraith:files():read("plugin", path)) end
    if table.run then records.start(table.run) end
    -- Its game is open already
    records.start(process.open)
    records.listen()
end

--- What's on of each record whose script Lua changed.
local changed = {}

--- The records whose script didn't go on.
local failed = {}

--- Runs a script's Lua as its tweak goes on, given its record's id, or 0.
function cheatTable.on(id, run)
    local r, text = records.with_id(id), records.changed_script(id)
    failed[id] = true
    if text then
        records.start(assembler.on, r, text, r)
        changed[id] = text
    else
        records.start(run, r)
    end
    failed[id] = nil
    records.listen()
end

--- The same as it goes off. One that didn't go on has nothing to undo.
function cheatTable.off(id, run)
    local r, text = records.with_id(id), changed[id]
    changed[id] = nil
    local skip = failed[id] and id ~= 0
    failed[id] = nil
    if skip then return end
    if text then return records.start(assembler.off, r, text, r) end
    records.start(run, r)
end

local texts = {}

--- Turns on a script that's run from its text, known as `key`. Raises if it can't.
function cheatTable.assemble(key, text, record)
    texts[key] = text
    assembler.on(key, text, record)
end

--- Turns it off as its text says to.
function cheatTable.disassemble(key, record)
    if texts[key] then assembler.off(key, texts[key], record) end
end

function cheatTable.close()
    unpause()
    debugger.close()
    records.close()
end
