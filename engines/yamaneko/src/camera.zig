//! The camera. Edits go into copies of what it's built from. Only events and cutscenes slow it with the world.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const places = @import("places.zig");
const F = @import("yamanekoplugin");
const Time = @import("time.zig").Time;
const math = @import("wraith_math").Wraith.Math;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Yama = F.YamanekoPlugin;
const Lens = Yama.CameraLens;
const Mat4d = math.Mat4d;
const Vec4f = math.Vec4f;
const io = sdk.io;

pub fn Camera(comptime tag: F.FalcomYamaneko) type {
    return struct {
        const GameCamera = Yama.Camera(tag);
        const is_nayuta = tag == .Nayuta;

        const Look = sdk.hooks.FnOf(@TypeOf(GameCamera.lookAt_find()));
        const Update = if (is_nayuta) fn () callconv(.c) void else sdk.hooks.FnOf(@TypeOf(GameCamera.update_find()));
        const Settle = if (is_nayuta) sdk.hooks.FnOf(@TypeOf(GameCamera.settle_find())) else fn () callconv(.c) void;
        const Fit = if (is_nayuta) sdk.hooks.FnOf(@TypeOf(Yama.fitToMap_find())) else fn () callconv(.c) void;

        var look: W.Detour(Look) = .{ .hook = .none, .original = undefined };
        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var settle: W.Detour(Settle) = .{ .hook = .none, .original = undefined };
        var fit: W.Detour(Fit) = .{ .hook = .none, .original = undefined };

        var entity: W.EntityId = undefined;
        var scene: W.Scene = .none;
        var writing: W.ProvidedPhase = .none;
        var active: Skry.Owned = .none;
        var names: W.ComponentMap(W.Name) = .none;
        var spots: W.ComponentMap(W.Transform) = .none;
        var cameras: W.ComponentMap(W.Camera) = .none;
        var lenses: W.ComponentMap(Lens) = .none;

        /// What it's built from.
        const Placing = struct {
            camera: *GameCamera,
            eye: Vec4f,
            target: Vec4f,
            roll: f32,
            fov: f32,
            near: f32,

            /// Moved by an edit, so it doesn't shake or look elsewhere.
            is_moved: bool = false,
        };

        /// What the game drew with.
        const Drawn = struct { view: Mat4d, projection: Mat4d, near: f32, far: f32 };

        // Game thread only

        /// The one that's about to be built.
        var placing: ?*Placing = null;

        /// The game's own of the last one, for while the world's stopped.
        var last: ?Placing = null;

        /// The near clip as the game had it, and as it's edited.
        var near: ?struct { camera: *GameCamera, own: f32, with: f32 } = null;

        /// It's being built where an edit put it.
        var is_steered: bool = false;

        /// The game's option for it: what's built over what's asked for.
        var fov_scale: f32 = 1;

        /// Under `lock`.
        var drawn: ?Drawn = null;

        var lock: std.Io.Mutex = .init;

        pub fn start(given: W.Api) void {
            scene = given.scene();
            writing = given.phases().provide(Yama.WriteCamera);
            if (writing.table == null) return;
            entity = scene.addEntity(.of(.{ .text = .from("camera") }));
            names = scene.components(W.Name).map(.from(readName));
            names.add(entity, .{}) catch {};
            spots = scene.components(W.Transform).map(.from(readPlace));
            cameras = scene.components(W.Camera).map(.from(readCamera));
            lenses = scene.components(Lens).map(.from(readLens));
            follow() catch given.log().write(.err, "edits to the camera can't be put in the game");
            active = scene.pushActiveCamera(entity);
            _ = sdk.hooks.add(Look, GameCamera.lookAt_find(), built, &look, "the camera can't be seen or moved", .{});
            if (is_nayuta) {
                _ = sdk.hooks.add(Settle, GameCamera.settle_find(), settled, &settle, "a moved camera is still kept out of walls", .{});
                _ = sdk.hooks.add(Fit, Yama.fitToMap_find(), fitted, &fit, "a moved camera still goes by the map", .{});
            } else _ = sdk.hooks.add(Update, GameCamera.update_find(), updated, &update, "the camera goes at the world's speed", .{});
        }

        fn follow() W.SceneError.Error!void {
            const Phase = Yama.WriteCamera;
            if (spots.table == null or cameras.table == null or lenses.table == null) return error.Failed;
            try spots.apply(Phase, .before, .from(writePlace));
            try cameras.apply(Phase, .before, .from(writeCamera));
            try lenses.apply(Phase, .before, .from(writeLens));
            try spots.add(entity, .{ .held = .onTop });
            try cameras.add(entity, .{ .held = .onTop });
            try lenses.add(entity, .{ .held = .onTop });
        }

        pub fn stop() void {
            sdk.drop(&fit.hook);
            sdk.drop(&settle.hook);
            sdk.drop(&update.hook);
            sdk.drop(&look.hook);
            sdk.drop(&active);
            sdk.drop(&spots);
            sdk.drop(&cameras);
            sdk.drop(&lenses);
            sdk.drop(&names);
            sdk.drop(&writing);
            putNearBack();
            last = null;
            drawn = null;
        }

        // The game's calls

        /// Following the player it gets the times without our speed, and the world theirs back.
        fn updated(camera: *GameCamera, event: i32, mode: i32) callconv(.c) void {
            const world = camera.scene orelse return update.original(camera, event, mode);
            const own = Time(tag).unslowed(world) orelse return update.original(camera, event, mode);
            if (event != 0 or camera.keyframes > 0) return update.original(camera, event, mode);
            const time = world.time;
            const slowed = world.slowedTime;
            world.time = own.time;
            world.slowedTime = own.slowed;
            defer {
                world.time = time;
                world.slowedTime = slowed;
            }
            update.original(camera, event, mode);
        }

        fn built(camera: *GameCamera, eye: *Vec4f, target: *Vec4f, fov: f32, snap: i32) callconv(.c) void {
            build(camera, eye.*, target.*, fov, snap);
        }

        /// Nayuta's steps build it, so while none run it's built from what it was last.
        pub fn whilePaused(field: *Yama.Field(tag)) void {
            const x = last orelse return;
            if (look.hook.table != null and x.camera == &field.camera) build(x.camera, x.eye, x.target, x.fov, 1);
        }

        fn build(camera: *GameCamera, eye: Vec4f, target: Vec4f, fov: f32, snap: i32) void {
            putNearBack();
            var x: Placing = .{ .camera = camera, .eye = eye, .target = target, .roll = camera.roll, .fov = fov, .near = camera.near };
            last = x;
            write(&x);
            if (x.near != camera.near) {
                near = .{ .camera = camera, .own = camera.near, .with = x.near };
                camera.near = x.near;
            }
            if (x.is_moved and !is_nayuta) camera.shake = .init(0, 0, 0, 0);
            const glance = if (is_nayuta) &camera.glanceSteps else &camera.glanceTime;
            const own_glance = glance.*;
            const own_roll = camera.roll;
            if (x.is_moved) glance.* = 0;
            camera.roll = x.roll;
            is_steered = x.is_moved;
            look.original(camera, &x.eye, &x.target, x.fov, snap);
            is_steered = false;
            camera.roll = own_roll;
            if (x.is_moved) glance.* = own_glance;
            const projection = camera.projection.cast(f64);
            if (places.fovOf(projection)) |now| if (x.fov > 0) {
                fov_scale = @floatCast(now / x.fov);
            };
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            drawn = .{ .view = camera.view.cast(f64), .projection = projection, .near = x.near, .far = camera.far };
        }

        /// A moved one stays where it's put. The game eases from here once it's its own again.
        fn settled(camera: *GameCamera, eye: *Vec4f, target: *Vec4f) callconv(.c) void {
            if (is_steered) camera.settled = target.* else settle.original(camera, eye, target);
        }

        fn fitted(unused: u64, eye: *Vec4f, target: *Vec4f) callconv(.c) void {
            if (!is_steered) fit.original(unused, eye, target);
        }

        /// The game's again, but for what it's changed since.
        fn putNearBack() void {
            if (near) |x| if (x.camera.near == x.with) {
                x.camera.near = x.own;
            };
            near = null;
        }

        /// Puts edits on it, or shows another in its place.
        fn write(x: *Placing) void {
            placing = x;
            defer placing = null;
            writing.begin();
            defer writing.end();
            const from = scene.drawnFrom(entity);
            if (from == entity) return;
            if (scene.components(W.Transform).raw(from)) |to| putAt(x, to);
            if (scene.components(W.Camera).raw(from)) |to| x.fov = @as(f32, @floatCast(to.fov)) / fov_scale;
        }

        fn putAt(x: *Placing, to: W.Transform) void {
            // As far ahead as it was, as the game may depend on that
            const aim = scene.aimOf(entity, to, @max(x.target.xyz().sub(x.eye.xyz()).cast(f64).length(), 0.01));
            x.eye = aim.eye.cast(f32).withW(x.eye.w);
            x.target = aim.target.cast(f32).withW(x.target.w);
            x.roll = @floatCast(aim.roll);
            x.is_moved = true;
        }

        fn placeOf(x: *const Placing) W.Transform {
            return scene.placeOf(entity, x.eye.xyz().cast(f64), x.target.xyz().cast(f64), null, x.roll);
        }

        fn lastDrawn() ?Drawn {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            return drawn;
        }

        // For the scene, which has it as it's about to be built, or as it was last

        fn readName(is: W.EntityId, into: *W.Name) bool {
            if (is != entity) return false;
            into.text = .from("Camera");
            return true;
        }

        fn readPlace(_: W.EntityId, into: *W.Transform) bool {
            into.* = if (placing) |x| placeOf(x) else places.placeOfView(scene, entity, (lastDrawn() orelse return false).view) orelse return false;
            return true;
        }

        fn writePlace(_: W.EntityId, to: W.Transform) W.SceneError.Error!void {
            putAt(placing orelse return error.NotFound, to);
        }

        fn readCamera(_: W.EntityId, into: *W.Camera) bool {
            if (placing) |x| {
                const fov = x.fov * fov_scale;
                into.* = .{
                    .view = places.viewOf(scene.aimOf(entity, placeOf(x), 1)) orelse return false,
                    .projection = places.withFov(x.camera.projection.cast(f64), fov),
                    .fov = fov,
                    .near = x.near,
                    .far = x.camera.far,
                };
                return true;
            }
            const x = lastDrawn() orelse return false;
            into.* = .{ .view = x.view, .projection = x.projection, .fov = places.fovOf(x.projection) orelse return false, .near = x.near, .far = x.far };
            return true;
        }

        fn writeCamera(_: W.EntityId, to: W.Camera) W.SceneError.Error!void {
            const x = placing orelse return error.NotFound;
            x.fov = @as(f32, @floatCast(to.fov)) / fov_scale;
        }

        fn readLens(_: W.EntityId, into: *Lens) bool {
            into.* = .{ .nearClip = if (placing) |x| x.near else (lastDrawn() orelse return false).near };
            return true;
        }

        fn writeLens(_: W.EntityId, to: Lens) W.SceneError.Error!void {
            const x = placing orelse return error.NotFound;
            x.near = to.nearClip;
        }
    };
}
