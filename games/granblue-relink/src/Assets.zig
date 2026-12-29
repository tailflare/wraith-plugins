//! Lists the files in the game's archives and beside them, logs which ones it asks for, and replaces them.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Packed = @import("Packed.zig");
const Tiles = @import("Tiles.zig");
const textures = @import("textures.zig");
const rt = @import("skry_rt_zig");
const io = sdk.io;
const wraith = @import("wraith");
const Relink = @import("granbluerelink").GranblueRelink;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;
const at32 = Packed.at32;
const at64 = Packed.at64;
const vector = Packed.vector;

const Assets = @This();

hooks: [8]W.Hook = @splat(.none),
tasks: W.Tasks = .none,

/// Opens its textures, including those streamed in tiles.
pictures: Skry.Owned = .none,

tiles: Tiles = .{},

/// What says all there is.
listing: W.TaskGroup = .none,

/// There before the detours' first calls.
var said: W.AssetSource = .none;

// Reads still running when it stops use these
var files: W.Files = .none;
pub var images: W.Images = .none;
var compression: W.Compression = .none;
pub var readers: W.Bytes = .none;
pub var runtime: rt.Runtime = undefined;

var archives: *Relink.Archives = undefined;
var findLoose: Relink.findLoose_fn = undefined;
var findPacked: Relink.findPacked_fn = undefined;
var exists: W.Detour(Child(Relink.assetExists_fn)) = undefined;
var size: W.Detour(Child(Relink.assetSize_fn)) = undefined;
var load: W.Detour(Child(Relink.loadAsset_fn)) = undefined;
var read: W.Detour(Child(Relink.readAsset_fn)) = undefined;
var open: W.Detour(Child(Relink.openAsset_fn)) = undefined;
var loose: W.Detour(Child(Relink.findLoose_fn)) = undefined;
var in_archives: W.Detour(Child(Relink.findPacked_fn)) = undefined;

/// What the game was last given in place of assets, by their hash.
var replaced: Replaced = .{};

fn Child(comptime P: type) type {
    return @typeInfo(P).pointer.child;
}

/// If anything it needs is missing, it does nothing, and the log says why.
pub fn start(x: *Assets, given: W.Api) void {
    files = given.files();
    images = given.images();
    compression = given.compression();
    readers = given.bytes();
    runtime = given.runtime();
    archives = Relink.archives_find() orelse return;
    findLoose = Relink.findLoose_find() orelse return;
    findPacked = Relink.findPacked_find() orelse return;
    const at_exists = Relink.assetExists_find() orelse return;
    const at_size = Relink.assetSize_find() orelse return;
    const at_load = Relink.loadAsset_find() orelse return;
    const at_read = Relink.readAsset_find() orelse return;
    const at_open = Relink.openAsset_find() orelse return;
    const listed = Relink.listedAsset_find() orelse return;
    said = given.assets().addSource("Archives", .{ .savesNames = true }, .from(openOne));
    if (said.table == null) return;
    x.pictures = given.assets().handle(&[_]W.AssetType{
        .{ .name = .from("wtb"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("texture"), .label = .from("Textures"), .icon = .from("image") },
    }, .from(textures.picture), .none, .none);
    x.tiles.start(given);
    x.tasks = given.tasks();
    x.hook(given, .{
        .{ at_exists, onExists, &exists },
        .{ at_size, onSize, &size },
        .{ at_load, onLoad, &load },
        .{ at_read, onRead, &read },
        .{ at_open, onOpen, &open },
        .{ findLoose, onFindLoose, &loose },
        .{ findPacked, onFindPacked, &in_archives },
    }, listed) catch |err| {
        given.log().write(.err, "can't hook how the game loads assets, so some won't be listed or replaced");
        given.log().write(.err, rt.explanation(given.runtime(), err));
    };
    if (x.hooks[5].table != null) findLoose = loose.original;
    if (x.hooks[6].table != null) {
        findPacked = in_archives.original;
        said.asFiles(.{ .folder = .from("data"), .saysUsed = false });
        replaced.is_on = true;
    }
    x.listing = x.tasks.group();
    if (x.listing.table != null) _ = x.listing.start(.init(x, list));
}

/// Direct, as the game asks for many at a time.
fn hook(x: *Assets, given: W.Api, each: anytype, listed: *u8) !void {
    const hooks = given.hooks();
    inline for (each, 0..) |one, i| {
        try hooks.add(Child(@TypeOf(one[0])), one[0], .from(one[1]), one[2], .{ .direct = true });
        x.hooks[i] = one[2].hook;
    }
    x.hooks[each.len] = try hooks.mid(listed, .init(x, onListed), .{ .direct = true });
}

pub fn stop(x: *Assets) void {
    for (x.hooks, 0..) |one, i| if (one.table != null and !isLookup(i)) one.drop();
    x.listing.drop();
    x.pictures.drop();
    x.tiles.stop();
    said.drop();
    said = .none;
    // Reads use what these call, so they're after the last one
    for (x.hooks, 0..) |one, i| if (one.table != null and isLookup(i)) one.drop();
    replaced.deinit();
    x.* = .{};
}

/// Whether it's `loose` or `in_archives` in `hooks`.
fn isLookup(i: usize) bool {
    return i == 5 or i == 6;
}

/// The game's told one's loose, so it opens a file, which Wraith replaces.
const Replaced = struct {
    /// Whether the hooks it needs are there.
    is_on: bool = false,

    lock: std.Io.Mutex = .init,

    /// Null for one that's missing.
    sizes: std.hash_map.Auto(u64, ?u64) = .empty,

    count: u32 = 0,

    const What = union(enum) { nothing, missing, size: u64 };

    fn deinit(r: *Replaced) void {
        r.sizes.deinit(sdk.allocator);
        r.* = .{};
    }

    /// Asks plugins for one, before the game looks for it. The plugin's id is empty if none gives it.
    fn ask(r: *Replaced, ids: []const W.AssetId) skry.String {
        if (!r.is_on) return .empty;
        const hash = ids[0].value;
        const given = said.replacement(ids) orelse {
            if (@atomicLoad(u32, &r.count, .acquire) != 0) _ = r.set(hash, .nothing);
            return .empty;
        };
        const blob = given.data.get();
        defer if (blob) |b| b.owner.drop();
        return if (r.set(hash, if (blob) |b| .{ .size = b.bytes.len } else .missing)) given.plugin else .empty;
    }

    /// False if there's no memory.
    fn set(r: *Replaced, hash: u64, what: What) bool {
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        switch (what) {
            .nothing => _ = r.sizes.remove(hash),
            .missing => r.sizes.put(sdk.allocator, hash, null) catch return false,
            .size => |n| r.sizes.put(sdk.allocator, hash, n) catch return false,
        }
        @atomicStore(u32, &r.count, r.sizes.count(), .release);
        return true;
    }

    fn get(r: *Replaced, hash: u64) What {
        if (@atomicLoad(u32, &r.count, .acquire) == 0) return .nothing;
        r.lock.lockUncancelable(io);
        defer r.lock.unlock(io);
        const bytes = r.sizes.get(hash) orelse return .nothing;
        return if (bytes) |n| .{ .size = n } else .missing;
    }
};

const not_found = 0x8000000080000000;

/// Only its archive's folder is used, and the first is the game's.
fn onFindLoose(hash: u64) callconv(.c) u64 {
    return switch (replaced.get(hash)) {
        .nothing => loose.original(hash),
        .missing => not_found,
        .size => 0,
    };
}

fn onFindPacked(hash: u64) callconv(.c) u64 {
    return if (replaced.get(hash) == .nothing) in_archives.original(hash) else not_found;
}

/// Says all there is, once the archives are open. A task, which ends early if it's cancelled.
fn list(x: *Assets) void {
    while (@atomicLoad(u8, &archives.isOpen, .acquire) != 1) if (!x.tasks.sleep(100 * std.time.ns_per_ms)) return;
    const arena = sdk.allocator.create(std.heap.ArenaAllocator) catch return;
    defer sdk.allocator.destroy(arena);
    arena.* = .init(sdk.allocator);
    defer arena.deinit();
    const b = arena.allocator().create(Batch) catch return;
    b.* = .{ .tasks = x.tasks };
    // Loose files next to the archives first, as those have names
    x.listFolders(arena.allocator(), b) catch |err| if (err == error.Canceled) return;
    x.tiles.list(arena.allocator(), b) catch |err| if (err == error.Canceled) return;
    const first: [*]const ?*Relink.Archive = @ptrCast(archives.first orelse return);
    for (first[0 .. (archives.end - @intFromPtr(first)) / @sizeOf(usize)]) |archive| listArchive(@intFromPtr((archive orelse continue).index orelse continue), b) catch return;
    b.flush() catch {};
}

/// Each file there is in the game's `data` folder that it would look for there.
fn listFolders(x: *Assets, a: std.mem.Allocator, b: *Batch) error{ OutOfMemory, Canceled }!void {
    var folders: std.ArrayList([]const u8) = .empty;
    try folders.append(a, "data");
    while (folders.pop()) |folder| {
        const all = files.list(.game, folder) catch if (x.tasks.checkCancel()) return error.Canceled else continue;
        for (all) |f| {
            const path = try std.mem.concat(a, u8, &.{ folder, "/", f.name.slice() });
            if (f.isFolder) {
                try folders.append(a, path);
                continue;
            }
            const name = normal(path, path) orelse continue;
            const hash = hashOf(name);
            if (isFound(findLoose(hash))) try b.add(hash, name, "loose", f.size);
        }
        // Its names are in the arena, but they've been copied by now
        try b.flush();
    }
}

/// Reports packed files, then loose ones next to it that weren't in the folder.
fn listArchive(index: usize, b: *Batch) error{Canceled}!void {
    if (vector(index, 3)) |hashes| if (vector(index, 4)) |all| for (0..@min(at32(hashes), at32(all))) |i| {
        var text: [16]u8 = undefined;
        const from = if (Packed.at(index, @intCast(i))) |one| std.fmt.bufPrint(&text, "data.{d}", .{one.file}) catch unreachable else "packed";
        try b.add(at64(hashes + 4 + i * 8), null, from, at32(all + 4 + i * 12 + 4));
    };
    if (vector(index, 6)) |hashes| if (vector(index, 7)) |sizes| for (0..@min(at32(hashes), at32(sizes))) |i| try b.add(at64(hashes + 4 + i * 8), null, "loose", at64(sizes + 4 + i * 8));
}

/// Files to report next, many at a time.
pub const Batch = struct {
    tasks: W.Tasks,
    count: usize = 0,
    entries: [most]W.AssetEntry = undefined,
    ids: [most][2]W.AssetId = undefined,
    froms: [most][16]u8 = undefined,

    const most = 512;

    /// `name` must last until the next flush.
    pub fn add(b: *Batch, hash: u64, name: ?[]const u8, from: []const u8, bytes: u64) error{Canceled}!void {
        const i = b.count;
        b.ids[i] = idsOf(hash, name orelse "");
        @memcpy(b.froms[i][0..from.len], from);
        b.entries[i] = .{ .kind = .file, .ids = .from(b.ids[i][0..if (name == null) 1 else 2]), .type = .empty, .from = .from(b.froms[i][0..from.len]), .size = .from(bytes), .key = hash };
        b.count += 1;
        if (b.count == most) try b.flush();
    }

    pub fn flush(b: *Batch) error{Canceled}!void {
        said.list(b.entries[0..b.count]);
        b.count = 0;
        if (b.tasks.checkCancel()) return error.Canceled;
    }
};

/// The hash first, as most only have that.
fn idsOf(hash: u64, path: []const u8) [2]W.AssetId {
    return .{
        .{ .kind = .hash, .scope = .empty, .text = .empty, .value = hash },
        .{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 },
    };
}

pub const ReadError = error{ NotFound, Unsupported, Failed };

/// For `AssetSource`, from the `data` files themselves, as the game's own ways need its path.
pub fn openOne(ids: []const W.AssetId) ReadError!W.ByteReader {
    if (@atomicLoad(u8, &archives.isOpen, .acquire) != 1) return rt.explain(runtime, error.NotFound, "the game hasn't opened its archives yet", .{});
    const hash = for (ids) |id| {
        if (id.kind == .hash) break id.value;
    } else return error.NotFound;
    if (isFound(findLoose(hash))) {
        const path = for (ids) |id| {
            if (id.kind == .path) break id.text.slice();
        } else return rt.explain(runtime, error.Unsupported, "it's a file outside the archives, and its name isn't known yet", .{});
        const name = std.mem.concat(sdk.allocator, u8, &.{ "data/", path }) catch return noMemory();
        defer sdk.allocator.free(name);
        return openFile(name);
    }
    const found = findPacked(hash);
    if (!isFound(found)) return error.NotFound;
    // An empty path isn't in any
    const one = packedAt(@truncate(found), @truncate(found >> 32)) orelse return readers.reader(.{ .bytes = .empty, .owner = .none }) catch |err| unread("it", err);
    var text: [16]u8 = undefined;
    const name = std.fmt.bufPrint(&text, "data.{d}", .{one.file}) catch unreachable;
    if (one.isStored()) return readers.part(try openFile(name), one.chunk + one.start, one.size) catch |err| unread(name, err);
    const chunk = readers.part(try openFile(name), one.chunk, one.packed_size) catch |err| return unread(name, err);
    defer chunk.drop();
    const block = readers.readAll(chunk) catch |err| return unread(name, err);
    defer block.owner.drop();
    // Only unpacked as far as needed
    const whole = runtime.blob(@min(@as(usize, one.start) + one.size, one.chunk_size));
    if (whole.owner.table == null) return noMemory();
    defer whole.owner.drop();
    const into = @constCast(whole.bytes.slice());
    const got: usize = @intCast(compression.decompress(.lz4, block.bytes.slice(), into) catch |err| return unread(name, err));
    return readers.reader(.{ .bytes = .from(into[@min(one.start, got)..got]), .owner = whole.owner }) catch |err| unread(name, err);
}

fn unread(name: []const u8, err: W.BytesError.Error) ReadError {
    return rt.explain(runtime, if (err == error.Unsupported) error.Unsupported else error.Failed, "can't read {s}: {s}", .{ name, rt.explanation(runtime, err) });
}

pub fn noMemory() ReadError {
    return rt.explain(runtime, error.Failed, "out of memory", .{});
}

/// One in the game's folder.
fn openFile(name: []const u8) ReadError!W.ByteReader {
    return files.open(.game, name) catch |err| rt.explain(runtime, if (err == error.NotFound) error.NotFound else error.Failed, "can't open {s}: {s}", .{ name, rt.explanation(runtime, err) });
}

fn onExists(path: *skry.String) callconv(.c) bool {
    var a: Asked = undefined;
    a.init(path);
    defer a.deinit();
    a.ask();
    const is_there = exists.original(path);
    _ = a.say(a.outcome(is_there, true), true);
    return is_there;
}

fn onSize(path: *skry.String) callconv(.c) i64 {
    var a: Asked = undefined;
    a.init(path);
    defer a.deinit();
    a.ask();
    const its = if (a.hash) |hash| replaced.get(hash) else .nothing;
    const bytes: i64 = if (its == .size) @intCast(its.size) else size.original(path);
    _ = a.say(a.outcome(bytes != 0, true), true);
    return bytes;
}

/// We only learn whether there's one to load, not the result.
fn onLoad(kind: u32, path: *skry.String, done: ?*u8, context: usize, more: usize) callconv(.c) usize {
    {
        var a: Asked = undefined;
        a.init(path);
        defer a.deinit();
        a.ask();
        _ = a.say(a.outcome(false, false), false);
    }
    return load.original(kind, path, done, context, more);
}

fn onRead(out: *Relink.AssetData, kind: usize, path: *skry.String) callconv(.c) *Relink.AssetData {
    var a: Asked = undefined;
    a.init(path);
    defer a.deinit();
    a.askFirst();
    const given = read.original(out, kind, path);
    a.sayOpened(out.handle != 0);
    return given;
}

fn onOpen(out: *Relink.AssetReader, path: *skry.String) callconv(.c) *Relink.AssetReader {
    var a: Asked = undefined;
    a.init(path);
    defer a.deinit();
    a.askFirst();
    const given = open.original(out, path);
    a.sayOpened(out.it != null);
    return given;
}

/// Only for packed files, as it calls `loadAsset` for the rest.
fn onListed(_: *Assets, cpu: *W.Cpu) void {
    if (cpu.rcx == 0 or cpu.rdx == 0) return;
    var a: Asked = undefined;
    a.initNormal(@as([*]const u8, @ptrFromInt(cpu.rcx))[0..cpu.rdx]);
    defer a.deinit();
    a.ask();
    // One that's replaced goes to `loadAsset` too
    if (a.place != null and !a.isLoose() and a.by.len == 0) _ = a.say(.asked, false);
}

/// One the game asks for. Its path's taken before the game gets it, which may change it.
const Asked = struct {
    /// Empty if it shouldn't be reported: the archives aren't open, or out of memory.
    path: []const u8,

    hash: ?u64,

    /// Where it's from, or null if it doesn't exist.
    place: ?[]const u8,

    /// Whose replacement the game gets. Empty if it's the game's own.
    by: skry.String,

    /// From `AssetSource.used`, if that's been called already.
    asked: u64,

    memory: ?[]u8,
    short: [512]u8,
    place_text: [16]u8,

    fn init(a: *Asked, given: *const skry.String) void {
        a.reset();
        const text = given.slice();
        if (archives.isOpen != 1 or text.len == 0) return;
        const into = if (text.len <= a.short.len) a.short[0..text.len] else more: {
            a.memory = sdk.allocator.alloc(u8, text.len) catch return;
            break :more a.memory.?;
        };
        a.path = normal(text, into) orelse {
            // Paths outside `data` are never in the archives
            a.path = into;
            return;
        };
        a.find();
    }

    /// `path` is already normalized for the game's hash, and must last until it's reported.
    fn initNormal(a: *Asked, path: []const u8) void {
        a.reset();
        if (archives.isOpen != 1) return;
        a.path = path;
        a.find();
    }

    fn reset(a: *Asked) void {
        a.path = "";
        a.hash = null;
        a.place = null;
        a.by = .empty;
        a.asked = 0;
        a.memory = null;
    }

    fn find(a: *Asked) void {
        const hash = hashOf(a.path);
        a.hash = hash;
        if (isFound(findLoose(hash))) {
            a.place = "loose";
            return;
        }
        const at = findPacked(hash);
        if (isFound(at)) a.place = a.placeOf(@truncate(at), @truncate(at >> 32));
    }

    fn deinit(a: *Asked) void {
        if (a.memory) |m| sdk.allocator.free(m);
    }

    fn isLoose(a: *const Asked) bool {
        return std.mem.eql(u8, a.place orelse return false, "loose");
    }

    fn placeOf(a: *Asked, archive: u32, i: u32) []const u8 {
        const one = packedAt(archive, i) orelse return "packed";
        return std.fmt.bufPrint(&a.place_text, "data.{d}", .{one.file}) catch unreachable;
    }

    /// The game also gets nothing for an empty file, so it's only missing if it isn't anywhere.
    fn outcome(a: *const Asked, given: bool, only_checked: bool) W.AssetOutcome {
        if (given) return .loaded;
        if (a.place == null) return .missing;
        return if (only_checked) .loaded else .asked;
    }

    /// Asks plugins for it, which the game's look-ups then follow.
    fn ask(a: *Asked) void {
        const hash = a.hash orelse return;
        const ids = idsOf(hash, a.path);
        a.by = replaced.ask(&ids);
        if (a.by.len > 0) a.place = if (replaced.get(hash) == .missing) null else "loose";
    }

    /// `ask`, for one the game opens. Its path has to be known by then, as that's all its file says.
    fn askFirst(a: *Asked) void {
        a.ask();
        if (a.by.len > 0) a.asked = a.say(.asked, false);
    }

    fn sayOpened(a: *const Asked, is_there: bool) void {
        const how = a.outcome(is_there, false);
        if (a.asked != 0) said.finished(a.asked, how) else _ = a.say(how, false);
    }

    fn say(a: *const Asked, how: W.AssetOutcome, only_checked: bool) u64 {
        if (a.path.len == 0) return 0;
        const ids = idsOf(a.hash orelse 0, a.path);
        return said.used(.{
            .kind = .file,
            .ids = .from(ids[if (a.hash == null) 1 else 0..]),
            .type = .empty,
            .from = .from(a.place orelse ""),
            .outcome = how,
            .onlyChecked = only_checked,
            .replacedBy = a.by,
            .key = a.hash orelse hashOf(a.path),
        });
    }
};

/// The size of the packed file `path`, which is normalized for hashing. Null if there isn't one.
pub fn sizeOf(path: []const u8) ?u64 {
    const at = findPacked(hashOf(path));
    if (!isFound(at)) return null;
    return (packedAt(@truncate(at), @truncate(at >> 32)) orelse return null).size;
}

pub fn hashOf(path: []const u8) u64 {
    return std.hash.XxHash64.hash(archives.seed, path);
}

fn packedAt(archive: u32, i: u32) ?Packed {
    const all: [*]const ?*Relink.Archive = @ptrCast(archives.first orelse return null);
    return .at(@intFromPtr((all[archive] orelse return null).index orelse return null), i);
}

fn isFound(at: u64) bool {
    return at & 0x8000000080000000 == 0;
}

/// Normalizes `text` as the game does before hashing, into `into`, which can be the same memory. Null if it isn't under `data`.
fn normal(text: []const u8, into: []u8) ?[]u8 {
    for (text, into) |c, *to| to.* = if (c == '\\') '/' else std.ascii.toLower(c);
    const data = "data/";
    const at = std.mem.indexOf(u8, into, data) orelse return null;
    const path = into[at + data.len ..];
    return if (path.len == 0) null else path;
}

const tests = struct {
    test "a path as the game hashes it" {
        var into: [64]u8 = undefined;
        for ([_][]const u8{ "C:\\Example\\Data\\Model\\A.bin", "data/data/b.bin", "other/c.bin", "data/" }, [_]?[]const u8{ "model/a.bin", "data/b.bin", null, null }) |text, path| {
            const is = normal(text, into[0..text.len]);
            if (path) |p| try std.testing.expectEqualStrings(p, is.?) else try std.testing.expectEqual(null, is);
        }
    }
};

test {
    _ = tests;
    _ = Tiles;
    _ = textures;
}
