//! The models of what's in the world, and what's on them, edited as their bones are worked out. Whatever isn't an object's, like a menu's, stays out.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const math = @import("wraith_math").Wraith.Math;
const bones = @import("bones.zig");
const places = @import("places.zig");
const N = @import("ntsplugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Mat4d = math.Mat4d;
const Mat4f = math.Mat4f;
const io = sdk.io;

const Nts = N.NtsPlugin;

/// Someone in the party, by what's in their files' names.
const Person = struct { []const u8, []const u8 };

const zestiria = [_]Person{
    .{ "SRA", "Sorey" },
    .{ "MIC", "Mikleo" },
    .{ "ALI", "Alisha" },
    .{ "ROS", "Rose" },
    .{ "LAI", "Lailah" },
    .{ "EDN", "Edna" },
    .{ "DEZ", "Dezel" },
    .{ "ZAB", "Zaveid" },
};

const berseria = [_]Person{
    .{ "VEL", "Velvet" },
    .{ "FIS", "Laphicet" },
    .{ "ROK", "Rokurou" },
    .{ "EIZ", "Eizen" },
    .{ "ELN", "Eleanor" },
    .{ "MGL", "Magilou" },
};

pub fn Models(comptime tag: N.BandaiNts) type {
    return struct {
        const Model = Nts.Model(tag);
        const WorldModel = Nts.WorldModel(tag);
        const ModelShape = Nts.ModelShape(tag);
        const Attachment = Nts.Attachment(tag);
        const AttachmentLink = Nts.AttachmentLink(tag);

        const Update = sdk.hooks.FnOf(@TypeOf(updater()));
        const Free = fn (*Model, u32) callconv(skry.thiscall) *u8;
        const Shape = if (tag == .Zestiria) fn (*ModelShape, u32, u32) callconv(skry.thiscall) void else fn (*ModelShape, *Mat4f) callconv(.c) void;

        // Hooks run with no context, so there's one of each

        var update: W.Detour(Update) = .{ .hook = .none, .original = undefined };
        var free: W.Detour(Free) = .{ .hook = .none, .original = undefined };
        var shape: W.Detour(Shape) = .{ .hook = .none, .original = undefined };

        var scene: W.Scene = .none;
        var skinning: W.ProvidedPipeline(Nts.Skinning) = .none;
        var spots: W.ComponentMap(W.Transform) = .none;
        var poses: W.ComponentMap(W.Pose) = .none;
        var names: W.ComponentMap(W.Name) = .none;
        var placed: W.EntityData(Nts.Placed) = .none;

        /// Held as one's added, so no other thread does too.
        var joining: std.Io.Mutex = .init;

        /// For what's in `placed`.
        var placing: std.Io.Mutex = .init;

        var maps: [2]Skry.Owned = @splat(.none);

        pub fn start(given: W.Api) void {
            scene = given.scene();
            placed = scene.entityData(Nts.Placed);
            if (placed.table == null) return;
            skinning = given.phases().providePipeline(Nts.Skinning);
            spots = scene.components(W.Transform).map(.from(readPlace));
            poses = scene.components(W.Pose).map(.from(readPose));
            names = scene.components(W.Name).map(.from(readName));
            maps = .{
                scene.components(W.Skeleton).map(.from(readSkeleton)).asOwned(),
                scene.components(W.Parent).map(.from(readParent)).asOwned(),
            };
            follow() catch given.log().write(.err, "nothing can be moved or posed");
            // First, as one that's known has to be forgotten
            if (!sdk.hooks.add(Free, if (Nts.ModelCalls_table(tag)) |t| @ptrCast(t.destroy) else null, freed, &free, "nobody's in the scene", .{})) return;
            _ = sdk.hooks.add(Update, updater(), if (tag == .Zestiria) updated else updatedBut, &update, "nothing can be moved or posed", .{});
            const table = Nts.ModelShapeCalls_table(tag);
            _ = sdk.hooks.add(Shape, if (table) |t| @ptrCast(if (tag == .Zestiria) t.update else t.updateAt) else null, if (tag == .Zestiria) shown else shownAt, &shape, "nobody's in the scene", .{});
        }

        /// Moved first, as a pose goes with where it is.
        fn follow() W.SceneError.Error!void {
            if (spots.table == null or poses.table == null) return error.Failed;
            try spots.apply(Nts.WriteBones, .before, .from(writePlace));
            try poses.apply(Nts.WriteBones, .on, .from(writePose));
        }

        pub fn stop() void {
            sdk.drop(&shape.hook);
            sdk.drop(&update.hook);
            sdk.drop(&spots);
            sdk.drop(&poses);
            sdk.drop(&names);
            for (&maps) |*x| sdk.drop(x);
            // Once nothing reads them
            sdk.drop(&free.hook);
            sdk.drop(&placed);
            sdk.drop(&skinning);
        }

        // The game's calls

        fn updater() @TypeOf(if (tag == .Zestiria) Model.update_find() else Model.updateBut_find()) {
            return if (tag == .Zestiria) Model.update_find() else Model.updateBut_find();
        }

        /// What's on it is updated in this too, so all of them are loaded after.
        fn shown(object: *ModelShape, a: u32, b: u32) callconv(skry.thiscall) void {
            const is_dirty = object.isDirty;
            shape.original(object, a, b);
            if (is_dirty) join(object);
        }

        fn shownAt(object: *ModelShape, world: *Mat4f) callconv(.c) void {
            const is_dirty = object.isDirty;
            shape.original(object, world);
            if (is_dirty) join(object);
        }

        /// Adds its model and what's on it.
        fn join(object: *const ModelShape) void {
            const holder = object.shown orelse return;
            if (!isGood(holder.serial, holder.was)) return;
            const world = holder.model orelse return;
            const model = modelIn(world) orelse return;
            const entity = entityOf(model) orelse add(model, null, definitionOf(object)) orelse return;
            for (attachmentsOf(world)) |*link| {
                if (isGood(link.serial, link.was)) hold(entity, link.attachment orelse continue);
            }
        }

        /// After IK and what moves by itself, and before what's on it is placed.
        fn updated(model: *Model, world: *Mat4f) callconv(.winapi) void {
            update.original(model, world);
            edit(model);
        }

        fn updatedBut(model: *Model, world: *Mat4f, skipped: u32) callconv(.c) void {
            update.original(model, world, skipped);
            edit(model);
        }

        fn edit(model: *Model) void {
            const entity = entityOf(model) orelse return;
            setPlace(entity, model.world.cast(f64));
            if (skinning.table == null) return;
            skinning.begin(.{ .entity = entity });
            skinning.end();
        }

        fn freed(model: *Model, flags: u32) callconv(skry.thiscall) *u8 {
            if (entityOf(model) != null) scene.removeEntity(handleOf(model));
            return free.original(model, flags);
        }

        // What's known of each

        fn handleOf(model: *const Model) W.GameHandle {
            return .of(.{ .pointer = @ptrCast(@constCast(model)) });
        }

        fn entityOf(model: *const Model) ?W.EntityId {
            return scene.find(handleOf(model));
        }

        fn modelOf(entity: W.EntityId) ?*Model {
            return switch ((scene.fromId(entity) orelse return null).get() orelse return null) {
                .pointer => |x| @ptrCast(@alignCast(x)),
                else => null,
            };
        }

        /// On any thread that updates them.
        fn add(model: *Model, on: ?Nts.Worn, definition: ?[]const u8) ?W.EntityId {
            if (bonesOf(model).len == 0) return null;
            joining.lockUncancelable(io);
            defer joining.unlock(io);
            if (entityOf(model)) |entity| return entity;
            const entity = scene.addEntity(handleOf(model));
            placed.add(entity, .{}) catch {};
            const title = if (fileOf(model) == null) definition else null;
            if (title) |x| scene.components(W.Name).give(entity, .{ .text = .from(titleOf(tag, x)) }) catch {} else names.add(entity, .{}) catch {};
            inline for (.{ W.Skeleton, W.Pose }) |C| scene.components(C).add(entity, .{}) catch {};
            scene.components(W.BoundsFromPose).give(entity, .{}) catch {};
            if (on) |x| {
                scene.components(Nts.Worn).give(entity, x) catch {};
                scene.components(W.Parent).add(entity, .{}) catch {};
            } else if (isCreature(model)) scene.components(W.Character).give(entity, .{}) catch {};
            // What's on another goes where that has it
            spots.add(entity, .{ .held = .onTop, .readOnly = on != null }) catch {};
            return entity;
        }

        /// Notes that `link` puts its model on `wearer`.
        fn hold(wearer: W.EntityId, link: *const Attachment) void {
            const holder = link.child orelse return;
            if (!isGood(holder.serial, holder.was)) return;
            const model = modelIn(holder.model orelse return) orelse return;
            const at_settings = link.settings & ~@as(usize, 1);
            if (at_settings == 0) return;
            const settings: *const Nts.AttachmentSettings = @ptrFromInt(at_settings);
            const on: Nts.Worn = .{ .by = wearer, .bone = settings.bone };
            const entity = entityOf(model) orelse {
                _ = add(model, on, null);
                return;
            };
            const was = scene.components(Nts.Worn).raw(entity) orelse {
                // A character that's carried is still one
                if (isCreature(model)) return;
                scene.removeEntity(handleOf(model));
                _ = add(model, on, null);
                return;
            };
            if (std.meta.eql(was, on)) return;
            scene.components(Nts.Worn).give(entity, on) catch return;
            scene.components(W.Parent).reread(entity);
        }

        fn modelIn(world: *WorldModel) ?*Model {
            if (!world.isLoaded()) return null;
            return (world.model() orelse return null).*;
        }

        fn attachmentsOf(world: *WorldModel) []const AttachmentLink {
            const fields: *const Nts.WorldModelFields(tag) = @ptrCast(@alignCast(world));
            const first = fields.attachments orelse return &.{};
            const end = fields.attachmentsEnd orelse return &.{};
            return @as([*]const AttachmentLink, @ptrCast(first))[0 .. (@intFromPtr(end) - @intFromPtr(first)) / @sizeOf(AttachmentLink)];
        }

        fn setPlace(entity: W.EntityId, to: Mat4d) void {
            const x = placed.get(entity) orelse return;
            placing.lockUncancelable(io);
            defer placing.unlock(io);
            x.world = .from(to);
        }

        /// With edits.
        fn placeOf(entity: W.EntityId) ?Mat4d {
            const x = placed.get(entity) orelse return null;
            placing.lockUncancelable(io);
            defer placing.unlock(io);
            return x.world.get();
        }

        // Its file

        /// Where each bone is in the model's `world`. None while it loads.
        fn bonesOf(model: *const Model) []Mat4f {
            const skeleton = model.skeleton orelse return &.{};
            if (model.boneCount != skeleton.count) return &.{};
            return @as([*]Mat4f, @ptrCast(model.bones orelse return &.{}))[0..model.boneCount];
        }

        fn isCreature(model: *const Model) bool {
            const skeleton = model.skeleton orelse return false;
            const ids = at(u32, &skeleton.ids) orelse return false;
            return std.mem.findScalar(u32, ids[0..skeleton.count], bones.root) != null;
        }

        /// The name of what it's made from, as a character's file has none.
        fn definitionOf(object: *const ModelShape) ?[]const u8 {
            if (tag != .Berseria) return null;
            const text = &object.definition;
            if (text.length == 0) return null;
            const inside: [*]const u8 = @ptrCast(text);
            return (if (text.room > 15) @as([*]const u8, @ptrFromInt(text.far)) else inside)[0..text.length];
        }

        /// Its file's name, without its end.
        fn fileOf(model: *const Model) ?[]const u8 {
            const content = (model.source orelse return null).content orelse return null;
            const file = content.file orelse return null;
            // One the game gave it is a string of its own kind
            if (file.name & 1 != 0) return null;
            const text = std.mem.span(@as([*:0]const u8, @ptrCast(at(u8, &file.name) orelse return null)));
            return std.mem.sliceTo(text, '.');
        }

        // For the scene

        fn readName(entity: W.EntityId, into: *W.Name) bool {
            const model = modelOf(entity) orelse return false;
            const file = fileOf(model) orelse return false;
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (lent.heap.table == null) return false;
            const text = if (isCreature(model)) titleOf(tag, file) else file;
            into.text = .from(lent.allocator().dupe(u8, text) catch return false);
            return true;
        }

        fn readSkeleton(entity: W.EntityId, into: *W.Skeleton) bool {
            const model = modelOf(entity) orelse return false;
            const skeleton = model.skeleton orelse return false;
            const count = bonesOf(model).len;
            if (count == 0) return false;
            const ids = at(u32, &skeleton.ids) orelse return false;
            const files = at(Nts.FileBone, &skeleton.bones) orelse return false;
            const binds = at(Mat4f, &skeleton.binds);
            var lent: sdk.Heap = .{ .heap = scene.lent() };
            if (lent.heap.table == null) return false;
            const a = lent.allocator();
            const all = a.alloc(W.Bone, count) catch return false;
            for (all, 0..) |*bone, i| {
                const parent: ?u32 = if (files[i].parent >= 0) @intCast(files[i].parent) else null;
                var text: bones.Text = undefined;
                const name = a.dupe(u8, bones.nameOf(ids[i], &text)) catch return false;
                bone.* = .{
                    .id = partOf(entity, ids[i]),
                    .name = .from(name),
                    .parent = if (parent) |p| .from(p) else .none,
                    .rest = if (binds) |x| if (restOf(x, i, parent)) |rest| .from(rest) else .none else .none,
                };
            }
            into.bones = .from(all);
            return true;
        }

        fn restOf(binds: [*]const Mat4f, i: usize, parent: ?u32) ?Mat4d {
            const its = binds[i].cast(f64);
            return its.mul(binds[parent orelse return its].cast(f64).inverse() orelse return null);
        }

        /// The bone of `entity` with that id.
        fn partOf(entity: W.EntityId, id: u32) W.PartId {
            return scene.components(W.Skeleton).addPart(entity, .of(.{ .number = id }));
        }

        fn readPose(entity: W.EntityId, into: *W.Pose) bool {
            const model = modelOf(entity) orelse return false;
            const its = bonesOf(model);
            if (its.len == 0 or !into.bones.resize(its.len)) return false;
            into.model = placeOf(entity) orelse return false;
            const world = model.world.cast(f64);
            for (into.bones.items(), its) |*to, *bone| to.* = bone.cast(f64).mul(world);
            return true;
        }

        fn writePose(entity: W.EntityId, to: W.Pose) W.SceneError.Error!void {
            const model = modelOf(entity) orelse return error.NotFound;
            const its = bonesOf(model);
            const from = to.bones.items();
            if (its.len == 0 or from.len != its.len) return error.NotFound;
            const back = model.world.cast(f64).inverse() orelse return error.NotFound;
            for (its, from) |*bone, *x| bone.* = x.mul(back).cast(f32);
        }

        fn readPlace(entity: W.EntityId, into: *W.Transform) bool {
            into.* = places.placeOf(placeOf(entity) orelse return false);
            return true;
        }

        /// Moves its bones, as what it's drawn at is worked out elsewhere.
        fn writePlace(entity: W.EntityId, to: W.Transform) W.SceneError.Error!void {
            const model = modelOf(entity) orelse return error.NotFound;
            const from = placeOf(entity) orelse return error.NotFound;
            const next = places.matrixOf(to);
            const move = places.moveOf(model.world.cast(f64), from, next) orelse return error.NotFound;
            for (bonesOf(model)) |*bone| bone.* = bone.cast(f64).mul(move).cast(f32);
            setPlace(entity, next);
        }

        fn readParent(entity: W.EntityId, into: *W.Parent) bool {
            const on = scene.components(Nts.Worn).raw(entity) orelse return false;
            into.* = .{ .entity = on.by, .bone = .from(partOf(on.by, on.bone)) };
            return true;
        }
    };
}

/// Is what it's for still there? One without a serial never goes, and 0 is for nothing.
fn isGood(serial: ?*const u32, was: u32) bool {
    return (serial orelse return was != 0).* == was;
}

/// What `offset`, in the file itself, says is there.
fn at(comptime T: type, offset: *const usize) ?[*]const T {
    const x = offset.*;
    if (x == 0) return null;
    return @ptrFromInt(if (x & 1 != 0) x & ~@as(usize, 1) else @intFromPtr(offset) +% x);
}

/// Whoever of the party `file` or a definition is of, else itself.
fn titleOf(comptime tag: N.BandaiNts, file: []const u8) []const u8 {
    const people: []const Person = switch (tag) {
        .Zestiria => &zestiria,
        .Berseria => &berseria,
        // Its files' names aren't known
        .BerseriaRemastered => return file,
    };
    var words = std.mem.splitScalar(u8, if (std.mem.startsWith(u8, file, "CDF_")) file[4..] else file, '_');
    if (!std.mem.eql(u8, words.first(), "CHR")) return file;
    while (words.next()) |word| for (people) |x| if (std.mem.eql(u8, x[0], word)) return x[1];
    return file;
}

const tests = struct {
    test isGood {
        const serial: u32 = 5;
        try std.testing.expect(isGood(&serial, 5) and !isGood(&serial, 4));
        try std.testing.expect(isGood(null, 1) and !isGood(null, 0));
    }

    test titleOf {
        const testing = std.testing;
        try testing.expectEqualStrings("Alisha", titleOf(.Zestiria, "CHR_BONE_ALI_ALL_000_MI"));
        try testing.expectEqualStrings("CHR_BONE_DOG_000_MI", titleOf(.Zestiria, "CHR_BONE_DOG_000_MI"));
        try testing.expectEqualStrings("MON_BONE_ALI_000_MI", titleOf(.Zestiria, "MON_BONE_ALI_000_MI"));
        try testing.expectEqualStrings("Velvet", titleOf(.Berseria, "CDF_CHR_VEL_HUM_001_SYS_000"));
        try testing.expectEqualStrings("CDF_CHR_LFI_HUM_000_SYS_000", titleOf(.Berseria, "CDF_CHR_LFI_HUM_000_SYS_000"));
    }

    test at {
        const step = @sizeOf(usize);
        var file = [_]usize{ 2 * step, 0, 41, 0 };
        try std.testing.expectEqual(41, at(usize, &file[0]).?[0]);
        try std.testing.expectEqual(null, at(usize, &file[1]));
        file[3] = @intFromPtr(&file[2]) | 1;
        try std.testing.expectEqual(41, at(usize, &file[3]).?[0]);
    }
};

test {
    _ = tests;
}
