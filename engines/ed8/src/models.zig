//! Characters, what they wear and hold, and the world's objects. A new costume remakes one, which stays the same entity. Edits come off before each update, as the game goes on from what's there.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const names = @import("names.zig");
const places = @import("places.zig");
const shapes = @import("shape.zig");
const Clips = @import("clips.zig").Clips;
const math = @import("wraith_math").Wraith.Math;
const F = @import("ed8plugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ed8 = F.Ed8Plugin;
const AttachPoint = Ed8.AttachPoint;
const Mat4d = math.Mat4d;
const Mat4f = math.Mat4f;
const Mesh = shapes.Mesh;
const Shape = shapes.Shape;
const io = sdk.io;

pub fn Models(comptime tag: F.FalcomEd8) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const Model = Ed8.Model(tag);
        const Object = Ed8.Object(tag);
        const Character = Ed8.Character(tag);

        /// The others' call `Model.update`.
        const equips_itself = switch (base) {
            .Cs1, .Cs2, .TokyoXanadu => false,
            else => true,
        };

        const Update = sdk.hooks.FnOf(@TypeOf(Model.update_find()));
        const Clear = fn (*Object) callconv(skry.thiscall) void;
        const Dress = fn (*Character, f32) callconv(skry.thiscall) void;
        const Equip = fn (*Object, f32) callconv(skry.thiscall) void;
        const Place = if (base == .Cs1) fn (*Object, f32) callconv(skry.thiscall) void else fn (*Object, f32, i32) callconv(skry.thiscall) void;

        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var clear: W.Detour(Clear) = .{ .hook = .none, .original = undefined };
        var dress: W.Detour(Dress) = .{ .hook = .none, .original = undefined };
        var equip: W.Detour(Equip) = .{ .hook = .none, .original = undefined };
        var place: W.Detour(Place) = .{ .hook = .none, .original = undefined };

        const Who = Ed8.Who;
        const Worn = Ed8.Worn;
        const Prop = Ed8.Prop;

        /// What's worked out of a model in the scene, till the game frees it.
        const One = struct {
            object: *const Object,
            model: *const Model,
            entity: W.EntityId,

            /// `object`, if it's a character.
            who: ?*const Character,

            /// Its `shape`'s.
            arena: std.heap.ArenaAllocator,

            shape: ?Shape = null,
            mark: u64 = 0,

            /// Which clips it has, as a hash.
            clips: u64 = 0,

            /// Its bones', in the order of `shape`'s.
            ids: []const W.PartId = &.{},

            // Till its next update

            /// Its joints are changed, and the game's are in its shape.
            is_saved: bool = false,

            /// Its body is posed, so its other skins follow it.
            is_posed: bool = false,

            /// How far it's moved from where the game has it.
            moved: ?Mat4d = null,

            fn destroy(one: *One) void {
                one.arena.deinit();
                sdk.allocator.destroy(one);
            }
        };

        /// By model. Under `lock`.
        var known: std.hash_map.Auto(*const Model, *One) = .empty;

        var lock: std.Io.Mutex = .init;

        /// Held as one's added or attached, so no other thread does too. Before `lock`.
        var joining: std.Io.Mutex = .init;

        /// Characters were, since `updatedAll`.
        var has_updated: bool = false;

        var characters: W.ProvidedPhase = .none;
        var scene: W.Scene = .none;
        var skinning: W.ProvidedPipeline(Ed8.Skinning) = .none;
        var spots: W.ComponentMap(W.Transform) = .none;
        var poses: W.ComponentMap(W.Pose) = .none;
        var called: W.ComponentMap(W.Name) = .none;
        var maps: [3]Skry.Owned = @splat(.none);

        pub fn start(given: W.Api) void {
            scene = given.scene();
            skinning = given.phases().providePipeline(Ed8.Skinning);
            characters = given.phases().provide(Ed8.CharactersUpdated);
            spots = scene.components(W.Transform).map(.from(readPlace));
            poses = scene.components(W.Pose).map(.from(readPose));
            called = scene.components(W.Name).map(.from(readName));
            maps = .{
                scene.components(W.Skeleton).map(.from(readSkeleton)).asOwned(),
                scene.components(W.Parent).map(.from(readParent)).asOwned(),
                scene.components(W.AnimationClips).map(.from(readClips)).asOwned(),
            };
            follow() catch given.log().write(.err, "nothing can be moved or posed");
            const lost = "nobody's in the scene";
            // First, as one that's known has to be forgotten
            const table = Ed8.ObjectCalls_table(tag);
            if (!sdk.hooks.add(Clear, if (table) |x| @ptrCast(x.clear) else null, cleared, &clear, lost, .{})) return;
            if (!sdk.hooks.add(Update, Model.update_find(), updated, &update, lost, .{})) return;
            if (equips_itself) {
                const calls = Ed8.EquipCalls_table(tag);
                _ = sdk.hooks.add(Equip, if (calls) |x| @ptrCast(x.update) else null, equipped, &equip, "what characters wear and hold can't be posed", .{});
            }
            const placing: ?*const Place = if (table) |x| @ptrCast(if (base == .Cs1) x.update else x.updateAs) else null;
            _ = sdk.hooks.add(Place, placing, if (base == .Cs1) placedFirst else placed, &place, "the world's objects aren't in the scene", .{});
            _ = sdk.hooks.add(Dress, dressOf(), dressed, &dress, lost, .{});
            Clips(tag).start(given);
        }

        fn dressOf() ?*const Dress {
            if (base == .Cs2 or base == .TokyoXanadu) return Character.updateModel_find();
            return @ptrCast((Ed8.CharacterCalls_table(tag) orelse return null).updateModel);
        }

        /// Moved first, as a pose goes with where it is.
        fn follow() W.SceneError.Error!void {
            if (spots.table == null or poses.table == null) return error.Failed;
            try spots.apply(Ed8.WriteBones, .before, .from(writePlace));
            try poses.apply(Ed8.WriteBones, .on, .from(writePose));
        }

        pub fn stop() void {
            Clips(tag).stop();
            sdk.drop(&dress.hook);
            sdk.drop(&place.hook);
            sdk.drop(&equip.hook);
            sdk.drop(&update.hook);
            {
                // While what's destroyed is still heard of
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                var each = known.valueIterator();
                while (each.next()) |one| putBack(one.*);
            }
            sdk.drop(&spots);
            sdk.drop(&poses);
            sdk.drop(&called);
            for (&maps) |*x| sdk.drop(x);
            // Once nothing reads them
            sdk.drop(&clear.hook);
            sdk.drop(&skinning);
            sdk.drop(&characters);
            var each = known.valueIterator();
            while (each.next()) |one| one.*.destroy();
            known.clearAndFree(sdk.allocator);
        }

        // The game's calls

        fn dressed(who: *Character, dt: f32) callconv(skry.thiscall) void {
            const object: *Object = @ptrCast(@alignCast(who));
            comeBack(who);
            if (object.model != null) {
                meet(object, who.id, null);
                for (childrenOf(who)) |x| {
                    const child = x orelse continue;
                    if (child.model != null) meet(child, -1, object);
                }
            }
            dress.original(who, dt);
        }

        fn placed(object: *Object, dt: f32, kind: i32) callconv(skry.thiscall) void {
            meetProp(object);
            place.original(object, dt, kind);
        }

        fn placedFirst(object: *Object, dt: f32) callconv(skry.thiscall) void {
            meetProp(object);
            place.original(object, dt);
        }

        /// The game can take its place from its model, so edits come off first.
        fn meetProp(object: *Object) void {
            if (!isProp(object)) return;
            const model = object.model orelse return;
            meet(object, -1, null);
            before(model);
        }

        fn isProp(object: *const Object) bool {
            const calls = @intFromPtr(object.calls);
            if (Ed8.PropCalls_table()) |table| if (calls == @intFromPtr(table)) return true;
            if (base == .TokyoXanadu) if (Ed8.DropCalls_table()) |table| return calls == @intFromPtr(table);
            return false;
        }

        fn childrenOf(who: *const Character) []const ?*Object {
            const first: [*]const ?*Object = @ptrCast(who.children orelse return &.{});
            return first[0..names.count(who.childCount)];
        }

        fn updated(model: *Model, dt: f32) callconv(skry.thiscall) void {
            before(model);
            noteClips(model);
            update.original(model, dt);
            after(model);
        }

        fn equipped(object: *Object, dt: f32) callconv(skry.thiscall) void {
            const model = object.model orelse return equip.original(object, dt);
            before(model);
            noteClips(model);
            equip.original(object, dt);
            after(model);
        }

        /// The game goes on from its own joints.
        fn before(model: *const Model) void {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            putBack(known.get(model) orelse return);
        }

        fn noteClips(model: *const Model) void {
            const entity, const is_other = of: {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                const one = known.get(model) orelse return;
                const clips = Clips(tag).hashOf(model, one.who);
                defer one.clips = clips;
                break :of .{ one.entity, one.clips != clips };
            };
            if (is_other) scene.components(W.AnimationClips).reread(entity);
            Clips(tag).note(entity, model);
        }

        /// Puts what's edited on its bones.
        fn after(model: *const Model) void {
            if (skinning.table == null) return;
            const entity = entity: {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                break :entity (known.get(model) orelse return).entity;
            };
            skinning.begin(.{ .entity = entity });
            skinning.end();
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            settle(known.get(model) orelse return);
        }

        /// Its model's freed, for another or as it's destroyed, which its table then says.
        fn cleared(object: *Object) callconv(skry.thiscall) void {
            forget(object);
            if (isBase(object)) if (scene.find(handleOf(object))) |entity| {
                if (scene.components(Prop).raw(entity) != null) {
                    scene.removeEntity(handleOf(object));
                } else scene.detachHandle(Ed8.CharactersUpdated, handleOf(object), 1);
            };
            clear.original(object);
        }

        /// Destructors go back to each base's table, so by then it's this one.
        fn isBase(object: *const Object) bool {
            const table = Ed8.ObjectCalls_table(tag) orelse return false;
            return @intFromPtr(object.calls) == @intFromPtr(table);
        }

        fn forget(object: *Object) void {
            forgetModel(object);
            const entity = scene.find(handleOf(object)) orelse return;
            // Where things hang goes with it, and a new one's can be at the same address
            const view = scene.view();
            if (view.table == null) return;
            defer view.drop();
            const worn = scene.components(Worn);
            for (view.having(Worn)) |x| {
                var on = worn.raw(x) orelse continue;
                if (on.by != entity or on.point == 0) continue;
                on.point = 0;
                on.target = 0;
                worn.give(x, on) catch {};
            }
        }

        fn forgetModel(object: *const Object) void {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = found: {
                var each = known.valueIterator();
                while (each.next()) |x| if (x.*.object == object) break :found x.*;
                return;
            };
            Clips(tag).forget(one.entity);
            _ = known.remove(one.model);
            one.destroy();
        }

        /// Makes `who`, and what they have on, those that were destroyed.
        fn comeBack(who: *const Character) void {
            @atomicStore(bool, &has_updated, true, .release);
            const object: *const Object = @ptrCast(@alignCast(who));
            const is_missing = scene.find(handleOf(object)) == null or for (childrenOf(who)) |x| {
                if (x) |child| if (scene.find(handleOf(child)) == null) break true;
            } else false;
            if (!is_missing) return;
            joining.lockUncancelable(io);
            defer joining.unlock(io);
            const view = scene.view();
            if (view.table == null) return;
            defer view.drop();
            const all = view.having(W.Detached);
            if (all.len == 0) return;
            const wearer = scene.find(handleOf(object)) orelse attach(object, wasWho(all, who.id)) orelse return;
            for (childrenOf(who)) |x| if (x) |child| if (scene.find(handleOf(child)) == null) {
                _ = attach(child, wasOn(all, wearer, hashOf(child)));
            };
        }

        fn attach(object: *const Object, entity: ?W.EntityId) ?W.EntityId {
            scene.attachHandle(entity orelse return null, handleOf(object)) catch return null;
            return entity;
        }

        /// The oldest, as a menu shows a copy that's destroyed along with it.
        fn wasWho(all: []const W.EntityId, id: i16) ?W.EntityId {
            if (id < 0) return null;
            return for (all) |entity| {
                const was = scene.components(Who).raw(entity) orelse continue;
                if (was.id == id) break entity;
            } else null;
        }

        /// What `wearer` had on by that name.
        fn wasOn(all: []const W.EntityId, wearer: W.EntityId, name: u64) ?W.EntityId {
            return for (all) |entity| {
                // One that's back already
                if (scene.fromId(entity) != null) continue;
                const was = scene.components(Worn).raw(entity) orelse continue;
                if (was.by == wearer and was.name == name) break entity;
            } else null;
        }

        /// After each update of the game.
        pub fn updatedAll() void {
            if (!@atomicRmw(bool, &has_updated, .Xchg, false, .acq_rel)) return;
            characters.begin();
            characters.end();
        }

        fn hashOf(object: *const Object) u64 {
            return std.hash.Wyhash.hash(0, nameOf(object));
        }

        fn nameOf(object: *const Object) []const u8 {
            return std.mem.span(@as([*:0]const u8, @ptrCast(&object.name)));
        }

        // What's known of each

        /// It's about to update, so it's in the scene from now on. `parent` has it on.
        fn meet(object: *Object, id: i16, parent: ?*const Object) void {
            const model = object.model.?;
            const entity = scene.find(handleOf(object)) orelse return add(object, model, id, parent);
            if (parent != null and scene.components(Prop).raw(entity) != null) {
                // It's on someone now
                forgetModel(object);
                scene.removeEntity(handleOf(object));
                return add(object, model, id, parent);
            }
            const is_other = !isKnown(object, model);
            if (is_other and !use(object, model, entity, parent)) return;
            if (scene.components(Who).raw(entity)) |was| {
                if (was.id != id) {
                    scene.components(Who).give(entity, .{ .id = id }) catch {};
                    scene.components(W.Name).reread(entity);
                }
            } else if (parent) |p| if (scene.find(handleOf(p))) |by| hang(object, entity, p, by);
            if (is_other) scene.components(W.Skeleton).reread(entity);
        }

        fn isKnown(object: *const Object, model: *const Model) bool {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            return (known.get(model) orelse return false).object == object;
        }

        fn use(object: *const Object, model: *const Model, entity: W.EntityId, parent: ?*const Object) bool {
            forgetModel(object);
            const one = sdk.allocator.create(One) catch return false;
            one.* = .{ .object = object, .model = model, .entity = entity, .who = if (parent == null and !isProp(object)) @ptrCast(@alignCast(object)) else null, .arena = .init(sdk.allocator) };
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const was = known.fetchPut(sdk.allocator, model, one) catch {
                one.destroy();
                return false;
            };
            if (was) |x| x.value.destroy();
            return true;
        }

        /// Notes where it hangs from `parent`.
        fn hang(object: *const Object, entity: W.EntityId, parent: *const Object, by: W.EntityId) void {
            const root = (object.model orelse return).root orelse return;
            const points = shapes.pointsOf(tag, parent.model orelse return);
            const worn = scene.components(Worn);
            const was = worn.raw(entity);
            if (was) |on| if (on.by == by) if (pointAt(points, on.point)) |point| if (point.target) |target| if (@intFromPtr(target) == on.target and shapes.owns(root, target)) return;
            var on: Worn = .{ .by = by, .name = hashOf(object), .point = 0, .target = 0 };
            for (points) |x| {
                const point = x orelse continue;
                const target = point.target orelse continue;
                if (!shapes.owns(root, target)) continue;
                on.point = @intFromPtr(point);
                on.target = @intFromPtr(target);
                break;
            }
            if (was) |x| if (std.meta.eql(x, on)) return;
            worn.give(entity, on) catch return;
            scene.components(W.Parent).reread(entity);
        }

        /// The one at `address`, if it's still there.
        fn pointAt(points: []const ?*AttachPoint, address: u64) ?*AttachPoint {
            return for (points) |x| {
                if (x) |point| if (@intFromPtr(point) == address) break point;
            } else null;
        }

        fn add(object: *Object, model: *const Model, id: i16, parent: ?*const Object) void {
            if (model.root == null) return;
            const by = if (parent) |p| scene.find(handleOf(p)) orelse return else null;
            joining.lockUncancelable(io);
            defer joining.unlock(io);
            if (scene.find(handleOf(object)) != null) return;
            const entity = scene.addEntity(handleOf(object));
            if (!use(object, model, entity, parent)) return scene.removeEntity(handleOf(object));
            // The camera's map is the first for names
            called.add(entity, .{}) catch {};
            inline for (.{ W.Skeleton, W.Pose, W.AnimationClips }) |T| scene.components(T).add(entity, .{}) catch {};
            scene.components(W.BoundsFromPose).give(entity, .{}) catch {};
            if (by) |x| {
                hang(object, entity, parent.?, x);
                scene.components(W.Parent).add(entity, .{}) catch {};
            } else if (isProp(object)) {
                scene.components(Prop).give(entity, .{}) catch {};
            } else {
                scene.components(Who).give(entity, .{ .id = id }) catch {};
                scene.components(W.Character).give(entity, .{}) catch {};
            }
            // What's on another goes where that has it
            spots.add(entity, .{ .held = .onTop, .readOnly = parent != null }) catch {};
        }

        fn handleOf(object: *const Object) W.GameHandle {
            return .of(.{ .pointer = @ptrCast(@constCast(object)) });
        }

        /// Null while it's detached.
        fn objectOf(entity: W.EntityId) ?*Object {
            return switch ((scene.fromId(entity) orelse return null).get() orelse return null) {
                .pointer => |x| @ptrCast(@alignCast(x)),
                else => null,
            };
        }

        /// What's in the scene, under the lock. Null for what isn't one, or has no model now.
        fn oneOf(entity: W.EntityId) ?*One {
            const object = objectOf(entity) orelse return null;
            const one = known.get(object.model orelse return null) orelse return null;
            return if (one.object == object) one else null;
        }

        /// Null for one that's no character, or has no model now.
        pub fn characterOf(entity: W.EntityId) ?*Character {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return null;
            return @constCast(one.who);
        }

        /// Its shape, found again if the game's changed its model. Under the lock.
        fn shapeOf(one: *One) ?*Shape {
            const mark = shapes.markOf(tag, one.model);
            if (one.shape) |*shape| if (one.mark == mark) return shape;
            one.is_saved = false;
            one.moved = null;
            relearn(one) catch return null;
            one.mark = mark;
            return &one.shape.?;
        }

        fn relearn(one: *One) error{ OutOfMemory, NotReady }!void {
            var arena: std.heap.ArenaAllocator = .init(sdk.allocator);
            errdefer arena.deinit();
            const shape = try shapes.learn(tag, arena.allocator(), one.model);
            const ids = try arena.allocator().alloc(W.PartId, shape.bones.len);
            for (ids, shape.bones) |*to, bone| to.* = scene.components(W.Skeleton).addPart(one.entity, .of(.{ .text = .from(bone.name) }));
            one.arena.deinit();
            one.arena = arena;
            one.shape = shape;
            one.ids = ids;
        }

        // Its joints, all under the lock

        fn save(one: *One, shape: *Shape) void {
            if (one.is_saved) return;
            one.is_saved = true;
            for (shape.meshes) |*mesh| @memcpy(mesh.saved, shapes.localsOf(mesh.skin));
            for (shape.nodes, shape.saved) |node, *to| to.* = node.local;
        }

        /// The game's again, but for nodes it's placed since.
        fn putBack(one: *One) void {
            defer one.is_posed = false;
            defer one.moved = null;
            if (!one.is_saved) return;
            if (one.object.model != one.model) return;
            // Its mark's still the same, or it isn't saved
            const shape = shapeOf(one) orelse return;
            if (!one.is_saved) return;
            one.is_saved = false;
            for (shape.meshes) |*mesh| @memcpy(shapes.localsOf(mesh.skin), mesh.saved);
            for (shape.nodes, shape.saved, shape.wrote) |node, was, wrote| if (std.meta.eql(node.local, wrote)) {
                node.local = was;
            };
        }

        /// Where each bone is in the world, in `shape.worlds`.
        fn workOut(shape: *Shape) void {
            const top: Mat4d = if (shape.meshes.len > 0) shape.meshes[0].place() else .identity;
            for (shape.worlds, 0..) |*world, i| {
                const local = shape.localOf(i).cast(f64);
                world.* = local.mul(if (shape.parentOf(i)) |p| shape.worlds[p] else top);
            }
        }

        /// Everything that goes with what's edited, once it all is.
        fn settle(one: *One) void {
            if (!one.is_saved) return;
            const shape = shapeOf(one) orelse return;
            if (!one.is_saved) return;
            for (shape.nodes, shape.wrote) |node, *to| to.* = node.local;
            if (shape.nodes.len > 0) {
                var top: Mat4f = .identity;
                if (Ed8.Node.updateWorlds_find(tag) != null) shape.root.updateWorlds(tag, &top);
            }
            workOut(shape);
            for (shape.meshes, 0..) |*mesh, i| {
                if (i > 0) goWithBody(shape, mesh, one.is_posed);
                const worlds = if (i > 0) mesh.worlds else shape.worlds;
                for (shape.held) |point| if (point.skin == mesh.skin and point.joint < worlds.len) if (foreign(shape, point)) |target| {
                    target.local = point.offset.cast(f64).mul(worlds[point.joint]).cast(f32);
                };
            }
            for (shape.held) |point| if (point.skin == null) if (foreign(shape, point)) |target| {
                if (shape.boneOf(point)) |i| {
                    target.local = point.offset.cast(f64).mul(shape.worlds[i]).cast(f32);
                } else if (one.moved) |change| target.local = target.local.cast(f64).mul(change).cast(f32);
            };
        }

        /// Another model's node, which hangs there.
        fn foreign(shape: *const Shape, point: *const AttachPoint) ?*Ed8.Node {
            const target = point.target orelse return null;
            return if (shapes.owns(shape.root, target)) null else target;
        }

        /// Puts each of its joints where the body has the one of that name, and the rest under those.
        fn goWithBody(shape: *const Shape, mesh: *const Mesh, is_posed: bool) void {
            const top = mesh.place();
            for (shapes.localsOf(mesh.skin), mesh.worlds, mesh.parents, mesh.follows) |*local, *world, parent, joint| {
                const under = if (parent) |p| mesh.worlds[p] else top;
                world.* = local.cast(f64).mul(under);
                if (!is_posed) continue;
                const to = shape.worlds[joint orelse continue];
                const undo = under.inverse() orelse continue;
                world.* = to;
                local.* = to.mul(undo).cast(f32);
            }
        }

        fn placeOf(one: *const One, shape: *const Shape) Mat4d {
            const top = if (shape.meshes.len > 0) shape.meshes[0].place() else shape.nodes[0].local.cast(f64);
            return if (shape.meshes.len > 0) top.mul(one.moved orelse .identity) else top;
        }

        // For the scene

        fn readSkeleton(entity: W.EntityId, into: *W.Skeleton) bool {
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (lent.heap.table == null) return false;
            const bones = bones: {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                break :bones bonesOf(lent.allocator(), oneOf(entity) orelse return false) catch return false;
            };
            forgetOthers(entity, bones);
            into.bones = .from(bones);
            return true;
        }

        /// In `a`. Under the lock.
        fn bonesOf(a: std.mem.Allocator, one: *One) error{ OutOfMemory, NotReady }![]const W.Bone {
            const shape = shapeOf(one) orelse return error.NotReady;
            const bones = try a.alloc(W.Bone, shape.bones.len);
            for (bones, shape.bones, one.ids) |*to, bone, id| to.* = .{
                .id = id,
                .name = .from(try a.dupe(u8, bone.name)),
                .parent = if (bone.parent) |p| .from(p) else .none,
            };
            return bones;
        }

        fn readClips(entity: W.EntityId, into: *W.AnimationClips) bool {
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (lent.heap.table == null) return false;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return false;
            const clips = Clips(tag).list(lent.allocator(), one.model, one.who, entity) catch return false;
            into.clips = .from(clips);
            return clips.len > 0;
        }

        /// Removes the bones it had that aren't in `bones`.
        fn forgetOthers(entity: W.EntityId, bones: []const W.Bone) void {
            const view = scene.view();
            if (view.table == null) return;
            defer view.drop();
            const had = scene.components(W.Skeleton).read(view, entity) orelse return;
            for (had.bones.slice()) |was| {
                for (bones) |bone| {
                    if (bone.id == was.id) break;
                } else scene.removePart(was.id);
            }
        }

        fn readPose(entity: W.EntityId, into: *W.Pose) bool {
            const is_other = other: {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                const one = oneOf(entity) orelse return false;
                const was = one.mark;
                const shape = shapeOf(one) orelse return false;
                if (!into.bones.resize(shape.bones.len)) return false;
                workOut(shape);
                @memcpy(into.bones.items(), shape.worlds);
                into.model = placeOf(one, shape);
                break :other was != one.mark;
            };
            if (is_other) scene.components(W.Skeleton).reread(entity);
            return true;
        }

        fn writePose(entity: W.EntityId, to: W.Pose) W.SceneError.Error!void {
            const wanted = to.bones.items();
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return error.NotFound;
            const shape = shapeOf(one) orelse return error.NotFound;
            if (wanted.len != shape.bones.len) return error.NotFound;
            save(one, shape);
            one.is_posed = true;
            workOut(shape);
            const top: Mat4d = if (shape.meshes.len > 0) shape.meshes[0].place() else .identity;
            for (wanted, 0..) |want, i| {
                const parent = shape.parentOf(i);
                // Those that aren't changed stay exactly the game's
                const is_same = std.meta.eql(want, shape.worlds[i]) and (parent == null or std.meta.eql(wanted[parent.?], shape.worlds[parent.?]));
                if (is_same) continue;
                const undo = (if (parent) |p| wanted[p] else top).inverse() orelse continue;
                shape.localOf(i).* = want.mul(undo).cast(f32);
            }
        }

        fn readPlace(entity: W.EntityId, into: *W.Transform) bool {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return false;
            into.* = places.placeOf(placeOf(one, shapeOf(one) orelse return false));
            return true;
        }

        /// Moves its joints with it, as the game's worked them out already.
        fn writePlace(entity: W.EntityId, to: W.Transform) W.SceneError.Error!void {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return error.NotFound;
            const shape = shapeOf(one) orelse return error.NotFound;
            const undo = placeOf(one, shape).inverse() orelse return error.NotFound;
            const change = undo.mul(places.matrixOf(to));
            save(one, shape);
            for (shape.meshes) |*mesh| {
                const top = mesh.place();
                const within = top.mul(change).mul(top.inverse() orelse continue);
                for (shapes.localsOf(mesh.skin), mesh.parents) |*local, parent| if (parent == null) {
                    local.* = local.cast(f64).mul(within).cast(f32);
                };
            }
            for (shape.nodes, 0..) |node, i| if (shape.parentOf(i) == null) {
                node.local = node.local.cast(f64).mul(change).cast(f32);
            };
            one.moved = (one.moved orelse Mat4d.identity).mul(change);
        }

        fn readName(entity: W.EntityId, into: *W.Name) bool {
            const object = objectOf(entity) orelse return false;
            const id = if (scene.components(Who).raw(entity)) |who| who.id else -1;
            const text = names.nameOf(tag, id) orelse nameOf(object);
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (text.len == 0 or lent.heap.table == null) return false;
            into.text = .from(lent.allocator().dupe(u8, text) catch return false);
            return true;
        }

        fn readParent(entity: W.EntityId, into: *W.Parent) bool {
            const on = scene.components(Worn).raw(entity) orelse return false;
            if (on.point == 0) return false;
            into.* = .{ .entity = on.by };
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const parent = oneOf(on.by) orelse return true;
            const point = pointAt(shapes.pointsOf(tag, parent.model), on.point) orelse return true;
            const shape = shapeOf(parent) orelse return true;
            if (shape.boneOf(point)) |i| into.bone = .from(parent.ids[i]);
            return true;
        }
    };
}
