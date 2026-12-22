--- Forms, each a panel of Wraith's over the game, sized by its contents.

local define = require("./define")
local controls = require("./controls")
local files = require("./files")
local graphics = require("./graphics")
local menus = require("./menus")
require("./widgets")
require("./lists")
require("./dialogs")
local def, class, state = define.def, define.class, define.state
local fire, touch = controls.fire, controls.touch
local tasks = wraith:tasks()

local Form = class("Form", controls.CustomControl)

--- How high the menu along a panel's top is.
local menu_h = 35

local function high(o) return o.Height + (o.Menu and menu_h or 0) end

--- Tells its panel how big it is, and where if it was put somewhere.
local function shape(o)
    local s = o[state]
    if not s.panel then return end
    -- Frames till then still have the old size
    s.sizing = 30
    if s.is_placed then
        s.panel:setRect({ x = o.Left, y = o.Top, width = o.Width, height = high(o) })
    else
        s.panel:setSize({ width = o.Width, height = high(o) })
    end
    touch(o)
end

--- The player sized it, as `size` says in a frame.
local function sized(o, size)
    local s = o[state]
    local width, height = math.floor(size.x + 0.5), math.floor(size.y + 0.5)
    local same = width == o.Width and height == o.Height
    if s.sizing then
        s.sizing = not same and s.sizing > 0 and s.sizing - 1 or nil
        return
    end
    if same then return end
    s.width, s.height = width, height
    tasks:spawn(function()
        touch(o)
        fire(o, "OnResize", o)
    end)
end

local function build(o, ui)
    local s = o[state]
    if s.destroyed then return end
    if o.Menu then menus.bar(ui, o.Menu, o) end
    if o.PopupMenu then menus.popup(ui, o.PopupMenu, o) end
    controls.arrange(o, o.Width, o.Height)
    if o.OnPaint then
        o.Canvas.clear()
        fire(o, "OnPaint", o)
    end
    local paints = {}
    -- Behind the rest, in all of it
    ui:canvas(0, function(d, size)
        sized(o, size)
        local color = graphics.rgba(o.Color)
        if color then d:rect({ x = 0, y = 0 }, size, color, 0, 0) end
        if s.canvas then graphics.replay(s.canvas, d) end
        controls.paint(d, paints)
    end)
    controls.build(o, ui, 0, 0, paints)
end

local function call_each(list, o)
    for _, f in ipairs(list or {}) do define.guarded(o, f, o) end
end

local function hide(o)
    o[state].visible = false
    if o[state].panel then o[state].panel:setOpen(false) end
end

--- Closes it as its handler says: hidden, unless that has another way.
local function close(o)
    local s = o[state]
    local how = fire(o, "OnClose", o)
    if how == caNone then
        if s.panel then s.panel:setOpen(true) end
        return
    end
    call_each(s.on_close, o)
    hide(o)
    if o.ModalResult == 0 then s.modalresult = mrCancel end
    if how == caFree then o.destroy() end
end

local shown = 0

--- Its panel, made as it's first seen.
local function open(o)
    local s = o[state]
    if s.destroyed or not s.visible then return end
    if not s.panel then
        shown = shown + 1
        local style = o.BorderStyle
        s.sizing = 30
        s.panel = wraith:panels():add({
            key = "form" .. shown,
            title = o.Caption,
            icon = "app-window",
            size = { width = o.Width, height = high(o) },
            least = { width = 60, height = 60 },
            fixed = style ~= bsSizeable and style ~= bsSizeToolWin and style ~= "bsSizeable" and style ~= "bsSizeToolWin",
            flush = true,
            open = true,
        }, function(ui) build(o, ui) end, function() close(o) end)
        if not s.panel then return end
        shape(o)
        call_each(s.on_first_show, o)
    end
    s.panel:setOpen(true)
    if not wraith:bar():isOpen() then wraith:bar():toggle() end
    fire(o, "OnShow", o)
end

--- What makes it often sets more of it right after, so that's waited for.
local function show(o)
    if o[state].visible then return end
    o[state].visible, o[state].modalresult = true, 0
    tasks:spawn(function() open(o) end)
end

Form:property("Visible", "bool", { get = function(o) return o[state].visible == true end, set = function(o, on) (on and show or hide)(o) end })
Form:property("Caption", "text", { default = "", changed = function(o)
    if o[state].panel then o[state].panel:setTitle(o.Caption) end
end })
Form:property("Width", "int", { default = 320, changed = shape })
Form:property("Height", "int", { default = 240, changed = shape })
for _, name in ipairs({ "Left", "Top" }) do
    local key = name:lower()
    Form:property(name, "int", {
        get = function(o)
            local at = o[state].panel and o[state].panel:rect()
            if at then return math.floor(name == "Left" and at.x or at.y) end
            return o[state][key] or 0
        end,
        set = function(o, v)
            -- The other stays where it is
            local left, top = o.Left, o.Top
            o[state].left, o[state].top, o[state].is_placed = left, top, true
            o[state][key] = v
            if o[state].panel then
                o[state].sizing = 30
                o[state].panel:setRect({ x = o[state].left, y = o[state].top, width = o.Width, height = high(o) })
            end
        end,
    })
end
Form:property("Menu", "any", { changed = shape })
Form:property("ModalResult", "int", { default = 0 })
Form:property("BorderStyle", "any", { default = bsSizeable })
Form:property("BorderIcons", "any")
Form:property("FormStyle", "any")
Form:property("Position", "any", { default = poScreenCenter })
Form:property("FormState", "any", { default = "[]" })
Form:property("DoNotSaveInTable", "bool", { default = false })
Form:property("AllowDropFiles", "bool", { default = false })
Form:property("OnClose", "call")
Form:property("OnShow", "call")
Form:property("OnHide", "call")
Form:property("OnCreate", "call")

Form:method("show", "", show)
Form:method("hide", "", hide)
Form:method("close", "", close)
Form:method("bringToFront", "", function(o)
    if o[state].panel and o.Visible then o[state].panel:setOpen(true) end
end)
Form:method("isForegroundWindow", "", function(o) return o.Visible and wraith:bar():isOpen() end)
Form:method("dragNow", "", function() end)
Form:method("fixDPI", "", function() end)
Form:method("saveCurrentStateAsDesign", "", function() end)
Form:method("centerScreen", "", function(o)
    local windows = wraith:windows()
    local all = windows:clientRect(windows:game())
    o.Left = (math.floor(all.width) - o.Width) // 2
    o.Top = (math.floor(all.height) - o.Height) // 2
end)

--- Waits till it's closed, or what's on it gives it a result.
Form:method("showModal", "", function(o)
    o.ModalResult = 0
    show(o)
    while o.Visible and o.ModalResult == 0 do tasks:delay(30) end
    local result = o.ModalResult
    if o.Visible then hide(o) end
    return result ~= 0 and result or mrCancel
end)

for name, list in pairs({ CloseCallback = "on_close", CreateCallback = "on_create", FirstShowCallback = "on_first_show" }) do
    Form:method("register" .. name, "call f", function(o, f)
        o[state][list] = o[state][list] or {}
        table.insert(o[state][list], f)
        return f
    end)
    Form:method("unregister" .. name, "any f", function(o, f)
        for i, one in ipairs(o[state][list] or {}) do
            if one == f then table.remove(o[state][list], i) end
        end
    end)
end

local function position_file(o) return ("forms/%s.txt"):format((o.Name ~= "" and o.Name or o.Caption):gsub("[^%w_ -]", "_")) end

--- Remembers where it is, and `more` numbers.
Form:method("saveFormPosition", "any? more", function(o, more)
    local numbers = { o.Left, o.Top, o.Width, o.Height }
    for _, n in ipairs(more or {}) do numbers[#numbers + 1] = math.floor(n) end
    files.write(position_file(o), table.concat(numbers, " "))
end)
Form:method("loadFormPosition", "", function(o)
    local data = files.read(position_file(o))
    if not data then return false end
    local numbers = {}
    for n in data:gmatch("%-?%d+") do numbers[#numbers + 1] = math.tointeger(n) end
    if #numbers < 4 then return false end
    o.Width, o.Height, o.Left, o.Top = numbers[3], numbers[4], numbers[1], numbers[2]
    return true, table.move(numbers, 5, #numbers, 1, {})
end)

function Form.on_destroy(o)
    hide(o)
    if o[state].panel then o[state].panel:drop() end
    o[state].panel = nil
    controls.Component.on_destroy(o)
end

def("createForm", "bool? visible", function(visible)
    local o = controls.make(Form, nil, { is_form = true })
    if visible ~= false then show(o) end
    return o
end)
