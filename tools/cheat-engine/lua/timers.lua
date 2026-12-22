--- Timers, threads and waiting. Each timer and thread is a task, which ends with the file.

local define = require("./define")
local controls = require("./controls")
local def, class, new, state = define.def, define.class, define.new, define.state
local guarded = define.guarded

local tasks = wraith:tasks()

--------------------------------------------------------------------------------------------------
-- Timers

--- Starts it from now, if it's on. One that was waiting sees it isn't its turn.
local function restart(t)
    local s = t[state]
    s.turn = (s.turn or 0) + 1
    local turn = s.turn
    if s.destroyed or not t.Enabled or not t.OnTimer or t.Interval <= 0 then return end
    tasks:spawn(function()
        while true do
            tasks:delay(t.Interval)
            if s.turn ~= turn then return end
            guarded(t, t.OnTimer, t)
        end
    end)
end

local Timer = class("Timer", controls.Component)
Timer:property("Interval", "int", { default = 1000, changed = restart })
Timer:property("Enabled", "bool", { default = true, changed = restart })
Timer:property("OnTimer", "call", { changed = restart })
function Timer.on_destroy(o)
    controls.Component.on_destroy(o)
    restart(o)
end
function controls.makers.timer(owner) return controls.make(Timer, owner) end

--- Takes how long to wait and what to call once, or an owner and whether it starts on.
def("createTimer", "", function(first, second, ...)
    if type(first) ~= "number" then return controls.make(Timer, first, { enabled = second ~= false }) end
    local t, f, given = new(Timer), define.kinds.call(second), table.pack(...)
    t.Interval = math.max(first, 1)
    t.OnTimer = function()
        t.destroy()
        f(table.unpack(given, 1, given.n))
    end
    return t
end)

--------------------------------------------------------------------------------------------------
-- Threads

--- Which thread's code this is, by coroutine.
local running = setmetatable({}, { __mode = "k" })

local Thread = class("Thread", define.classes.object)
Thread:property("Finished", "bool", { default = false })
Thread:property("Terminated", "bool", { default = false })
Thread:property("Result", "text", { default = "" })
Thread:method("terminate", "", function(o) o[state].terminated = true end)
Thread:method("freeOnTerminate", "bool? on", function() end)
Thread:method("synchronize", "call f", function(_, f, ...) return f(...) end)
Thread:method("queue", "call f", function(_, f, ...) return f(...) end)
Thread:method("waitfor", "", function(o)
    while not o.Finished do tasks:delay(10) end
end)

local function start(o)
    local s = o[state]
    if s.started then return end
    s.started = true
    tasks:spawn(function()
        running[coroutine.running()] = o
        local result = guarded(o, s.f, o, table.unpack(s.given, 1, s.given.n))
        s.result = result ~= nil and tostring(result) or ""
        s.finished = true
    end)
end
Thread:method("resume", "", start)

local function suspended(f, ...)
    return new(Thread, { f = f, given = table.pack(...) })
end

local function started(f, ...)
    local o = suspended(f, ...)
    start(o)
    return o
end
def("createThread", "call f", started)
def("createNativeThread", "call f", started)
def("createThreadNewState", "call f", started)
def("createNativeThreadNewState", "call f", started)
def("createMonoThread", "call f", started)
def("createThreadSuspended", "call f", suspended)
def("createNativeThreadSuspended", "call f", suspended)

def("inMainThread", "", function() return running[coroutine.running()] == nil end)
def("getCurrentThreadObject", "", function() return running[coroutine.running()] end)

-- Scripts take turns, so any thread will do
def("synchronize", "call f", function(f, ...) return f(...) end)
def("queue", "call f", function(f, ...)
    local given = table.pack(...)
    tasks:spawn(function() f(table.unpack(given, 1, given.n)) end)
end)

--------------------------------------------------------------------------------------------------
-- Waiting and the time

def("sleep", "int ms", function(ms) tasks:delay(math.max(ms, 0)) end)
def("processMessages", "", function() tasks:delay(1) end)
def("processMessagesPaintOnly", "", function() tasks:delay(1) end)
def("checkSynchronize", "int? ms", function(ms) tasks:delay(ms or 1) end)
def("getTickCount", "", function() return math.floor(wraith:time():real() * 1000) end)

os.clock = os.clock or function() return wraith:time():real() end
