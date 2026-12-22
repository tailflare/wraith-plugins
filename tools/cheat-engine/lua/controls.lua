--- What every control on a form has, where it is, and how it's put in a panel of Wraith's.
--- What's only looked at, like labels, is drawn together behind the rest. The rest are the panel's own controls.

local define = require("./define")
local graphics = require("./graphics")
local def, class, new, state = define.def, define.class, define.new, define.state

local M = {}
local tasks = wraith:tasks()

--------------------------------------------------------------------------------------------------
-- Components

local Component = class("Component", define.classes.object)
M.Component = Component

local function parts(o)
    o[state].components = o[state].components or {}
    return o[state].components
end

--- Makes one that `owner`'s destroying destroys.
function M.make(c, owner, values)
    local o = new(c, values)
    if define.inherits(owner, Component) then
        o[state].owner = owner
        table.insert(parts(owner), o)
    end
    return o
end

local function component_named(o, name)
    for _, one in ipairs(parts(o)) do
        if one.Name:lower() == name:lower() then return one end
    end
end

Component:property("ComponentCount", "int", { get = function(o) return #parts(o) end })
Component:property("Component", "any", { indexed = true, get = function(o, i) return parts(o)[i + 1] end })
Component:property("ComponentByName", "any", { indexed = true, get = component_named })
Component:method("findComponentByName", "text name", component_named)

--- A form's controls are also by name, like `form.Button1`.
function Component.named(o, name) return component_named(o, name) end

local function remove(list, o)
    for i, one in ipairs(list) do
        if one == o then return table.remove(list, i) end
    end
end

function Component.on_destroy(o)
    for _, one in ipairs(table.move(parts(o), 1, #parts(o), 1, {})) do one.destroy() end
    local owner = o[state].owner
    if owner and owner[state].components then remove(parts(owner), o) end
end

--------------------------------------------------------------------------------------------------
-- Controls

local Control = class("Control", Component)
M.Control = Control

--- The form it's on, or nil.
local function form_of(o)
    while o and not o[state].is_form do o = o[state].parent end
    return o
end
M.form_of = form_of

--- Shows it as it is now, soon.
function M.touch(o)
    local form = form_of(o)
    if form and form[state].panel then form[state].panel:changed() end
end
local touch = M.touch

--- Calls `o`'s handler `name`, if it has one, and gives what it gives.
function M.fire(o, name, ...)
    local f = o[name]
    if f then return define.guarded(o, f, ...) end
end
local fire = M.fire

--- As `fire`, from where nothing can wait, like a frame.
local function fire_soon(o, name, ...)
    if not o[name] then return end
    local given = table.pack(...)
    tasks:spawn(function() fire(o, name, table.unpack(given, 1, given.n)) end)
end

local function children(o)
    o[state].controls = o[state].controls or {}
    return o[state].controls
end
M.children = children

for name, default in pairs({ Left = 0, Top = 0, Width = 75, Height = 25, Align = alNone }) do
    Control:property(name, "int", { default = default, changed = touch })
end
Control:property("Caption", "text", { default = "", changed = touch })
Control:property("Enabled", "bool", { default = true, changed = touch })
Control:property("Visible", "bool", { default = true, changed = touch })
Control:property("Color", "int", { default = clDefault, changed = touch })
Control:property("RGBColor", "int", {
    get = function(o) return o.Color end,
    set = function(o, v) o.Color = v end,
})
Control:property("Hint", "text", { default = "", changed = touch })
Control:property("ShowHint", "bool", { default = true, changed = touch })
Control:property("AutoSize", "bool", { default = false, changed = touch })
Control:property("Anchors", "any", { default = "[akTop,akLeft]" })
Control:property("Cursor", "int", { default = 0 })
Control:property("PopupMenu", "any", { changed = touch })
Control:property("Font", "any", {
    get = function(o)
        local s = o[state]
        if not s.font then
            s.font = new(define.classes.font)
            s.font[state].touched = function() touch(o) end
        end
        return s.font
    end,
    set = function(o, from)
        o.Font.assign(from)
    end,
})
Control:property("Parent", "any", {
    get = function(o) return o[state].parent end,
    set = function(o, to)
        touch(o)
        if o[state].parent then remove(children(o[state].parent), o) end
        o[state].parent = to
        if to then table.insert(children(to), o) end
        touch(o)
    end,
})
for _, name in ipairs({ "OnClick", "OnDblClick", "OnMouseDown", "OnMouseUp", "OnMouseMove", "OnMouseEnter", "OnMouseLeave", "OnMouseWheel", "OnResize", "OnChangeBounds" }) do
    Control:property(name, "call", { changed = touch })
end

--- As big as it is inside its edges, which are only a form's.
for _, name in ipairs({ "Width", "Height" }) do
    Control:property("Client" .. name, "int", { get = function(o) return o[name] end, set = function(o, v) o[name] = v end })
end

function Control.on_destroy(o)
    Component.on_destroy(o)
    o.Parent = nil
end

Control:method("setPosition", "int x, int y", function(o, x, y) o.Left, o.Top = x, y end)
Control:method("getPosition", "", function(o) return o.Left, o.Top end)
Control:method("setSize", "int width, int height", function(o, width, height) o.Width, o.Height = width, height end)
Control:method("getSize", "", function(o) return o.Width, o.Height end)
Control:method("doClick", "", function(o) fire(o, "OnClick", o) end)
for _, name in ipairs({ "repaint", "refresh", "update", "invalidate" }) do Control:method(name, "", touch) end

--- In front is last, as that's drawn over the rest.
Control:method("bringToFront", "", function(o)
    local parent = o[state].parent
    if not parent then return end
    remove(children(parent), o)
    table.insert(children(parent), o)
    touch(o)
end)
Control:method("sendToBack", "", function(o)
    local parent = o[state].parent
    if not parent then return end
    remove(children(parent), o)
    table.insert(children(parent), 1, o)
    touch(o)
end)

--- Where its top left is on the screen.
local function origin(o)
    local x, y = 0, 0
    while o and not o[state].is_form do
        x, y = x + o.Left, y + o.Top
        o = o[state].parent
    end
    if o then x, y = x + o.Left, y + o.Top end
    return x, y
end
Control:method("clientToScreen", "any x, int? y", function(o, x, y)
    local left, top = origin(o)
    if type(x) == "table" then return { x = x.x + left, y = x.y + top } end
    return x + left, y + top
end)
Control:method("screenToClient", "any x, int? y", function(o, x, y)
    local left, top = origin(o)
    if type(x) == "table" then return { x = x.x - left, y = x.y - top } end
    return x - left, y - top
end)

--------------------------------------------------------------------------------------------------
-- Those with others in them, or the keyboard

local WinControl = class("WinControl", Control)
M.WinControl = WinControl
WinControl:property("ControlCount", "int", { get = function(o) return #children(o) end })
WinControl:property("Control", "any", { indexed = true, get = function(o, i) return children(o)[i + 1] end })
WinControl:property("Handle", "int", { get = function() return wraith:windows():game() end })
WinControl:property("DoubleBuffered", "bool", { default = true })
WinControl:property("TabOrder", "int", { default = 0 })
WinControl:property("OnEnter", "call", { changed = touch })
WinControl:property("OnExit", "call", { changed = touch })
WinControl:property("OnKeyDown", "call")
WinControl:property("OnKeyUp", "call")
WinControl:property("OnKeyPress", "call")
WinControl:method("canFocus", "", function(o) return o.Enabled and o.Visible end)
WinControl:method("focused", "", function(o) return o[state].has_keys == true end)
WinControl:method("setFocus", "", function(o)
    o[state].takes_keys = (o[state].takes_keys or 0) + 1
    touch(o)
end)
WinControl:method("setShape", "any shape", function() end)
WinControl:method("setLayeredAttributes", "int key, int alpha, int flags", function() end)
WinControl:method("getControlAtPos", "int x, int y", function(o, x, y)
    for i = #children(o), 1, -1 do
        local one = children(o)[i]
        if one.Visible and x >= one.Left and y >= one.Top and x < one.Left + one.Width and y < one.Top + one.Height then return one end
    end
end)

--- Has a canvas, drawn on in `OnPaint` or whenever.
local GraphicControl = class("GraphicControl", Control)
M.GraphicControl = GraphicControl
local CustomControl = class("CustomControl", WinControl)
M.CustomControl = CustomControl
for _, c in ipairs({ GraphicControl, CustomControl }) do
    c:property("Canvas", "any", {
        get = function(o)
            local s = o[state]
            s.canvas = s.canvas or graphics.canvas(function() return o.Width, o.Height end)
            return s.canvas
        end,
    })
    c:property("OnPaint", "call", { changed = touch })
end

--------------------------------------------------------------------------------------------------
-- Where each is

--- Those that say so go along the sides, in the order Windows' forms have them, and the last fill what's left.
local sides = { alTop, alBottom, alLeft, alRight, alClient }

local function along(o, side)
    local out = {}
    for i, one in ipairs(children(o)) do
        if one.Visible and one.Align == side then out[#out + 1] = { one = one, i = i } end
    end
    local by = (side == alTop or side == alBottom) and "Top" or "Left"
    local down = side == alBottom or side == alRight
    table.sort(out, function(a, b)
        local x, y = a.one[by], b.one[by]
        if x ~= y then return (x < y) ~= down end
        return a.i < b.i
    end)
    return out
end

local function put(o, x, y, width, height)
    local s = o[state]
    s.left, s.top, s.width, s.height = x, y, math.max(width, 0), math.max(height, 0)
end

--- One that holds onto an edge follows it.
local function follow(o, across, down)
    local held = type(o.Anchors) == "string" and o.Anchors or ""
    local function has(edge) return held:find(edge, 1, true) ~= nil end
    local x, y, width, height = o.Left, o.Top, o.Width, o.Height
    if has("akRight") then
        if has("akLeft") then width = width + across else x = x + across end
    end
    if has("akBottom") then
        if has("akTop") then height = height + down else y = y + down end
    end
    put(o, x, y, width, height)
end

--- Puts what's in `o` where it goes, in `width` by `height` from `top`.
function M.arrange(o, width, height, top)
    top = top or 0
    local s = o[state]
    if s.laid_width and (s.laid_width ~= width or s.laid_height ~= height) then
        for _, one in ipairs(children(o)) do
            if one.Align == alNone then follow(one, width - s.laid_width, height - s.laid_height) end
        end
    end
    s.laid_width, s.laid_height = width, height
    local left, right, bottom = 0, width, height
    for _, side in ipairs(sides) do
        for _, at in ipairs(along(o, side)) do
            local one = at.one
            if side == alTop then
                put(one, left, top, right - left, one.Height)
                top = top + one.Height
            elseif side == alBottom then
                bottom = bottom - one.Height
                put(one, left, bottom, right - left, one.Height)
            elseif side == alLeft then
                put(one, left, top, one.Width, bottom - top)
                left = left + one.Width
            elseif side == alRight then
                right = right - one.Width
                put(one, right, top, one.Width, bottom - top)
            else
                put(one, left, top, right - left, bottom - top)
            end
        end
    end
end

--------------------------------------------------------------------------------------------------
-- Showing them

--- Whether it and all it's in are.
function M.is_enabled(o)
    while o do
        if not o.Enabled then return false end
        o = o[state].parent
    end
    return true
end

local last_id = 0

--- What tells it from others, across builds.
local function id_of(o)
    local s = o[state]
    if not s.id then
        last_id = last_id + 1
        s.id = last_id
    end
    return s.id
end
M.id_of = id_of

--- How the panel's told of `o`, exactly where it is. `more` is added.
function M.with(o, more)
    local s = o[state]
    local how = {
        key = "c" .. id_of(o),
        at = { x = math.floor(s.x), y = math.floor(s.y), width = math.max(o.Width, 1), height = math.max(o.Height, 1) },
        enabled = M.is_enabled(o),
        tip = o.ShowHint and o.Hint or "",
    }
    -- A new key makes it new, so it takes the keyboard again
    if s.takes_keys then
        how.key = how.key .. "k" .. s.takes_keys
        how.on = true
    end
    for k, v in pairs(more or {}) do how[k] = v end
    return how
end

local heard = { "OnClick", "OnDblClick", "OnMouseDown", "OnMouseUp", "OnMouseMove", "OnMouseEnter", "OnMouseLeave" }

local function hears(o)
    if not o.Enabled then return false end
    for _, name in ipairs(heard) do
        if o[name] then return true end
    end
    return false
end

--- Tells `o` what the mouse does on it, from a frame.
local function mouse(o, d)
    local s = o[state]
    local grab = d:grabIn(id_of(o), { x = s.x, y = s.y }, { x = o.Width, y = o.Height })
    local x, y = math.floor(grab.at.x - s.x), math.floor(grab.at.y - s.y)
    if grab.hovered ~= (s.hovered or false) then
        s.hovered = grab.hovered
        fire_soon(o, grab.hovered and "OnMouseEnter" or "OnMouseLeave", o)
    end
    if (grab.hovered or grab.held) and (x ~= s.mouse_x or y ~= s.mouse_y) then
        s.mouse_x, s.mouse_y = x, y
        fire_soon(o, "OnMouseMove", o, x, y)
    end
    if grab.pressed then fire_soon(o, "OnMouseDown", o, mbLeft, x, y) end
    if not grab.released then return end
    fire_soon(o, "OnMouseUp", o, mbLeft, x, y)
    if x < 0 or y < 0 or x >= o.Width or y >= o.Height then return end
    local now = getTickCount()
    local again = s.clicked_at and now - s.clicked_at < 500
    s.clicked_at = not again and now or nil
    fire_soon(o, "OnClick", o)
    if again then fire_soon(o, "OnDblClick", o) end
end

--- Adds what's in `o` to `ui`, from `x` and `y` there. `paints` gets what's drawn behind it all, in order.
function M.build(o, ui, x, y, paints)
    for _, one in ipairs(children(o)) do
        local s = one[state]
        if one.Visible then
            s.x, s.y = x + one.Left, y + one.Top
            local c = define.classes[getmetatable(one).__name:lower()]
            if c.prepare then c.prepare(one) end
            if c.paint or hears(one) and not c.build then paints[#paints + 1] = { o = one, paint = c.paint, hears = hears(one) and not c.build } end
            if c.build then c.build(one, ui, paints) end
        end
    end
end

--- Draws `paints`, each frame.
function M.paint(d, paints)
    for _, one in ipairs(paints) do
        local s = one.o[state]
        if one.paint then one.paint(one.o, d, { x = s.x, y = s.y }, { x = one.o.Width, y = one.o.Height }) end
        if one.hears then mouse(one.o, d) end
    end
end

--- Text in a box, centred down it, or from its top.
function M.write(o, d, at, size, text, how)
    how = how or {}
    local style = graphics.style(o.Font, d:colors()[o.Enabled and "text" or "dim"], { room = size.x, align = how.align, fit = how.wrap and "wrap" or how.fit })
    local tall = how.middle and d:measure(text, style).y or 0
    d:text({ x = at.x, y = how.middle and at.y + (size.y - tall) / 2 or at.y }, text, style)
end

--- What makes each, given its owner, by name in lower case.
M.makers = {}

--- Makes `create<name>`, for a control of `c` on the one it's given.
function M.creates(name, c, values, made)
    M.makers[name:lower()] = function(owner)
        local start = {}
        for k, v in pairs(values or {}) do start[k:lower()] = v end
        local o = M.make(c, owner, start)
        if made then made(o) end
        if define.inherits(o, Control) and define.inherits(owner, WinControl) then o.Parent = owner end
        return o
    end
    def("create" .. name, "any? owner", M.makers[name:lower()])
end

--------------------------------------------------------------------------------------------------
-- By name

local function is_a(name)
    return function(o) return define.inherits(o, define.classes[name]) end
end
def("inheritsFromObject", "any object", function(o) return define.type(o) == "table" and rawget(o, state) ~= nil end)
def("inheritsFromComponent", "any object", is_a("component"))
def("inheritsFromControl", "any object", is_a("control"))
def("inheritsFromWinControl", "any object", is_a("wincontrol"))

def("getProperty", "any object, text name", function(o, name)
    local v = o[name]
    return v == nil and "" or v
end)
def("setProperty", "any object, text name, any value", function(o, name, value) o[name] = value end)
def("setMethodProperty", "any object, text name, any? f", function(o, name, f) o[name] = f end)
def("getMethodProperty", "any object, text name", function(o, name) return o[name] end)
def("getPropertyList", "any object", function(o)
    local names = {}
    for _, p in pairs(define.classes[getmetatable(o).__name:lower()].properties) do
        if not p.indexed then names[#names + 1] = p.name end
    end
    table.sort(names)
    return require("./strings").list(names)
end)

return M
