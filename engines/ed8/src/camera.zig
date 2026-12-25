//! The camera. Edits are only on while the game applies it, so it still eases from its own values.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const places = @import("places.zig");
const F = @import("ed8plugin");
const Time = @import("time.zig").Time;
const math = @import("wraith_math").Wraith.Math;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ed8 = F.Ed8Plugin;
const Lens = Ed8.CameraLens;
const Mat4d = math.Mat4d;
const Vec3f = math.Vec3f;
const io = sdk.io;

pub fn Camera(comptime tag: F.FalcomEd8) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const Manager = Ed8.CameraManager(tag);

        /// Where it's eased to and where it's going, where the others have one.
        const has_sets = switch (base) {
            .Cs1, .Cs2, .TokyoXanadu => false,
            else => true,
        };

        const Apply = if (has_sets) sdk.hooks.FnOf(@TypeOf(Manager.applySet_find())) else sdk.hooks.FnOf(@TypeOf(Manager.apply_find()));
        const Move = sdk.hooks.FnOf(@TypeOf(Manager.moveScripted_find()));
        const has_battles = base != .TokyoXanadu;

        const Battle = if (has_battles) sdk.hooks.FnOf(@TypeOf(Ed8.BattleCamera.update_find(tag))) else fn () callconv(.c) void;

        var apply: W.Detour(Apply) = .{ .hook = .none, .original = undefined };
        var move: W.Detour(Move) = .{ .hook = .none, .original = undefined };
        var battle: W.Detour(Battle) = .{ .hook = .none, .original = undefined };

        var entity: W.EntityId = undefined;
        var scene: W.Scene = .none;
        var writing: W.ProvidedPhase = .none;
        var active: Skry.Owned = .none;
        var names: W.ComponentMap(W.Name) = .none;
        var spots: W.ComponentMap(W.Transform) = .none;
        var cameras: W.ComponentMap(W.Camera) = .none;
        var lenses: W.ComponentMap(Lens) = .none;

        /// What it's applied from.
        const Set = struct { eye: Vec3f, target: Vec3f, angles: Vec3f, fov: f32 };

        /// One call of `apply`, where edits are written.
        const Applying = struct {
            manager: *Manager,
            is_eased: bool,
            shakes: bool,
            set: Set,
            near: f32,

            /// Moved by an edit, so it doesn't shake or sway.
            is_moved: bool = false,
        };

        /// What the game drew with.
        const Drawn = struct { place: Mat4d, projection: Mat4d, fov: f32, near: f32, far: f32 };

        // Game thread only

        var applying: ?*Applying = null;

        /// The last one with edits, and what the game had there.
        var edited: ?struct { was: Set, now: Applying } = null;

        /// The near clip as the game had it, and as it's edited.
        var near: ?struct { manager: *Manager, own: f32, with: f32 } = null;

        /// In battle's own update, which has the world's time already.
        var is_battle: bool = false;

        /// Under `lock`.
        var drawn: ?Drawn = null;

        var lock: std.Io.Mutex = .init;

        pub fn start(given: W.Api) void {
            scene = given.scene();
            writing = given.phases().provide(Ed8.WriteCamera);
            if (writing.table == null) return;
            entity = scene.addEntity(.of(.{ .text = .from("camera") }));
            names = scene.components(W.Name).map(.from(readName));
            names.add(entity, .{}) catch {};
            spots = scene.components(W.Transform).map(.from(readPlace));
            cameras = scene.components(W.Camera).map(.from(readCamera));
            lenses = scene.components(Lens).map(.from(readLens));
            follow() catch given.log().write(.err, "edits to the camera can't be put in the game");
            active = scene.pushActiveCamera(entity);
            const at = if (has_sets) Manager.applySet_find() else Manager.apply_find();
            _ = sdk.hooks.add(Apply, at, if (has_sets) appliedSet else appliedOne, &apply, "the camera can't be seen or moved", .{});
            const lost = "the camera keeps its pace in cutscenes and battles as the game's slowed";
            if (has_battles) _ = sdk.hooks.add(Battle, Ed8.BattleCamera.update_find(tag), updatedBattle, &battle, lost, .{});
            _ = sdk.hooks.add(Move, Manager.moveScripted_find(), movedScripted, &move, lost, .{});
        }

        fn follow() W.SceneError.Error!void {
            const Phase = Ed8.WriteCamera;
            if (spots.table == null or cameras.table == null or lenses.table == null) return error.Failed;
            try spots.apply(Phase, .before, .from(writePlace));
            try cameras.apply(Phase, .before, .from(writeCamera));
            try lenses.apply(Phase, .before, .from(writeLens));
            try spots.add(entity, .{ .held = .onTop });
            try cameras.add(entity, .{ .held = .onTop });
            try lenses.add(entity, .{ .held = .onTop });
        }

        pub fn stop() void {
            sdk.drop(&move.hook);
            sdk.drop(&battle.hook);
            sdk.drop(&apply.hook);
            sdk.drop(&active);
            sdk.drop(&spots);
            sdk.drop(&cameras);
            sdk.drop(&lenses);
            sdk.drop(&names);
            sdk.drop(&writing);
            putNearBack();
            edited = null;
            drawn = null;
        }

        // The game's calls

        fn movedScripted(manager: *Manager, dt: f32) callconv(skry.thiscall) void {
            move.original(manager, if (is_battle) dt else dt * Time(tag).pace());
        }

        /// The player doesn't move battle's, so all of it goes at the world's pace.
        fn updatedBattle(camera: *Ed8.BattleCamera, dt: f32) callconv(skry.thiscall) void {
            is_battle = true;
            defer is_battle = false;
            battle.original(camera, dt * Time(tag).pace());
        }

        fn appliedSet(manager: *Manager, is_eased: bool, shakes: bool) callconv(skry.thiscall) void {
            applied(manager, is_eased, shakes);
        }

        fn appliedOne(manager: *Manager) callconv(skry.thiscall) void {
            applied(manager, true, true);
        }

        fn applied(manager: *Manager, is_eased: bool, shakes: bool) void {
            const own = setOf(manager, is_eased);
            if (!Time(tag).isUpdating()) {
                // The minimap's camera is applied too, then this one again
                if (edited) |x| if (x.now.manager == manager and std.meta.eql(own, x.was)) {
                    var again = x.now;
                    again.is_eased = is_eased;
                    return workOut(&again);
                };
                return original(manager, is_eased, shakes);
            }
            putNearBack();
            original(manager, is_eased, shakes);
            var x: Applying = .{ .manager = manager, .is_eased = is_eased, .shakes = shakes, .set = own, .near = manager.near };
            write(&x);
            const is_edited = x.is_moved or x.set.fov != own.fov or x.near != manager.near;
            edited = if (is_edited) .{ .was = own, .now = x } else null;
            if (x.near != manager.near) {
                near = .{ .manager = manager, .own = manager.near, .with = x.near };
                manager.near = x.near;
            }
            const picture = drawnBy(&x);
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            drawn = picture;
        }

        fn original(manager: *Manager, is_eased: bool, shakes: bool) void {
            if (has_sets) apply.original(manager, is_eased, shakes) else apply.original(manager);
        }

        /// The game's again, but for what it's changed since.
        fn putNearBack() void {
            if (near) |x| if (x.manager.near == x.with) {
                x.manager.near = x.own;
            };
            near = null;
        }

        /// Puts edits on it, or shows another in its place.
        fn write(x: *Applying) void {
            applying = x;
            defer applying = null;
            writing.begin();
            defer writing.end();
            const from = scene.drawnFrom(entity);
            if (from == entity) return;
            if (scene.components(W.Transform).raw(from)) |to| putAt(x, to);
            if (scene.components(W.Camera).raw(from)) |to| x.set.fov = @floatCast(to.fov);
            workOut(x);
        }

        fn setOf(m: *const Manager, is_eased: bool) Set {
            if (has_sets and !is_eased) return .{ .eye = m.goalEye, .target = m.goalTarget, .angles = m.goalAngles, .fov = m.goalFov };
            return .{ .eye = m.eye, .target = m.target, .angles = m.angles, .fov = m.fov };
        }

        fn putSet(m: *Manager, is_eased: bool, to: Set) void {
            if (has_sets and !is_eased) {
                m.goalEye = to.eye;
                m.goalTarget = to.target;
                m.goalAngles = to.angles;
                m.goalFov = to.fov;
            } else {
                m.eye = to.eye;
                m.target = to.target;
                m.angles = to.angles;
                m.fov = to.fov;
            }
        }

        /// Has the game apply it with the edits, then have its own back.
        fn workOut(x: *const Applying) void {
            const m = x.manager;
            const own = setOf(m, x.is_eased);
            const own_near = m.near;
            putSet(m, x.is_eased, x.set);
            m.near = x.near;
            defer {
                putSet(m, x.is_eased, own);
                m.near = own_near;
            }
            const shake = if (has_sets) &m.shakeRoll else &m.shaking;
            const own_shake = shake.*;
            if (x.is_moved) shake.* = 0;
            defer shake.* = own_shake;
            original(m, x.is_eased, x.shakes and !x.is_moved);
        }

        fn putAt(x: *Applying, to: W.Transform) void {
            const aim = scene.aimOf(entity, to, @max(x.set.target.sub(x.set.eye).cast(f64).length(), 0.01));
            x.set.eye = aim.eye.cast(f32);
            x.set.target = aim.target.cast(f32);
            // Level and not past straight up, where it'd have -Y as up. Its roll tips the top to the left
            x.set.angles = .init(0, x.set.angles.y, @floatCast(-aim.roll));
            x.is_moved = true;
        }

        fn drawnBy(x: *const Applying) Drawn {
            const m = x.manager;
            const eye = if (has_sets) m.placedEye else if (m.shaking != 0 and !x.is_moved) x.set.eye.add(m.shake) else x.set.eye;
            const turn = m.basis.cast(f64);
            const place: Mat4d = .fromRows(turn.row(0).xyz().withW(0), turn.row(1).xyz().withW(0), turn.row(2).xyz().withW(0), eye.cast(f64).withW(1));
            return .{ .place = place, .projection = m.projection.cast(f64), .fov = m.appliedFov, .near = x.near, .far = m.far };
        }

        /// The one being applied, or as it was last.
        fn now() ?Drawn {
            if (applying) |x| return drawnBy(x);
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            return drawn;
        }

        // For the scene

        fn readName(is: W.EntityId, into: *W.Name) bool {
            if (is != entity) return false;
            into.text = .from("Camera");
            return true;
        }

        fn readPlace(_: W.EntityId, into: *W.Transform) bool {
            into.* = places.placeOf((now() orelse return false).place);
            into.scale = .one;
            return true;
        }

        fn writePlace(_: W.EntityId, to: W.Transform) W.SceneError.Error!void {
            const x = applying orelse return error.NotFound;
            putAt(x, to);
            workOut(x);
        }

        fn readCamera(_: W.EntityId, into: *W.Camera) bool {
            const x = now() orelse return false;
            into.* = .{ .view = x.place.inverse() orelse return false, .projection = x.projection, .fov = x.fov, .near = x.near, .far = x.far };
            return true;
        }

        fn writeCamera(_: W.EntityId, to: W.Camera) W.SceneError.Error!void {
            const x = applying orelse return error.NotFound;
            x.set.fov = @floatCast(to.fov);
            workOut(x);
        }

        fn readLens(_: W.EntityId, into: *Lens) bool {
            into.* = .{ .nearClip = (now() orelse return false).near };
            return true;
        }

        fn writeLens(_: W.EntityId, to: Lens) W.SceneError.Error!void {
            const x = applying orelse return error.NotFound;
            x.near = to.nearClip;
            workOut(x);
        }
    };
}
