//! Everyone with bones, edited right after the game places them, on whichever thread did. A new costume remakes one, which stays the same entity.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const places = @import("places.zig");
const F = @import("yamanekoplugin");
const math = @import("wraith_math").Wraith.Math;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Yama = F.YamanekoPlugin;
const Mat4d = math.Mat4d;
const Mat4f = math.Mat4f;
const Vec3d = math.Vec3d;
const io = sdk.io;

pub fn Models(comptime tag: F.FalcomYamaneko) type {
    return struct {
        const Model = Yama.Model(tag);
        const Node = Yama.Node(tag);
        const Object = Yama.Object(tag);
        const SkinContext = Yama.SkinContext(tag);
        const is_nayuta = tag == .Nayuta;

        const Update = if (tag == .Ys9) sdk.hooks.FnOf(@TypeOf(Object.updateModel_find())) else fn (*Object) callconv(.c) u64;
        const Place = if (is_nayuta) sdk.hooks.FnOf(@TypeOf(Model.animate_find())) else sdk.hooks.FnOf(@TypeOf(Model.place_find()));
        const Free = sdk.hooks.FnOf(@TypeOf(Model.free_find()));

        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var place: W.Detour(Place) = .{ .hook = .none, .original = undefined };
        var free: W.Detour(Free) = .{ .hook = .none, .original = undefined };

        const Who = Yama.Who;
        const SkeletonParts = Yama.SkeletonParts;

        /// What's worked out of a model in the scene, till the game frees it.
        const One = struct {
            model: *Model,
            entity: W.EntityId,

            /// Its bones were edited, so its meshes are worked out again.
            is_edited: bool = false,

            /// Its bones, and its old ones.
            arena: std.heap.ArenaAllocator,

            /// As the model lists them.
            listed: []const *Node = &.{},

            /// Which of `listed` the game leaves out.
            left_out: []const bool = &.{},

            /// All of them, so edits last while one's left out.
            parts: []const W.PartId = &.{},

            /// Those that aren't left out, each after its parent, as `bones` are.
            nodes: []const *Node = &.{},

            bones: []const W.Bone = &.{},
        };

        // Under `lock`

        /// By model.
        var known: std.hash_map.Auto(*const Model, *One) = .empty;

        /// Models without bones, like chests.
        var plain: std.hash_map.Auto(*const Model, void) = .empty;

        var lock: std.Io.Mutex = .init;

        /// Held as one's added or attached, so no other thread does too. Before `lock`.
        var joining: std.Io.Mutex = .init;

        /// Objects were, since `updatedAll`.
        var has_updated: bool = false;

        var objects: W.ProvidedPhase = .none;

        var scene: W.Scene = .none;
        var skinning: W.ProvidedPipeline(Yama.Skinning) = .none;
        var spots: W.ComponentMap(W.Transform) = .none;
        var poses: W.ComponentMap(W.Pose) = .none;
        var called: W.ComponentMap(W.Name) = .none;
        var maps: [2]Skry.Owned = @splat(.none);

        pub fn start(given: W.Api) void {
            scene = given.scene();
            skinning = given.phases().providePipeline(Yama.Skinning);
            objects = given.phases().provide(Yama.ObjectsUpdated);
            spots = scene.components(W.Transform).map(.from(readPlace));
            poses = scene.components(W.Pose).map(.from(readPose));
            called = scene.components(W.Name).map(.from(readName));
            maps = .{
                scene.components(W.Skeleton).map(.from(readSkeleton)).asOwned(),
                scene.components(W.Bounds).map(.from(readBounds)).asOwned(),
            };
            follow() catch given.log().write(.err, "nobody can be moved or posed");
            // First, as one that's known has to be forgotten
            if (!sdk.hooks.add(Free, Model.free_find(), freed, &free, "nobody's in the scene", .{})) return;
            if (Node.updateSkin_find() == null or Yama.graphics_find(tag) == null) {
                given.log().write(.err, "the game's code isn't as expected, so posing doesn't move meshes");
            }
            _ = sdk.hooks.add(Place, if (is_nayuta) Model.animate_find() else Model.place_find(), if (is_nayuta) animated else placed, &place, "nobody can be moved or posed", .{});
            _ = sdk.hooks.add(Update, updateAt(), if (tag == .Ys9) updatedModel else updated, &update, "nobody's in the scene", .{});
        }

        fn updateAt() ?*const Update {
            if (tag == .Ys9) return Object.updateModel_find();
            const table = Yama.ObjectCalls_table(tag) orelse return null;
            return @ptrCast(table.update);
        }

        /// Moved first, as a pose goes with where it is.
        fn follow() W.SceneError.Error!void {
            if (spots.table == null or poses.table == null) return error.Failed;
            try spots.apply(Yama.WriteBones, .before, .from(writePlace));
            try poses.apply(Yama.WriteBones, .on, .from(writePose));
        }

        pub fn stop() void {
            sdk.drop(&update.hook);
            sdk.drop(&place.hook);
            sdk.drop(&spots);
            sdk.drop(&poses);
            sdk.drop(&called);
            for (&maps) |*x| sdk.drop(x);
            // Once nothing reads them
            sdk.drop(&free.hook);
            sdk.drop(&skinning);
            sdk.drop(&objects);
            var each = known.valueIterator();
            while (each.next()) |one| destroy(one.*);
            known.clearAndFree(sdk.allocator);
            plain.clearAndFree(sdk.allocator);
        }

        fn destroy(one: *One) void {
            one.arena.deinit();
            sdk.allocator.destroy(one);
        }

        // The game's calls

        fn updated(who: *Object) callconv(.c) u64 {
            meet(who);
            return update.original(who);
        }

        fn updatedModel(who: *Object, base: ?*Mat4f, a: u64, b: u64, c: i32) callconv(.c) u64 {
            meet(who);
            return update.original(who, base, a, b, c);
        }

        fn meet(who: *const Object) void {
            const model = who.model orelse return;
            @atomicStore(bool, &has_updated, true, .release);
            const is: Who = .{ .name = who.id, .object = @intFromPtr(who) };
            const people = scene.components(Who);
            if (scene.find(handleOf(model))) |entity| {
                const was = people.raw(entity);
                if (was) |x| if (std.meta.eql(x, is)) return;
                people.give(entity, is) catch {};
                if (was == null or !std.mem.eql(u8, &was.?.name, &is.name)) scene.components(W.Name).reread(entity);
                return;
            }
            {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                if (plain.contains(model)) return;
                const nodes = nodesOf(model);
                // Not loaded yet
                if (nodes.len == 0) return;
                if (!hasBones(nodes)) {
                    plain.put(sdk.allocator, model, {}) catch {};
                    return;
                }
            }
            joining.lockUncancelable(io);
            defer joining.unlock(io);
            if (scene.find(handleOf(model)) != null) return;
            // Before its model's first in the scene, so it can be who it was
            const entity = wasWho(is) orelse return add(model, is);
            if (!know(model, entity)) return;
            scene.attachHandle(entity, handleOf(model)) catch return forget(model);
            people.give(entity, is) catch {};
        }

        /// Its own bones, which characters and monsters have, and not only parts.
        fn hasBones(nodes: []const ?*Node) bool {
            for (nodes) |x| if (x) |node| if (std.mem.startsWith(u8, &node.name, "Bone_")) return true;
            return false;
        }

        fn placed(model: *Model, base: ?*Mat4f, view: ?*Mat4f, a: u64, b: i32) callconv(.c) i32 {
            const is_done = isPlaced(model);
            const result = place.original(model, base, view, a, b);
            if (!is_done) pose(model, base, view, a);
            return result;
        }

        fn animated(model: *Model, base: ?*Mat4f, view: ?*Mat4f, a: u64, time: f32, b: u64, keep: i32) callconv(.c) u64 {
            const is_done = keep != 0 and isPlaced(model);
            const result = place.original(model, base, view, a, time, b, keep);
            if (!is_done) pose(model, base, view, a);
            return result;
        }

        /// Whether any of it was this frame, so the game leaves that as it is, edits too.
        fn isPlaced(model: *const Model) bool {
            for (nodesOf(model)) |x| if (x) |node| if (node.flags.placed) return true;
            return false;
        }

        /// Puts what's edited on its bones, and on its meshes.
        fn pose(model: *Model, base: ?*Mat4f, view: ?*Mat4f, a: u64) void {
            const entity = entity: {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                const one = known.get(model) orelse return;
                one.is_edited = false;
                break :entity one.entity;
            };
            if (skinning.table == null) return;
            skinning.begin(.{ .entity = entity });
            skinning.end();
            {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                const one = known.get(model) orelse return;
                if (!one.is_edited) return;
            }
            const updateSkin = Node.updateSkin_find() orelse return;
            const graphics = (Yama.graphics_find(tag) orelse return).* orelse return;
            if (graphics.skins == 0) return;
            for (nodesOf(model)) |x| {
                const node = x orelse continue;
                if (!node.flags.placed or node.flags.leftOut) continue;
                const skin = node.skin orelse continue;
                if (skin.isOff or skin.boneCount == 0) continue;
                var context: SkinContext = std.mem.zeroes(SkinContext);
                context.base = base;
                context.view = view;
                context.a = a;
                context.isOfModel = true;
                context.isWhole = !is_nayuta;
                context.model = model;
                _ = updateSkin(node, &context);
            }
        }

        /// A new costume's another model. Without one by the next update of objects, they're gone.
        fn freed(model: *Model, whole: i32) callconv(.c) u64 {
            scene.detachHandle(Yama.ObjectsUpdated, handleOf(model), 1);
            forget(model);
            return free.original(model, whole);
        }

        fn forget(model: *const Model) void {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            _ = plain.remove(model);
            if (known.fetchRemove(model)) |x| destroy(x.value);
        }

        /// The very one that's detached, else the oldest of its name, as a menu's copy can have the same one.
        fn wasWho(is: Who) ?W.EntityId {
            const view = scene.view();
            if (view.table == null) return null;
            defer view.drop();
            var found: ?W.EntityId = null;
            for (view.having(W.Detached)) |entity| {
                const was = scene.components(Who).raw(entity) orelse continue;
                if (!std.mem.eql(u8, &was.name, &is.name)) continue;
                if (was.object == is.object) return entity;
                if (is.name[0] != 0 and found == null) found = entity;
            }
            return found;
        }

        /// After each update of the game.
        pub fn updatedAll() void {
            if (!@atomicRmw(bool, &has_updated, .Xchg, false, .acq_rel)) return;
            objects.begin();
            objects.end();
        }

        // What's known of each

        fn handleOf(model: *const Model) W.GameHandle {
            return .of(.{ .pointer = @ptrCast(@constCast(model)) });
        }

        /// The one in the scene, under the lock. Null for what isn't one, or is detached.
        fn oneOf(entity: W.EntityId) ?*One {
            return switch ((scene.fromId(entity) orelse return null).get() orelse return null) {
                .pointer => |x| known.get(@ptrCast(@alignCast(x))),
                else => null,
            };
        }

        /// Under `joining`.
        fn add(model: *Model, who: Who) void {
            const entity = scene.addEntity(handleOf(model));
            if (!know(model, entity)) return scene.removeEntity(handleOf(model));
            scene.components(Who).give(entity, who) catch {};
            // The camera's map is the first for names
            called.add(entity, .{}) catch {};
            inline for (.{ W.Bounds, W.Skeleton, W.Pose }) |T| scene.components(T).add(entity, .{}) catch {};
            scene.components(W.Character).give(entity, .{}) catch {};
            spots.add(entity, .{ .held = .onTop }) catch {};
        }

        fn know(model: *Model, entity: W.EntityId) bool {
            const one = sdk.allocator.create(One) catch return false;
            one.* = .{ .model = model, .entity = entity, .arena = .init(sdk.allocator) };
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            known.putNoClobber(sdk.allocator, model, one) catch {
                destroy(one);
                return false;
            };
            return true;
        }

        // Its bones

        fn nodesOf(model: *const Model) []const ?*Node {
            const first: [*]const ?*Node = @ptrCast(model.nodes orelse return &.{});
            return first[0..@intCast(@max(model.nodeCount, 0))];
        }

        fn nameOf(node: *const Node) []const u8 {
            return std.mem.sliceTo(&node.name, 0);
        }

        /// Its bones are `one.nodes`, which are found again if the game's changed them. Under the lock.
        fn learned(one: *One) bool {
            const now = nodesOf(one.model);
            // Not loaded yet
            if (now.len == 0 or std.mem.findScalar(?*Node, now, null) != null) return false;
            if (isSame(one, now)) return true;
            learn(one, now) catch return false;
            return true;
        }

        fn isSame(one: *const One, now: []const ?*Node) bool {
            if (one.listed.len != now.len) return false;
            for (one.listed, one.left_out, now) |node, is_out, x| if (node != x or node.flags.leftOut != is_out) return false;
            return true;
        }

        fn learn(one: *One, now: []const ?*Node) error{OutOfMemory}!void {
            const a = one.arena.allocator();
            const listed = try a.alloc(*Node, now.len);
            const left_out = try a.alloc(bool, now.len);
            for (listed, left_out, now) |*to, *is_out, x| {
                to.* = x.?;
                is_out.* = x.?.flags.leftOut;
            }
            const nodes = try a.alloc(*Node, now.len);
            const parents = try a.alloc(?u32, now.len);
            try order(Node, a, listed, nodes, parents);
            const parts = try a.alloc(W.PartId, now.len);
            var seen: std.ArrayList(*Node) = try .initCapacity(a, now.len);
            var bones: std.ArrayList(W.Bone) = try .initCapacity(a, now.len);
            // Where each is in `bones`, or what it's under
            const at = try a.alloc(?u32, now.len);
            var names: std.hash_map.String(void) = .empty;
            const skeletons = scene.components(W.Skeleton);
            for (parts, nodes, parents, at, 0..) |*part, node, parent, *to, i| {
                var name: []const u8 = try a.dupe(u8, nameOf(node));
                // Edits go by name, so each has its own
                if (name.len == 0 or names.contains(name)) name = try std.fmt.allocPrint(a, "{s}#{d}", .{ name, i });
                try names.put(a, name, {});
                part.* = skeletons.addPart(one.entity, .of(.{ .text = .from(name) }));
                const under = if (parent) |p| at[p] else null;
                to.* = under;
                // The game never places it, so it's at the world's origin. The model's own always counts
                if (node.flags.leftOut and parent != null) continue;
                to.* = @intCast(bones.items.len);
                seen.appendAssumeCapacity(node);
                bones.appendAssumeCapacity(.{ .id = part.*, .name = .from(name), .parent = if (under) |p| .from(p) else .none });
            }
            one.listed = listed;
            one.left_out = left_out;
            one.parts = parts;
            one.nodes = seen.items;
            one.bones = bones.items;
        }

        fn moveBy(one: *const One, change: Mat4d) void {
            for (one.nodes) |node| node.world = node.world.cast(f64).mul(change).cast(f32);
        }

        /// The model's own node.
        fn rootOf(one: *const One) Mat4d {
            return one.nodes[0].world.cast(f64);
        }

        // For the scene

        fn readSkeleton(entity: W.EntityId, into: *W.Skeleton) bool {
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (lent.heap.table == null) return false;
            const a = lent.allocator();
            const bones, const parts = found: {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                const one = oneOf(entity) orelse return false;
                if (!learned(one)) return false;
                const bones = a.dupe(W.Bone, one.bones) catch return false;
                for (bones) |*bone| bone.name = .from(a.dupe(u8, bone.name.slice()) catch return false);
                break :found .{ bones, a.dupe(W.PartId, one.parts) catch return false };
            };
            const all = scene.components(SkeletonParts);
            if (all.raw(entity)) |had| for (had.all.slice()) |was| if (std.mem.findScalar(W.PartId, parts, was) == null) scene.removePart(was);
            all.give(entity, .{ .all = .from(parts) }) catch {};
            into.bones = .from(bones);
            return true;
        }

        fn readPose(entity: W.EntityId, into: *W.Pose) bool {
            const changed = changed: {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                const one = oneOf(entity) orelse return false;
                const was = one.nodes.ptr;
                if (!learned(one)) return false;
                into.model = rootOf(one);
                if (!into.bones.resize(one.nodes.len)) return false;
                for (into.bones.items(), one.nodes) |*to, node| to.* = node.world.cast(f64);
                break :changed was != one.nodes.ptr;
            };
            if (changed) scene.components(W.Skeleton).reread(entity);
            return true;
        }

        fn writePose(entity: W.EntityId, to: W.Pose) W.SceneError.Error!void {
            const worlds = to.bones.items();
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return error.NotFound;
            if (!learned(one) or worlds.len != one.nodes.len) return error.NotFound;
            for (worlds, one.nodes) |want, node| node.world = want.cast(f32);
            one.is_edited = true;
        }

        fn readPlace(entity: W.EntityId, into: *W.Transform) bool {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return false;
            if (!learned(one)) return false;
            into.* = places.placeOf(rootOf(one));
            return true;
        }

        /// Moves its bones with it, as the game's placed them already.
        fn writePlace(entity: W.EntityId, to: W.Transform) W.SceneError.Error!void {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return error.NotFound;
            if (!learned(one)) return error.NotFound;
            const undo = rootOf(one).inverse() orelse return error.NotFound;
            moveBy(one, undo.mul(places.matrixOf(to)));
            one.is_edited = true;
        }

        /// The box around its bones.
        fn readBounds(entity: W.EntityId, into: *W.Bounds) bool {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return false;
            if (!learned(one)) return false;
            var is_any = false;
            for (one.nodes) |node| {
                if (node.flags.leftOut or !std.mem.startsWith(u8, &node.name, "Bone_")) continue;
                const at = node.world.getTranslation().cast(f64);
                // Not placed
                if (at.x == 0 and at.y == 0 and at.z == 0) continue;
                into.* = if (is_any) .{ .min = into.min.min(at), .max = into.max.max(at) } else .{ .min = at, .max = at };
                is_any = true;
            }
            const skin: Vec3d = .init(0.08, 0.08, 0.08);
            into.min = into.min.sub(skin);
            into.max = into.max.add(skin);
            return is_any;
        }

        /// As scripts call it, or its model's file.
        fn readName(entity: W.EntityId, into: *W.Name) bool {
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (lent.heap.table == null) return false;
            const who = scene.components(Who).raw(entity);
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            const one = oneOf(entity) orelse return false;
            const id = if (who) |*x| std.mem.sliceTo(&x.name, 0) else "";
            const text = if (id.len > 0) id else std.mem.sliceTo(&one.model.file, 0);
            into.text = .from(lent.allocator().dupe(u8, text) catch return false);
            return text.len > 0;
        }
    };
}

/// Puts `listed` in `nodes` with each after its parent, and where that is in `parents`.
fn order(comptime Node: type, a: std.mem.Allocator, listed: []const *Node, nodes: []*Node, parents: []?u32) error{OutOfMemory}!void {
    var at: std.hash_map.Auto(*const Node, ?u32) = .empty;
    defer at.deinit(a);
    for (listed) |node| try at.put(a, node, null);
    var count: u32 = 0;
    var is_ring = false;
    while (count < listed.len) {
        const before = count;
        for (listed) |node| {
            if (at.get(node).? != null) continue;
            const parent: ?u32 = parent: {
                // One that isn't in the list is as none
                const x = at.get(node.parent orelse break :parent null) orelse break :parent null;
                if (x == null and !is_ring) continue;
                break :parent x;
            };
            nodes[count] = node;
            parents[count] = parent;
            try at.put(a, node, count);
            count += 1;
        }
        is_ring = count == before;
    }
}

const tests = struct {
    test order {
        const Node = struct { parent: ?*@This() = null };
        const a = std.testing.allocator;
        var outside: Node = .{};
        var root: Node = .{ .parent = &outside };
        var arm: Node = .{ .parent = &root };
        var hand: Node = .{ .parent = &arm };
        var nodes: [3]*Node = undefined;
        var parents: [3]?u32 = undefined;
        try order(Node, a, &.{ &root, &hand, &arm }, &nodes, &parents);
        try std.testing.expectEqualSlices(*Node, &.{ &root, &arm, &hand }, &nodes);
        try std.testing.expectEqualSlices(?u32, &.{ null, 0, 1 }, &parents);
        // Round in a ring, which still ends
        root.parent = &hand;
        try order(Node, a, &.{ &root, &hand, &arm }, &nodes, &parents);
    }
};

test {
    _ = tests;
}
