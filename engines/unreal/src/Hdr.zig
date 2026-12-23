//! Tells Wraith whether the game draws HDR, from its settings. Ported from wraith1's.

const log = @import("log.zig");
const wraith = @import("wraith");
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

var api: W.Api = .none;

// Game thread only from here down

var graphics: W.Graphics = .none;

var hinted: Skry.Owned = .none;
var told: ?bool = null;

/// After the loop's started.
pub fn start(given: W.Api) void {
    if (U.GameUserSettings.GetGameUserSettings_find() == null or U.GameUserSettings.IsHDREnabled_find() == null)
        return log.write(.info, "Unreal's IsHDREnabled isn't there, so Wraith goes by the swap chain for HDR", .{});
    api = given;
    graphics = given.graphics();
}

/// Before the loop stops, on the game thread, as it asks there.
pub fn stop() void {
    if (api.table == null) return;
    var nothing: u8 = 0;
    api.tasks().within(W.Update, .after, .init(&nothing, leave)) catch leave(&nothing);
    api = .none;
}

fn leave(_: *u8) void {
    if (hinted.table != null) hinted.drop();
    hinted = .none;
    told = null;
    graphics = .none;
}

/// From the scene after a look. Game thread only.
pub fn step() void {
    if (graphics.table == null) return;
    const settings = (U.GameUserSettings.GetGameUserSettings().get() catch return) orelse return;
    const on = U.GameUserSettings.IsHDREnabled(settings).get() catch return;
    if (told == on) return;
    told = on;
    const now = graphics.hint(if (on) .hdr10 else .srgb);
    if (hinted.table != null) hinted.drop();
    hinted = now;
    log.write(.info, "The game's HDR is {s}", .{if (on) "on" else "off"});
}
