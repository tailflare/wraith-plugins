//! The camera, right after its manager places it, so what's edited goes over what the game set.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const places = @import("places.zig");
const F = @import("fdkplugin");
const Look = @import("look.zig").Look;
const Time = @import("time.zig").Time;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Lens = F.FdkPlugin.CameraLens;
const io = sdk.io;

pub fn Camera(comptime tag: F.FalcomFdk) type {
    return struct {
        const Self = @This();
        const GameCamera = F.FdkPlugin.Camera(tag);

        /// Ys X's camera places itself, and the others' manager has one of its controllers do it.
        const places_itself = tag == .YsX;

        const Owner = if (places_itself) GameCamera else F.FdkPlugin.CameraManager(tag);
        const has_shift = @hasField(GameCamera, "shiftX");
        const edited = [_][]const u8{ "eye", "target", "up", "fov", "roll", "near" } ++ (if (has_shift) [_][]const u8{ "shiftX", "shiftY" } else [_][]const u8{});
        const Saved = places.Saved(GameCamera, &edited);

        /// Sky's cutscene controller, which goes at the world's speed.
        const cutscene: ?i32 = switch (tag) {
            .Sora1, .Sora2 => 1,
            else => null,
        };

        const Apply = sdk.hooks.FnOf(@TypeOf(if (places_itself) GameCamera.place_find() else Owner.apply_find()));
        var hook: W.Detour(Apply) = .{ .hook = .none, .original = undefined };

        /// The camera that's drawn, whichever that is.
        pub var entity: W.EntityId = undefined;

        var scene: W.Scene = .none;
        var writing: W.ProvidedPhase = .none;
        var active: Skry.Owned = .none;
        var names: W.ComponentMap(W.Name) = .none;
        var spots: W.ComponentMap(W.Transform) = .none;
        var cameras: W.ComponentMap(W.Camera) = .none;
        var lenses: W.ComponentMap(Lens) = .none;
        var lacking: Skry.Owned = .none;

        // Game thread only

        /// The one it's placing.
        var placing: ?*GameCamera = null;

        var saved: ?Saved = null;

        /// What it last placed, for while the world's stopped.
        var last: ?struct { owner: *Owner, index: i32 } = null;

        /// As it was last placed, edits and all, as it may be gone by a read. Under `lock`.
        var drawn: ?GameCamera = null;

        var lock: std.Io.Mutex = .init;

        pub fn start(given: W.Api) void {
            scene = given.scene();
            writing = given.phases().provide(F.FdkPlugin.WriteCamera);
            if (writing.table == null) return;
            entity = scene.addEntity(.of(.{ .text = .from("camera") }));
            names = scene.components(W.Name).map(.from(readName));
            names.add(entity, .{}) catch {};
            spots = scene.components(W.Transform).map(.from(readPlace));
            cameras = scene.components(W.Camera).map(.from(readCamera));
            lenses = scene.components(Lens).map(.from(readLens));
            if (!has_shift) lacking = scene.components(Lens).lacks(&.{ .from("shiftAcross"), .from("shiftUp") });
            follow() catch given.log().write(.err, "edits to the camera can't be put in the game");
            Look(tag).join(entity);
            active = scene.pushActiveCamera(entity);
            const at = if (places_itself) GameCamera.place_find() else Owner.apply_find();
            _ = sdk.hooks.add(Apply, at, if (places_itself) placedItself else placed, &hook, "the camera can't be seen or moved", .{});
        }

        /// Before anything's added. Look focuses from where the camera's put, so that's `on`.
        fn follow() W.SceneError.Error!void {
            const Phase = F.FdkPlugin.WriteCamera;
            if (spots.table == null or cameras.table == null or lenses.table == null) return error.Failed;
            try spots.apply(Phase, .before, .from(writePlace));
            try cameras.apply(Phase, .before, .from(writeCamera));
            try lenses.apply(Phase, .before, .from(writeLens));
            try spots.add(entity, .{ .held = .onTop });
            try cameras.add(entity, .{ .held = .onTop });
            try lenses.add(entity, .{ .held = .onTop });
        }

        pub fn stop() void {
            sdk.drop(&hook.hook);
            sdk.drop(&active);
            sdk.drop(&spots);
            sdk.drop(&cameras);
            sdk.drop(&lenses);
            sdk.drop(&lacking);
            sdk.drop(&names);
            sdk.drop(&writing);
            if (saved) |x| if (last) |l| if (cameraOf(l.owner) == x.at) {
                x.putBack();
                workOut(x.at);
            };
            saved = null;
            last = null;
            drawn = null;
        }

        fn cameraOf(owner: *Owner) ?*GameCamera {
            return if (places_itself) owner else owner.camera;
        }

        fn placedItself(camera: *GameCamera, dt: f32) callconv(.c) void {
            place(camera, dt, 0);
        }

        fn placed(manager: *Owner, dt: f32, index: i32) callconv(.c) void {
            place(manager, dt, index);
        }

        /// The world's stopped, and `dt` is the real time.
        pub fn whilePaused(dt: f32) void {
            const l = last orelse return;
            place(l.owner, if (l.index == cutscene) 0 else dt, l.index);
        }

        fn place(owner: *Owner, dt: f32, index: i32) void {
            last = .{ .owner = owner, .index = index };
            if (saved) |x| if (cameraOf(owner) == x.at) x.putBack();
            saved = null;
            const own = if (index == cutscene) dt else Time(tag).unslowedCamera(dt);
            if (places_itself) hook.original(owner, own) else hook.original(owner, own, index);
            const camera = cameraOf(owner) orelse return;
            var x: Saved = .init(camera);
            write(camera);
            x.now = camera.*;
            saved = x;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            drawn = camera.*;
        }

        /// Puts edits on it, or shows another in its place.
        fn write(camera: *GameCamera) void {
            placing = camera;
            defer placing = null;
            writing.begin();
            defer writing.end();
            defer Look(tag).note(camera);
            const from = scene.drawnFrom(entity);
            if (from == entity) return;
            if (scene.components(W.Transform).raw(from)) |to| putAt(camera, to);
            if (scene.components(W.Camera).raw(from)) |to| camera.fov = @floatCast(to.fov);
            workOut(camera);
        }

        /// The one being placed, on its thread.
        pub fn placingNow() ?*const GameCamera {
            return placing;
        }

        fn workOut(camera: *GameCamera) void {
            @as(*F.FdkPlugin.CameraMatrices, @ptrCast(@alignCast(camera))).update();
        }

        fn putAt(camera: *GameCamera, to: W.Transform) void {
            // As far ahead as it was, as the game may depend on that
            const aim = scene.aimOf(entity, to, @max(camera.target.sub(camera.eye).cast(f64).length(), 0.01));
            camera.eye = aim.eye.cast(f32);
            camera.target = aim.target.cast(f32);
            camera.up = aim.up.cast(f32);
            camera.roll = 0;
        }

        /// The one being placed on its thread, or as it was last.
        fn now() ?GameCamera {
            if (placing) |x| return x.*;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            return drawn;
        }

        fn readName(is: W.EntityId, into: *W.Name) bool {
            if (is != entity) return false;
            into.text = .from("Camera");
            return true;
        }

        fn readPlace(_: W.EntityId, into: *W.Transform) bool {
            const x = now() orelse return false;
            into.* = places.placeOf(x.view.cast(f64).inverse() orelse return false);
            into.scale = .one;
            return true;
        }

        fn writePlace(_: W.EntityId, to: W.Transform) W.SceneError.Error!void {
            const x = placing orelse return error.NotFound;
            putAt(x, to);
            workOut(x);
        }

        fn readCamera(_: W.EntityId, into: *W.Camera) bool {
            const x = now() orelse return false;
            into.* = .{ .view = x.view.cast(f64), .projection = x.projection.cast(f64), .fov = x.fov, .near = x.near, .far = x.far };
            return true;
        }

        fn writeCamera(_: W.EntityId, to: W.Camera) W.SceneError.Error!void {
            const x = placing orelse return error.NotFound;
            x.fov = @floatCast(to.fov);
            workOut(x);
        }

        fn readLens(_: W.EntityId, into: *Lens) bool {
            const x = now() orelse return false;
            into.* = .{ .nearClip = x.near };
            if (has_shift) {
                into.shiftAcross = x.shiftX;
                into.shiftUp = x.shiftY;
            }
            return true;
        }

        fn writeLens(_: W.EntityId, to: Lens) W.SceneError.Error!void {
            const x = placing orelse return error.NotFound;
            x.near = to.nearClip;
            if (has_shift) {
                x.shiftX = to.shiftAcross;
                x.shiftY = to.shiftUp;
            }
            workOut(x);
        }
    };
}
