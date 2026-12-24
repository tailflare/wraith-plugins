//! Lists, reads and replaces the game's packages, loose ones and those in `assets.pka`.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Packages = @import("Packages.zig");
const textures = @import("textures.zig");
const W = wraith.Wraith;

const a = sdk.allocator;
const io = sdk.io;

const Error = error{ OutOfMemory, Failed };

const folders = [_][]const u8{ "data/asset", "data/dlc/asset" };

var api: W.Api = .none;
var source: W.AssetSource = .none;
var listing: W.TaskGroup = .none;
var is_over: bool = false;

/// Over the next two.
var lock: std.Io.Mutex = .init;

/// The `.pka` files, and where each package in them is, by `keyOf` its path.
var archives: std.ArrayList(Archive) = .empty;
var places: std.hash_map.Auto(u64, struct { archive: u32, place: Packages.Place }) = .empty;

const Archive = struct {
    path: []const u8,

    /// Its files. Null till all its packages are listed.
    files: ?Packages.Place = null,
};

pub fn start(given: W.Api) void {
    api = given;
    is_over = false;
    source = given.assets().addSource("Packages", .{}, .from(open));
    if (source.table == null) return;
    textures.start(given);
    listing = given.tasks().group();
    if (listing.table != null) _ = listing.start(.from(list));
}

pub fn stop() void {
    if (source.table == null) return;
    @atomicStore(bool, &is_over, true, .monotonic);
    sdk.drop(&listing);
    textures.stop();
    sdk.drop(&source);
    for (archives.items) |x| a.free(x.path);
    archives.deinit(a);
    archives = .empty;
    places.deinit(a);
    places = .empty;
}

fn list() void {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const top = (topOf(arena.allocator()) catch return failed("data", "out of memory")) orelse return failed("data", "not found");
    // The game looks for each beside its `.pka` first
    source.asFiles(.{ .folder = .from(top), .types = .from(&[_]wraith.skry.String{.from("pkg")}) });
    for (folders) |folder| listIn(arena.allocator(), top, folder);
}

/// The folder with `data` in it. The exe can be in one inside it.
fn topOf(arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    const exe = api.files().fullPath(.game, "x") catch return null;
    var at: ?[]const u8 = std.fs.path.dirname(try arena.dupe(u8, exe));
    while (at) |folder| : (at = std.fs.path.dirname(folder)) {
        _ = api.files().info(.game, try std.fs.path.join(arena, &.{ folder, folders[0] })) catch continue;
        return folder;
    }
    return null;
}

/// The packages in `folder`, from `top`, and in those inside it.
fn listIn(arena: std.mem.Allocator, top: []const u8, folder: []const u8) void {
    listed(arena, top, folder) catch |err| failed(folder, @errorName(err));
}

fn listed(arena: std.mem.Allocator, top: []const u8, folder: []const u8) Error!void {
    const whole = try std.fs.path.join(arena, &.{ top, folder });
    const files = api.files().list(.game, whole) catch |err| switch (err) {
        // Only some games have DLC
        error.NotFound => return,
        else => return error.Failed,
    };
    // It's only there till the next call
    const inside = try arena.alloc(struct { name: []const u8, is_folder: bool, size: u64 }, files.len);
    for (inside, files) |*to, file| to.* = .{ .name = try arena.dupe(u8, file.name.slice()), .is_folder = file.isFolder, .size = file.size };
    for (inside) |file| if (!file.is_folder and std.ascii.endsWithIgnoreCase(file.name, ".pka")) {
        var one: Packed = .{ .arena = arena, .name = file.name, .path = try std.fs.path.join(arena, &.{ whole, file.name }), .folder = folder };
        one.run();
    };
    // After the packed ones, as the same key replaces
    const batch: *Batch = try .create(arena);
    for (inside) |file| if (!file.is_folder and std.ascii.endsWithIgnoreCase(file.name, ".pkg")) {
        try batch.add(arena, folder, file.name, "loose", file.size);
    };
    batch.send();
    for (inside) |file| if (file.is_folder and !isOver()) listIn(arena, top, try std.mem.concat(arena, u8, &.{ folder, "/", file.name }));
}

/// One `.pka` to list.
const Packed = struct {
    arena: std.mem.Allocator,
    name: []const u8,
    path: []const u8,
    folder: []const u8,

    fn run(p: *Packed) void {
        p.all() catch |err| failed(p.name, switch (err) {
            error.OutOfMemory => "out of memory",
            error.Unreadable => "unknown format",
            error.Failed => "can't read it",
        });
    }

    fn all(p: *Packed) (Packages.Error || error{OutOfMemory})!void {
        const file = api.files().open(.game, p.path) catch return error.Failed;
        const stream = api.bytes().stream(file) catch return error.Failed;
        defer stream.drop();
        var packages: Packages = try .open(stream);
        const batch: *Batch = try .create(p.arena);
        var name: [32]u8 = undefined;
        const number = try add(p.path);
        while (try packages.next(&name)) |one| {
            try put(try std.mem.concat(p.arena, u8, &.{ p.folder, "/", one.name }), number, one.place);
            try batch.add(p.arena, p.folder, one.name, p.name, null);
            if (isOver()) return;
        }
        const files = try packages.files();
        {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            archives.items[number].files = files;
        }
        batch.send();
    }
};

/// Some to list at once. Too big for a task's stack.
const Batch = struct {
    ids: [256][1]W.AssetId,
    entries: [256]W.AssetEntry,
    count: usize,

    fn create(arena: std.mem.Allocator) error{OutOfMemory}!*Batch {
        const b = try arena.create(Batch);
        b.count = 0;
        return b;
    }

    fn add(b: *Batch, arena: std.mem.Allocator, folder: []const u8, name: []const u8, from: []const u8, size: ?u64) error{OutOfMemory}!void {
        const path = try std.mem.concat(arena, u8, &.{ folder, "/", name });
        b.ids[b.count] = .{.{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 }};
        b.entries[b.count] = .{ .kind = .container, .ids = .from(&b.ids[b.count]), .type = .from(textures.package), .from = .from(from), .size = if (size) |s| .from(s) else .none, .key = keyOf(path) };
        b.count += 1;
        if (b.count == b.entries.len) b.send();
    }

    fn send(b: *Batch) void {
        source.list(b.entries[0..b.count]);
        b.count = 0;
    }
};

fn isOver() bool {
    return @atomicLoad(bool, &is_over, .monotonic);
}

fn open(ids: []const W.AssetId) W.AssetError.Error!W.ByteReader {
    const path = for (ids) |id| {
        if (id.kind == .path) break id.text.slice();
    } else return error.NotFound;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const whole = whole: {
        const top = topOf(arena.allocator()) catch break :whole null;
        break :whole std.fs.path.join(arena.allocator(), &.{ top orelse return error.NotFound, path }) catch null;
    } orelse return rt.explain(api.runtime(), error.Failed, "out of memory", .{});
    return api.files().open(.game, whole) catch |err| {
        if (err != error.NotFound) return rt.explain(api.runtime(), error.Failed, "{s}", .{rt.explanation(api.runtime(), err)});
        return unpacked(path) catch |why| switch (why) {
            error.NotFound => error.NotFound,
            error.OutOfMemory => rt.explain(api.runtime(), error.Failed, "out of memory", .{}),
            error.Unreadable => rt.explain(api.runtime(), error.Failed, "unknown format", .{}),
            error.Failed => rt.explain(api.runtime(), error.Failed, "can't read it", .{}),
        };
    };
}

/// Its number.
fn add(path: []const u8) error{OutOfMemory}!u32 {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    try archives.ensureUnusedCapacity(a, 1);
    archives.appendAssumeCapacity(.{ .path = try a.dupe(u8, path) });
    return @intCast(archives.items.len - 1);
}

fn put(path: []const u8, archive: u32, place: Packages.Place) error{OutOfMemory}!void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    try places.put(a, keyOf(path), .{ .archive = archive, .place = place });
}

/// One put together from a `.pka`.
fn unpacked(path: []const u8) (Packages.Error || error{ OutOfMemory, NotFound })!W.ByteReader {
    const archive, const place = where: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const x = places.get(keyOf(path)) orelse return error.NotFound;
        break :where .{ archives.items[x.archive], x.place };
    };
    const files = archive.files orelse return error.NotFound;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const file = api.files().open(.game, archive.path) catch return error.Failed;
    defer file.drop();
    const plan: Packages.Plan = try .make(arena.allocator(), file, files, place);
    const blob = api.runtime().blob(std.math.cast(usize, plan.size) orelse return error.OutOfMemory);
    if (blob.owner.table == null) return error.OutOfMemory;
    defer blob.owner.drop();
    try plan.write(file, @constCast(blob.bytes.slice()));
    return api.bytes().reader(blob) catch error.Failed;
}

fn failed(what: []const u8, why: []const u8) void {
    const text = std.fmt.allocPrint(a, "can't list {s}: {s}", .{ what, why }) catch return api.log().write(.err, why);
    defer a.free(text);
    api.log().write(.err, text);
}

/// A hash of the path, ignoring case.
fn keyOf(path: []const u8) u64 {
    var h: u64 = 14695981039346656037;
    for (path) |c| h = (h ^ std.ascii.toLower(c)) *% 1099511628211;
    return h;
}
