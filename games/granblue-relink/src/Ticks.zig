//! When the game does its update.

const rt = @import("skry_rt_zig");
const W = @import("wraith").Wraith;
const Skry = @import("wraith").Skry;
const Relink = @import("granbluerelink").GranblueRelink;

const Ticks = @This();

phase: W.ProvidedPhase = .none,
hook: W.Hook = .none,

/// Has the scene read in `ReadScene`.
reads: Skry.Owned = .none,

/// There before the detour's first call.
var provided: W.ProvidedPhase = .none;
const Update = @typeInfo(Relink.update_fn).pointer.child;
var hooked: W.Detour(Update) = undefined;

/// Without it, it's all the game does between two frames. Why is in the log.
pub fn start(t: *Ticks, wraith: W.Api) void {
    const update = Relink.update_find() orelse return;
    t.phase = wraith.phases().provide(W.Update);
    if (t.phase.table == null) return;
    provided = t.phase;
    t.reads = wraith.scene().readIn(Relink.ReadScene, .on);
    // Direct, as the whole game runs inside it, so it stays on the game's stack
    wraith.hooks().add(Update, update, .from(updated), &hooked, .{ .direct = true }) catch |err| {
        wraith.log().write(.err, "can't hook the game's update");
        wraith.log().write(.err, rt.explanation(wraith.runtime(), err));
        return t.stop();
    };
    t.hook = hooked.hook;
}

/// Waits for the current update.
pub fn stop(t: *Ticks) void {
    if (t.hook.table != null) t.hook.drop();
    if (t.reads.table != null) t.reads.drop();
    if (t.phase.table != null) t.phase.drop();
    t.* = .{};
}

fn updated(loop: *u8) callconv(.c) void {
    provided.begin();
    defer provided.end();
    hooked.original(loop);
}
