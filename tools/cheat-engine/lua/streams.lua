--- Bytes read and written in order, and a table's own files.

local define = require("./define")
local files = require("./files")
local memory = require("./memory")
local def, class, new, state = define.def, define.class, define.new, define.state

local M = {}

--------------------------------------------------------------------------------------------------
-- Streams

local Stream = class("Stream", define.classes.object)

--- Frees the copy `Memory` gave.
local function forget(o)
    if o[state].copy then wraith:code():free(o[state].copy) end
    o[state].copy = nil
end

local function put(o, text)
    local s = o[state]
    s.text = s.text:sub(1, s.position) .. ("\0"):rep(s.position - #s.text) .. text .. s.text:sub(s.position + #text + 1)
    s.position = s.position + #text
    forget(o)
end

--- Up to `count` bytes.
local function take(o, count)
    local s = o[state]
    local text = s.text:sub(s.position + 1, s.position + count)
    s.position = s.position + #text
    return text
end

--- The `count` bytes a value needs, or an error.
local function take_all(o, count)
    local text = take(o, count)
    if #text < count then error("the stream has no more to read", 0) end
    return text
end

Stream:property("Size", "int", {
    get = function(o) return #o[state].text end,
    set = function(o, size)
        local s = o[state]
        s.text = s.text:sub(1, size) .. ("\0"):rep(size - #s.text)
        s.position = math.min(s.position, size)
        forget(o)
    end,
})
Stream:property("Position", "int", {
    get = function(o) return o[state].position end,
    set = function(o, at) o[state].position = math.max(at, 0) end,
})
Stream:property("Memory", "int", {
    get = function(o)
        local s = o[state]
        if #s.text == 0 then return 0 end
        if not s.copy then
            s.copy = wraith:code():alloc(#s.text, 0)
            memory.write(s.copy, s.text)
        end
        return s.copy
    end,
})
Stream:property("DataString", "text", {
    get = function(o) return o[state].text end,
    set = function(o, text)
        o[state].text, o[state].position = text, 0
        forget(o)
    end,
})
Stream:method("clear", "", function(o) o.Size = 0 end)
Stream:method("copyFrom", "any from, int count", function(o, from, count)
    -- 0 is all of it, from its start
    if count == 0 then
        from.Position = 0
        count = from.Size
    end
    local text = take(from, count)
    put(o, text)
    return #text
end)
Stream:method("read", "int count", function(o, count) return { take(o, count):byte(1, -1) } end)
Stream:method("write", "any bytes, int? count", function(o, bytes, count)
    local text = {}
    for i = 1, count or #bytes do text[i] = string.char((bytes[i] or 0) & 0xFF) end
    put(o, table.concat(text))
    return #text
end)

local values = { Byte = "<I1", Word = "<I2", Dword = "<I4", Qword = "<i8", Float = "<f", Double = "<d" }
for name, format in pairs(values) do
    local size, is_float = format:packsize(), name == "Float" or name == "Double"
    Stream:method("read" .. name, "", function(o) return (format:unpack(take_all(o, size))) end)
    Stream:method("write" .. name, is_float and "number value" or "int value", function(o, v)
        put(o, format:pack(is_float and v or size < 8 and v & ((1 << size * 8) - 1) or v))
    end)
end
Stream:method("readString", "int count", function(o, count) return (take(o, count):gsub("%z.*$", "")) end)
Stream:method("writeString", "text text, bool? ended", function(o, text, ended) put(o, ended and text .. "\0" or text) end)
Stream:method("readAnsiString", "", function(o) return take_all(o, o.readDword()) end)
Stream:method("writeAnsiString", "text text", function(o, text)
    o.writeDword(#text)
    put(o, text)
end)

local function load_from(o, path)
    local data, why = files.read(path)
    if not data then return false, why end
    o.DataString = data
    return true
end
local function save_to(o, path)
    local ok, why = files.write(path, o[state].text)
    return ok ~= nil, why
end
Stream:method("loadFromFileNoError", "text path", load_from)
Stream:method("saveToFileNoError", "text path", save_to)
Stream:method("loadFromFile", "text path", function(o, path)
    local ok, why = load_from(o, path)
    if not ok then error(why, 0) end
end)
Stream:method("saveToFile", "text path", function(o, path)
    local ok, why = save_to(o, path)
    if not ok then error(why, 0) end
end)
Stream.on_destroy = function(o)
    forget(o)
    if o[state].path then files.write(o[state].path, o[state].text) end
end

local function stream(text, path) return new(Stream, { text = text or "", position = 0, path = path }) end

def("createMemoryStream", "", function() return stream() end)
def("createStringStream", "text? text", stream)

--- Written as it's destroyed, if it can write.
def("createFileStream", "text path, int mode", function(path, mode)
    if mode & fmCreate == fmCreate then return stream("", path) end
    local data, why = files.read(path)
    if not data then error(why, 0) end
    return stream(data, mode & 3 ~= fmOpenRead and path or nil)
end)

--------------------------------------------------------------------------------------------------
-- The table's files, and any its Lua makes

local made = {}

local TableFile = class("TableFile", define.classes.object)
TableFile:property("Stream", "any", {
    get = function(o)
        local s = o[state]
        s.stream = s.stream or stream(wraith:files():read("plugin", s.path))
        return s.stream
    end,
})
TableFile:property("DoNotSave", "bool", { default = false })
TableFile:method("getData", "", function(o) return o.Stream end)
TableFile:method("saveToFile", "text path", function(o, path) o.Stream.saveToFile(path) end)
TableFile:method("delete", "", function(o)
    for i, f in ipairs(made) do
        if f == o then table.remove(made, i) end
    end
end)

--- Adds the ones it was saved with: where each is among the plugin's, by name. Each is read as it's asked for.
function M.has(saved)
    for name, path in pairs(saved) do made[#made + 1] = new(TableFile, { name = name, path = path }) end
end

def("createTableFile", "text name, text? path", function(name, path)
    local data = stream()
    if path then data.loadFromFile(path) end
    local file = new(TableFile, { name = name, stream = data })
    made[#made + 1] = file
    return file
end)

def("findTableFile", "text name", function(name)
    for _, f in ipairs(made) do
        if f.Name:lower() == name:lower() then return f end
    end
end)

--- Text that's one of the table's files is named after it in errors.
local load_text = load
function load(text, name, ...)
    if name == nil and type(text) == "string" then
        for _, f in ipairs(made) do
            local s = f[state].stream
            if s and s[state].text == text then name = "@" .. f.Name end
        end
    end
    return load_text(text, name, ...)
end
loadstring = load

--------------------------------------------------------------------------------------------------
-- Sound

--- Plays a WAV from a stream or a table's file.
def("playSound", "any from, bool? wait", function(from, wait)
    if define.is(from, TableFile) then from = from.Stream end
    local sound = wraith:audio():play(from[state].text, 1)
    while wait and sound:isPlaying() do wraith:tasks():delay(20) end
end)

return M
