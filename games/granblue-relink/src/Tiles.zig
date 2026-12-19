//! The game's streamed textures: 18 Granite tile sets, as `granite/2k/gts/3/3.gts` and again in `4k`. All are packed, so only their names are needed.

const std = @import("std");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const Granite = @import("granite").Granite;
const Assets = @import("Assets.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

const Tiles = @This();

tasks: W.Tasks = .none,
granite: Granite.TileSets = .none,
shown: Skry.Owned = .none,

const a = memory.allocator;

/// More than there are of each.
const most_sets = 64;

pub fn start(t: *Tiles, given: W.Api) void {
    t.tasks = given.tasks();
    t.granite = given.plugins().get(Granite.TileSets);
    if (t.granite.table == null) return;
    t.shown = t.granite.show(.folder, .from(read));
}

pub fn stop(t: *Tiles) void {
    if (t.shown.table != null) t.shown.drop();
    t.* = .{};
}

/// A file by its path, as the game hashes it.
fn read(path: skry.String, offset: u64, into: skry.Slice(u8)) Granite.TileError.Error!u64 {
    const lower = std.ascii.allocLowerString(a, path.slice()) catch return Assets.noMemory();
    defer a.free(lower);
    return Assets.readOne(.from(&[_]W.AssetId{.{ .kind = .hash, .scope = .empty, .text = .empty, .value = Assets.hashOf(lower) }}), offset, into);
}

/// Names each texture file, in `arena`. Runs as a task, and stops early if cancelled.
pub fn list(t: *Tiles, arena: std.mem.Allocator, b: *Assets.Batch) error{ OutOfMemory, Canceled }!void {
    if (t.granite.table == null) return;
    for ([_][]const u8{ "2k", "4k" }) |size| for (0..most_sets) |n| {
        const folder = try std.fmt.allocPrint(arena, "granite/{s}/gts/{d}", .{ size, n });
        const path = try std.fmt.allocPrint(arena, "{s}/{d}.gts", .{ folder, n });
        try b.add(Assets.hashOf(path), path, "packed", Assets.sizeOf(path) orelse break);
        var naming: Naming = .{ .granite = t.granite, .arena = arena, .folder = folder, .path = path };
        t.tasks.blocking(.init(&naming, Naming.run));
        for (naming.names) |name| if (Assets.sizeOf(name)) |len| try b.add(Assets.hashOf(name), name, "packed", len);
    };
    // The names are the arena's
    try b.flush();
}

/// One set's page files, by their paths as the game hashes them. None if it can't be read.
const Naming = struct {
    granite: Granite.TileSets,
    arena: std.mem.Allocator,
    folder: []const u8,

    /// Its `.gts`.
    path: []const u8,

    names: []const []const u8 = &.{},

    fn run(n: *Naming) void {
        const set = n.granite.open(.init(n, readSet)).get() catch return;
        defer set.drop();
        const files = set.files().slice();
        const names = n.arena.alloc([]const u8, files.len) catch return;
        for (names, files) |*to, f| {
            const path = std.fmt.allocPrint(n.arena, "{s}/{s}", .{ n.folder, f.slice() }) catch return;
            for (path) |*c| c.* = std.ascii.toLower(c.*);
            to.* = path;
        }
        n.names = names;
    }

    fn readSet(n: *Naming, file: skry.String, offset: u64, into: skry.Slice(u8)) Granite.TileError.Error!u64 {
        if (file.len == 0) return read(.from(n.path), offset, into);
        const path = std.fmt.allocPrint(a, "{s}/{s}", .{ n.folder, file.slice() }) catch return Assets.noMemory();
        defer a.free(path);
        return read(.from(path), offset, into);
    }
};
