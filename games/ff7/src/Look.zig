//! Each game's own post-processing on every camera, in place of Unreal's.

const wraith = @import("wraith");
const FF7 = @import("ff7").FF7;
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// `T` by its `Maps` on `Settings`, which is what this game has Unreal's as.
pub fn Look(comptime T: type, comptime Settings: type) type {
    return struct {
        const Self = @This();

        unreal: U.Api = .none,
        map: W.ComponentMap(T) = .none,
        finding: Skry.Owned = .none,
        hiding: Skry.Owned = .none,
        watching: Skry.Owned = .none,

        pub fn start(l: *Self, given: W.Api, unreal: U.Api) W.SceneError.Error!void {
            const scene = given.scene();
            l.unreal = unreal;
            l.finding = scene.objects(Settings).find(.init(l, settingsOf));
            l.map = scene.components(T).map(.none);
            if (l.map.table == null) return;
            try l.map.apply(U.WriteCamera, .on, .none);
            try l.map.rollback(U.WriteCamera, .before, .none);
            const theirs = U.CameraLook.skry_type.name.slice();
            l.hiding = scene.components(U.CameraLook).hide();
            l.watching = scene.watch(theirs, .init(l, added), .init(l, removed));
            // Those there already
            const view = scene.view();
            defer view.drop();
            for (view.having(theirs)) |camera| l.added(camera);
        }

        pub fn stop(l: *Self) void {
            if (l.map.table != null) l.map.drop();
            for ([_]Skry.Owned{ l.watching, l.finding, l.hiding }) |x| if (x.table != null) x.drop();
            l.* = .{};
        }

        fn added(l: *Self, camera: W.EntityId) void {
            l.map.add(camera, .{ .held = .onTop }) catch {};
        }

        /// It goes with its camera.
        fn removed(_: *Self, _: W.EntityId) void {}

        fn settingsOf(l: *Self, camera: W.EntityId) ?*Settings {
            return @ptrCast(l.unreal.settings(camera) orelse return null);
        }
    };
}

pub const Remake = Look(FF7.RemakeLook, FF7.RemakeSettings);
pub const Rebirth = Look(FF7.RebirthLook, FF7.RebirthSettings);
