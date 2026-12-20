//! Unreal's packages and their public objects, loaded or on disk, as assets.

const std = @import("std");
const log = @import("log.zig");
const memory = @import("memory.zig");
const Reflection = @import("Reflection.zig");
const Registry = @import("Registry.zig");
const wraith = @import("wraith");
const W = wraith.Wraith;

const gpa = memory.allocator;
const io = @import("io.zig").io;
const object = Reflection.object;

/// Entries listed at a time.
const batch = 1024;

/// Packages that aren't assets.
const left_out = [_][]const u8{ "/Script/", "/Engine/Transient", "/Temp/", "/Memory/" };

var api: W.Api = .none;
var ue: *const Reflection = undefined;
var source: W.AssetSource = .none;
var listing: W.TaskGroup = .none;
var package_class: usize = 0;

/// `made` reports, from `start` till `stop`.
var on: bool = false;

/// Each asset's object by its key, and its key by its object, under `lock`.
var objects: std.AutoHashMapUnmanaged(u64, At) = .empty;

var keys: std.AutoHashMapUnmanaged(usize, u64) = .empty;

/// Each asset's `FAssetData` by key, and the registry, under `lock`.
var records: std.AutoHashMapUnmanaged(u64, usize) = .empty;

var registry: ?Registry = null;

/// Set by whichever of the listing or `Update` comes second lists what's on disk.
var disk_waits: bool = false;

var updates: bool = false;

var lock: std.Io.Mutex = .init;

const At = struct { object: usize, slot: u32 };

/// After the loop's started, before the scene's listener hears anything.
pub fn start(given: W.Api, reflection: *const Reflection) void {
    api = given;
    ue = reflection;
    var found: [1]usize = undefined;
    ue.findIn("/Script/CoreUObject", &.{"Package"}, &found);
    if (found[0] == 0) return log.write(.info, "Unreal's Package class isn't there, so no assets are listed", .{});
    package_class = found[0];
    source = given.assets().addSource(.from("Unreal"), .{}, .none);
    if (source.table == null) return;
    @atomicStore(bool, &on, true, .release);
    listing = given.tasks().group();
    if (listing.table != null) _ = listing.start(.init(&listing, listAll));
}

/// After the scene's listener has stopped.
pub fn stop() void {
    @atomicStore(bool, &on, false, .release);
    if (listing.table != null) listing.drop();
    listing = .none;
    if (source.table != null) source.drop();
    source = .none;
    inline for (.{ &objects, &keys, &records }) |m| {
        m.deinit(gpa);
        m.* = .empty;
    }
    registry = null;
    @atomicStore(bool, &disk_waits, false, .release);
    @atomicStore(bool, &updates, false, .release);
}

/// `Update`'s begun, on the game thread, so what's on disk can be asked for.
pub fn updating() void {
    @atomicStore(bool, &updates, true, .seq_cst);
    if (@atomicRmw(bool, &disk_waits, .Xchg, false, .seq_cst) and listing.table != null) _ = listing.start(.init(&listing, listLater));
}

fn listLater(_: *W.TaskGroup) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    listDisk(&arena) catch log.write(.warn, "Out of memory listing the asset registry's assets", .{});
}

/// The object an asset of ours is, if it's still there. Game thread.
pub fn objectOf(key: u64) ?usize {
    const at = at: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        break :at objects.get(key) orelse return null;
    };
    return if (ue.objects.isAt(at.object, at.slot)) at.object else null;
}

/// Its object, loaded through the registry if it isn't. Game thread.
pub fn loaded(key: u64) ?usize {
    if (objectOf(key)) |obj| return obj;
    const r, const record = found: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const r = registry orelse return null;
        break :found .{ r, records.get(key) orelse return null };
    };
    const obj = r.load(ue, record);
    if (obj == 0) return null;
    remember(obj, key);
    return obj;
}

fn remember(obj: usize, key: u64) void {
    // Read carefully, as `made` may be on another thread
    const slot = @import("objects.zig").slotAt(ue.mem, obj) orelse return;
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    objects.put(gpa, key, .{ .object = obj, .slot = slot }) catch return;
    keys.put(gpa, obj, key) catch {};
}

/// From the scene's listener, as `obj` is freed, on any thread.
pub fn freed(obj: usize) void {
    if (!@atomicLoad(bool, &on, .acquire)) return;
    const key = key: {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        const kv = keys.fetchRemove(obj) orelse return;
        _ = objects.remove(kv.value);
        break :key kv.value;
    };
    source.unloaded(.from(&[_]u64{key}));
}

/// From the object listener as `obj` is made, any thread.
pub fn made(obj: usize) void {
    if (!@atomicLoad(bool, &on, .acquire)) return;
    var buf: Text = undefined;
    const found = assetOf(obj, &buf) orelse return;
    var ids = [_]W.AssetId{idOf(found.path)};
    remember(obj, keyOf(found.path));
    _ = source.used(.{ .kind = found.kind, .ids = .from(&ids), .type = .from(found.type), .from = .from(found.from), .outcome = .loaded, .key = keyOf(found.path) });
}

/// What's loaded already, in batches.
fn listAll(_: *W.TaskGroup) void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var entries: std.ArrayList(W.AssetEntry) = .empty;
    var listed: usize = 0;
    const count = ue.objects.count();
    for (0..count) |i| {
        if (!@atomicLoad(bool, &on, .acquire)) return;
        const obj = ue.objects.get(i) orelse continue;
        var buf: Text = undefined;
        const found = assetOf(obj, &buf) orelse continue;
        remember(obj, keyOf(found.path));
        add(arena.allocator(), &entries, found, true) catch return log.write(.warn, "Out of memory listing Unreal's assets", .{});
        if (entries.items.len < batch) continue;
        source.list(.from(entries.items));
        listed += entries.items.len;
        entries = .empty;
        _ = arena.reset(.retain_capacity);
    }
    source.list(.from(entries.items));
    listed += entries.items.len;
    log.write(.info, "Listed {d} loaded packages and assets", .{listed});
    entries = .empty;
    _ = arena.reset(.retain_capacity);
    listDisk(&arena) catch log.write(.warn, "Out of memory listing the asset registry's assets", .{});
}

/// What the registry has on disk, in batches, by their loaded paths.
fn listDisk(arena: *std.heap.ArenaAllocator) error{OutOfMemory}!void {
    const r = Registry.find(ue) orelse return;
    {
        lock.lockUncancelable(io);
        defer lock.unlock(io);
        registry = r;
    }
    var asking: Asking = .{ .r = &r };
    api.tasks().within(W.Update, .after, .init(&asking, Asking.run)).check() catch |err| switch (err) {
        error.NoFrames => if (!@atomicLoad(bool, &updates, .seq_cst)) {
            // Asked again once updates begin
            @atomicStore(bool, &disk_waits, true, .seq_cst);
            if (@atomicLoad(bool, &updates, .seq_cst) and @atomicRmw(bool, &disk_waits, .Xchg, false, .seq_cst)) _ = listing.start(.init(&listing, listLater));
            return;
        } else return log.write(.warn, "Can't ask the asset registry for its assets: {t}", .{err}),
        else => return log.write(.warn, "Can't ask the asset registry for its assets: {t}", .{err}),
    };
    const array = asking.array orelse return log.write(.info, "The asset registry isn't there to ask, so only loaded assets are listed", .{});
    const data = @intFromPtr(array.data orelse return);
    var packages: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer packages.deinit(gpa);
    var entries: std.ArrayList(W.AssetEntry) = .empty;
    var listed: usize = 0;
    for (0..@intCast(@max(array.num, 0))) |i| {
        if (!@atomicLoad(bool, &on, .acquire)) return;
        const record = data + i * r.stride;
        var package_buf: [Reflection.Names.text_most]u8 = undefined;
        var name_buf: [Reflection.Names.text_most]u8 = undefined;
        var class_buf: [Reflection.Names.text_most]u8 = undefined;
        const package = ue.fname(record + r.package_at, &package_buf) orelse continue;
        if (package.len < 2 or package[0] != '/' or leftOut(package)) continue;
        const name = ue.fname(record + r.asset_at, &name_buf) orelse continue;
        const a = arena.allocator();
        if (!(try packages.getOrPut(gpa, keyOf(package))).found_existing)
            try add(a, &entries, .{ .kind = .container, .path = package, .type = "Package", .from = "" }, false);
        const path = try std.fmt.allocPrint(a, "{s}.{s}", .{ package, name });
        {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            try records.put(gpa, keyOf(path), record);
        }
        try add(a, &entries, .{ .kind = .object, .path = path, .type = ue.fname(record + r.class_at, &class_buf) orelse "", .from = package }, false);
        if (entries.items.len < batch) continue;
        source.list(.from(entries.items));
        listed += entries.items.len;
        entries = .empty;
        _ = arena.reset(.retain_capacity);
    }
    source.list(.from(entries.items));
    listed += entries.items.len;
    log.write(.info, "Listed {d} packages and assets on disk, from the asset registry", .{listed});
}

/// The registry's assets, asked for on the game thread.
const Asking = struct {
    r: *const Registry,
    array: ?@import("Mem.zig").TArray = null,

    fn run(x: *Asking) void {
        x.array = x.r.all(ue) catch null;
    }
};

fn add(a: std.mem.Allocator, entries: *std.ArrayList(W.AssetEntry), found: Found, is_loaded: bool) error{OutOfMemory}!void {
    const path = try a.dupe(u8, found.path);
    const ids = try a.alloc(W.AssetId, 1);
    ids[0] = idOf(path);
    try entries.append(a, .{
        .kind = found.kind,
        .ids = .from(ids),
        .type = .from(try a.dupe(u8, found.type)),
        .from = .from(try a.dupe(u8, found.from)),
        .size = .none,
        .key = keyOf(path),
        .isLoaded = is_loaded,
    });
}

/// A package's path, and an object's, like `/Game/Maps/Town.Town`, with its class's name.
const Text = struct { path: [Reflection.Names.text_most * 2 + 1]u8, type: [Reflection.Names.text_most]u8 };

const Found = struct { kind: W.AssetKind, path: []const u8, type: []const u8, from: []const u8 };

/// A package, or a public object in one, read carefully.
fn assetOf(obj: usize, buf: *Text) ?Found {
    const class = ue.classOf(obj) orelse return null;
    const flags = ue.mem.read(u32, obj + object.flags) orelse return null;
    if (flags & (Reflection.class_default | 0x20) != 0) return null;
    const outer = ue.outerOf(obj) orelse {
        if (class != package_class) return null;
        const path = ue.nameOf(obj, &buf.path) orelse return null;
        if (leftOut(path)) return null;
        return .{ .kind = .container, .path = path, .type = "Package", .from = "" };
    };
    if (flags & public_flag == 0 or ue.outerOf(outer) != null) return null;
    const package = ue.nameOf(outer, &buf.path) orelse return null;
    if (leftOut(package)) return null;
    buf.path[package.len] = '.';
    const name = ue.nameOf(obj, buf.path[package.len + 1 ..]) orelse return null;
    return .{
        .kind = .object,
        .path = buf.path[0 .. package.len + 1 + name.len],
        .type = ue.nameOf(class, &buf.type) orelse "",
        .from = buf.path[0..package.len],
    };
}

/// `RF_Public`, which assets are.
const public_flag = 0x1;

fn leftOut(path: []const u8) bool {
    for (left_out) |x| if (std.mem.startsWith(u8, path, x)) return true;
    return false;
}

fn idOf(path: []const u8) W.AssetId {
    return .{ .kind = .path, .scope = .from(""), .text = .from(path), .value = 0 };
}

fn keyOf(path: []const u8) u64 {
    return std.hash.Wyhash.hash(0, path);
}
