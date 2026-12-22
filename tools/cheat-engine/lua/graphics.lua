--- Colours, fonts, pictures, and canvases a table draws on. A canvas remembers what's drawn, and each frame draws it again.

local define = require("./define")
local files = require("./files")
local def, class, new, state = define.def, define.class, define.new, define.state

local M = {}

--- A colour as `Ui.Draw`'s, or nil for one that's Windows' own, which the player's theme has instead.
function M.rgba(color)
    if not color or color < 0 or color >= 0x1FFFFFFF then return nil end
    return (color & 0xFF) << 24 | (color & 0xFF00) << 8 | (color >> 8 & 0xFF00) | 0xFF
end

local function changed(o)
    if o[state].touched then o[state].touched() end
end

local Font = class("Font", define.classes.object)
Font:property("Name", "text", { default = "default", changed = changed })
Font:property("Size", "int", { default = 0, changed = changed })
Font:property("Color", "int", { default = clDefault, changed = changed })
Font:property("Style", "any", { default = "[]", changed = changed })
Font:property("Height", "int", {
    get = function(o) return -math.floor(M.pixels(o) + 0.5) end,
    set = function(o, v) o.Size = math.floor(math.abs(v) * 3 / 4 + 0.5) end,
})
Font:method("assign", "any from", function(o, from)
    o.Name, o.Size, o.Color, o.Style = from.Name, from.Size, from.Color, from.Style
end)
def("createFont", "", function() return new(Font) end)

--- How high its letters are, as its size is in points.
function M.pixels(font)
    return font.Size == 0 and 13 or math.abs(font.Size) * 4 / 3
end

--- How `Ui.Draw` writes with it. `usual` is its colour where it has none.
function M.style(font, usual, more)
    local mono = font.Name:lower():find("courier") or font.Name:lower():find("consol")
    local style = { font = mono and "code" or "text", size = M.pixels(font), color = M.rgba(font.Color) or usual }
    for k, v in pairs(more or {}) do style[k] = v end
    return style
end

local Pen = class("Pen", define.classes.object)
Pen:property("Color", "int", { default = clBlack })
Pen:property("Width", "int", { default = 1 })

local Brush = class("Brush", define.classes.object)
Brush:property("Color", "int", { default = clWhite })
Brush:property("Style", "any")

--------------------------------------------------------------------------------------------------
-- Canvases

local Canvas = class("Canvas", define.classes.object)

--- A canvas `size()` big.
function M.canvas(size)
    return new(Canvas, { ops = {}, size = size, x = 0, y = 0, pen = new(Pen), brush = new(Brush), font = new(Font), pixels = {} })
end

--- Draws all that's on it.
function M.replay(o, d)
    for _, op in ipairs(o[state].ops) do op(d) end
end

local function op(o, f)
    local ops = o[state].ops
    ops[#ops + 1] = f
end

local function wipe(o)
    o[state].ops, o[state].pixels = {}, {}
end

--- Whether it's all of the canvas, so what's under it won't show again.
local function covers(o, x1, y1, x2, y2)
    local w, h = o[state].size()
    return x1 <= 0 and y1 <= 0 and x2 >= w and y2 >= h
end

local function box(x1, y1, x2, y2)
    return { x = math.min(x1, x2), y = math.min(y1, y2) }, { x = math.abs(x2 - x1), y = math.abs(y2 - y1) }
end

local function pen(o) return M.rgba(o.Pen.Color) or 0xFF, math.max(o.Pen.Width, 1) end

--- Nil for one that fills nothing.
local function brush(o)
    if o.Brush.Style == 1 or o.Brush.Style == "bsClear" then return nil end
    return M.rgba(o.Brush.Color) or 0xF0F0F0FF
end

Canvas:property("Pen", "any")
Canvas:property("Brush", "any")
Canvas:property("Font", "any")
Canvas:property("Handle", "int", { default = 0 })
Canvas:property("Width", "int", { get = function(o) return (o[state].size()) end })
Canvas:property("Height", "int", { get = function(o) return (select(2, o[state].size())) end })
Canvas:method("clear", "", wipe)
Canvas:method("getClipRect", "", function(o) return { Left = 0, Top = 0, Right = o.Width, Bottom = o.Height } end)
Canvas:method("getPenPosition", "", function(o) return o[state].x, o[state].y end)

local function move(o, x, y) o[state].x, o[state].y = x, y end
Canvas:method("setPenPosition", "int x, int y", move)
Canvas:method("moveTo", "int x, int y", move)

local function line(o, x1, y1, x2, y2)
    local color, width = pen(o)
    op(o, function(d) d:line({ x = x1, y = y1 }, { x = x2, y = y2 }, color, width) end)
    move(o, x2, y2)
end
Canvas:method("line", "int x, int y, int toX, int toY", line)
Canvas:method("lineTo", "int x, int y", function(o, x, y) line(o, o[state].x, o[state].y, x, y) end)

local function rounded(o, x1, y1, x2, y2, rounding)
    local at, size = box(x1, y1, x2, y2)
    local color, width = pen(o)
    local fill = brush(o)
    op(o, function(d)
        if fill then d:rect(at, size, fill, rounding, 0) end
        d:rect(at, size, color, rounding, width)
    end)
end
Canvas:method("rect", "int x, int y, int toX, int toY", function(o, x1, y1, x2, y2) rounded(o, x1, y1, x2, y2, 0) end)
Canvas:method("roundRect", "int x, int y, int toX, int toY, int across, int down", function(o, x1, y1, x2, y2, across, down)
    rounded(o, x1, y1, x2, y2, math.min(across, down) / 2)
end)
Canvas:method("drawFocusRect", "int x, int y, int toX, int toY", function(o, x1, y1, x2, y2)
    local at, size = box(x1, y1, x2, y2)
    op(o, function(d) d:rect(at, size, d:colors().dim, 0, 1) end)
end)
Canvas:method("fillRect", "int x, int y, int toX, int toY", function(o, x1, y1, x2, y2)
    if covers(o, x1, y1, x2, y2) then wipe(o) end
    local at, size = box(x1, y1, x2, y2)
    local fill = brush(o)
    if fill then op(o, function(d) d:rect(at, size, fill, 0, 0) end) end
end)

--- All of it, as what's drawn on it isn't looked at.
Canvas:method("floodFill", "int x, int y, any? color, any? kind", function(o) o.fillRect(0, 0, o.Width, o.Height) end)

Canvas:method("ellipse", "int x, int y, int toX, int toY", function(o, x1, y1, x2, y2)
    local at, size = box(x1, y1, x2, y2)
    local points = {}
    for i = 0, 47 do
        local a = i * math.pi / 24
        points[i + 1] = { x = at.x + size.x / 2 * (1 + math.cos(a)), y = at.y + size.y / 2 * (1 + math.sin(a)) }
    end
    local color, width = pen(o)
    local fill = brush(o)
    op(o, function(d)
        if fill then d:shape(points, fill) end
        d:path(points, color, width, true)
    end)
end)

Canvas:method("gradientFill", "int x, int y, int toX, int toY, int from, int to, int? across", function(o, x1, y1, x2, y2, from, to, across)
    local at, size = box(x1, y1, x2, y2)
    local far = { x = at.x + size.x, y = at.y + size.y }
    local points = { at, { x = far.x, y = at.y }, far, { x = at.x, y = far.y } }
    local stops = { { at = 0, color = M.rgba(from) or 0xFF }, { at = 1, color = M.rgba(to) or 0xFF } }
    op(o, function(d) d:shade(points, at, across == 1 and points[2] or points[4], stops) end)
end)

local function write(o, x, y, text, room)
    local style = M.style(o.Font, 0xFF, room and { room = room, fit = "cut" })
    local at = { x = x, y = y }
    op(o, function(d) d:text(at, text, style) end)
end
Canvas:method("textOut", "int x, int y, text text", write)
Canvas:method("textRect", "any rect, int x, int y, text text", function(o, rect, x, y, text) write(o, x, y, text, rect.Right - x) end)

--- About as wide as the player's font has it, which only a frame knows.
function M.width_of(font, text) return math.ceil((utf8.len(text) or #text) * M.pixels(font) * 0.52) end
Canvas:method("getTextWidth", "text text", function(o, text) return M.width_of(o.Font, text) end)
Canvas:method("getTextHeight", "text text", function(o) return math.ceil(M.pixels(o.Font) * 1.3) end)

local function pixel_key(x, y) return x << 32 | y & 0xFFFFFFFF end
Canvas:method("setPixel", "int x, int y, int color", function(o, x, y, color)
    o[state].pixels[pixel_key(x, y)] = color
    local rgba = M.rgba(color) or 0xFF
    op(o, function(d) d:rect({ x = x, y = y }, { x = 1, y = 1 }, rgba, 0, 0) end)
end)

--- One that was set, or its picture's.
Canvas:method("getPixel", "int x, int y", function(o, x, y)
    local set = o[state].pixels[pixel_key(x, y)]
    if set then return set end
    local of = o[state].of
    return of and of[state].image and M.pixel(of, x, y) or 0
end)

--------------------------------------------------------------------------------------------------
-- Pictures

local Graphic = class("Graphic", define.classes.object)

--- Draws `of`, a picture with what's drawn on it, at `at` and `size` big.
function M.draw(of, d, at, size)
    local s = of[state]
    if s.picture then d:picture(s.picture, at, size, 0xFFFFFFFF, false) end
    if s.canvas then M.replay(s.canvas, d:within(at, size)) end
end

local function resized(o)
    if o[state].touched then o[state].touched() end
end
Graphic:property("Width", "int", { default = 0, changed = resized })
Graphic:property("Height", "int", { default = 0, changed = resized })
Graphic:property("Transparent", "bool", { default = false })

local function load(o, data)
    local s = o[state]
    local image = wraith:images():decode(data, "rgba8")
    s.data, s.image, s.pixels, s.picture = data, image, nil, image:picture()
    local size = image:info().size
    s.width, s.height = math.floor(size.width), math.floor(size.height)
    if s.canvas then wipe(s.canvas) end
    resized(o)
end
M.load = load

--- One of a loaded picture's, as Windows has colours.
function M.pixel(o, x, y)
    local s = o[state]
    if x < 0 or y < 0 or x >= s.width or y >= s.height then return 0 end
    s.pixels = s.pixels or s.image:pixels()
    local r, g, b = s.pixels:byte((y * s.width + x) * 4 + 1, (y * s.width + x) * 4 + 3)
    return r | g << 8 | b << 16
end

local kinds = { png = "png", bmp = "bmp", tga = "tga" }

--- As a file of `kind`, or the one it was loaded from.
local function encoded(o, kind)
    local s = o[state]
    if not s.image then error("only a picture that was loaded can be saved", 0) end
    if s.canvas and #s.canvas[state].ops > 0 then error("a picture that's been drawn on can't be saved", 0) end
    return kinds[kind] and s.image:encode(kinds[kind]) or s.data
end

local function read(path)
    local data, why = files.read(path)
    return data or error(why, 0)
end

local function save(o, path)
    local ok, why = files.write(path, encoded(o, path:match("%.(%w+)$") and path:match("%.(%w+)$"):lower()))
    if not ok then error(why, 0) end
end

Graphic:method("loadFromFile", "text path", function(o, path) load(o, read(path)) end)
Graphic:method("saveToFile", "text path", save)

local Raster = class("RasterImage", Graphic)
Raster:property("PixelFormat", "int", { default = 7 })
Raster:property("TransparentColor", "int", { default = clNone })
Raster:property("Canvas", "any", {
    get = function(o)
        local s = o[state]
        if not s.canvas then
            s.canvas = M.canvas(function() return o.Width, o.Height end)
            s.canvas[state].of = o
        end
        return s.canvas
    end,
})
Raster:method("loadFromStream", "any stream, int? size", function(o, stream) load(o, stream.DataString) end)
Raster:method("saveToStream", "any stream", function(o, stream) stream.DataString = encoded(o) end)

local function maker(name, class_name)
    local made = class(class_name, Raster)
    def(name, "int? width, int? height", function(width, height) return new(made, { width = width or 0, height = height or 0 }) end)
    return made
end
local Bitmap = maker("createBitmap", "Bitmap")
maker("createPNG", "PortableNetworkGraphic")
maker("createJpeg", "JpegImage")
maker("createIcon", "Icon")

local Picture = class("Picture", define.classes.object)
M.Picture = Picture

--- Its picture, whatever kind that is.
local function graphic(o)
    local s = o[state]
    if not s.graphic then
        s.graphic = new(Bitmap, { width = 0, height = 0 })
        s.graphic[state].touched = function() changed(o) end
    end
    return s.graphic
end
M.graphic = graphic

local function assign(o, from)
    o[state].graphic = define.is(from, Picture) and graphic(from) or from
    if from then graphic(o)[state].touched = function() changed(o) end end
    changed(o)
end
for _, name in ipairs({ "Graphic", "Bitmap", "PNG", "Jpeg", "Icon" }) do Picture:property(name, "any", { get = graphic, set = assign }) end
Picture:method("assign", "any from", assign)
Picture:method("loadFromFile", "text path", function(o, path) load(graphic(o), read(path)) end)
Picture:method("loadFromStream", "any stream, any? kind", function(o, stream) load(graphic(o), stream.DataString) end)
Picture:method("saveToFile", "text path", function(o, path) save(graphic(o), path) end)
function M.picture(touched) return new(Picture, { touched = touched }) end
def("createPicture", "", function() return M.picture() end)

Canvas:method("draw", "int x, int y, any graphic", function(o, x, y, of)
    op(o, function(d) M.draw(of, d, { x = x, y = y }, { x = of.Width, y = of.Height }) end)
end)
Canvas:method("drawWithMask", "int x, int y, any graphic", function(o, x, y, of) o.draw(x, y, of) end)
Canvas:method("stretchDraw", "any rect, any graphic", function(o, rect, of)
    local at, size = box(rect.Left, rect.Top, rect.Right, rect.Bottom)
    op(o, function(d) M.draw(of, d, at, size) end)
end)

--- Copies all that's on `from` as it is now, moved but not stretched.
Canvas:method("copyRect", "int x, int y, int toX, int toY, any from, int fromX, int fromY, int fromToX, int fromToY", function(o, x1, y1, x2, y2, from, sx, sy)
    if covers(o, x1, y1, x2, y2) and from ~= o then wipe(o) end
    local at, size = box(x1, y1, x2, y2)
    local ops, of = table.move(from[state].ops, 1, #from[state].ops, 1, {}), from[state].of
    op(o, function(d)
        local part = d:within(at, size):within({ x = -sx, y = -sy }, { x = sx + size.x, y = sy + size.y })
        if of and of[state].picture then part:picture(of[state].picture, { x = 0, y = 0 }, { x = of.Width, y = of.Height }, 0xFFFFFFFF, false) end
        for _, one in ipairs(ops) do one(part) end
    end)
end)

local ImageList = class("ImageList", define.classes.object)
ImageList:property("Width", "int", { default = 16 })
ImageList:property("Height", "int", { default = 16 })
ImageList:property("Count", "int", { get = function(o) return #o[state].images end })
ImageList:method("add", "any graphic, any? mask", function(o, of)
    local images = o[state].images
    images[#images + 1] = of
    return #images - 1
end)
ImageList:method("draw", "any canvas, int x, int y, int index", function(o, canvas, x, y, i)
    if o[state].images[i + 1] then canvas.draw(x, y, o[state].images[i + 1]) end
end)
ImageList:method("getBitmap", "int index, any graphic", function(o, i, to)
    local from = o[state].images[i + 1] or error(("there's no picture %d"):format(i), 0)
    for k, v in pairs({ data = from[state].data or false, image = from[state].image or false, picture = from[state].picture or false }) do to[state][k] = v or nil end
    to.Width, to.Height = from.Width, from.Height
end)
def("createImageList", "", function() return new(ImageList, { images = {} }) end)

--- What a window's shape is made of. Every window here is a box, so it's only held.
local Region = class("Region", define.classes.object)
Region:method("addRectangle", "int x, int y, int toX, int toY", function() end)
Region:method("addPolygon", "any points", function() end)
def("createRegion", "", function() return new(Region) end)

return M
