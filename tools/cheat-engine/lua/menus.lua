--- A form's menu and what's shown by a right click.

local define = require("./define")
local controls = require("./controls")
local keys = require("./keys")
local def, class, state = define.def, define.class, define.state

local M = {}

local Item = class("MenuItem", controls.Component)

--- Shows a menu's forms as it is now.
local function changed(o)
    while o do
        for form in pairs(o[state].shown_on or {}) do controls.touch(form) end
        o = o[state].parent
    end
end

local function items(o)
    o[state].items = o[state].items or {}
    return o[state].items
end

local function insert(o, i, one)
    table.insert(items(o), i + 1, one)
    one[state].parent = o
    changed(o)
end

local function delete(o, i)
    local one = table.remove(items(o), i + 1)
    if one then one[state].parent = nil end
    changed(o)
end

local function index(o)
    for i, one in ipairs(o[state].parent and items(o[state].parent) or {}) do
        if one == o then return i - 1 end
    end
    return -1
end

Item:property("Caption", "text", { default = "", changed = changed })
Item:property("Shortcut", "any", { default = "", changed = changed })
Item:property("Checked", "bool", { default = false, changed = changed })
Item:property("RadioItem", "bool", { default = false })
Item:property("AutoCheck", "bool", { default = false })
Item:property("Enabled", "bool", { default = true, changed = changed })
Item:property("Visible", "bool", { default = true, changed = changed })
Item:property("Default", "bool", { default = false })
Item:property("ImageIndex", "int", { default = -1 })
Item:property("OnClick", "call", { changed = changed })
Item:property("Parent", "any", { get = function(o) return o[state].parent end })
Item:property("MenuIndex", "int", {
    get = index,
    set = function(o, i)
        local parent = o[state].parent
        if not parent then return end
        delete(parent, index(o))
        insert(parent, i, o)
    end,
})
Item:property("Count", "int", { get = function(o) return #items(o) end })
Item:property("Item", "any", { indexed = true, get = function(o, i) return items(o)[i + 1] end })
Item:method("add", "any item", function(o, one) insert(o, #items(o), one) end)
Item:method("insert", "int index, any item", insert)
Item:method("delete", "int index", delete)
Item:method("clear", "", function(o)
    for i = #items(o), 1, -1 do delete(o, i - 1) end
end)

local function click(o)
    if o.AutoCheck then o.Checked = not o.Checked end
    if o.OnClick then define.guarded(o, o.OnClick, o) end
end
Item:method("doClick", "", click)
function Item.at(o, i) return items(o)[i + 1] end
function Item.on_destroy(o)
    controls.Component.on_destroy(o)
    if o[state].parent then delete(o[state].parent, index(o)) end
end

function controls.makers.menuitem(owner) return controls.make(Item, owner) end
def("createMenuItem", "any? owner", function(owner)
    -- Cheat Engine's own menus aren't here
    if owner == define.nothing then return define.nothing end
    return controls.makers.menuitem(owner)
end)

local Menu = class("Menu", controls.Component)
Menu:property("Items", "any", {
    get = function(o)
        local s = o[state]
        s.root = s.root or define.new(Item)
        return s.root
    end,
})
Menu:property("Images", "any")
Menu:property("OnPopup", "call")

for _, name in ipairs({ "MainMenu", "PopupMenu" }) do
    local c = class(name, Menu)
    controls.makers[name:lower()] = function(owner)
        local menu = controls.make(c, owner)
        -- A form has the first that's made for it
        if name == "MainMenu" and owner and owner[state] and owner[state].is_form and not owner.Menu then owner.Menu = menu end
        return menu
    end
    def("create" .. name, "any? owner", controls.makers[name:lower()])
end

local mods = { ctrl = "ctrl", shift = "shift", alt = "alt" }

--- `Ctrl+Shift+S`, as Wraith has it, or none for one it doesn't know.
local function chords(text)
    if type(text) ~= "string" or text == "" then return {} end
    local held, vk = {}, nil
    for one in text:gmatch("[^+]+") do
        local part = define.trim(one)
        if mods[part:lower()] then held[mods[part:lower()]] = true else vk = _G["VK_" .. part:upper()] or #part == 1 and part:upper():byte() or nil end
    end
    local control = vk and keys.control(vk)
    return control and { { control = control, mods = held } } or {}
end

--- Adds `o`'s items to `ui` as commands. One with more in it has them all after its name.
local function commands(ui, o, before)
    for _, one in ipairs(items(o)) do
        local caption = one.Caption:gsub("&(.)", "%1")
        if one.Visible then
            if caption == "-" then
                ui:line()
            elseif #items(one) > 0 then
                commands(ui, one, before .. caption .. ": ")
            else
                ui:with({ enabled = one.Enabled, on = one.Checked }):command(before .. caption, chords(one.Shortcut), function() click(one) end)
            end
        end
    end
end

local function shown_on(menu, form)
    local s = menu.Items[state]
    s.shown_on = s.shown_on or setmetatable({}, { __mode = "k" })
    s.shown_on[form] = true
end

--- Shows `menu` on a right click in `ui`, part of `form`.
function M.popup(ui, menu, form)
    shown_on(menu, form)
    commands(ui, menu.Items, "")
end

--- Shows `menu` along the top of `form`.
function M.bar(ui, menu, form)
    shown_on(menu, form)
    local bar = ui:corner()
    for _, one in ipairs(items(menu.Items)) do
        local caption = one.Caption:gsub("&(.)", "%1")
        if one.Visible then
            local place = bar:with({ enabled = one.Enabled, key = caption })
            if #items(one) > 0 then commands(place:menu(caption), one, "") else place:button(caption, function() click(one) end) end
        end
    end
end

return M
