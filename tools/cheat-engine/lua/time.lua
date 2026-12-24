--- The date, and how fast the game runs.

local define = require("./define")
local native = require("./native")
local def = define.def

--------------------------------------------------------------------------------------------------
-- Dates, by days since 1970

--- The days before `year-month-day`, by years that start in March.
local function days_of(year, month, day)
    -- Months past the ends carry into years
    year, month = year + (month - 1) // 12, (month - 1) % 12 + 1
    if month <= 2 then year = year - 1 end
    local era, of_year = year // 400, (153 * ((month + 9) % 12) + 2) // 5 + day - 1
    local of_era = year % 400
    return era * 146097 + of_era * 365 + of_era // 4 - of_era // 100 + of_year - 719468
end

local function date_of(days)
    days = days + 719468
    local era, day = days // 146097, days % 146097
    local year = (day - day // 1460 + day // 36524 - day // 146096) // 365
    local of_year = day - (365 * year + year // 4 - year // 100)
    local month = (5 * of_year + 2) // 153
    local whole = month < 10 and month + 3 or month - 9
    return year + era * 400 + (whole <= 2 and 1 or 0), whole, of_year - (153 * month + 2) // 5 + 1
end

local day_length = 86400

--- Seconds since 1970, in UTC.
local function utc()
    return native.with_memory(8, function(at)
        native.windows("kernel32.dll", "GetSystemTimeAsFileTime", at)
        return readQword(at) // 10000000 - 11644473600
    end)
end

local function local_seconds()
    local d = wraith:time():date()
    return days_of(d.year, d.month, d.day) * day_length + d.hour * 3600 + d.minute * 60 + d.second
end

--- How far ahead of UTC the clock is, to the quarter hour. As it is now, for other dates too.
local offset
local function ahead()
    offset = offset or (local_seconds() - utc() + 450) // 900 * 900
    return offset
end

function os.time(t)
    if not t then return utc() end
    local function part(name, default)
        return math.tointeger(tonumber(t[name] or default)) or error(("field '%s' missing in date table"):format(name), 3)
    end
    local days = days_of(part("year"), part("month"), part("day"))
    return days * day_length + part("hour", 12) * 3600 + part("min", 0) * 60 + part("sec", 0) - ahead()
end

function os.difftime(a, b) return (a - (b or 0)) + 0.0 end

local week = { "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }
local months = {
    "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December",
}

local codes = {
    a = function(d) return week[d.wday]:sub(1, 3) end,
    A = function(d) return week[d.wday] end,
    b = function(d) return months[d.month]:sub(1, 3) end,
    B = function(d) return months[d.month] end,
    c = "%a %b %d %H:%M:%S %Y",
    d = function(d) return ("%02d"):format(d.day) end,
    D = "%m/%d/%y",
    F = "%Y-%m-%d",
    H = function(d) return ("%02d"):format(d.hour) end,
    I = function(d) return ("%02d"):format((d.hour - 1) % 12 + 1) end,
    j = function(d) return ("%03d"):format(d.yday) end,
    m = function(d) return ("%02d"):format(d.month) end,
    M = function(d) return ("%02d"):format(d.min) end,
    n = function() return "\n" end,
    p = function(d) return d.hour < 12 and "AM" or "PM" end,
    r = "%I:%M:%S %p",
    R = "%H:%M",
    S = function(d) return ("%02d"):format(d.sec) end,
    t = function() return "\t" end,
    T = "%H:%M:%S",
    w = function(d) return tostring(d.wday - 1) end,
    x = "%m/%d/%y",
    X = "%H:%M:%S",
    y = function(d) return ("%02d"):format(d.year % 100) end,
    Y = function(d) return tostring(d.year) end,
    ["%"] = function() return "%" end,
}

local function written(format, d)
    return (format:gsub("%%(.)", function(c)
        local code = codes[c] or error(("invalid conversion specifier '%%%s'"):format(c), 4)
        return type(code) == "string" and written(code, d) or code(d)
    end))
end

function os.date(format, at)
    format = format or "%c"
    at = at and define.kinds.int(at) or utc()
    if format:sub(1, 1) == "!" then format = format:sub(2) else at = at + ahead() end
    local days, second = at // day_length, at % day_length
    local year, month, day = date_of(days)
    local d = {
        year = year, month = month, day = day, hour = second // 3600, min = second // 60 % 60, sec = second % 60,
        wday = (days + 4) % 7 + 1, yday = days - days_of(year, 1, 1) + 1, isdst = false,
    }
    if format:find("^%*t") then return d end
    return written(format, d)
end

def("getTimeStamp", "", function() return os.date("%H:%M:%S") end)

--- Calendar days count from December 30, 1899.
local calendar_start = days_of(1899, 12, 30)

local function calendar_days(text)
    local year, month, day = text:match("^%s*(%d+)-(%d+)-(%d+)")
    if not year then error("a date like 2020-01-31, not " .. text, 0) end
    return days_of(math.tointeger(tonumber(year)), math.tointeger(tonumber(month)), math.tointeger(tonumber(day))) - calendar_start
end
def("calendarDateToNumber", "text date", calendar_days)
def("calendarNumberToDate", "int days", function(days) return ("%04d-%02d-%02d"):format(date_of(days + calendar_start)) end)
def("calendarDiffDays", "text first, text second", function(a, b) return calendar_days(a) - calendar_days(b) end)

--------------------------------------------------------------------------------------------------
-- Speed

--- The game itself, which is its own parent, if its speed can be set.
local function game_in(view)
    local game
    for _, e in ipairs(view:entities()) do
        if e.entity == e.parent then game = e.entity end
    end
    for _, e in ipairs(view:havingNamed("Wraith.SpeedRange")) do
        if e == game then return game end
    end
end

local speed = 1.0

def("speedhack_setSpeed", "number to", function(to)
    local scene = wraith:scene()
    local view <close> = scene:view()
    local game = game_in(view) or error("Wraith can't change this game's speed", 0)
    speed = to
    if to == 1 then return scene:removeNamed(game, "Wraith.Speed") end
    scene:setNamed(game, "Wraith.Speed", "simulation", { number = to })
end)
def("speedhack_getSpeed", "", function() return speed end)
