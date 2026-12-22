--- What's put on a form: labels, buttons, boxes and pictures. `lists.lua` has those with rows.

local define = require("./define")
local graphics = require("./graphics")
local controls = require("./controls")
local strings = require("./strings")
local class, state = define.class, define.state
local fire, touch, creates, with = controls.fire, controls.touch, controls.creates, controls.with

local M = {}

--- A caption without the mark of its shortcut letter.
local function plain(text) return (text:gsub("&(.)", "%1")) end
M.plain = plain

local aligns = { taLeftJustify = "left", taRightJustify = "right", taCenter = "center", [0] = "left", [1] = "right", [2] = "center" }

local function fill(o, d, at, size)
    local color = graphics.rgba(o.Color)
    if color then d:rect(at, size, color, 0, 0) end
end

--------------------------------------------------------------------------------------------------
-- Labels

local Label = class("Label", controls.GraphicControl)
Label:property("Alignment", "any", { default = 0, changed = touch })
Label:property("Layout", "any", { default = 0, changed = touch })
Label:property("WordWrap", "bool", { default = false, changed = touch })
Label:property("Transparent", "bool", { default = true })

local function fit(o)
    if o.AutoSize then
        o[state].width = graphics.width_of(o.Font, o.Caption)
        o[state].height = math.ceil(graphics.pixels(o.Font) * 1.3)
    end
    touch(o)
end
Label:property("Caption", "text", { default = "", changed = fit })

function Label.paint(o, d, at, size)
    local text = plain(o.Caption)
    fill(o, d, at, size)
    local lone = o.AutoSize and not o.WordWrap
    if lone then
        local took = d:measure(text, graphics.style(o.Font))
        o[state].width, o[state].height = math.ceil(took.x), math.ceil(took.y)
    end
    controls.write(o, d, at, size, text, {
        align = not lone and aligns[o.Alignment] or nil,
        wrap = o.WordWrap,
        middle = o.Layout == 1 or o.Layout == "tlCenter",
    })
end
creates("Label", Label, { AutoSize = true, Width = 60, Height = 17 })

--------------------------------------------------------------------------------------------------
-- Buttons

local Button = class("Button", controls.WinControl)
Button:property("ModalResult", "int", { default = 0 })
Button:property("Default", "bool", { default = false, changed = touch })
Button:property("Cancel", "bool", { default = false })

local function press(o)
    fire(o, "OnClick", o)
    local form = controls.form_of(o)
    if form and o.ModalResult ~= 0 then form.ModalResult = o.ModalResult end
end
Button:method("doClick", "", press)

function Button.build(o, ui)
    ui:with(with(o, { tone = o.Default and "main" or "plain" })):button(plain(o.Caption), function() press(o) end)
end
creates("Button", Button)

local Custom = class("CustomButton", Button)
Custom.build = Button.build
Custom:method("startAnimatorTimer", "", function() end)
Custom:method("stopAnimatorTimer", "", function() end)
creates("CECustomButton", Custom)
define.classes.cecustombutton = Custom

--- One that's on or off, which hears of it whoever changes it.
local function changed(o)
    touch(o)
    fire(o, "OnChange", o)
end

local Ticked = class("CustomCheckBox", controls.WinControl)
Ticked:property("State", "int", { default = cbUnchecked, changed = changed })
Ticked:property("Checked", "bool", {
    get = function(o) return o.State == cbChecked end,
    set = function(o, on)
        if on ~= o.Checked or o.State == cbGrayed then o.State = on and cbChecked or cbUnchecked end
    end,
})
Ticked:property("OnChange", "call")

local function set(o, on)
    o.Checked = on
    fire(o, "OnClick", o)
end

local ToggleBox = class("ToggleBox", Ticked)
function ToggleBox.build(o, ui)
    ui:with(with(o, { on = o.Checked, size = "small" })):button(plain(o.Caption), function() set(o, not o.Checked) end)
end
creates("ToggleBox", ToggleBox)

local function tick(o, ui)
    ui:with(with(o, { size = "small", partly = o.State == cbGrayed })):toggle(plain(o.Caption), o.Checked, function(on) set(o, on) end)
end

local CheckBox = class("CheckBox", Ticked)
CheckBox:property("AllowGrayed", "bool", { default = false })
CheckBox.build = tick
creates("CheckBox", CheckBox, { AutoSize = true, Width = 120, Height = 22 })

local RadioButton = class("RadioButton", Ticked)
function RadioButton.build(o, ui)
    ui:with(with(o, { size = "small" })):toggle(plain(o.Caption), o.Checked, function()
        for _, one in ipairs(controls.children(o.Parent)) do
            if one ~= o and define.is(one, RadioButton) then one.Checked = false end
        end
        set(o, true)
    end)
end
creates("RadioButton", RadioButton, { Width = 120, Height = 22 })

--------------------------------------------------------------------------------------------------
-- Text

local Edit = class("Edit", controls.WinControl)

local function typed(o)
    touch(o)
    fire(o, "OnChange", o)
end
Edit:property("Text", "text", { default = "", changed = typed })
Edit:property("Caption", "text", { get = function(o) return o.Text end, set = function(o, v) o.Text = v end })
Edit:property("ReadOnly", "bool", { default = false, changed = touch })
Edit:property("MaxLength", "int", { default = 0 })
Edit:property("NumbersOnly", "bool", { default = false })
Edit:property("PasswordChar", "any")
Edit:property("OnChange", "call")
Edit:property("SelStart", "int", { default = 0 })
Edit:property("SelLength", "int", { default = 0 })
Edit:property("CaretPos", "any", { get = function(o) return { x = o.SelStart, y = 0 } end, set = function(o, at) o.SelStart = at.x or at[1] end })
Edit:property("SelText", "text", {
    get = function(o) return o.Text:sub(o.SelStart + 1, o.SelStart + o.SelLength) end,
    set = function(o, text)
        local was, start = o.Text, o.SelStart
        o.Text = was:sub(1, start) .. text .. was:sub(start + o.SelLength + 1)
        o.SelStart, o.SelLength = start + #text, 0
    end,
})
Edit:method("clear", "", function(o) o.Text = "" end)
Edit:method("setPasswordChar", "any char", function(o, char) o.PasswordChar = char end)
Edit:method("selectAll", "", function(o) o.SelStart, o.SelLength = 0, #o.Text end)
Edit:method("select", "int start, int? length", function(o, start, length) o.SelStart, o.SelLength = start, length or #o.Text - start end)
Edit:method("selectText", "int start, int? length", function(o, start, length) o.select(start, length) end)
Edit:method("clearSelection", "", function(o) o.SelText = "" end)
Edit:method("copyToClipboard", "", function(o) writeToClipboard(o.SelText) end)
Edit:method("cutToClipboard", "", function(o)
    writeToClipboard(o.SelText)
    o.SelText = ""
end)
Edit:method("pasteFromClipboard", "", function(o) o.SelText = readFromClipboard() or "" end)

--- As the player has it, unless a handler or the control won't have that.
local function take(o, text)
    if o.NumbersOnly then text = text:gsub("%D", "") end
    if o.MaxLength > 0 then text = text:sub(1, (utf8.offset(text, o.MaxLength + 1) or #text + 1) - 1) end
    if not o[state].has_keys then
        o[state].has_keys = true
        fire(o, "OnEnter", o)
    end
    o[state].selstart, o[state].sellength = #text, 0
    if text ~= o.Text then o.Text = text end
end

local function left(o)
    if not o[state].has_keys then return end
    o[state].has_keys = false
    fire(o, "OnExit", o)
end

--- Enter goes to its handlers, then to the form's usual button.
local function enter(o)
    fire(o, "OnKeyDown", o, VK_RETURN, "")
    fire(o, "OnKeyPress", o, "\r")
    fire(o, "OnKeyUp", o, VK_RETURN, "")
    local function usual(of)
        for _, one in ipairs(controls.children(of)) do
            if define.is(one, Button) and one.Default and one.Enabled then return one end
            local inner = usual(one)
            if inner then return inner end
        end
    end
    local form = controls.form_of(o)
    local button = form and usual(form)
    if button then button.doClick() end
end

--- `at` is where, if it isn't all of it.
function M.field(o, ui, how)
    how = how or with(o)
    if o.ReadOnly then how.enabled = false end
    local text = o.PasswordChar and not o[state].has_keys and ("*"):rep(utf8.len(o.Text) or #o.Text) or o.Text
    ui:with(how):field("", text, function(to) take(o, to) end, function() enter(o) end, function() left(o) end)
end

function Edit.build(o, ui) M.field(o, ui) end
creates("Edit", Edit, { Width = 80, Height = 23 })
M.Edit = Edit

local Memo = class("Memo", Edit)

--- Its lines changed, by the table unless the player's typing.
local function lines_changed(o)
    local s = o[state]
    if s.editor and not s.typing then s.editor:set((o.Lines.Text:gsub("\r\n", "\n"):gsub("\n$", ""))) end
    if not s.typing then typed(o) end
end
Memo:property("Lines", "any", {
    get = function(o)
        local s = o[state]
        s.lines = s.lines or strings.list({}, function() lines_changed(o) end)
        return s.lines
    end,
    set = function(o, from) o.Lines.assign(from) end,
})
Memo:property("Text", "text", { get = function(o) return o.Lines.Text end, set = function(o, v) o.Lines.Text = v end })
Memo:property("WordWrap", "bool", { default = true })
Memo:property("WantTabs", "bool", { default = false })
Memo:property("WantReturns", "bool", { default = true })
Memo:property("Scrollbars", "int", { default = ssNone })
Memo:method("append", "text line", function(o, line) o.Lines.add(line) end)
Memo:method("clear", "", function(o) o.Lines.clear() end)

function Memo.build(o, ui)
    local s = o[state]
    if not s.editor or s.editor_read_only ~= o.ReadOnly then
        if s.editor then s.editor:drop() end
        s.editor_read_only = o.ReadOnly
        s.editor = wraith:editors():make({ text = o.Lines.Text:gsub("\r\n", "\n"):gsub("\n$", ""), readOnly = o.ReadOnly })
    end
    if not s.editor then return end
    ui:with(with(o)):editor(s.editor, 0):changed(function()
        s.typing = true
        o.Lines.Text = s.editor:text()
        s.typing = false
        fire(o, "OnChange", o)
    end)
end
function Memo.on_destroy(o)
    controls.WinControl.on_destroy(o)
    if o[state].editor then o[state].editor:drop() end
    o[state].editor = nil
end
creates("Memo", Memo, { Width = 150, Height = 90 })

--------------------------------------------------------------------------------------------------
-- Places for others

--- Adds what's in `o`, inset by `side`, and `top` from its top.
local function inside(o, ui, paints, side, top)
    controls.arrange(o, o.Width - 2 * side, o.Height - top - side)
    controls.build(o, ui, o[state].x + side, o[state].y + top, paints)
end
M.inside = inside

local GroupBox = class("GroupBox", controls.CustomControl)
local caption_h = 18

local function group(o, d, at, size)
    local style = graphics.style(o.Font, d:colors().soft)
    local caption = plain(o.Caption)
    fill(o, d, { x = at.x, y = at.y + caption_h / 2 }, { x = size.x, y = size.y - caption_h / 2 })
    local wide = caption == "" and 0 or d:measure(caption, style).x
    local top, bottom, right = at.y + caption_h / 2, at.y + size.y, at.x + size.x
    local color = d:colors().lineStrong
    -- Its line stops for the caption
    local from = caption == "" and at.x or at.x + 6
    d:path({ { x = from, y = top }, { x = at.x, y = top }, { x = at.x, y = bottom }, { x = right, y = bottom }, { x = right, y = top }, { x = from + wide + 8, y = top } }, color, 1, false)
    if caption ~= "" then d:text({ x = from + 4, y = at.y }, caption, style) end
end
GroupBox.paint = group
function GroupBox.build(o, ui, paints) inside(o, ui, paints, 2, caption_h) end
creates("GroupBox", GroupBox, { Width = 185, Height = 105 })

local Panel = class("Panel", controls.CustomControl)
Panel:property("Alignment", "any", { default = 2, changed = touch })
Panel:property("BevelInner", "any", { default = 0, changed = touch })
Panel:property("BevelOuter", "any", { default = 2, changed = touch })
Panel:property("BevelWidth", "int", { default = 1 })
Panel:property("FullRepaint", "bool", { default = true })
function Panel.paint(o, d, at, size)
    fill(o, d, at, size)
    if o.BevelOuter ~= 0 and o.BevelOuter ~= "bvNone" then d:rect(at, size, d:colors().line, 0, 1) end
    if o.Caption ~= "" then controls.write(o, d, at, size, plain(o.Caption), { align = aligns[o.Alignment], middle = true }) end
    if o[state].canvas then graphics.replay(o[state].canvas, d:within(at, size)) end
end
function Panel.build(o, ui, paints) inside(o, ui, paints, 0, 0) end
creates("Panel", Panel, { Width = 170, Height = 50 })

local RadioGroup = class("RadioGroup", GroupBox)
RadioGroup.paint = group
RadioGroup:property("ItemIndex", "int", { default = -1, changed = function(o)
    touch(o)
    fire(o, "OnSelectionChanged", o)
end })
RadioGroup:property("Columns", "int", { default = 1, changed = touch })
RadioGroup:property("Items", "any", {
    get = function(o)
        local s = o[state]
        s.items = s.items or strings.list({}, function() touch(o) end)
        return s.items
    end,
    set = function(o, from) o.Items.assign(from) end,
})
RadioGroup:property("Rows", "int", { get = function(o) return math.ceil(o.Items.Count / math.max(o.Columns, 1)) end })
RadioGroup:property("OnSelectionChanged", "call")
function RadioGroup.build(o, ui)
    local lines, rows, columns = o.Items[state].lines, math.max(o.Rows, 1), math.max(o.Columns, 1)
    local wide, high = (o.Width - 12) // columns, (o.Height - caption_h - 4) // rows
    for i, line in ipairs(lines) do
        local column, row = (i - 1) // rows, (i - 1) % rows
        local at = { x = o[state].x + 6 + column * wide, y = o[state].y + caption_h + row * high, width = wide, height = high }
        ui:with(with(o, { key = "c" .. controls.id_of(o) .. "." .. i, at = at, size = "small" })):toggle(plain(line), o.ItemIndex == i - 1, function()
            o.ItemIndex = i - 1
            fire(o, "OnClick", o)
        end)
    end
end
creates("RadioGroup", RadioGroup, { Width = 185, Height = 105 })

local TabSheet = class("TabSheet", controls.CustomControl)
TabSheet:property("TabVisible", "bool", { default = true, changed = touch })

local PageControl = class("PageControl", controls.CustomControl)
local tabs_h = 36
PageControl:property("TabIndex", "int", { default = 0, changed = function(o)
    touch(o)
    fire(o, "OnChange", o)
end })
PageControl:property("OnChange", "call")
PageControl:property("PageCount", "int", { get = function(o) return #controls.children(o) end })
PageControl:property("Page", "any", { indexed = true, get = function(o, i) return controls.children(o)[i + 1] end })
PageControl:property("ActivePageIndex", "int", { get = function(o) return o.TabIndex end, set = function(o, i) o.TabIndex = i end })
PageControl:property("ActivePage", "any", {
    get = function(o) return controls.children(o)[o.TabIndex + 1] end,
    set = function(o, page)
        for i, one in ipairs(controls.children(o)) do
            if one == page then o.TabIndex = i - 1 end
        end
    end,
})
PageControl:method("addTab", "", function(o)
    local page = controls.make(TabSheet, o)
    page.Parent = o
    return page
end)
PageControl:method("tabRect", "int index", function(o, i)
    local x = 0
    for n, one in ipairs(controls.children(o)) do
        local wide = graphics.width_of(o.Font, one.Caption) + 24
        if n == i + 1 then return { Left = x, Top = 0, Right = x + wide, Bottom = tabs_h } end
        x = x + wide
    end
end)
function PageControl.build(o, ui, paints)
    local pages = controls.children(o)
    local labels, shown, picked = {}, {}, 0
    for i, one in ipairs(pages) do
        if one.TabVisible then
            labels[#labels + 1], shown[#shown + 1] = plain(one.Caption), i - 1
            if i - 1 == o.TabIndex then picked = #shown - 1 end
        end
    end
    if #labels == 0 then return end
    local s = o[state]
    ui:with(with(o, { at = { x = s.x, y = s.y, width = o.Width, height = tabs_h } })):tabs(labels, picked, function(i) o.TabIndex = shown[i + 1] end)
    local page = pages[shown[picked + 1] + 1]
    local p = page[state]
    p.x, p.y, p.left, p.top, p.width, p.height = s.x, s.y + tabs_h, 0, tabs_h, o.Width, o.Height - tabs_h
    inside(page, ui, paints, 0, 0)
end
creates("PageControl", PageControl, { Width = 200, Height = 200 })
define.classes.tabsheet, define.classes.pagecontrol = TabSheet, PageControl

--------------------------------------------------------------------------------------------------
-- How far along something is

local function clamped(o)
    local s = o[state]
    s.position = math.max(math.min(o.Position, o.Max), o.Min)
    touch(o)
end

local ProgressBar = class("ProgressBar", controls.WinControl)
ProgressBar:property("Min", "int", { default = 0, changed = clamped })
ProgressBar:property("Max", "int", { default = 100, changed = clamped })
ProgressBar:property("Position", "int", { default = 0, changed = clamped })
ProgressBar:property("Position2", "int", { get = function(o) return o.Position end, set = function(o, v) o.Position = v end })
ProgressBar:property("Step", "int", { default = 10 })
ProgressBar:method("stepBy", "int by", function(o, by) o.Position = o.Position + by end)
ProgressBar:method("stepIt", "", function(o) o.Position = o.Position + o.Step end)
function ProgressBar.build(o, ui)
    local range = o.Max - o.Min
    ui:with(with(o)):bar(range > 0 and (o.Position - o.Min) / range or 0)
end
creates("ProgressBar", ProgressBar, { Width = 100, Height = 20 })

local TrackBar = class("TrackBar", controls.WinControl)
local function moved(o)
    local before = o[state].told
    clamped(o)
    o[state].told = o.Position
    if before ~= o.Position then fire(o, "OnChange", o) end
end
TrackBar:property("Min", "int", { default = 0, changed = moved })
TrackBar:property("Max", "int", { default = 10, changed = moved })
TrackBar:property("Position", "int", { default = 0, changed = moved })
TrackBar:property("Frequency", "int", { default = 1 })
TrackBar:property("LineSize", "int", { default = 1 })
TrackBar:property("PageSize", "int", { default = 2 })
TrackBar:property("OnChange", "call")
function TrackBar.build(o, ui)
    ui:with(with(o)):slider("", o.Position, { min = o.Min, max = o.Max, step = 1 }, function(to) o.Position = math.floor(to + 0.5) end)
end
creates("TrackBar", TrackBar, { Width = 100, Height = 25 })

--------------------------------------------------------------------------------------------------
-- Pictures

local Image = class("Image", controls.GraphicControl)
Image:property("Stretch", "bool", { default = false })
Image:property("Proportional", "bool", { default = false })
Image:property("Center", "bool", { default = false })
Image:property("Transparent", "bool", { default = false })
Image:property("Picture", "any", {
    get = function(o)
        local s = o[state]
        s.picture = s.picture or graphics.picture(function() touch(o) end)
        return s.picture
    end,
    set = function(o, from) o.Picture.assign(from) end,
})

--- Its picture's, which is as big as this if it has nothing yet.
Image:property("Canvas", "any", {
    get = function(o)
        local of = graphics.graphic(o.Picture)
        if of.Width == 0 then of.Width, of.Height = o.Width, o.Height end
        return of.Canvas
    end,
})
Image:method("loadImageFromFile", "text path", function(o, path) o.Picture.loadFromFile(path) end)

function Image.paint(o, d, at, size)
    local of = graphics.graphic(o.Picture)
    local w, h = of.Width, of.Height
    if w == 0 or h == 0 then return end
    if o.AutoSize then o[state].width, o[state].height = w, h end
    if o.Proportional then
        local scale = math.min(size.x / w, size.y / h)
        if not o.Stretch then scale = math.min(scale, 1) end
        w, h = w * scale, h * scale
    elseif o.Stretch then
        w, h = size.x, size.y
    end
    local x, y = 0, 0
    if o.Center then x, y = (size.x - w) / 2, (size.y - h) / 2 end
    graphics.draw(of, d:within(at, size), { x = x, y = y }, { x = w, y = h })
end
creates("Image", Image, { Width = 90, Height = 90 })

local PaintBox = class("PaintBox", controls.GraphicControl)

--- Drawn from nothing each time it's asked to be.
function PaintBox.prepare(o)
    if o.OnPaint then
        o.Canvas.clear()
        fire(o, "OnPaint", o)
    end
end
function PaintBox.paint(o, d, at, size)
    fill(o, d, at, size)
    graphics.replay(o.Canvas, d:within(at, size))
end
creates("PaintBox", PaintBox, { Width = 105, Height = 105 })

--------------------------------------------------------------------------------------------------
-- A line that's dragged to size what's beside it

local Splitter = class("Splitter", controls.CustomControl)
Splitter:property("MinSize", "int", { default = 30 })
Splitter:property("OnMoved", "call")

--- The one that goes along the same side, right before it.
local function beside(o)
    local by = (o.Align == alTop or o.Align == alBottom) and "Top" or "Left"
    local first = o.Align == alTop or o.Align == alLeft
    local best
    for _, one in ipairs(controls.children(o.Parent)) do
        if one ~= o and one.Visible and one.Align == o.Align and (one[by] < o[by]) == first then
            if not best or (one[by] > best[by]) == first then best = one end
        end
    end
    return best, by == "Top" and "Height" or "Width", by == "Top" and "y" or "x", first and 1 or -1
end

function Splitter.paint(o, d, at, size)
    local s = o[state]
    local grab = d:grabIn(controls.id_of(o), at, size)
    d:rect(at, size, d:colors()[(grab.hovered or grab.held) and "accent" or "line"], 0, 0)
    local one, part, axis, sign = beside(o)
    if not one then return end
    if grab.pressed then s.dragged_from = one[part] + sign * (at[axis] - grab.from[axis]) end
    if not grab.held or not s.dragged_from then return end
    local to = math.max(math.floor(s.dragged_from + sign * (grab.at[axis] - at[axis])), o.MinSize)
    if to == s.dragged_to then return end
    s.dragged_to = to
    wraith:tasks():spawn(function()
        one[part] = to
        fire(o, "OnMoved", o)
    end)
end
creates("Splitter", Splitter, { Width = 5, Height = 100, Align = alLeft })

return M
