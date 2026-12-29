//! World speed, through the game's slow rate group that everyone is in, and actor speed, through each actor's own.

const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Relink = @import("granbluerelink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Speed = @This();

/// The player's party, with everyone else's inside it. The camera uses the one before it, so it isn't slowed.
const everyone = 1;

/// Of normal, 0 while it's paused. Set from a task, and read in the game's update.
ours: f32 = 1,

tasks: W.Tasks = .none,
scene: W.Scene = .none,
actors: ?*Relink.ActorList = null,

/// Of actors with their own speed. Game thread only, like everything below.
paces: W.EntityData(Pace) = .none,

/// How many of the actors have been looked at for a rate of their own, going round.
looked: usize = 0,

update: Relink.updateSlowRates_fn = undefined,

hook: W.Hook = .none,
applied: Skry.Owned = .none,
ranges: Skry.Owned = .none,

const Pace = Relink.Pace;

/// The least the game has a step be.
const least_step = 1e-5;

/// How many actors are looked at in an update, so all of them are within about a second.
const looks = 256;

/// If anything it needs is missing, speeds do nothing, and the log says why.
pub fn start(s: *Speed, given: W.Api) void {
    s.tasks = given.tasks();
    s.scene = given.scene();
    s.actors = Relink.allActors_find();
    s.scene.components(Relink.SlowRateManager).add(W.game_entity, .{}) catch {};
    s.update = Relink.updateSlowRates_find() orelse return;
    const call = Relink.slowRatesCall_find() orelse return;
    // Replaces the call, as the called function can't be hooked
    s.hook = given.hooks().mid(call, .init(s, updating), .{ .replace = 5, .direct = true }) catch |err| {
        given.log().write(.err, "can't hook the game's slow motion, so its speed can't be changed");
        given.log().write(.err, rt.explanation(given.runtime(), err));
        return;
    };
    s.paces = s.scene.entityData(Pace);
    if (s.paces.table == null) return;
    s.applied = s.scene.components(W.Speed).apply(.init(s, apply));
    s.ranges = s.scene.components(W.SpeedRange).map(.from(readRange)).asOwned();
    s.scene.components(W.SpeedRange).add(W.game_entity, .{}) catch {};
}

pub fn stop(s: *Speed) void {
    s.ranges.drop();
    s.applied.drop();
    // Waits for the current update
    s.hook.drop();
    if (s.paces.table != null) s.paces.each(.from(putBack));
    s.paces.drop();
    s.* = .{};
}

/// Applied on the game's thread for actors. Anything without a rate has no `SpeedRange`.
fn apply(s: *Speed, entity: W.EntityId, value: ?W.Speed) !void {
    const given: ?W.Speed = value;
    const asked: W.Speed = given orelse .{};
    const to: f32 = if (asked.paused) 0 else @floatCast(@max(asked.simulation, 0));
    if (entity == W.game_entity) return @atomicStore(f32, &s.ours, to, .monotonic);
    var change: Change = .{ .speed = s, .entity = entity, .to = if (given != null) to else null };
    s.tasks.within(W.Update, .before, .init(&change, Change.run)) catch return error.Failed;
    return change.result;
}

/// An actor's new rate, or null for the game's.
const Change = struct {
    speed: *Speed,
    entity: W.EntityId,
    to: ?f32,
    result: W.SceneError.Error!void = {},

    fn run(c: *Change) void {
        c.result = c.put();
    }

    fn put(c: *Change) W.SceneError.Error!void {
        const paces = &c.speed.paces;
        const x = paces.get(c.entity) orelse return if (c.to) |to| paces.add(c.entity, .{ .speed = to }) catch error.Failed;
        if (c.to) |to| {
            x.speed = to;
            return;
        }
        putBack(c.entity, x);
        paces.remove(c.entity);
    }
};

fn readRange(_: W.EntityId, into: *W.SpeedRange) bool {
    into.* = .{};
    return true;
}

fn updating(s: *Speed, _: *W.Cpu) void {
    if (s.paces.table != null) s.paces.each(.from(putBack));
    s.updateWorld();
    if (s.paces.table != null) s.paces.each(.init(s, pace));
    s.look();
}

/// The rate's the game's own again once it's gone by it.
fn updateWorld(s: *Speed) void {
    const ours = @atomicLoad(f32, &s.ours, .monotonic);
    if (ours == 1) return s.update();
    const manager = Relink.SlowRateManager.instance() orelse return s.update();
    const group = &manager.groups[everyone];
    const rate = group.rate;
    group.rate = rate * ours;
    s.update();
    group.rate = rate;
    group.lastRate = rate;
}

/// Sets its rate too until the next update, as what it holds copies that.
fn pace(s: *Speed, entity: W.EntityId, x: *Pace) void {
    if (x.speed == 1) return;
    if (x.actor == null) x.actor = s.actorOf(entity);
    const rate = (x.actor orelse return).rate orelse return;
    x.was = rate.rate;
    rate.rate *= x.speed;
    x.now = .from(rate.rate);
    rate.step = @max(rate.step * x.speed, least_step);
}

/// Its own again, unless the game's given it another since.
fn putBack(_: W.EntityId, x: *Pace) void {
    const now = x.now.get() orelse return;
    x.now = .none;
    const rate = (x.actor orelse return).rate orelse return;
    if (rate.rate == now) rate.rate = x.was;
}

/// Null if it's something else.
fn actorOf(s: *Speed, entity: W.EntityId) ?*Relink.Actor {
    const handle = s.scene.fromId(entity) orelse return null;
    const is: *Relink.Actor = switch (handle.get() orelse return null) {
        .pointer => |p| @ptrCast(@alignCast(p)),
        else => return null,
    };
    return for (s.all()) |actor| {
        if (actor == is) break is;
    } else null;
}

/// It changes only in the game's update.
fn all(s: *const Speed) []const ?*Relink.Actor {
    const list = s.actors orelse return &.{};
    if (list.first == 0) return &.{};
    return @as([*]const ?*Relink.Actor, @ptrFromInt(list.first))[0 .. (list.end - list.first) / @sizeOf(usize)];
}

/// Adds `SpeedRange` to a few actors per update, as they get their rate some time after they're made.
fn look(s: *Speed) void {
    const those = s.all();
    for (0..@min(looks, those.len)) |_| {
        if (s.looked >= those.len) s.looked = 0;
        defer s.looked += 1;
        const actor = those[s.looked] orelse continue;
        if (actor.rate == null) continue;
        s.scene.components(W.SpeedRange).add(s.scene.fromHandle(.of(.{ .pointer = actor })), .{}) catch {};
    }
}
