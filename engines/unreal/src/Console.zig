//! Makes Unreal's console for games that ship without one. Ported from wraith1's.

const log = @import("log.zig");
const Reflection = @import("Reflection.zig");
const Scene = @import("Scene.zig");
const U = @import("unrealplugin").UnrealPlugin;

var ready: bool = false;

/// The `Console` class, for an engine with no `ConsoleClass`.
var console_class: ?*U.Object = null;

/// Game thread only.
var done: bool = false;

/// After the loop's started.
pub fn start(reflection: *const Reflection) void {
    if (U.GameViewportClient.ViewportConsole_place_find() == null or U.GameplayStatics.SpawnObject_find() == null)
        return log.write(.info, "Unreal's viewport console or SpawnObject isn't there, so a game with no console doesn't get one", .{});
    var found: [1]usize = undefined;
    reflection.findIn("/Script/Engine", &.{"Console"}, &found);
    console_class = @ptrFromInt(found[0]);
    ready = true;
}

pub fn stop() void {
    ready = false;
}

/// After the scene's look, once there's a world. Game thread only.
pub fn step(world: usize) void {
    if (!ready or done or world == 0) return;
    const at = Scene.viewportNow();
    if (at == 0) return;
    const viewport: *U.GameViewportClient = @ptrFromInt(at);
    done = true;
    if (viewport.ViewportConsole() != null) return;
    const engine: *U.Engine = @ptrFromInt(Scene.engineNow());
    const class = engine.ConsoleClass() orelse console_class orelse return log.write(.info, "The game has no console, and no console class to make one of", .{});
    const made = U.GameplayStatics.SpawnObject(class, @ptrCast(viewport)).get() catch null;
    viewport.ViewportConsole_set(made orelse return log.write(.warn, "Couldn't make the game a console", .{}));
    log.write(.info, "The game had no console, so it has one now, opened by its console key, usually ` or ~", .{});
}
