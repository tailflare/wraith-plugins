//! The game's actors, as entities in the scene from when they're made until they're freed.

const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Parents = @import("Parents.zig");
const Places = @import("Places.zig");
const Posing = @import("Posing.zig");
const Skeletons = @import("Skeletons.zig");
const Relink = @import("granbluerelink").GranblueRelink;
const W = wraith.Wraith;
const skry = wraith.skry;

const Actors = @This();

/// Lists those already there, on the game's thread.
listing: wraith.Skry.Queue = .none,

const Create = @typeInfo(Relink.createActor_fn).pointer.child;
const Free = @typeInfo(Relink.freeActor_fn).pointer.child;

var created: W.Detour(Create) = .{ .hook = .none, .original = undefined };
var freed: W.Detour(Free) = .{ .hook = .none, .original = undefined };
var scene: W.Scene = .none;
var parents: *Parents = undefined;
var skeletons: *Skeletons = undefined;
var posing: *Posing = undefined;

/// If anything it needs is missing, the scene only has the game, and the log says why.
pub fn start(x: *Actors, wraith_: W.Api, under: *Parents, jointed: *Skeletons, posed: *Posing) void {
    parents = under;
    skeletons = jointed;
    posing = posed;
    scene = wraith_.scene();
    const list = Relink.allActors_find() orelse return;
    const creates = Relink.createActor_find() orelse return;
    const frees = Relink.freeActor_find() orelse return;
    const hooks = wraith_.hooks();
    // Direct, as the game makes and frees many at a time
    hooks.add(Free, frees, .from(onFree), &freed, .{ .direct = true }) catch |err| return failed(wraith_, err);
    hooks.add(Create, creates, .from(onCreate), &created, .{ .direct = true }) catch |err| return failed(wraith_, err);
    // Existing ones, which can only be listed on the game's thread
    x.listing = wraith_.phases().queue(W.Update, .before);
    _ = x.listing.post(.init(list, addAll));
}

fn failed(wraith_: W.Api, err: anyerror) void {
    wraith_.log().write(.err, "can't hook how the game makes and frees objects, so some won't be in the scene");
    wraith_.log().write(.err, rt.explanation(wraith_.runtime(), err));
}

pub fn stop(x: *Actors) void {
    for ([_]W.Hook{ created.hook, freed.hook }) |hook| if (hook.table != null) hook.drop();
    created.hook = .none;
    freed.hook = .none;
    if (x.listing.table != null) x.listing.drop();
    x.* = .{};
}

fn onCreate(system: *u8, name: *skry.String, resource: *u8, info: ?*u8) callconv(.c) ?*Relink.Actor {
    const actor = created.original(system, name, resource, info) orelse return null;
    add(actor);
    return actor;
}

fn onFree(actor: *Relink.Actor) callconv(.c) void {
    posing.remove(actor);
    parents.remove(actor);
    skeletons.remove(actor);
    scene.removeEntity(.of(.{ .pointer = actor }));
    freed.original(actor);
}

fn addAll(list: *Relink.ActorList) void {
    var at = list.first;
    while (at < list.end) : (at += @sizeOf(usize)) {
        if (@as(*const ?*Relink.Actor, @ptrFromInt(at)).*) |actor| add(actor);
    }
}

fn add(actor: *Relink.Actor) void {
    const entity = scene.addEntity(.of(.{ .pointer = actor }));
    scene.components(W.Name).add(entity, .{}) catch {};
    scene.components(W.Transform).add(entity, .{}) catch {};
    scene.components(W.Bounds).add(entity, .{}) catch {};
    if (Places.isCharacter(actor)) scene.components(W.Character).add(entity, .{}) catch {};
    skeletons.add(entity);
    parents.add(actor);
}
