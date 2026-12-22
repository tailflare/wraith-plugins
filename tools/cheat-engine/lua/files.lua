--- Files, `io` and `os`. A path that isn't whole is in the plugin's data folder.

local define = require("./define")
local addresses = require("./addresses")
local memory = require("./memory")
local strings = require("./strings")
local def, state = define.def, define.state

local M = {}
local files, tasks = wraith:files(), wraith:tasks()

--- What `files[name]` gives for `path`, or nil and why, and Windows' number for that.
local function try(name, path, ...)
    local ok, v = pcall(files[name], files, "data", path, ...)
    if ok then return v == nil and true or v end
    local why = type(v) == "table" and (v.message or v.name) or tostring(v)
    local missing = pcall(files.info, files, "data", path) == false
    return nil, ("%s: %s"):format(path, missing and "No such file or directory" or why), missing and 2 or 13
end

--- A file's data, or nil and why.
function M.read(path) return try("read", path) end

--- Writes all of a file. Nil and why if it can't.
function M.write(path, data) return try("write", path, data) end

local function info(path)
    local ok, v = pcall(files.info, files, "data", path)
    return ok and v or nil
end

--------------------------------------------------------------------------------------------------
-- Open files

local File = {}
File.__index = File
File.__name = "FILE*"
File.__tostring = function(f) return f.closed and "file (closed)" or ("file (%s)"):format(f.path) end

local function check(f)
    if f.closed then error("attempt to use a closed file", 3) end
end

--- Reads one thing `how` asks for: `n`, `l`, `L`, `a` or a count.
local function read_one(f, how)
    if type(how) == "string" then how = how:gsub("^%*", ""):sub(1, 1) end
    local rest = #f.data - f.at + 1
    if how == "a" then
        local text = f.data:sub(f.at)
        f.at = #f.data + 1
        return text
    end
    if rest <= 0 then return nil end
    if how == "l" or how == "L" then
        local last = f.data:find("\n", f.at, true)
        local line = f.data:sub(f.at, last or #f.data)
        f.at = f.at + #line
        if how == "l" then line = line:gsub("\r?\n$", "") end
        return line
    end
    if how == "n" then
        local text = f.data:match("^%s*([^%s,;]+)", f.at)
        local n = text and tonumber(text)
        if n then f.at = f.data:find(text, f.at, true) + #text end
        return n
    end
    local count = define.kinds.int(how)
    local text = f.data:sub(f.at, f.at + count - 1)
    f.at = f.at + #text
    return text
end

function File:read(...)
    check(self)
    local wanted = select("#", ...) == 0 and { "l" } or { ... }
    local out = {}
    for i, how in ipairs(wanted) do
        out[i] = read_one(self, how)
        if out[i] == nil then return table.unpack(out, 1, i) end
    end
    return table.unpack(out)
end

function File:lines(...)
    check(self)
    local wanted = table.pack(...)
    return function()
        if self.closed then return nil end
        local got = table.pack(self:read(table.unpack(wanted, 1, wanted.n)))
        if got[1] == nil and self.closes then self:close() end
        return table.unpack(got, 1, got.n)
    end
end

function File:flush()
    check(self)
    if not self.changed then return self end
    self.changed = false
    local ok, why, code = M.write(self.path, self.data)
    if not ok then return nil, why, code end
    return self
end

function File:write(...)
    check(self)
    if not self.writes then return nil, self.path .. ": Bad file descriptor", 9 end
    local text = {}
    for i, v in ipairs({ ... }) do text[i] = tostring(v) end
    local added = table.concat(text)
    local at = self.appends and #self.data + 1 or self.at
    self.data = self.data:sub(1, at - 1) .. ("\0"):rep(at - 1 - #self.data) .. added .. self.data:sub(at + #added)
    self.at = at + #added
    -- One that's never closed is written too
    if not self.changed then
        self.changed = true
        tasks:spawn(function()
            tasks:delay(500)
            if not self.closed then self:flush() end
        end)
    end
    return self
end

function File:seek(from, by)
    check(self)
    local start = from == "set" and 0 or from == "end" and #self.data or self.at - 1
    local to = start + (by or 0)
    if to < 0 then return nil, "Invalid argument", 22 end
    self.at = to + 1
    return to
end

function File:setvbuf() return true end

function File:close()
    check(self)
    local ok, why, code = self:flush()
    self.closed = true
    if not ok then return nil, why, code end
    return true
end

local function open(path, mode)
    mode = (mode or "r"):gsub("b", "")
    if not mode:find("^[rwa]%+?$") then error("invalid mode", 3) end
    local kind = mode:sub(1, 1)
    local f = { path = path, data = "", at = 1, writes = mode ~= "r", appends = kind == "a" }
    if kind == "w" then
        local ok, why, code = M.write(path, "")
        if not ok then return nil, why, code end
    else
        local data, why, code = M.read(path)
        if not data and (kind == "r" or code ~= 2) then return nil, why, code end
        f.data = data or ""
    end
    return setmetatable(f, File)
end

io = {}

function io.open(path, mode) return open(tostring(path), mode) end

function io.lines(path, ...)
    local f, why = open(tostring(path))
    if not f then error(why, 2) end
    f.closes = true
    return f:lines(...)
end

function io.type(v)
    if getmetatable(v) ~= File then return nil end
    return v.closed and "closed file" or "file"
end

--- Goes to the log, as there's no console.
local output = {}
function output:write(...)
    local text = {}
    for i, v in ipairs({ ... }) do text[i] = tostring(v) end
    local line = table.concat(text):gsub("\r?\n$", "")
    if line ~= "" then wraith:log():write("info", line) end
    return self
end
function output:flush() return self end
function output:close() return true end
io.stdout, io.stderr = output, output

local input
function io.output(to)
    if type(to) == "string" then to = assert(open(to, "w")) end
    if to then output = to end
    return output
end
function io.input(from)
    if type(from) == "string" then from = assert(open(from)) end
    if from then input = from end
    return input
end
function io.write(...) return output:write(...) end
function io.read(...) return input and input:read(...) or nil end
function io.close(f) return (f or output):close() end

--------------------------------------------------------------------------------------------------
-- Paths

--- The plugin's data folder, which stands for Cheat Engine's own.
local function data_folder() return (files:fullPath("data", "x"):gsub("/", "\\"):sub(1, -2)) end

--- Where the player's own folders are, from where Wraith's is.
local function folders()
    local user, name = data_folder():match("^(%a:\\Users\\([^\\]+))\\")
    if not user then return {} end
    local drive = user:sub(1, 2)
    return {
        USERPROFILE = user, USERNAME = name, HOMEDRIVE = drive, HOMEPATH = user:sub(3), SYSTEMDRIVE = drive,
        LOCALAPPDATA = user .. "\\AppData\\Local", APPDATA = user .. "\\AppData\\Roaming",
        TEMP = user .. "\\AppData\\Local\\Temp", TMP = user .. "\\AppData\\Local\\Temp",
        SYSTEMROOT = drive .. "\\Windows", WINDIR = drive .. "\\Windows", OS = "Windows_NT",
    }
end

os = {}
function os.getenv(name) return folders()[tostring(name):upper()] end

def("getCheatEngineDir", "", data_folder)
def("getAutorunPath", "", function() return data_folder() .. "autorun\\" end)
def("getAutoRunPath", "", function() return data_folder() .. "autorun\\" end)
def("getTempFolder", "", function() return (folders().TEMP or data_folder() .. "temp") .. "\\" end)

--------------------------------------------------------------------------------------------------
-- Changing files

--- Also how tables ask whether a folder is there, by renaming it to itself.
function os.rename(from, to)
    if from == to then
        if info(from) then return true end
        return nil, from .. ": No such file or directory", 2
    end
    return try("move", from, "data", to)
end

function os.remove(path) return try("remove", path) end

local temporary = 0
function os.tmpname()
    temporary = temporary + 1
    return ("%swraith-%x-%d"):format(getTempFolder(), math.floor(wraith:time():real() * 1000), temporary)
end

--- Makes folders and opens web pages. It runs no programs.
function os.execute(command)
    if command == nil then return false end
    local rest = command:match("^%s*[mM][kK]?[dD][iI]?[rR]?%s+(.+)$")
    if rest then
        local made = true
        for path in rest:gsub("%s+%d?>.*$", ""):gsub('"([^"]*)"', function(p) return p:gsub(" ", "\1") end):gmatch("%S+") do
            made = try("makeFolder", (path:gsub("\1", " "))) and made
        end
        return made or nil, "exit", made and 0 or 1
    end
    local page = command:match('^%s*start%s.-(https?://[^%s"]+)')
    if page then
        shellExecute(page)
        return true, "exit", 0
    end
    wraith:log():write("warn", "Wraith runs no programs, so this did nothing: " .. command)
    return nil, "exit", 1
end

def("fileExists", "text path", function(path)
    local i = info(path)
    return i ~= nil and not i.isFolder
end)
def("deleteFile", "text path", function(path) return try("remove", path) ~= nil end)

--- `*.lua` as a Lua pattern. Several are split by `;`.
local function masks(text)
    local out = {}
    for mask in (text and text ~= "" and text or "*"):gmatch("[^;]+") do
        local pattern = (mask == "*.*" and "*" or mask):lower():gsub("[%^%$%(%)%%%.%[%]%+%-]", "%%%0"):gsub("%*", ".*"):gsub("%?", ".")
        out[#out + 1] = "^" .. pattern .. "$"
    end
    return out
end

--- Adds the paths in `folder` that `takes` is true for to `out`.
local function walk(folder, deep, takes, out)
    local all = try("list", folder)
    local base = folder:gsub("[\\/]+$", "") .. "\\"
    for _, f in ipairs(type(all) == "table" and all or {}) do
        if takes(f) then out[#out + 1] = base .. f.name end
        if deep and f.isFolder then walk(base .. f.name, deep, takes, out) end
    end
    return out
end

def("getFileList", "text path, text? mask, bool? deep", function(path, mask, deep)
    local wanted = masks(mask)
    return walk(path, deep, function(f)
        if f.isFolder then return false end
        for _, pattern in ipairs(wanted) do
            if f.name:lower():find(pattern) then return true end
        end
        return false
    end, {})
end)

def("getDirectoryList", "text path, bool? deep", function(path, deep)
    return walk(path, deep, function(f) return f.isFolder end, {})
end)

def("getFileVersion", "text path", function(path)
    local v = try("version", path)
    if not v then return nil end
    local parts = {}
    for n in v.version:gmatch("%d+") do parts[#parts + 1] = math.tointeger(tonumber(n)) end
    local major, minor, release, build = parts[1] or 0, parts[2] or 0, parts[3] or 0, parts[4] or 0
    return major << 48 | minor << 32 | release << 16 | build, { major = major, minor = minor, release = release, build = build }
end)

--------------------------------------------------------------------------------------------------
-- Checksums

local function md5(data)
    local hash
    addresses.native:md5(data, function(found) hash = found end)
    return hash
end

def("stringToMD5String", "text text", md5)
def("md5memory", "place? address, int size", function(at, size)
    local text = at and memory.bytes(at, size)
    return text and md5(text)
end)
def("md5file", "text path", function(path)
    local data = M.read(path)
    return data and md5(data)
end)

--------------------------------------------------------------------------------------------------
-- Memory to and from files

def("writeRegionToFile", "text path, address from, int size", function(path, from, size)
    local text = memory.bytes(from, size)
    return text and M.write(path, text) and size or 0
end)

def("readRegionFromFile", "text path, address to", function(path, to)
    local data = M.read(path)
    return data ~= nil and memory.write(to, data)
end)

--------------------------------------------------------------------------------------------------
-- Lua from text and files

function loadfile(path, ...)
    local data, why = M.read(path)
    if not data then return nil, "cannot open " .. why end
    return load(data, "@" .. path, ...)
end

function dofile(path) return assert(loadfile(path))() end

def("loadLuaScriptsFromPath", "text path", function(path)
    for _, file in ipairs(getFileList(path, "*.lua")) do dofile(file) end
end)

--------------------------------------------------------------------------------------------------
-- Lists of lines

strings.Strings:method("loadFromFile", "text path, bool? quiet", function(o, path, quiet)
    local data, why = M.read(path)
    if data then
        o.Text = data:gsub("^\xEF\xBB\xBF", "")
        return true
    end
    if quiet then return false end
    error(why, 0)
end)
strings.Strings:method("saveToFile", "text path", function(o, path)
    local ok, why = M.write(path, o.Text)
    if not ok then error(why, 0) end
    return true
end)

--------------------------------------------------------------------------------------------------
-- Options, saved by name

--- Reads and writes a file of `name=value` lines, for `getSettings` and table options.
function M.saved(path)
    local values
    local function all()
        if values then return values end
        values = {}
        local data = M.read(path)
        for name, v in (data or ""):gmatch("([^\r\n=]+)=([^\r\n]*)") do
            values[name] = v:gsub("\\(.)", { n = "\n", r = "\r", ["\\"] = "\\" })
        end
        return values
    end
    local S = {}
    function S.get(name) return all()[name] end
    function S.set(name, v)
        all()[name] = v ~= nil and tostring(v) or nil
        local lines = {}
        for k, x in pairs(values) do lines[#lines + 1] = k .. "=" .. x:gsub("[\\\n\r]", { ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r" }) end
        table.sort(lines)
        M.write(path, table.concat(lines, "\n") .. "\n")
    end
    return S
end

return M
