--- What a table says and asks. One that asks waits for the player's answer.

local define = require("./define")
local strings = require("./strings")
local def, state = define.def, define.state

local M = {}

--- The table's name, from `tables.lua`.
M.title = "Cheat Engine table"

--- A toast, and the log.
function M.say(text)
    wraith:log():write("info", text)
    wraith:toasts():push({ title = M.title, text = text, seconds = math.min(4 + #text / 20, 20) })
end

def("showMessage", "any text", function(text) M.say(tostring(text)) end)
-- As older tables spell it
def("ShowMessage", "any text", function(text) M.say(tostring(text)) end)
def("outputDebugString", "any text", function(text) wraith:log():write("debug", tostring(text)) end)
def("printf", "text format", function(format, ...) print(format:format(...)) end)

--- How many are open, as each has a key of its own.
local open = 0

--- Shows a window `build(ui, answer)` fills, and waits. Gives what `answer` is given, or nil if it's closed.
function M.ask(title, size, build)
    local given
    local function answer(...) given = table.pack(...) end
    open = open + 1
    local options = { key = "question" .. open, title = title, size = size, open = true, tile = false }
    local panel <close> = wraith:panels():add(options, function(ui) build(ui, answer) end)
    panel:setOpen(true)
    if not wraith:bar():isOpen() then wraith:bar():toggle() end
    while not given and panel:isOpen() do wraith:tasks():delay(50) end
    open = open - 1
    if given then return table.unpack(given, 1, given.n) end
end

local buttons = {
    [mbYes] = { "Yes", mrYes },
    [mbNo] = { "No", mrNo },
    [mbOK] = { "OK", mrOK },
    [mbCancel] = { "Cancel", mrCancel },
    [mbAbort] = { "Abort", mrAbort },
    [mbRetry] = { "Retry", mrRetry },
    [mbIgnore] = { "Ignore", mrIgnore },
    [mbAll] = { "All", mrAll },
    [mbNoToAll] = { "No to all", mrNoToAll },
    [mbYesToAll] = { "Yes to all", mrYesToAll },
    [mbClose] = { "Close", mrCancel },
}

--- Takes `text`, or `text, kind, buttons...`, or a title before those.
def("messageDialog", "text text", function(text, ...)
    local rest = { ... }
    local title = M.title
    if type(rest[1]) == "string" then title, text = text, table.remove(rest, 1) end
    local shown = {}
    for i = 2, #rest do shown[#shown + 1] = buttons[rest[i]] end
    -- Nothing to decide
    if #shown < 2 then
        M.say(text)
        return shown[1] and shown[1][2] or mrOK
    end
    return M.ask(title, { width = 460, height = 260 }, function(ui, answer)
        ui:scroll(130):text(text)
        local row = ui:row()
        for _, b in ipairs(shown) do row:button(b[1], function() answer(b[2]) end) end
    end) or mrCancel
end)

def("inputQuery", "text title, text label, text? start", function(title, label, start)
    local text = start or ""
    return M.ask(title, { width = 420, height = 190 }, function(ui, answer)
        ui:text(label)
        ui:field("", text, function(to) text = to end, answer, nil)
        local row = ui:row()
        row:button("OK", function() answer(text) end)
        row:button("Cancel", function() answer(nil) end)
    end)
end)

--- Which was picked, from 0, and its text. -1 for one typed, or none.
def("showSelectionList", "text title, text label, any list, bool? typed", function(title, label, list, typed)
    local lines = define.is(list, strings.Strings) and list[state].lines or list
    local text = ""
    local i, picked = M.ask(title, { width = 420, height = 420 }, function(ui, answer)
        ui:text(label)
        local rows = ui:scroll(typed and 230 or 290)
        for n, line in ipairs(lines) do
            rows:button(tostring(line), function() answer(n - 1, tostring(line)) end)
        end
        if typed then
            ui:field("Other", text, function(to) text = to end, function(to) answer(-1, to) end, nil)
        end
        ui:button("Cancel", function() answer(-1, "") end)
    end)
    return i or -1, picked or ""
end)

return M
