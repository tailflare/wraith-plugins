--- Lists of lines, and what Cheat Engine adds to text.

local define = require("./define")
local def, class, new, state = define.def, define.class, define.new, define.state

local M = {}

local Strings = class("Strings", define.classes.object)
M.Strings = Strings
define.classes.stringlist = Strings

--- A list of `lines`, which it then owns.
--- `touched` is called as they change.
function M.list(lines, touched)
    return new(Strings, { lines = lines or {}, data = {}, touched = touched })
end

local function changed(o)
    if o[state].touched then o[state].touched() end
end

local function lines_in(text)
    local out = {}
    for line in text:gsub("\r\n", "\n"):gsub("([^\n])$", "%1\n"):gmatch("([^\n]*)\n") do out[#out + 1] = line end
    return out
end

--- Where `i`, counted from 0, is.
local function at(o, i)
    if not o[state].lines[i + 1] then error(("there's no line %s of %d"):format(i, #o[state].lines), 0) end
    return i + 1
end

local function key(o, text)
    return o[state].casesensitive and text or text:lower()
end

local function index_of(o, text)
    for i, line in ipairs(o[state].lines) do
        if key(o, line) == key(o, text) then return i - 1 end
    end
    return -1
end

local function insert(o, i, text, data)
    table.insert(o[state].lines, i + 1, text)
    table.insert(o[state].data, i + 1, data or 0)
    changed(o)
    return i
end

local function add(o, text, data)
    local lines = o[state].lines
    if not o[state].sorted then return insert(o, #lines, text, data) end
    if o.Duplicates == dupIgnore and index_of(o, text) >= 0 then return index_of(o, text) end
    local i = 0
    while lines[i + 1] and key(o, lines[i + 1]) <= key(o, text) do i = i + 1 end
    return insert(o, i, text, data)
end

local function delete(o, i)
    table.remove(o[state].lines, at(o, i))
    table.remove(o[state].data, i + 1)
    changed(o)
end

local function replace(o, lines, data)
    o[state].lines, o[state].data = {}, {}
    for i, line in ipairs(lines) do add(o, line, data and data[i]) end
    changed(o)
end

Strings:property("Count", "int", { get = function(o) return #o[state].lines end })
Strings:property("String", "text", {
    indexed = true,
    get = function(o, i) return o[state].lines[at(o, i)] end,
    set = function(o, i, v)
        o[state].lines[at(o, i)] = v
        changed(o)
    end,
})
Strings:property("Data", "any", {
    indexed = true,
    get = function(o, i) return o[state].data[at(o, i)] end,
    set = function(o, i, v) o[state].data[at(o, i)] = v end,
})
Strings:property("Text", "text", {
    get = function(o)
        local lines = o[state].lines
        return #lines == 0 and "" or table.concat(lines, o.LineBreak) .. o.LineBreak
    end,
    set = function(o, v) replace(o, lines_in(v)) end,
})
Strings:property("LineBreak", "text", { default = "\r\n" })
Strings:property("CaseSensitive", "bool", { default = false })
Strings:property("Duplicates", "any", { default = dupAccept })
Strings:property("Sorted", "bool", { default = false, changed = function(o) replace(o, o[state].lines, o[state].data) end })
Strings:method("clear", "", function(o) replace(o, {}) end)
Strings:method("add", "text line, any? data", add)
Strings:method("addText", "text text", function(o, text)
    for _, line in ipairs(lines_in(text)) do add(o, line) end
end)
Strings:method("insert", "int index, text line", insert)
Strings:method("delete", "int index", delete)
Strings:method("remove", "text line", function(o, text)
    local i = index_of(o, text)
    if i >= 0 then delete(o, i) end
end)
Strings:method("indexOf", "text line", index_of)
Strings:method("assign", "any from", function(o, from) replace(o, from[state].lines, from[state].data) end)
Strings:method("beginUpdate", "", function() end)
Strings:method("endUpdate", "", function() end)
function Strings.at(o, i) return o.String[i] end
function Strings.set_at(o, i, v) o.String[i] = v end

local function create() return M.list() end
def("createStringlist", "", create)
def("createStringList", "", create)

--------------------------------------------------------------------------------------------------
-- Text

function string.split(text, by)
    by = by or ","
    local out, first = {}, 1
    while by ~= "" do
        local i, j = text:find(by, first, true)
        if not i then break end
        out[#out + 1] = text:sub(first, i - 1)
        first = j + 1
    end
    out[#out + 1] = text:sub(first)
    return table.unpack(out)
end

function string.trim(text) return define.trim(text) end
function string.startsWith(text, start) return text:sub(1, #start) == start end
function string.endsWith(text, ending) return ending == "" or text:sub(-#ending) == ending end
def("unpack", "", table.unpack)

def("extractFileName", "text path", function(path) return path:match("[^\\/]*$") end)
def("extractFileExt", "text path", function(path) return path:match("%.[^.\\/]*$") or "" end)
def("extractFilePath", "text path", function(path) return path:match("^.*[\\/]") or "" end)
def("extractFileNameWithoutExt", "text path", function(path) return (path:match("[^\\/]*$"):gsub("%.[^.]*$", "")) end)

-- Text is UTF-8 here
def("ansiToUtf8", "text text", function(text) return text end)
def("utf8ToAnsi", "text text", function(text) return text end)
def("UTF8ToAnsi", "text text", function(text) return text end)
def("translate", "text text", function(text) return text end)
def("translateID", "any id, text? text", function(_, text) return text end)

return M
