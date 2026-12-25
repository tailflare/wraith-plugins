//! Moves static objects, which the game draws from a batch made as the map loads, by its own flag to place one again.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("fdkplugin");
const W = wraith.Wraith;

pub fn Objects(comptime tag: F.FalcomFdk) type {
    return struct {
        const Models = @import("models.zig").Models(tag);
        const Actor = F.FdkPlugin.ObjectActor(tag);
        const Static = F.FdkPlugin.StaticObject;
        const Update = fn (actor: *Actor, dt: f32) callconv(.c) void;

        const has = tag != .YsX;

        /// Daybreak only places them as the map loads.
        const can_move = tag != .Kuro;

        // In `ObjectActor.flags`

        /// Drawn from a batch.
        const is_static: u32 = 0x10;

        /// In several places. Placing it again would put them all in one.
        const has_copies: u32 = 0x8000;

        /// Its next update places it in the batch again.
        const is_stale: u32 = 0x4000_0000;

        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var scene: W.Scene = .none;
        var known: W.EntityData(Static) = .none;

        pub fn start(given: W.Api) void {
            if (!has) return;
            scene = given.scene();
            known = scene.entityData(Static);
            if (known.table == null) return;
            const at: ?*const Update = if (F.FdkPlugin.ObjectActorCalls_table(tag)) |table| @ptrCast(table.update) else null;
            _ = sdk.hooks.add(Update, at, updated, &update, "static objects can't be moved", .{});
        }

        /// Once nothing's edited.
        pub fn stop() void {
            if (!has) return;
            sdk.drop(&update.hook);
            if (known.table != null) known.each(.from(putBack));
            sdk.drop(&known);
        }

        fn putBack(_: W.EntityId, x: *Static) void {
            if (x.isEdited) placeAgain(actorOf(x));
        }

        fn updated(actor: *Actor, dt: f32) callconv(.c) void {
            if (actor.flags & is_static != 0) if (staticOf(actor)) |entity| {
                _ = settle(entity);
            };
            update.original(actor, dt);
        }

        /// In the scene too if Wraith came after the map loaded.
        fn staticOf(actor: *Actor) ?W.EntityId {
            const entity = Models.propOf(actor.model orelse return null) orelse return null;
            if (known.get(entity) == null) {
                known.add(entity, .{ .actor = @ptrCast(actor) }) catch return null;
                if (!canMove(actor)) Models.fix(entity);
            }
            return entity;
        }

        fn canMove(actor: *const Actor) bool {
            return can_move and actor.flags & has_copies == 0;
        }

        /// Has its next update place it, if it's edited or was. Returns its actor then.
        fn settle(entity: W.EntityId) ?*Actor {
            const x = known.get(entity) orelse return null;
            const actor = actorOf(x);
            if (!canMove(actor)) return null;
            const is_edited = scene.components(W.Transform).held(entity) != null or
                scene.components(W.Pose).held(entity) != null or
                scene.components(W.SkeletonOverride).raw(entity) != null;
            if (!is_edited and !x.isEdited) return null;
            x.isEdited = is_edited;
            placeAgain(actor);
            return actor;
        }

        fn placeAgain(actor: *Actor) void {
            _ = @atomicRmw(u32, &actor.flags, .Or, is_stale, .monotonic);
        }

        fn actorOf(x: *const Static) *Actor {
            return @ptrCast(@alignCast(x.actor));
        }

        /// Whether it's one, edited or not. Game thread.
        pub fn whilePaused(entity: W.EntityId) bool {
            if (!has or update.hook.table == null) return false;
            if (known.get(entity) == null) return false;
            if (settle(entity)) |actor| update.original(actor, 0);
            return true;
        }
    };
}
