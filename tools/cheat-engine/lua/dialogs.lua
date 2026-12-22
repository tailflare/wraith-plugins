--- Dialogs that pick a file, a folder or a colour, or find text. Each waits for the player.

local define = require("./define")
local controls = require("./controls")
local graphics = require("./graphics")
local messages = require("./messages")
local strings = require("./strings")
local def, class, state = define.def, define.class, define.state

--- `Text files|*.txt;*.log|All files|*.*`, as the kinds Wraith shows, the one at `first` before the rest.
local function kinds(text, first)
    local out = {}
    local parts = { text:split("|") }
    for i = 1, #parts - 1, 2 do
        local extensions = {}
        for one in parts[i + 1]:gmatch("[^;]+") do
            local extension = define.trim(one):match("^%*%.([^*?]+)$")
            -- Anything else is matched by any file
            if not extension then extensions = {} break end
            extensions[#extensions + 1] = extension
        end
        out[#out + 1] = { name = parts[i]:gsub("%s*%(.*%)$", ""), extensions = extensions }
    end
    if first > 1 and out[first] then table.insert(out, 1, table.remove(out, first)) end
    return out
end

--- Asks for a path. False if it's cancelled.
local function browse(o, what)
    local folder, name = o.InitialDir, o.FileName
    if folder ~= "" and not name:find("^%a:") then name = folder:gsub("[\\/]+$", "") .. "\\" .. name end
    local shown = what ~= "folder" and kinds(o.Filter, o.FilterIndex) or {}
    if what == "save" and #shown == 0 and o.DefaultExt ~= "" then shown = { { name = "", extensions = { (o.DefaultExt:gsub("^%.", "")) } } } end
    local picked = wraith:files():pickPath({ what = what, title = o.Title, kinds = shown, start = name, tag = "cheat-engine" })
    if not picked then return false end
    o.FileName = picked
    return true
end

local CommonDialog = class("CommonDialog", controls.Component)
CommonDialog:property("Title", "text", { default = "" })
CommonDialog:property("OnShow", "call")
CommonDialog:property("OnClose", "call")
CommonDialog:method("execute", "", function() return false end)

local FileDialog = class("FileDialog", CommonDialog)
FileDialog:property("FileName", "text", { default = "" })
FileDialog:property("Filter", "text", { default = "" })
FileDialog:property("FilterIndex", "int", { default = 1 })
FileDialog:property("DefaultExt", "text", { default = "" })
FileDialog:property("InitialDir", "text", { default = "" })
FileDialog:property("Options", "any", { default = "[]" })
FileDialog:property("Files", "any", { get = function(o) return strings.list({ o.FileName ~= "" and o.FileName or nil }) end })

for name, what in pairs({ OpenDialog = "open", SaveDialog = "save", SelectDirectoryDialog = "folder" }) do
    local c = class(name, FileDialog)
    c:method("execute", "", function(o) return browse(o, what) end)
    controls.creates(name, c)
end

local ColorDialog = class("ColorDialog", CommonDialog)
ColorDialog:property("Color", "int", { default = clBlack })
ColorDialog:method("execute", "", function(o)
    local color = o.Color & 0xFFFFFF
    local picked = messages.ask(o.Title ~= "" and o.Title or "Pick a colour", { width = 420, height = 330 }, function(ui, answer)
        ui:canvas(40, function(d, size) d:rect({ x = 0, y = 0 }, size, graphics.rgba(color), 0, 0) end)
        for i, part in ipairs({ "Red", "Green", "Blue" }) do
            local by = (i - 1) * 8
            ui:slider(part, color >> by & 0xFF, { min = 0, max = 255, step = 1 }, function(to) color = color & ~(0xFF << by) | math.floor(to) << by end)
        end
        local row = ui:row()
        row:gap()
        row:with({ tone = "main" }):button("OK", function() answer(color) end)
        row:button("Cancel", function() answer(nil) end)
    end)
    if picked then o.Color = picked end
    return picked ~= nil
end)
controls.creates("ColorDialog", ColorDialog)

--- Stays up, and calls `OnFind` each time.
local FindDialog = class("FindDialog", CommonDialog)
FindDialog:property("FindText", "text", { default = "" })
FindDialog:property("OnFind", "call")
FindDialog:property("Options", "any", { default = "[]" })
for _, name in ipairs({ "Left", "Top", "Width", "Height" }) do FindDialog:property(name, "int", { default = 0 }) end
FindDialog:method("execute", "", function(o)
    wraith:tasks():spawn(function()
        messages.ask(o.Title ~= "" and o.Title or "Find", { width = 420, height = 170 }, function(ui, answer)
            local function find() controls.fire(o, "OnFind", o) end
            ui:with({ on = true }):field("Text", o.FindText, function(to) o.FindText = to end, find, nil)
            local row = ui:row()
            row:gap()
            row:with({ tone = "main" }):button("Find next", find)
            row:button("Close", function() answer(true) end)
        end)
    end)
    return true
end)
controls.creates("FindDialog", FindDialog)
