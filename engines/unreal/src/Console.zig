//! Makes Unreal's console for games that ship without one. Ported from wraith1's.

const log = @import("log.zig");
const Reflection = @import("Reflection.zig");
const Scene = @import("Scene.zig");
const U = @import("unreal").Unreal;

var ue: ?*const Reflection = null;

/// The `Console` class, for an engine with no `ConsoleClass`.
var console_class: usize = 0;

/// Game thread only.
var done: bool = false;

/// After the loop's started.
pub fn start(reflection: *const Reflection) void {
    if (declared(U.Console.viewportConsole_find) == null or U.GameplayStatics.SpawnObject_find() == null)
        return log.write(.info, "Unreal's viewport console or SpawnObject isn't there, so a game with no console doesn't get one", .{});
    var found: [1]usize = undefined;
    reflection.findIn("/Script/Engine", &.{"Console"}, &found);
    console_class = found[0];
    ue = reflection;
}

pub fn stop() void {
    ue = null;
}

/// After the scene's look, once there's a world. Game thread only.
pub fn step(world: usize) void {
    const r = ue orelse return;
    if (done or world == 0) return;
    const viewport = Scene.viewportNow();
    if (viewport == 0) return;
    done = true;
    const at: *usize = @ptrFromInt(viewport + declared(U.Console.viewportConsole_find).?);
    if (at.* != 0) return;
    const engine_class = if (declared(U.Console.consoleClass_find)) |c| r.mem.live(usize, Scene.engineNow() + c) else 0;
    const class = if (engine_class != 0) engine_class else console_class;
    if (class == 0) return log.write(.info, "The game has no console, and no console class to make one of", .{});
    const made = U.GameplayStatics.SpawnObject(@ptrFromInt(class), @ptrFromInt(viewport)).get() catch null;
    at.* = @intFromPtr(made orelse return log.write(.warn, "Couldn't make the game a console", .{}));
    log.write(.info, "The game had no console, so it has one now, opened by its console key, usually ` or ~", .{});
}

fn declared(find: anytype) ?usize {
    const o = find() orelse return null;
    return if (o.* == 0) null else o.*;
}
