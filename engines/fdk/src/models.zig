//! Everyone's model, what's on them and the world's objects, edited on whichever thread works out its bones, or from here while the world's stopped. A new costume remakes one, which stays the same entity.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const places = @import("places.zig");
const F = @import("fdkplugin");
const Clips = @import("clips.zig").Clips;
const Names = @import("names.zig").Names;
const Objects = @import("objects.zig").Objects;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Mat4d = @import("wraith_math").Wraith.Math.Mat4d;
const Mat4f = @import("wraith_math").Wraith.Math.Mat4f;
const io = sdk.io;

/// How deep things can be on each other, in case one's on itself.
const most_deep = 8;

pub fn Models(comptime tag: F.FalcomFdk) type {
    return struct {
        const Model = F.FdkPlugin.Model(tag);
        const Node = F.FdkPlugin.Node(tag);
        const Character = F.FdkPlugin.Character(tag);
        const Attachment = F.FdkPlugin.Attachment(tag);
        const says_model = tag == .YsX;

        const Modify = sdk.hooks.FnOf(@TypeOf(Model.updateModifiers_find()));
        const Free = sdk.hooks.FnOf(@TypeOf(Model.free_find()));
        const Animated = if (says_model) sdk.hooks.FnOf(@TypeOf(Character.onModelAnimated_find())) else sdk.hooks.FnOf(@TypeOf(Character.onAnimated_find()));

        var modify: W.Detour(Modify) = .{ .hook = .none, .original = undefined };
        var free: W.Detour(Free) = .{ .hook = .none, .original = undefined };
        var animated: W.Detour(Animated) = .{ .hook = .none, .original = undefined };

        const Who = F.FdkPlugin.Who;
        const Worn = F.FdkPlugin.Worn;
        const Prop = F.FdkPlugin.Prop;
        const SkeletonNodes = F.FdkPlugin.SkeletonNodes;

        /// Held as one's added or attached, so no other thread does too.
        var joining: std.Io.Mutex = .init;

        /// Held while a stopped world's bones are worked out, so none are freed.
        var pausing: std.Io.Mutex = .init;

        /// Who has `pausing`, as the game can free one in what's called with it.
        var pausing_thread: std.Thread.Id = 0;

        /// Characters were, since `updatedAll`.
        var has_updated: bool = false;

        /// Where the bones that things are on were, for `whilePaused`.
        var were: std.ArrayList(?Mat4f) = .empty;

        var characters: W.ProvidedPhase = .none;
        var scene: W.Scene = .none;
        var skinning: W.ProvidedPipeline(F.FdkPlugin.Skinning) = .none;
        var spots: W.ComponentMap(W.Transform) = .none;
        var poses: W.ComponentMap(W.Pose) = .none;
        var called: W.ComponentMap(W.Name) = .none;
        var maps: [2]Skry.Owned = @splat(.none);

        pub fn start(given: W.Api) void {
            scene = given.scene();
            skinning = given.phases().providePipeline(F.FdkPlugin.Skinning);
            characters = given.phases().provide(F.FdkPlugin.CharactersUpdated);
            spots = scene.components(W.Transform).map(.from(readPlace));
            poses = scene.components(W.Pose).map(.from(readPose));
            called = scene.components(W.Name).map(.from(readName));
            maps = .{
                scene.components(W.Skeleton).map(.from(readSkeleton)).asOwned(),
                scene.components(W.Parent).map(.from(readParent)).asOwned(),
            };
            follow() catch given.log().write(.err, "nothing can be moved or posed");
            // First, as one that's known has to be forgotten
            if (!sdk.hooks.add(Free, Model.free_find(), freed, &free, "nobody's in the scene", .{})) return;
            Clips(tag).start(given);
            const at = if (says_model) Character.onModelAnimated_find() else Character.onAnimated_find();
            _ = sdk.hooks.add(Animated, at, if (says_model) heardModel else heard, &animated, "characters have their models' names", .{});
            _ = sdk.hooks.add(Modify, Model.updateModifiers_find(), modified, &modify, "nobody's in the scene", .{});
            Objects(tag).start(given);
        }

        /// Moved first, as a pose goes with where it is.
        fn follow() W.SceneError.Error!void {
            if (spots.table == null or poses.table == null) return error.Failed;
            try spots.apply(F.FdkPlugin.WriteBones, .before, .from(writePlace));
            try poses.apply(F.FdkPlugin.WriteBones, .on, .from(writePose));
        }

        pub fn stop() void {
            sdk.drop(&modify.hook);
            sdk.drop(&animated.hook);
            Clips(tag).stop();
            sdk.drop(&spots);
            sdk.drop(&poses);
            sdk.drop(&called);
            for (&maps) |*x| sdk.drop(x);
            Objects(tag).stop();
            // Once nothing reads them
            sdk.drop(&free.hook);
            sdk.drop(&skinning);
            sdk.drop(&characters);
            were.clearAndFree(sdk.allocator);
        }

        // The game's calls

        fn heard(who: *Character, dt: f32) callconv(.c) void {
            meet(who, who.model);
            animated.original(who, dt);
        }

        fn heardModel(who: *Character, dt: f32, model: ?*Model) callconv(.c) void {
            meet(who, model);
            animated.original(who, dt, model);
        }

        /// Before its model's first in the scene, so it can be the one it was.
        fn meet(who: *const Character, model: ?*Model) void {
            const x = model orelse return;
            const is: Who = .{ .id = if (tag == .Kuro) who.shortId else who.id, .character = @intFromPtr(who) };
            const entity = entityOf(x) orelse attached(x, wasWho, is) orelse return;
            const people = scene.components(Who);
            const was = people.raw(entity);
            if (was) |y| if (std.meta.eql(y, is)) return;
            people.give(entity, is) catch {};
            if (was == null or was.?.id != is.id) scene.components(W.Name).reread(entity);
        }

        /// The detached entity that `find` says `is` was, at `model` from now on.
        fn attached(model: *Model, comptime find: anytype, is: anytype) ?W.EntityId {
            joining.lockUncancelable(io);
            defer joining.unlock(io);
            if (entityOf(model)) |entity| return entity;
            const view = scene.view();
            if (view.table == null) return null;
            defer view.drop();
            const entity = find(view.having(W.Detached), is) orelse return null;
            scene.attachHandle(entity, handleOf(model)) catch return null;
            return entity;
        }

        /// The very one, else the oldest with its `id`, as a menu's copy has the same one.
        fn wasWho(all: []const W.EntityId, is: Who) ?W.EntityId {
            if (is.id == 0) return null;
            var found: ?W.EntityId = null;
            for (all) |entity| {
                const was = scene.components(Who).raw(entity) orelse continue;
                if (was.id != is.id) continue;
                if (was.character == is.character) return entity;
                if (found == null) found = entity;
            }
            return found;
        }

        /// What the same one had on by that name.
        fn wasOn(all: []const W.EntityId, on: Worn) ?W.EntityId {
            return for (all) |entity| {
                const was = scene.components(Worn).raw(entity) orelse continue;
                if (was.by == on.by and was.name == on.name) break entity;
            } else null;
        }

        /// After each update of the world.
        pub fn updatedAll() void {
            if (!@atomicRmw(bool, &has_updated, .Xchg, false, .acq_rel)) return;
            characters.begin();
            characters.end();
        }

        /// A new costume's another model. Without one by the next update of characters, it's gone.
        fn freed(model: *Model) callconv(.c) void {
            if (entityOf(model)) |entity| {
                const is_ours = @atomicLoad(std.Thread.Id, &pausing_thread, .acquire) == std.Thread.getCurrentId();
                if (!is_ours) pausing.lockUncancelable(io);
                defer if (!is_ours) pausing.unlock(io);
                if (isProp(entity)) {
                    scene.removeEntity(handleOf(model));
                } else scene.detachHandle(F.FdkPlugin.CharactersUpdated, handleOf(model), 1);
                unhang(entity);
                Clips(tag).forget(entity);
            }
            free.original(model);
        }

        /// The bones things are on go with `wearer`'s model, and a new one's can be at the same addresses.
        fn unhang(wearer: W.EntityId) void {
            const view = scene.view();
            if (view.table == null) return;
            defer view.drop();
            const worn = scene.components(Worn);
            for (view.having(Worn)) |entity| {
                var on = worn.raw(entity) orelse continue;
                if (on.by != wearer or on.bone == 0) continue;
                on.bone = 0;
                worn.give(entity, on) catch {};
            }
        }

        /// After IK and what moves by itself, and before what's on it is placed.
        fn modified(model: *Model, dt: f32, context: u64, step: ?*f32) callconv(.c) void {
            modify.original(model, dt, context, step);
            // What moves by itself is left to a later call this frame
            if (step) |x| if (x.* < 0) return;
            if (model.listener != 0) @atomicStore(bool, &has_updated, true, .release);
            const entity = known: {
                const entity = entityOf(model) orelse break :known add(model, null) orelse return;
                if (model.listener == 0 or !isProp(entity)) break :known entity;
                // It's a character since
                break :known addAgain(model, null) orelse return;
            };
            round(entity);
            for (attachmentsOf(model)) |at| hold(entity, at orelse continue);
        }

        /// Puts what's edited on its bones.
        fn round(entity: W.EntityId) void {
            if (skinning.table == null) return;
            skinning.begin(.{ .entity = entity });
            skinning.end();
        }

        /// Before each update of the world. Game thread.
        pub fn loadClips() void {
            Clips(tag).load();
        }

        /// Everyone's, in place of the game's update. Game thread.
        pub fn whilePaused() void {
            pausing.lockUncancelable(io);
            defer pausing.unlock(io);
            @atomicStore(std.Thread.Id, &pausing_thread, std.Thread.getCurrentId(), .release);
            defer @atomicStore(std.Thread.Id, &pausing_thread, 0, .release);
            const view = scene.view();
            if (view.table == null) return;
            defer view.drop();
            Clips(tag).whilePaused();
            // Only the game's updates count
            @atomicStore(bool, &has_updated, false, .release);
            for (view.having(W.Character)) |entity| if (!Clips(tag).isOn(entity)) settleAll(entity);
            for (view.having(Prop)) |entity| if (!Objects(tag).whilePaused(entity) and !Clips(tag).isOn(entity)) settleAll(entity);
        }

        fn settleAll(entity: W.EntityId) void {
            const model = modelOf(entity) orelse return;
            were.clearRetainingCapacity();
            noteBones(model) catch return;
            settle(model, 0, 0);
        }

        /// Adds where the bones that things on `model` are on are to `were`.
        fn noteBones(model: *const Model) error{OutOfMemory}!void {
            for (attachmentsOf(model)) |x| {
                const bone = if (x) |at| at.bone else null;
                const world = if (bone) |y| worldOf(y) else null;
                try were.append(sdk.allocator, if (world) |y| y.* else null);
            }
        }

        /// Its own of `were` start at `first`.
        fn settle(model: *Model, first: usize, deep: usize) void {
            round(entityOf(model) orelse return);
            if (deep == most_deep) return;
            for (attachmentsOf(model), first..) |x, i| {
                const at = x orelse continue;
                const child = at.model orelse continue;
                const bone = at.bone orelse continue;
                if (entityOf(child) == null) continue;
                const next = were.items.len;
                defer were.shrinkRetainingCapacity(next);
                noteBones(child) catch return;
                if (were.items[i]) |was| if (worldOf(bone)) |now| if (!std.meta.eql(was, now.*)) bring(at, child, was, now.*);
                settle(child, next, deep + 1);
            }
        }

        /// Puts `child` where its bone is now, by the game's own call, or moved as one where there's none.
        fn bring(at: *Attachment, child: *Model, was: Mat4f, now: Mat4f) void {
            switch (tag) {
                .Kai => if (Attachment.place_find()) |place| return place(at, 0, 0, null, false),
                .Kuro, .Kuro2 => if (Attachment.update_find()) |place| return place(at, 0, 0, null),
                else => {},
            }
            const change = (was.cast(f64).inverse() orelse return).mul(now.cast(f64));
            moveBy(child.root orelse return, change);
        }

        // What's known of each

        fn handleOf(model: *const Model) W.GameHandle {
            return .of(.{ .pointer = @ptrCast(@constCast(model)) });
        }

        pub fn entityOf(model: *const Model) ?W.EntityId {
            return scene.find(handleOf(model));
        }

        /// Null while it's detached.
        pub fn modelOf(entity: W.EntityId) ?*Model {
            return switch ((scene.fromId(entity) orelse return null).get() orelse return null) {
                .pointer => |x| @ptrCast(@alignCast(x)),
                else => null,
            };
        }

        fn rootOf(entity: W.EntityId) ?*Node {
            return (modelOf(entity) orelse return null).root;
        }

        /// On any thread that animates.
        fn add(model: *Model, on: ?Worn) ?W.EntityId {
            if (model.root == null) return null;
            joining.lockUncancelable(io);
            defer joining.unlock(io);
            if (entityOf(model)) |entity| return entity;
            const entity = scene.addEntity(handleOf(model));
            // The camera's map is the first for names
            called.add(entity, .{}) catch {};
            Clips(tag).add(entity);
            inline for (.{ W.Skeleton, W.Pose }) |T| scene.components(T).add(entity, .{}) catch {};
            scene.components(W.BoundsFromPose).give(entity, .{}) catch {};
            if (on) |x| {
                scene.components(Worn).give(entity, x) catch {};
                scene.components(W.Parent).add(entity, .{}) catch {};
            } else if (model.listener != 0) {
                scene.components(W.Character).give(entity, .{}) catch {};
            } else scene.components(Prop).give(entity, .{}) catch {};
            // What's on another goes where that has it
            spots.add(entity, .{ .held = .onTop, .readOnly = on != null }) catch {};
            return entity;
        }

        /// Added if it's new, or null for what isn't one.
        pub fn propOf(model: *Model) ?W.EntityId {
            const entity = entityOf(model) orelse add(model, null) orelse return null;
            return if (isProp(entity)) entity else null;
        }

        /// Has it say it can't be moved or posed.
        pub fn fix(entity: W.EntityId) void {
            spots.add(entity, .{ .readOnly = true }) catch {};
            poses.add(entity, .{ .readOnly = true }) catch {};
        }

        fn isProp(entity: W.EntityId) bool {
            return scene.components(Prop).raw(entity) != null;
        }

        /// As what it is now.
        fn addAgain(model: *Model, on: ?Worn) ?W.EntityId {
            scene.removeEntity(handleOf(model));
            return add(model, on);
        }

        /// Notes that `at` is on `wearer`, whose bones are done, so its own are placed next.
        fn hold(wearer: W.EntityId, at: *const Attachment) void {
            const child = at.model orelse return;
            const bone = at.bone orelse return;
            if (worldOf(bone) == null) return;
            const on: Worn = .{
                .by = wearer,
                .name = std.hash.Wyhash.hash(0, nameOf(child.root orelse return)),
                .bone = @intFromPtr(bone),
            };
            const entity = entityOf(child) orelse attached(child, wasOn, on) orelse {
                if (child.listener == 0) _ = add(child, on);
                return;
            };
            const was = scene.components(Worn).raw(entity) orelse {
                // A character that's carried is still one
                if (child.listener == 0) _ = addAgain(child, on);
                return;
            };
            if (!std.meta.eql(was, on)) wear(entity, on);
        }

        fn wear(entity: W.EntityId, on: Worn) void {
            scene.components(Worn).give(entity, on) catch return;
            scene.components(W.Parent).reread(entity);
        }

        fn attachmentsOf(model: *const Model) []const ?*Attachment {
            const first: [*]const ?*Attachment = @ptrCast(model.attachments orelse return &.{});
            return first[0..@intCast(model.attachmentCount)];
        }

        // Its bones

        /// Null for one that has none, in Sky 2nd.
        fn worldOf(node: *const Node) ?*Mat4f {
            if (tag == .Sora2) return &(node.place orelse return null).world;
            return @constCast(&node.world);
        }

        fn nameOf(node: *const Node) []const u8 {
            if (tag == .Sora2) return std.mem.span(@as([*:0]const u8, @ptrCast(node.text orelse return "")));
            return std.mem.sliceTo(&node.name, 0);
        }

        /// Gives `to` each bone from `node` down after its parent, without those that aren't anywhere.
        fn walk(node: *const Node, parent: ?u32, i: *u32, to: anytype) void {
            var from = parent;
            if (worldOf(node)) |world| {
                from = i.*;
                to.bone(i.*, parent, node, world);
                i.* += 1;
            }
            var child = node.child;
            while (child) |x| : (child = x.sibling) walk(x, from, i, to);
        }

        fn walkAll(root: *const Node, to: anytype) void {
            var i: u32 = 0;
            walk(root, null, &i, to);
        }

        /// How many there are, and which.
        const Counted = struct {
            count: usize = 0,
            hash: u64 = 0xcbf29ce484222325,

            fn of(root: *const Node) Counted {
                var x: Counted = .{};
                walkAll(root, &x);
                return x;
            }

            fn bone(x: *Counted, _: u32, _: ?u32, node: *const Node, _: *Mat4f) void {
                x.count += 1;
                x.hash = (x.hash ^ @intFromPtr(node)) *% 0x100000001b3;
            }
        };

        const Read = struct {
            to: []Mat4d,

            fn bone(x: *Read, i: u32, _: ?u32, _: *const Node, world: *Mat4f) void {
                x.to[i] = world.cast(f64);
            }
        };

        const Written = struct {
            from: []const Mat4d,

            fn bone(x: *Written, i: u32, _: ?u32, _: *const Node, world: *Mat4f) void {
                world.* = x.from[i].cast(f32);
            }
        };

        const Moved = struct {
            by: Mat4d,

            fn bone(x: *Moved, _: u32, _: ?u32, _: *const Node, world: *Mat4f) void {
                world.* = world.cast(f64).mul(x.by).cast(f32);
            }
        };

        /// Each bone's name, or with its index for one that has none or another's. Edits go by it.
        const Listed = struct {
            entity: W.EntityId,
            a: std.mem.Allocator,
            bones: []W.Bone,
            names: std.hash_map.String(void) = .empty,
            is_lost: bool = false,

            fn bone(x: *Listed, i: u32, parent: ?u32, node: *const Node, _: *Mat4f) void {
                x.name(i, parent, nameOf(node)) catch {
                    x.is_lost = true;
                };
            }

            fn name(x: *Listed, i: u32, parent: ?u32, given: []const u8) error{OutOfMemory}!void {
                const is_taken = given.len == 0 or x.names.contains(given);
                const text = if (is_taken) try std.fmt.allocPrint(x.a, "{s}#{d}", .{ given, i }) else try x.a.dupe(u8, given);
                try x.names.put(x.a, text, {});
                x.bones[i] = .{
                    .id = scene.components(W.Skeleton).addPart(x.entity, .of(.{ .text = .from(text) })),
                    .name = .from(text),
                    .parent = if (parent) |p| .from(p) else .none,
                };
            }
        };

        /// `entity`'s bones, in what's lent to a read.
        fn bonesOf(entity: W.EntityId, root: *const Node, count: usize) ?[]const W.Bone {
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (lent.heap.table == null) return null;
            const a = lent.allocator();
            var list: Listed = .{ .entity = entity, .a = a, .bones = a.alloc(W.Bone, count) catch return null };
            walkAll(root, &list);
            return if (list.is_lost) null else list.bones;
        }

        fn moveBy(root: *const Node, by: Mat4d) void {
            var moving: Moved = .{ .by = by };
            walkAll(root, &moving);
        }

        // For the scene

        fn readSkeleton(entity: W.EntityId, into: *W.Skeleton) bool {
            const root = rootOf(entity) orelse return false;
            const all: Counted = .of(root);
            const bones = bonesOf(entity, root, all.count) orelse return false;
            forgetOthers(entity, bones);
            into.bones = .from(bones);
            scene.components(SkeletonNodes).give(entity, .{ .hash = all.hash }) catch {};
            return true;
        }

        /// Removes the bones it had that aren't in `bones`.
        fn forgetOthers(entity: W.EntityId, bones: []const W.Bone) void {
            const view = scene.view();
            if (view.table == null) return;
            defer view.drop();
            const before = scene.components(W.Skeleton).read(view, entity) orelse return;
            for (before.bones.slice()) |was| {
                for (bones) |bone| {
                    if (bone.id == was.id) break;
                } else scene.removePart(was.id);
            }
        }

        fn readPose(entity: W.EntityId, into: *W.Pose) bool {
            const root = rootOf(entity) orelse return false;
            into.model = (worldOf(root) orelse return false).cast(f64);
            const all: Counted = .of(root);
            if (!into.bones.resize(all.count)) return false;
            var reading: Read = .{ .to = into.bones.items() };
            walkAll(root, &reading);
            // The game changed them
            if (scene.components(SkeletonNodes).raw(entity)) |was| if (was.hash != all.hash) scene.components(W.Skeleton).reread(entity);
            return true;
        }

        fn writePose(entity: W.EntityId, to: W.Pose) W.SceneError.Error!void {
            const root = rootOf(entity) orelse return error.NotFound;
            var writing: Written = .{ .from = to.bones.items() };
            if (writing.from.len != Counted.of(root).count) return error.NotFound;
            walkAll(root, &writing);
        }

        fn readPlace(entity: W.EntityId, into: *W.Transform) bool {
            into.* = places.placeOf((worldOf(rootOf(entity) orelse return false) orelse return false).cast(f64));
            return true;
        }

        /// Moves its bones with it, as the game's worked them out already.
        fn writePlace(entity: W.EntityId, to: W.Transform) W.SceneError.Error!void {
            const root = rootOf(entity) orelse return error.NotFound;
            const now = (worldOf(root) orelse return error.NotFound).cast(f64);
            moveBy(root, (now.inverse() orelse return error.NotFound).mul(places.matrixOf(to)));
        }

        fn readName(entity: W.EntityId, into: *W.Name) bool {
            if (scene.components(Who).raw(entity)) |who| if (who.id != 0) if (Names(tag).of(who.id)) |text| {
                into.text = .from(text);
                return true;
            };
            const text = nameOf(rootOf(entity) orelse return false);
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (text.len == 0 or lent.heap.table == null) return false;
            into.text = .from(lent.allocator().dupe(u8, text) catch return false);
            return true;
        }

        fn readParent(entity: W.EntityId, into: *W.Parent) bool {
            const on = scene.components(Worn).raw(entity) orelse return false;
            into.* = .{ .entity = on.by };
            const root = rootOf(on.by) orelse return true;
            const bones = bonesOf(on.by, root, Counted.of(root).count) orelse return true;
            var finding: Found = .{ .address = on.bone };
            walkAll(root, &finding);
            if (finding.at) |i| into.bone = .from(bones[i].id);
            return true;
        }

        const Found = struct {
            address: u64,
            at: ?u32 = null,

            fn bone(x: *Found, i: u32, _: ?u32, node: *const Node, _: *Mat4f) void {
                if (@intFromPtr(node) == x.address) x.at = i;
            }
        };
    };
}
