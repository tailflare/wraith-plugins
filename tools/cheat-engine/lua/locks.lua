--- Locks and signals between a table's threads, which take turns but can wait in the middle of something.

local define = require("./define")
local def, class, new, state = define.def, define.class, define.new, define.state

local tasks = wraith:tasks()

--- Waits till `ready` is true, or for `ms` if there is one. False if that ran out.
local function wait_for(ready, ms)
    local till = ms and ms >= 0 and getTickCount() + ms
    while not ready() do
        if till and getTickCount() >= till then return false end
        tasks:delay(1)
    end
    return true
end

--- Takes `s.lock` for this thread, which can already have it.
local function is_free(s) return not s.owner or s.owner == coroutine.running() end
local function take(s) s.owner, s.times = coroutine.running(), (s.times or 0) + 1 end
local function let_go(s)
    if s.owner ~= coroutine.running() then return end
    s.times = s.times - 1
    if s.times == 0 then s.owner = nil end
end

local Section = class("CriticalSection", define.classes.object)
Section:method("enter", "", function(o)
    wait_for(function() return is_free(o[state]) end)
    take(o[state])
end)
Section:method("tryEnter", "", function(o)
    if not is_free(o[state]) then return false end
    take(o[state])
    return true
end)
Section:method("leave", "", function(o) let_go(o[state]) end)
def("createCriticalSection", "", function() return new(Section) end)

local Event = class("Event", define.classes.object)
Event:method("setEvent", "", function(o) o[state].on = true end)
Event:method("resetEvent", "", function(o) o[state].on = false end)
Event:method("waitFor", "int? ms", function(o, ms)
    local s = o[state]
    if not wait_for(function() return s.on end, ms) then return wrTimeout end
    if not s.stays then s.on = false end
    return wrSignaled
end)
def("createEvent", "bool? stays, bool? on", function(stays, on) return new(Event, { stays = stays, on = on }) end)

local Semaphore = class("Semaphore", define.classes.object)
Semaphore:method("acquire", "", function(o)
    wait_for(function() return o[state].count > 0 end)
    o[state].count = o[state].count - 1
end)
Semaphore:method("release", "", function(o) o[state].count = o[state].count + 1 end)
def("createSemaphore", "int count", function(count) return new(Semaphore, { count = count }) end)

local Many = class("MultiReadExclusiveWriteSynchronizer", define.classes.object)
Many:method("beginWrite", "", function(o)
    wait_for(function() return is_free(o[state]) and o[state].readers == 0 end)
    take(o[state])
end)
Many:method("endWrite", "", function(o) let_go(o[state]) end)
Many:method("beginRead", "", function(o)
    wait_for(function() return is_free(o[state]) end)
    o[state].readers = o[state].readers + 1
end)
Many:method("endRead", "", function(o) o[state].readers = o[state].readers - 1 end)
def("createMultiReadExclusiveWriteSynchronizer", "", function() return new(Many, { readers = 0 }) end)
