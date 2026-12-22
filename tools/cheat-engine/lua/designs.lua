--- Forms made in Cheat Engine's designer, from the Lua the plugin makes of them, as `table/src/saved.rs` has it.

local addresses = require("./addresses")
local define = require("./define")
local controls = require("./controls")
local files = require("./files")
local graphics = require("./graphics")
local def, state = define.def, define.state

local M = {}

--- `TCEButton` as here: `button`.
local function kind(name)
    local short = name:lower():gsub("^t", "")
    if controls.makers[short] then return short end
    return (short:gsub("^ce", ""))
end

local function make(of, form, parent)
    local name = kind(of.class)
    if name == "tabsheet" then return parent.addTab() end
    local maker = controls.makers[name]
    return maker and maker(form)
end

local function has(o, name)
    local c = define.type(o) == "table" and rawget(o, state) and define.classes[getmetatable(o).__name:lower()]
    return c and c.properties[name:lower()] ~= nil
end

local starts = { "\x89PNG", "\xFF\xD8\xFF", "BM", "\0\0\1\0" }

--- The picture in `data`, after what says its class and size.
local function picture_in(data)
    local first
    for _, start in ipairs(starts) do
        local at = data:sub(1, 64):find(start, 1, true)
        if at and (not first or at < first) then first = at end
    end
    return first and data:sub(first)
end

--- Sets what one has, like `Font.Color`. What isn't here is left.
local set
local function apply(o, one, form)
    local path = {}
    for part in one[1]:gmatch("[^.]+") do path[#path + 1] = part end
    local last = table.remove(path)
    for _, part in ipairs(path) do
        if not has(o, part) then return end
        o = o[part]
    end
    if one.list and last == "Strings" then
        o.Text = table.concat(one.list, "\n")
    elseif one.data then
        local data = last == "Data" and define.is(o, graphics.Picture) and picture_in(one.data)
        if data then graphics.load(graphics.graphic(o), data) end
    elseif not has(o, last) then
        return
    elseif one.items then
        for _, values in ipairs(one.items) do
            local item = o[last].add()
            for _, v in ipairs(values) do set(item, v, form) end
        end
    elseif one.set then
        o[last] = "[" .. table.concat(one.set, ",") .. "]"
    elseif one.name and last:find("^On%u") then
        -- Its function can be made later
        o[last] = function(...)
            local f = _G[one.name]
            if type(f) == "function" then return f(...) end
        end
    elseif one.name then
        local v = rawget(_G, one.name)
        if type(v) ~= "number" then v = form.findComponentByName(one.name) end
        if v ~= nil then o[last] = v end
    elseif one[2] ~= nil then
        o[last] = one[2]
    end
end

function set(o, one, form)
    local ok, why = pcall(apply, o, one, form)
    if not ok then wraith:log():write("warn", ("%s's %s: %s"):format(form.Name, one[1], why)) end
end

--- What needs the rest first: other parts of the form, handlers, and what's kept within limits.
local late = { Position = true, ItemIndex = true, TabIndex = true, ActivePageIndex = true, Checked = true, State = true, Visible = true }
local function is_late(one) return late[one[1]] or one[1]:find("^On%u") or one.name and rawget(_G, one.name) == nil end

local function fill(o, of, form, after)
    o.Name = of.name
    for _, one in ipairs(of) do
        if one.class then
            local child = make(one, form, o)
            if child then
                if define.inherits(child, define.classes.menuitem) then
                    (has(o, "Items") and o.Items or o).add(child)
                elseif define.inherits(child, controls.Control) then
                    child.Parent = o
                end
                fill(child, one, form, after)
            else
                wraith:log():write("warn", ("%s has a %s, which isn't supported"):format(form.Name, one.class))
            end
        elseif is_late(one) then
            after[#after + 1] = { o, one }
        else
            set(o, one, form)
        end
    end
end

--- Makes the form in `text`, as a global of its name too.
function M.make(text)
    local of = assert(load(text, "=form", "t", {}))()
    local form = createForm(false)
    local after, shows = {}, false
    fill(form, of, form, after)
    for _, one in ipairs(after) do
        if one[1] == form and one[2][1] == "Visible" then shows = one[2][2] else set(one[1], one[2], form) end
    end
    if of.name ~= "" then _G[of.name] = form end
    if form.OnCreate then define.guarded(form, form.OnCreate, form) end
    if shows then form.show() end
    return form
end

--- As `make`, of a file the designer saved.
local function from_file(data)
    local text
    addresses.native:form(data, function(lua) text = lua end)
    return M.make(text)
end

def("createFormFromFile", "text path", function(path)
    local data, why = files.read(path)
    return from_file(data or error(why, 0))
end)
def("createFormFromStream", "any stream", function(stream) return from_file(stream.DataString) end)

return M
