//! Makes Unreal's console for games that ship without one.

const sdk = @import("wraith_sdk");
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
        return sdk.log.write(.info, "Unreal's viewport console or SpawnObject isn't there, so a game with no console doesn't get one", .{});
    console_class = @ptrFromInt(reflection.objectIn("/Script/Engine", "Console"));
    ready = true;
}

pub fn stop() void {
    ready = false;
}

/// After the scene's look, once there's a world. Game thread only.
pub fn step(world: ?*U.World) void {
    if (!ready or done or world == null) return;
    const viewport = Scene.viewportNow() orelse return;
    const engine = Scene.engineNow() orelse return;
    done = true;
    if (viewport.ViewportConsole() != null) return;
    const class = engine.ConsoleClass() orelse console_class orelse return sdk.log.write(.info, "The game has no console, and no console class to make one of", .{});
    const made = U.GameplayStatics.SpawnObject(class, @ptrCast(viewport)).get() catch null;
    viewport.ViewportConsole_set(made orelse return sdk.log.write(.warn, "Couldn't make the game a console", .{}));
    sdk.log.write(.info, "The game had no console, so it has one now, opened by its console key, usually ` or ~", .{});
}
