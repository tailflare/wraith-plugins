//! Lists, reads and replaces the game's packages, loose ones and those in `assets.pka` or Tokyo Xanadu's `.bra` files.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const skry = @import("skry").skry;
const F = @import("ed8plugin");
const Bra = @import("Bra.zig");
const Packages = @import("Packages.zig");
const textures = @import("textures.zig");
const W = wraith.Wraith;
const Ed8 = F.Ed8Plugin;

const a = sdk.allocator;
const io = sdk.io;

const Error = error{ OutOfMemory, Failed };

const folders = [_][]const u8{ "data/asset", "data/dlc/asset" };
const bra_folders = [_][]const u8{ "", "dlc/asset" };

/// The archive with Tokyo Xanadu's in Japanese, all of which are in another too.
const japanese = "Japanese.bra";

var api: W.Api = .none;
var source: W.AssetSource = .none;
var listing: W.TaskGroup = .none;
var is_over: bool = false;

/// Set once every package is listed, if they could all be read.
var is_listed: bool = false;
var has_failed: bool = false;

/// It's Tokyo Xanadu, whose packages are in `.bra` files beside the exe.
var has_bras: bool = false;

/// Whether the game takes those in `japanese`.
var isJapanese: *const fn () bool = never;

/// Over the next three.
var lock: std.Io.Mutex = .init;

/// The `.pka` and `.bra` files, and where each package in them is, by `keyOf` its path.
var archives: std.ArrayList(Archive) = .empty;
var places: Places = .empty;

/// Those in `japanese`.
var japanese_places: Places = .empty;

const Places = std.hash_map.Auto(u64, struct { archive: u32, place: Place });
const Place = union(enum) { pka: Packages.Place, bra: Bra.Place };

const Archive = struct {
    path: []const u8,

    /// A `.pka`'s files. Null till all its packages are listed.
    files: ?Packages.Place = null,
};

pub fn start(comptime tag: F.FalcomEd8, given: W.Api) void {
    api = given;
    is_over = false;
    is_listed = false;
    has_failed = false;
    has_bras = tag == .TokyoXanadu;
    isJapanese = if (tag == .TokyoXanadu) Opening(tag).isJapanese else never;
    source = given.assets().addSource("Packages", .{}, .from(open));
    if (source.table == null) return;
    textures.start(given);
    if (tag == .TokyoXanadu) Opening(tag).start();
    listing = given.tasks().group();
    if (listing.table != null) _ = listing.start(.from(list));
}

fn never() bool {
    return false;
}

/// Tokyo Xanadu opens every file through one function. It only checks for a loose one before its archives, so what's used is from a hook.
fn Opening(comptime tag: F.FalcomEd8) type {
    return struct {
        const Open = sdk.hooks.FnOf(@TypeOf(Ed8.FileSystem.open_find()));

        var hook: W.Detour(Open) = .{ .hook = .none, .original = undefined };

        fn start() void {
            comptime std.debug.assert(tag == .TokyoXanadu);
            _ = sdk.hooks.add(Open, Ed8.FileSystem.open_find(), opened, &hook, "used packages don't show", .{});
        }

        fn stop() void {
            sdk.drop(&hook.hook);
        }

        fn isJapanese() bool {
            const all = (Ed8.options_find() orelse return false).* orelse return false;
            return all.language == 1;
        }

        fn opened(files: *Ed8.FileSystem, name: ?*u8, how: u32) callconv(skry.thiscall) usize {
            if (name) |x| used(std.mem.span(@as([*:0]const u8, @ptrCast(x))));
            return hook.original(files, name, how);
        }

        fn used(name: []const u8) void {
            if (!isPackage(name)) return;
            const path = pathOf(a, name) catch return;
            defer a.free(path);
            const ids = [_]W.AssetId{.{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 }};
            _ = source.used(.{ .kind = .container, .ids = .from(&ids), .type = .from(textures.package), .from = .empty, .outcome = .loaded, .replacedBy = .empty, .key = keyOf(path) });
        }
    };
}

pub fn stop(comptime tag: F.FalcomEd8) void {
    if (source.table == null) return;
    if (tag == .TokyoXanadu) Opening(tag).stop();
    @atomicStore(bool, &is_over, true, .monotonic);
    sdk.drop(&listing);
    textures.stop();
    sdk.drop(&source);
    for (archives.items) |x| a.free(x.path);
    archives.deinit(a);
    archives = .empty;
    places.deinit(a);
    places = .empty;
    japanese_places.deinit(a);
    japanese_places = .empty;
}

fn list() void {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const top = (topOf(arena.allocator()) catch return failed("data", "out of memory")) orelse return failed("data", "not found");
    // The game looks for a loose one first
    source.asFiles(.{ .folder = .from(top), .types = .from(&[_]wraith.skry.String{.from("pkg")}), .saysUsed = !has_bras });
    for (if (has_bras) bra_folders else folders) |folder| listIn(arena.allocator(), top, folder);
    if (!has_failed) @atomicStore(bool, &is_listed, true, .release);
}

/// Any thread.
pub fn isListed() bool {
    return @atomicLoad(bool, &is_listed, .acquire);
}

/// The folder with `data` or the `.bra` files in it. The exe can be in one inside it.
fn topOf(arena: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
    const exe = api.files().fullPath(.game, "x") catch return null;
    var at: ?[]const u8 = std.fs.path.dirname(try arena.dupe(u8, exe));
    while (at) |folder| : (at = std.fs.path.dirname(folder)) {
        _ = api.files().info(.game, try std.fs.path.join(arena, &.{ folder, if (has_bras) japanese else folders[0] })) catch continue;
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
    for (inside) |file| if (!file.is_folder and std.ascii.endsWithIgnoreCase(file.name, if (has_bras) ".bra" else ".pka")) {
        var one: Packed = .{ .arena = arena, .name = file.name, .path = try std.fs.path.join(arena, &.{ whole, file.name }), .folder = folder };
        one.run();
    };
    // After the packed ones, as the same key replaces
    const batch: *Batch = try .create(arena);
    for (inside) |file| if (!file.is_folder and isPackage(file.name)) {
        try batch.add(arena, folder, file.name, "loose", file.size);
    };
    batch.send();
    // Beside the exe, only what's there itself
    if (folder.len == 0) return;
    for (inside) |file| if (file.is_folder and !isOver()) listIn(arena, top, try std.mem.concat(arena, u8, &.{ folder, "/", file.name }));
}

fn isPackage(name: []const u8) bool {
    return std.ascii.endsWithIgnoreCase(name, ".pkg");
}

/// As the game's own calls or archives have it, from the top. The caller's.
fn pathOf(to: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]u8 {
    const path = try to.dupe(u8, if (std.mem.startsWith(u8, name, "./")) name[2..] else name);
    std.mem.replaceScalar(u8, path, '\\', '/');
    return path;
}

/// One `.pka` or `.bra` to list.
const Packed = struct {
    arena: std.mem.Allocator,
    name: []const u8,
    path: []const u8,
    folder: []const u8,

    fn run(p: *Packed) void {
        (if (has_bras) p.allOfBra() else p.all()) catch |err| failed(p.name, switch (err) {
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
            try put(&places, try std.mem.concat(p.arena, u8, &.{ p.folder, "/", one.name }), number, .{ .pka = one.place });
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

    fn allOfBra(p: *Packed) (Bra.Error || error{OutOfMemory})!void {
        const file = api.files().open(.game, p.path) catch return error.Failed;
        defer file.drop();
        var bra: Bra = try .open(p.arena, file);
        const batch: *Batch = try .create(p.arena);
        const number = try add(p.path);
        const is_japanese = std.ascii.eqlIgnoreCase(p.name, japanese);
        while (try bra.next()) |one| {
            if (!isPackage(one.name)) continue;
            const path = try pathOf(p.arena, one.name);
            try put(if (is_japanese) &japanese_places else &places, path, number, .{ .bra = one.place });
            if (!is_japanese) try batch.add(p.arena, "", path, p.name, null);
            if (isOver()) return;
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
        const path = if (folder.len == 0) name else try std.mem.concat(arena, u8, &.{ folder, "/", name });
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

fn put(in: *Places, path: []const u8, archive: u32, place: Place) error{OutOfMemory}!void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    try in.put(a, keyOf(path), .{ .archive = archive, .place = place });
}

/// One put together from a `.pka`, or from a `.bra`.
fn unpacked(path: []const u8) (Packages.Error || error{ OutOfMemory, NotFound })!W.ByteReader {
    const takes_japanese = isJapanese();
    const archive, const place = where: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const key = keyOf(path);
        const x = (if (takes_japanese) japanese_places.get(key) else null) orelse places.get(key) orelse return error.NotFound;
        break :where .{ archives.items[x.archive], x.place };
    };
    const file = api.files().open(.game, archive.path) catch return error.Failed;
    defer file.drop();
    switch (place) {
        .pka => |x| return fromPka(file, archive.files orelse return error.NotFound, x),
        .bra => |x| return fromBra(file, x),
    }
}

fn fromBra(file: W.ByteReader, place: Bra.Place) (Bra.Error || error{OutOfMemory})!W.ByteReader {
    const from = file.read(place.at, place.packed_size) catch return error.Failed;
    defer from.owner.drop();
    const blob = api.runtime().blob(place.size);
    if (blob.owner.table == null) return error.OutOfMemory;
    defer blob.owner.drop();
    const size = api.compression().decompress(.deflate, from.bytes.slice(), @constCast(blob.bytes.slice())) catch return error.Unreadable;
    if (size != place.size) return error.Unreadable;
    return api.bytes().reader(blob) catch error.Failed;
}

fn fromPka(file: W.ByteReader, files: Packages.Place, place: Packages.Place) (Packages.Error || error{OutOfMemory})!W.ByteReader {
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const plan: Packages.Plan = try .make(arena.allocator(), file, files, place);
    const blob = api.runtime().blob(std.math.cast(usize, plan.size) orelse return error.OutOfMemory);
    if (blob.owner.table == null) return error.OutOfMemory;
    defer blob.owner.drop();
    try plan.write(file, @constCast(blob.bytes.slice()));
    return api.bytes().reader(blob) catch error.Failed;
}

fn failed(what: []const u8, why: []const u8) void {
    has_failed = true;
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

const tests = struct {
    test pathOf {
        const names = [_][]const u8{ "C_PLY000.pkg", "./dlc/asset/D3D11/A.pkg", "dlc\\asset\\D3D11\\A.pkg" };
        for (names, [_][]const u8{ names[0], names[1][2..], names[1][2..] }) |name, to| {
            const path = try pathOf(std.testing.allocator, name);
            defer std.testing.allocator.free(path);
            try std.testing.expectEqualStrings(to, path);
        }
    }
};

test {
    _ = tests;
}
