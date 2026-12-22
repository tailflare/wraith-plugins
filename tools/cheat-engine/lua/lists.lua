--- What has rows on a form: lists, tables and trees, each a table of the panel's.

local define = require("./define")
local controls = require("./controls")
local graphics = require("./graphics")
local strings = require("./strings")
local widgets = require("./widgets")
local class, new, state = define.class, define.new, define.state
local fire, touch, creates, with = controls.fire, controls.touch, controls.creates, controls.with

--- Its lines, as the property `Items`.
local function lined(c, changed)
    c:property("Items", "any", {
        get = function(o)
            local s = o[state]
            s.items = s.items or strings.list({}, function() (changed or touch)(o) end)
            return s.items
        end,
        set = function(o, from) o.Items.assign(from) end,
    })
    c:method("clear", "", function(o)
        o.Items.clear()
        o.ItemIndex = -1
    end)
end

--- `0` to `count - 1`, as rows are told apart.
local function numbers_to(count)
    local out = {}
    for i = 1, count do out[i] = i - 1 end
    return out
end

--------------------------------------------------------------------------------------------------
-- Lists

local ListBox = class("ListBox", controls.CustomControl)
ListBox:property("MultiSelect", "bool", { default = false, changed = touch })
ListBox:property("Sorted", "bool", { get = function(o) return o.Items.Sorted end, set = function(o, on) o.Items.Sorted = on end })
ListBox:property("ItemIndex", "int", { default = -1, changed = function(o)
    o[state].picks = { o.ItemIndex >= 0 and o.ItemIndex or nil }
    touch(o)
end })
ListBox:property("Selected", "bool", {
    indexed = true,
    get = function(o, i)
        for _, one in ipairs(o[state].picks or {}) do
            if one == i then return true end
        end
        return false
    end,
    set = function(o, i, on)
        local picks = {}
        for _, one in ipairs(o.MultiSelect and o[state].picks or {}) do
            if one ~= i then picks[#picks + 1] = one end
        end
        if on then picks[#picks + 1] = i end
        o[state].picks, o[state].itemindex = picks, picks[#picks] or -1
        touch(o)
    end,
})
ListBox:property("SelCount", "int", { get = function(o) return #(o[state].picks or {}) end })
ListBox:property("ItemHeight", "int", { default = 0 })
ListBox:property("OnSelectionChange", "call")
lined(ListBox)
ListBox:method("clearSelection", "", function(o) o.ItemIndex = -1 end)
ListBox:method("selectAll", "", function(o)
    if o.MultiSelect then o[state].picks = numbers_to(o.Items.Count) end
    touch(o)
end)

local function list(o, ui, row)
    local s = o[state]
    local count = o.Items.Count
    local rows = ui:with(with(o, { size = "small" })):tableOf({ {} }, numbers_to(count), function(line, i)
        if row then row(line, i) end
        line:text(s.items[state].lines[i + 1] or "")
    end)
    local picks = {}
    for _, i in ipairs(s.picks or {}) do
        if i < count then picks[#picks + 1] = i end
    end
    rows:picks(picks)
    rows:picked(function(keys)
        s.picks = o.MultiSelect and keys or { keys[#keys] }
        s.itemindex = s.picks[#s.picks] or -1
        fire(o, "OnSelectionChange", o, true)
        fire(o, "OnClick", o)
    end)
    rows:opened(function() fire(o, "OnDblClick", o) end)
end
function ListBox.build(o, ui) list(o, ui) end
creates("ListBox", ListBox, { Width = 100, Height = 80 })

local CheckListBox = class("CheckListBox", ListBox)
CheckListBox:property("OnClickCheck", "call")
CheckListBox:property("Checked", "bool", {
    indexed = true,
    get = function(o, i) return (o[state].checked or {})[i] == true end,
    set = function(o, i, on)
        o[state].checked = o[state].checked or {}
        o[state].checked[i] = on
        touch(o)
    end,
})
function CheckListBox.build(o, ui)
    list(o, ui, function(line, i)
        line:toggle("", o.Checked[i], function(on)
            o.Checked[i] = on
            fire(o, "OnClickCheck", o)
        end)
    end)
end
creates("CheckListBox", CheckListBox, { Width = 100, Height = 80 })

--------------------------------------------------------------------------------------------------
-- One of a list, typed or picked

local ComboBox = class("ComboBox", widgets.Edit)
ComboBox:property("Style", "any", { default = 0, changed = touch })
ComboBox:property("DroppedDown", "bool", { default = false })
ComboBox:property("DropDownCount", "int", { default = 8 })
ComboBox:property("ItemIndex", "int", { default = -1, changed = function(o)
    local line = o.ItemIndex >= 0 and o.Items[state].lines[o.ItemIndex + 1]
    o[state].text = line or ""
    touch(o)
end })
ComboBox:property("Canvas", "any", { get = function(o) return graphics.canvas(function() return o.Width, o.Height end) end })
ComboBox:property("OnSelect", "call")
lined(ComboBox)
ComboBox:method("getExtraWidth", "", function() return 26 end)
ComboBox:method("clear", "", function(o)
    o.Items.clear()
    o[state].itemindex, o[state].text = -1, ""
end)

local function pick(o, i)
    o.ItemIndex = i
    fire(o, "OnChange", o)
    fire(o, "OnSelect", o)
    fire(o, "OnClick", o)
end

function ComboBox.build(o, ui)
    local lines = o.Items[state].lines
    if o.Style == 2 or o.Style == "csDropDownList" then
        return ui:with(with(o)):choice("", lines, o.ItemIndex >= 0 and o.ItemIndex or #lines, function(i) pick(o, i) end)
    end
    local s, wide = o[state], 26
    widgets.field(o, ui, with(o, { at = { x = s.x, y = s.y, width = math.max(o.Width - wide, 20), height = o.Height } }))
    local menu = ui:with(with(o, { key = "c" .. controls.id_of(o) .. "list", at = { x = s.x + o.Width - wide, y = s.y, width = wide, height = o.Height } })):menu("")
    for i, line in ipairs(lines) do
        menu:command(line, {}, function() pick(o, i - 1) end)
    end
end
creates("ComboBox", ComboBox, { Width = 100, Height = 23 })

local colors = {
    { "Black", clBlack }, { "Maroon", clMaroon }, { "Green", clGreen }, { "Olive", clOlive }, { "Navy", clNavy }, { "Purple", clPurple },
    { "Teal", clTeal }, { "Gray", clGray }, { "Silver", clSilver }, { "Red", clRed }, { "Lime", clLime }, { "Yellow", clYellow },
    { "Blue", clBlue }, { "Fuchsia", clFuchsia }, { "Aqua", clAqua }, { "White", clWhite },
}
local ColorBox = class("ColorBox", controls.CustomControl)
ColorBox:property("Selected", "int", { default = clBlack, changed = touch })
ColorBox:property("OnChange", "call")
function ColorBox.build(o, ui)
    local choices = {}
    for i, one in ipairs(colors) do choices[i] = { value = one[2], label = one[1] } end
    ui:with(with(o)):pick("", choices, o.Selected, function(to)
        o.Selected = to
        fire(o, "OnChange", o)
    end)
end
creates("ColorBox", ColorBox, { Width = 100, Height = 23 })

--------------------------------------------------------------------------------------------------
-- Tables

--- Things in order that tell `owner` as they change.
local Collection = class("Collection", define.classes.object)
local CollectionItem = class("CollectionItem", define.classes.object)

local function told(o) touch(o[state].of) end

local function index_in(o)
    for i, one in ipairs(o[state].list[state].all) do
        if one == o then return i - 1 end
    end
    return -1
end

local function collection(c, of) return new(c, { all = {}, of = of }) end

local last_row = 0
local function add(o, item, i)
    last_row = last_row + 1
    local one = new(item, { list = o, of = o[state].of, id = last_row })
    table.insert(o[state].all, i and i + 1 or #o[state].all + 1, one)
    told(o)
    return one
end

local function take_out(o)
    local i = index_in(o)
    if i >= 0 then table.remove(o[state].list[state].all, i + 1) end
    told(o)
end

Collection:property("Count", "int", { get = function(o) return #o[state].all end })
Collection:property("Items", "any", { indexed = true, get = function(o, i) return o[state].all[i + 1] end })
Collection:method("clear", "", function(o)
    o[state].all = {}
    told(o)
end)
Collection:method("delete", "int index", function(o, i)
    table.remove(o[state].all, i + 1)
    told(o)
end)
Collection:method("beginUpdate", "", function() end)
Collection:method("endUpdate", "", function() end)
function Collection.at(o, i) return o[state].all[i + 1] end
CollectionItem:property("ID", "int", { get = function(o) return o[state].id end })
CollectionItem:property("Index", "int", {
    get = index_in,
    set = function(o, i)
        take_out(o)
        table.insert(o[state].list[state].all, i + 1, o)
    end,
})
CollectionItem:property("DisplayName", "text", { default = "", changed = told })
CollectionItem.on_destroy = take_out

local ListColumn = class("ListColumn", CollectionItem)
ListColumn:property("Caption", "text", { default = "", changed = told })
ListColumn:property("Width", "int", { default = 50, changed = told })
ListColumn:property("MinWidth", "int", { default = 0 })
ListColumn:property("MaxWidth", "int", { default = 0 })
ListColumn:property("Autosize", "bool", { default = false, changed = told })
ListColumn:property("Alignment", "any", { default = 0, changed = told })
ListColumn:property("Visible", "bool", { default = true, changed = told })

local ListColumns = class("ListColumns", Collection)
ListColumns:method("add", "", function(o) return add(o, ListColumn) end)
ListColumns:property("Column", "any", { indexed = true, get = function(o, i) return o[state].all[i + 1] end })

local ListItem = class("ListItem", CollectionItem)
ListItem:property("Caption", "text", { default = "", changed = told })
ListItem:property("Checked", "bool", { default = false, changed = told })
ListItem:property("Data", "any", { default = 0 })
ListItem:property("ImageIndex", "int", { default = -1 })
ListItem:property("StateIndex", "int", { default = -1 })
ListItem:property("Owner", "any", { get = function(o) return o[state].list end })
ListItem:property("Selected", "bool", {
    get = function(o) return o[state].of[state].picks[o[state].id] == true end,
    set = function(o, on)
        local list = o[state].of
        if not list.MultiSelect then list[state].picks = {} end
        list[state].picks[o[state].id] = on or nil
        told(o)
    end,
})
ListItem:property("SubItems", "any", {
    get = function(o)
        local s = o[state]
        s.subitems = s.subitems or strings.list({}, function() told(o) end)
        return s.subitems
    end,
    set = function(o, from) o.SubItems.assign(from) end,
})
ListItem:method("delete", "", take_out)
ListItem:method("makeVisible", "any? partly", function(o)
    o[state].of[state].shows = { o[state].id }
    told(o)
end)

local ListItems = class("ListItems", Collection)
ListItems:method("add", "", function(o) return add(o, ListItem) end)
ListItems:method("insert", "int index", function(o, i) return add(o, ListItem, i) end)
ListItems:property("Item", "any", { indexed = true, get = function(o, i) return o[state].all[i + 1] end })
ListItems:property("Count", "int", {
    get = function(o) return #o[state].all end,
    set = function(o, count)
        while #o[state].all < count do add(o, ListItem) end
        while #o[state].all > count do table.remove(o[state].all) end
        told(o)
    end,
})

local row_h, title_h = 24, 28

local ListView = class("ListView", controls.CustomControl)
ListView:property("Columns", "any")
ListView:property("Items", "any")
ListView:property("ViewStyle", "any", { default = vsReport })
ListView:property("RowSelect", "bool", { default = true })
ListView:property("ReadOnly", "bool", { default = true })
ListView:property("MultiSelect", "bool", { default = false })
ListView:property("HideSelection", "bool", { default = false })
ListView:property("Checkboxes", "bool", { default = false, changed = touch })
ListView:property("OwnerData", "bool", { default = false })
for _, name in ipairs({ "OnSelectItem", "OnColumnClick", "OnItemChecked", "OnChange", "OnData" }) do ListView:property(name, "call") end
ListView:property("Selected", "any", {
    get = function(o)
        for _, one in ipairs(o.Items[state].all) do
            if o[state].picks[one[state].id] then return one end
        end
    end,
    set = function(o, item)
        o[state].picks = item and { [item[state].id] = true } or {}
        touch(o)
    end,
})
ListView:property("ItemIndex", "int", {
    get = function(o) return o.Selected and o.Selected.Index or -1 end,
    set = function(o, i) o.Selected = o.Items[state].all[i + 1] end,
})
ListView:property("SelCount", "int", { get = function(o)
    local count = 0
    for _ in pairs(o[state].picks) do count = count + 1 end
    return count
end })

--- The first, as how far it's scrolled isn't told.
ListView:property("TopItem", "any", { get = function(o) return o.Items[state].all[1] end })
ListView:property("VisibleRowCount", "int", { get = function(o) return math.max((o.Height - title_h) // row_h, 0) end })
ListView:method("getItemAt", "int x, int y", function(o, _, y) return o.Items[state].all[(y - title_h) // row_h + 1] end)
ListView:method("clear", "", function(o)
    o.Items.clear()
    o[state].picks = {}
end)
ListView:method("beginUpdate", "", function() end)
ListView:method("endUpdate", "", function() end)

function ListView.build(o, ui)
    local s = o[state]
    local columns = {}
    for i, one in ipairs(o.Columns[state].all) do
        columns[i] = { title = one.Caption, part = math.max(one.Width, 10), align = ({ [1] = "right", [2] = "center", taRightJustify = "right", taCenter = "center" })[one.Alignment] or "left" }
    end
    if #columns == 0 then columns[1] = {} end
    local keys, by_key, picks = {}, {}, {}
    for i, one in ipairs(o.Items[state].all) do
        local id = one[state].id
        keys[i], by_key[id] = id, one
        if s.picks[id] then picks[#picks + 1] = id end
    end
    local all = table.move(o.Items[state].all, 1, #keys, 1, {})
    local rows = ui:with(with(o, { size = "small" })):tableOf(columns, keys, function(line, i)
        local one = all[i + 1]
        if o.OwnerData then fire(o, "OnData", o, one) end
        local first = line
        if o.Checkboxes then
            first = line:row()
            first:toggle("", one.Checked, function(on)
                one.Checked = on
                fire(o, "OnItemChecked", o, one)
            end)
        end
        first:with({ cut = true }):text(one.Caption)
        local more = one.SubItems[state].lines
        for n = 2, #columns do line:with({ cut = true }):text(more[n - 1] or "") end
    end)
    rows:picks(picks)
    if s.shows then rows:show(s.shows) end
    rows:picked(function(ids)
        if not o.MultiSelect then ids = { ids[#ids] } end
        s.picks = {}
        for _, id in ipairs(ids) do s.picks[id] = true end
        local last = by_key[ids[#ids]]
        if last then fire(o, "OnSelectItem", o, last, true) end
        fire(o, "OnClick", o)
    end)
    rows:opened(function() fire(o, "OnDblClick", o) end)
    if o.OnColumnClick then
        rows:sorted(nil, function(by) fire(o, "OnColumnClick", o, o.Columns[state].all[by.column + 1]) end)
    end
end
creates("ListView", ListView, { Width = 250, Height = 150 }, function(o)
    o[state].picks = {}
    o[state].columns, o[state].items = collection(ListColumns, o), collection(ListItems, o)
end)

--------------------------------------------------------------------------------------------------
-- Trees

local TreeNode = class("TreeNode", define.classes.object)
local TreeNodes = class("TreeNodes", define.classes.object)

--- Those under `o`, a node or the tree's nodes.
local function under(o) return o[state].nodes end

local function add_node(o, text, i)
    last_row = last_row + 1
    local one = new(TreeNode, { nodes = {}, text = text or "", over = o, of = o[state].of, id = last_row })
    table.insert(under(o), i or #under(o) + 1, one)
    told(o)
    return one
end

--- Every node under `o`, in order, with how deep it is. `f` gives false to leave out what's under one.
local function each(o, f, depth)
    for _, one in ipairs(under(o)) do
        if f(one, depth or 0) ~= false then each(one, f, (depth or 0) + 1) end
    end
end

local function all_nodes(o)
    local out = {}
    each(o, function(one) out[#out + 1] = one end)
    return out
end

local function place_of(o)
    for i, one in ipairs(under(o[state].over)) do
        if one == o then return i end
    end
end

local function parent_of(o)
    local over = o[state].over
    return define.is(over, TreeNode) and over or nil
end

TreeNode:property("Text", "text", { default = "", changed = told })
TreeNode:property("Data", "any", { default = 0 })
TreeNode:property("ImageIndex", "int", { default = -1 })
TreeNode:property("Visible", "bool", { default = true, changed = told })
TreeNode:property("Parent", "any", { get = parent_of })
TreeNode:property("Count", "int", { get = function(o) return #under(o) end })
TreeNode:property("HasChildren", "bool", { default = false, get = function(o) return #under(o) > 0 or o[state].has == true end, set = function(o, on)
    o[state].has = on
    told(o)
end })
TreeNode:property("Items", "any", { indexed = true, get = function(o, i) return under(o)[i + 1] end })
TreeNode:property("Index", "int", { get = function(o) return (place_of(o) or 0) - 1 end })
TreeNode:property("AbsoluteIndex", "int", { get = function(o)
    for i, one in ipairs(all_nodes(o[state].of.Items)) do
        if one == o then return i - 1 end
    end
    return -1
end })
TreeNode:property("Level", "int", { get = function(o)
    local depth = 0
    while parent_of(o) do o, depth = parent_of(o), depth + 1 end
    return depth
end })
TreeNode:property("Expanded", "bool", { default = false, changed = told })
TreeNode:property("Selected", "bool", {
    get = function(o) return o[state].of.Selected == o end,
    set = function(o, on) o[state].of.Selected = on and o or nil end,
})
TreeNode:property("MultiSelected", "bool", { get = function(o) return o.Selected end, set = function(o, on) o.Selected = on end })
TreeNode:method("add", "text? text", function(o, text) return add_node(o, text) end)
TreeNode:method("expand", "bool? all", function(o, all)
    o.Expanded = true
    if all then each(o, function(one) one.Expanded = true end) end
end)
TreeNode:method("collapse", "bool? all", function(o, all)
    o.Expanded = false
    if all then each(o, function(one) one.Expanded = false end) end
end)
TreeNode:method("getNextSibling", "", function(o)
    local i = place_of(o)
    return i and under(o[state].over)[i + 1]
end)
TreeNode:method("getDisplayRect", "", function(o)
    local y = 0
    each(o[state].of.Items, function(one)
        if one == o then y = -y - 1 end
        if y < 0 then return false end
        y = y + 1
        return one.Expanded
    end)
    local top = (y < 0 and -y - 1 or y) * row_h
    return { Left = 0, Top = top, Right = o[state].of.Width, Bottom = top + row_h }
end)
TreeNode:method("deleteChildren", "", function(o)
    o[state].nodes = {}
    told(o)
end)
TreeNode:method("makeVisible", "", function(o)
    local over = parent_of(o)
    while over do over, over.Expanded = parent_of(over), true end
    o[state].of[state].shows = { o[state].id }
    told(o)
end)
function TreeNode.on_destroy(o)
    local i = place_of(o)
    if i then table.remove(under(o[state].over), i) end
    local tree = o[state].of
    if tree[state].selected == o then tree[state].selected = nil end
    told(o)
end
TreeNode:method("delete", "", TreeNode.on_destroy)
function TreeNode.at(o, i) return under(o)[i + 1] end

TreeNodes:property("Count", "int", { get = function(o) return #all_nodes(o) end })
TreeNodes:property("Item", "any", { indexed = true, get = function(o, i) return all_nodes(o)[i + 1] end })
TreeNodes:method("clear", "", function(o)
    o[state].nodes, o[state].of[state].selected = {}, nil
    told(o)
end)

--- Under a node, or at the top, whichever way round Lua gives them.
TreeNodes:method("add", "any? over, any? text", function(o, over, text)
    if type(over) ~= "table" then over, text = nil, over or text end
    return add_node(over or o, text)
end)
TreeNodes:method("insert", "any node, text? text", function(_, node, text) return add_node(node[state].over, text, place_of(node)) end)
TreeNodes:method("insertBehind", "any node, text? text", function(_, node, text) return add_node(node[state].over, text, place_of(node) + 1) end)
TreeNodes:method("beginUpdate", "", function() end)
TreeNodes:method("endUpdate", "", function() end)
function TreeNodes.at(o, i) return all_nodes(o)[i + 1] end

local TreeView = class("TreeView", controls.CustomControl)
TreeView:property("Items", "any")
TreeView:property("ReadOnly", "bool", { default = false })
TreeView:property("Selected", "any", { changed = function(o)
    touch(o)
    fire(o, "OnSelectionChanged", o)
end })
for _, name in ipairs({ "OnSelectionChanged", "OnChange", "OnExpanding", "OnExpanded", "OnCollapsing", "OnCollapsed" }) do TreeView:property(name, "call") end
TreeView:method("fullExpand", "", function(o) each(o.Items, function(one) one.Expanded = true end) end)
TreeView:method("fullCollapse", "", function(o) each(o.Items, function(one) one.Expanded = false end) end)
TreeView:method("beginUpdate", "", function() end)
TreeView:method("endUpdate", "", function() end)

--- A line for each, with a tab for how deep it is.
TreeView:method("saveToFile", "text path", function(o, path)
    local lines = {}
    each(o.Items, function(one, depth) lines[#lines + 1] = ("\t"):rep(depth) .. one.Text end)
    local ok, why = require("./files").write(path, table.concat(lines, "\r\n") .. "\r\n")
    if not ok then error(why, 0) end
end)
TreeView:method("loadFromFile", "text path", function(o, path)
    local data, why = require("./files").read(path)
    if not data then error(why, 0) end
    o.Items.clear()
    local over = { [0] = o.Items }
    for tabs, text in data:gmatch("(\t*)([^\r\n]+)") do
        local depth = math.min(#tabs, #over)
        over[depth + 1] = add_node(over[depth], text)
        for i = #over, depth + 2, -1 do over[i] = nil end
    end
end)

--- Opens or closes one, unless its handler won't let it.
local function fold(o, node, open)
    if fire(o, open and "OnExpanding" or "OnCollapsing", o, node) == false then return touch(o) end
    node.Expanded = open
    fire(o, open and "OnExpanded" or "OnCollapsed", o, node)
end

function TreeView.build(o, ui)
    local s = o[state]
    local keys, shapes, shown, by_key = {}, {}, {}, {}
    each(o.Items, function(one, depth)
        if not one.Visible then return false end
        local id = one[state].id
        keys[#keys + 1], shown[#shown + 1], by_key[id] = id, one, one
        shapes[#shapes + 1] = { depth = depth, folds = one.HasChildren, open = one.Expanded }
        return one.Expanded
    end)
    local rows = ui:with(with(o, { size = "small" })):tableOf({ {} }, keys, function(line, i) line:with({ cut = true }):text(shown[i + 1].Text) end)
    rows:tree(shapes)
    rows:picks(s.selected and { s.selected[state].id } or {})
    if s.shows then rows:show(s.shows) end
    rows:folded(function(id, open)
        if by_key[id] then fold(o, by_key[id], open) end
    end)
    rows:picked(function(ids)
        o.Selected = by_key[ids[#ids]]
        fire(o, "OnChange", o, o.Selected)
        fire(o, "OnClick", o)
    end)
    rows:opened(function() fire(o, "OnDblClick", o) end)
end
creates("TreeView", TreeView, { Width = 121, Height = 97 }, function(o) o[state].items = new(TreeNodes, { nodes = {}, of = o }) end)

--------------------------------------------------------------------------------------------------
-- A day

local Calendar = class("Calendar", widgets.Edit)

--- As `2026-12-22`.
Calendar:property("Date", "text", { get = function(o) return o.Text end, set = function(o, v) o.Text = v end })
Calendar:method("getDateLocalFormat", "", function(o)
    local y, m, d = o.Text:match("^(%d+)%-(%d+)%-(%d+)$")
    return y and os.date("%x", os.time({ year = y, month = m, day = d })) or o.Text
end)
function Calendar.build(o, ui) widgets.field(o, ui) end
creates("Calendar", Calendar, { Width = 220, Height = 28 }, function(o) o[state].text = os.date("%Y-%m-%d") end)
