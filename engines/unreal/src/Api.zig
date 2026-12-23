//! `UnrealPlugin.Api`, what plugins made for one game use of this one.

const PostProcess = @import("PostProcess.zig");
const wraith = @import("wraith");
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Api = @This();

/// The one that's provided.
pub var only: Api = .{};

provided: Skry.Owned = .none,

/// Before Unreal's found, so plugins can ask as they start.
pub fn start(x: *Api, given: W.Api) void {
    x.provided = given.plugins().provide(U.Api, .from(x));
}

/// Plugins using it have stopped by now.
pub fn stop(x: *Api) void {
    if (x.provided.table != null) x.provided.drop();
    x.* = .{};
}

pub fn settings(_: *Api, camera: W.EntityId) ?*U.PostProcessSettings {
    return PostProcess.settingsOf(camera);
}
