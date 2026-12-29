//! A model's skeleton as posing sees it: its body's joints, or its nodes when it has none, and what follows them.

const std = @import("std");
const names = @import("names.zig");
const math = @import("wraith_math").Wraith.Math;
const F = @import("ed8plugin");
const Ed8 = F.Ed8Plugin;
const Node = Ed8.Node;
const Skin = Ed8.Skin;
const AttachPoint = Ed8.AttachPoint;
const Mat4d = math.Mat4d;
const Mat4f = math.Mat4f;

/// Deeper than any model is, in case one's nodes loop.
const most_deep = 512;

pub fn skinsOf(comptime tag: F.FalcomEd8, model: *const Ed8.Model(tag)) []const ?*Skin {
    const first: [*]const ?*Skin = @ptrCast(model.skins orelse return &.{});
    return first[0..names.count(model.skinCount)];
}

pub fn pointsOf(comptime tag: F.FalcomEd8, model: *const Ed8.Model(tag)) []const ?*AttachPoint {
    const first: [*]const ?*AttachPoint = @ptrCast(model.points orelse return &.{});
    return first[0..names.count(model.pointCount)];
}

pub fn localsOf(skin: *const Skin) []Mat4f {
    const skeleton = skin.skeleton orelse return &.{};
    const first: [*]Mat4f = @ptrCast(skin.locals orelse return &.{});
    return first[0..names.count(skeleton.jointCount)];
}

fn parentsOf(skin: *const Skin) []const i32 {
    const skeleton = skin.skeleton orelse return &.{};
    const first: [*]const i32 = @ptrCast(skeleton.parents orelse return &.{});
    return first[0..names.count(skeleton.jointCount)];
}

fn jointName(skin: *const Skin, i: usize) []const u8 {
    const skeleton = skin.skeleton orelse return "";
    const all: [*]const ?*u8 = @ptrCast(skeleton.names orelse return "");
    return names.textAt(all[i]);
}

/// Whether `node` is one of the model's own.
pub fn owns(root: ?*const Node, node: *const Node) bool {
    return within(root, node, 0);
}

fn within(first: ?*const Node, node: *const Node, deep: usize) bool {
    if (deep > most_deep) return false;
    var at = first;
    while (at) |x| : (at = x.sibling) if (x == node or within(x.child, node, deep + 1)) return true;
    return false;
}

fn withWorld(first: ?*Node, world: *const u8, deep: usize) ?*Node {
    if (deep > most_deep) return null;
    var at = first;
    while (at) |x| : (at = x.sibling) {
        if (x.world == world) return x;
        if (withWorld(x.child, world, deep + 1)) |found| return found;
    }
    return null;
}

/// In the world, from its locals up to the top.
pub fn worldOf(node: ?*const Node) Mat4d {
    var world: Mat4d = .identity;
    var at = node;
    while (at) |x| : (at = x.parent) world = world.mul(x.local.cast(f64));
    return world;
}

/// A skin, and how it goes with the body.
pub const Mesh = struct {
    skin: *Skin,

    /// What places it.
    node: ?*Node,

    /// Each joint's own parent. Null for a top one.
    parents: []const ?u32,

    /// Each joint's of the same name on the body.
    follows: []const ?u32,

    /// Its joints as the game had them, while they're changed.
    saved: []Mat4f,

    /// In the world, for working out.
    worlds: []Mat4d,

    pub fn place(mesh: *const Mesh) Mat4d {
        return worldOf(mesh.node);
    }
};

/// Everything's in the arena it was made with, and good while `mark` is the same.
pub const Shape = struct {
    pub const Bone = struct { name: []const u8, parent: ?u32 };

    root: *Node,

    /// Skins with joints, the body first. Empty for a model with only nodes, like a sword.
    meshes: []const Mesh = &.{},

    /// The body's joints, or every node that's used.
    bones: []const Bone = &.{},

    /// For a model without skins.
    nodes: []const *Node = &.{},

    /// The nodes as the game had them, while they're changed.
    saved: []Mat4f = &.{},

    /// The nodes as they were changed.
    wrote: []Mat4f = &.{},

    /// For working out, one for each bone.
    worlds: []Mat4d = &.{},

    /// Other models' nodes hang here.
    held: []const *AttachPoint = &.{},

    pub fn parentOf(shape: *const Shape, i: usize) ?u32 {
        return shape.bones[i].parent;
    }

    pub fn localOf(shape: *const Shape, i: usize) *Mat4f {
        return if (shape.meshes.len > 0) &localsOf(shape.meshes[0].skin)[i] else &shape.nodes[i].local;
    }

    /// The bone it hangs from.
    pub fn boneOf(shape: *const Shape, point: *const AttachPoint) ?usize {
        if (point.skin) |skin| {
            for (shape.meshes, 0..) |*mesh, i| if (mesh.skin == skin and point.joint < mesh.parents.len)
                return if (i == 0) point.joint else mesh.follows[point.joint] orelse return null;
            return null;
        }
        return std.mem.findScalar(*Node, shape.nodes, point.node orelse return null);
    }
};

/// Changes when any of what's in its `Shape` does.
pub fn markOf(comptime tag: F.FalcomEd8, model: *const Ed8.Model(tag)) u64 {
    var hash: std.hash.Wyhash = .init(0);
    hash.update(std.mem.asBytes(&model.root));
    hash.update(std.mem.asBytes(&model.points));
    hash.update(std.mem.asBytes(&model.pointCount));
    for (skinsOf(tag, model)) |x| {
        hash.update(std.mem.asBytes(&x));
        if (x) |skin| {
            hash.update(std.mem.asBytes(&skin.locals));
            hash.update(std.mem.asBytes(&skin.skeleton));
        }
    }
    return hash.final();
}

pub fn learn(comptime tag: F.FalcomEd8, a: std.mem.Allocator, model: *const Ed8.Model(tag)) error{ OutOfMemory, NotReady }!Shape {
    const root = model.root orelse return error.NotReady;
    var shape: Shape = .{ .root = root };
    var skins: std.ArrayList(*Skin) = .empty;
    for (skinsOf(tag, model)) |x| {
        const skin = x orelse continue;
        const n = localsOf(skin).len;
        if (n == 0 or parentsOf(skin).len != n) continue;
        // The body has the most joints
        if (skins.items.len > 0 and n > localsOf(skins.items[0]).len) try skins.insert(a, 0, skin) else try skins.append(a, skin);
    }
    if (skins.items.len > 0) {
        const meshes = try a.alloc(Mesh, skins.items.len);
        const body = skins.items[0];
        shape.bones = try jointsOf(a, body);
        var by_name: std.hash_map.String(u32) = .empty;
        for (shape.bones, 0..) |bone, i| if (bone.name.len > 0) try by_name.put(a, bone.name, @intCast(i));
        for (meshes, skins.items) |*mesh, skin| {
            const parents = parentsOf(skin);
            const above = try a.alloc(?u32, parents.len);
            const follows = try a.alloc(?u32, parents.len);
            for (parents, above, follows, 0..) |parent, *to, *body_joint, i| {
                to.* = before(parent, i);
                body_joint.* = by_name.get(jointName(skin, i));
            }
            mesh.* = .{
                .skin = skin,
                .node = if (skin.world) |world| withWorld(root, world, 0) else null,
                .parents = above,
                .follows = follows,
                .saved = try a.alloc(Mat4f, parents.len),
                .worlds = try a.alloc(Mat4d, parents.len),
            };
        }
        shape.meshes = meshes;
    } else {
        var nodes: std.ArrayList(*Node) = .empty;
        var bones: std.ArrayList(Shape.Bone) = .empty;
        _ = try list(a, root, null, pointsOf(tag, model), &nodes, &bones, 0);
        shape.nodes = nodes.items;
        shape.bones = bones.items;
        shape.saved = try a.alloc(Mat4f, nodes.items.len);
        shape.wrote = try a.alloc(Mat4f, nodes.items.len);
    }
    shape.worlds = try a.alloc(Mat4d, shape.bones.len);
    try nameEach(a, @constCast(shape.bones));
    var held: std.ArrayList(*AttachPoint) = .empty;
    for (pointsOf(tag, model)) |x| try held.append(a, x orelse continue);
    shape.held = held.items;
    return shape;
}

/// A joint's parent, which comes before it. Null for a top one.
fn before(parent: i32, i: usize) ?u32 {
    return if (parent >= 0 and parent < i) @intCast(parent) else null;
}

fn jointsOf(a: std.mem.Allocator, skin: *const Skin) error{OutOfMemory}![]Shape.Bone {
    const parents = parentsOf(skin);
    const bones = try a.alloc(Shape.Bone, parents.len);
    for (bones, parents, 0..) |*bone, parent, i| bone.* = .{ .name = try a.dupe(u8, jointName(skin, i)), .parent = before(parent, i) };
    return bones;
}

/// `first`, those beside it and all under them, parents first, without unused ones like cameras and lights. False if none are used.
fn list(a: std.mem.Allocator, first: ?*Node, parent: ?u32, points: []const ?*AttachPoint, nodes: *std.ArrayList(*Node), bones: *std.ArrayList(Shape.Bone), deep: usize) error{OutOfMemory}!bool {
    if (deep > most_deep) return false;
    var is_any_used = false;
    var at = first;
    while (at) |x| : (at = x.sibling) {
        const i: u32 = @intCast(nodes.items.len);
        try nodes.append(a, x);
        try bones.append(a, .{ .name = try a.dupe(u8, names.textAt(x.name)), .parent = parent });
        const has_used = try list(a, x.child, i, points, nodes, bones, deep + 1);
        if (has_used or x.world != null or holds(points, x)) {
            is_any_used = true;
        } else if (i > 0) {
            // The root stays
            nodes.shrinkRetainingCapacity(i);
            bones.shrinkRetainingCapacity(i);
        }
    }
    return is_any_used;
}

fn holds(points: []const ?*AttachPoint, node: *const Node) bool {
    for (points) |x| if (x) |point| if (point.node == node) return true;
    return false;
}

/// Edits go by name, so each has its own.
fn nameEach(a: std.mem.Allocator, bones: []Shape.Bone) error{OutOfMemory}!void {
    var seen: std.hash_map.String(void) = .empty;
    for (bones, 0..) |*bone, i| {
        if (bone.name.len == 0 or seen.contains(bone.name)) bone.name = try std.fmt.allocPrint(a, "{s}#{d}", .{ bone.name, i });
        try seen.put(a, bone.name, {});
    }
}

const tests = struct {
    test nameEach {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var bones = [_]Shape.Bone{ .{ .name = "Hips", .parent = null }, .{ .name = "", .parent = 0 }, .{ .name = "Hips", .parent = 0 } };
        try nameEach(arena.allocator(), &bones);
        try std.testing.expectEqualStrings("Hips", bones[0].name);
        try std.testing.expectEqualStrings("#1", bones[1].name);
        try std.testing.expectEqualStrings("Hips#2", bones[2].name);
    }

    test learn {
        const tag = F.FalcomEd8.here[0];
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const Joints = struct {
            names: [3]?*u8,
            parents: [3]i32,
            locals: [3]Mat4f = @splat(.identity),
            skeleton: Ed8.Skeleton = .{},
            skin: Skin = .{},

            fn join(x: *@This(), n: u32, world: *u8) void {
                // Its top bit's a flag
                x.skeleton = .{ .jointCount = n | 0x8000_0000, .names = @ptrCast(&x.names), .parents = @ptrCast(&x.parents) };
                x.skin = .{ .skeleton = &x.skeleton, .world = world, .locals = @ptrCast(&x.locals) };
            }
        };
        const T = struct {
            fn text(comptime s: [:0]const u8) ?*u8 {
                const Text = struct {
                    var bytes: [s.len + 1]u8 align(2) = s[0 .. s.len + 1].*;
                };
                return &Text.bytes[0];
            }
        };
        var world: u8 = 0;
        var mesh: Node = .{ .world = &world, .local = .translation(.init(0, 1, 0)) };
        var root: Node = .{ .child = &mesh, .local = .translation(.init(5, 0, 0)) };
        mesh.parent = &root;
        var face: Joints = .{ .names = .{ T.text("Head"), T.text("Jaw"), null }, .parents = .{ -1, 0, 0 } };
        var body: Joints = .{ .names = .{ T.text("Hips"), T.text("Spine"), T.text("Head") }, .parents = .{ -1, 0, 1 } };
        face.join(2, &world);
        body.join(3, &world);
        var skins = [_]?*Skin{ &face.skin, null, &body.skin };
        var sword: Node = .{};
        var hand: AttachPoint = .{ .skin = &face.skin, .joint = 0, .target = &sword };
        var points = [_]?*AttachPoint{&hand};
        var model: Ed8.Model(tag) = .{ .root = &root, .skins = @ptrCast(&skins), .skinCount = 3, .points = @ptrCast(&points), .pointCount = 1 };

        const shape = try learn(tag, arena.allocator(), &model);
        try std.testing.expectEqual(@as(usize, 2), shape.meshes.len);
        try std.testing.expect(shape.meshes[0].skin == &body.skin);
        try std.testing.expectEqualStrings("Head", shape.bones[2].name);
        try std.testing.expectEqual(@as(?u32, 1), shape.bones[2].parent);
        // The face's head goes with the body's, and nothing there has its jaw
        try std.testing.expectEqualSlices(?u32, &.{ 2, null }, shape.meshes[1].follows);
        try std.testing.expectEqual(@as(?usize, 2), shape.boneOf(&hand));
        try std.testing.expect(owns(&root, &mesh) and !owns(&root, &sword));
        try std.testing.expect(shape.meshes[0].place().getTranslation().approxEql(.init(5, 1, 0), 1e-6));
        const mark = markOf(tag, &model);
        skins[1] = &face.skin;
        try std.testing.expect(mark != markOf(tag, &model));

        // Without skins, its nodes are its bones, but for those nothing uses
        model.skins = null;
        var light: Node = .{ .parent = &root };
        var grip: Node = .{ .parent = &root, .sibling = &light };
        var group: Node = .{ .parent = &root, .child = &mesh, .sibling = &grip };
        mesh.parent = &group;
        root.child = &group;
        hand = .{ .node = &grip };
        const plain = try learn(tag, arena.allocator(), &model);
        try std.testing.expectEqualSlices(*Node, &.{ &root, &group, &mesh, &grip }, plain.nodes);
        try std.testing.expect(plain.bones[2].parent.? == 1 and plain.bones[3].parent.? == 0);
    }
};

test {
    _ = tests;
}
