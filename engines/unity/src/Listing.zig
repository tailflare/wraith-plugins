//! What Unity has, as assets: bundles and what's in them, Addressables' catalogs and objects.

const std = @import("std");
const rt = @import("skry_rt_zig");
const Addressables = @import("Addressables.zig");
const Engine = @import("Engine.zig");
const Loads = @import("Loads.zig");
const Records = @import("Records.zig");
const log = @import("log.zig");
const Scene = @import("Scene.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const U = @import("unity").Unity;
const W = wraith.Wraith;

const Declared = U.Assets;
const Handle = Engine.Handle;
const gpa = memory.allocator;
const io = @import("io.zig").io;

const Listing = @This();

loads: Loads = .{},

/// Ids' scopes, so `read` can tell them apart. What's in a bundle is scoped by the bundle's name.
const bundle_scope = Loads.bundle_scope;

const addressables_scope = "Addressables";
pub const object_scope = Records.object_scope;

// Used by the hooks and `read`, which can run as it stops
var api: W.Api = .none;
var runtime: W.ManagedRuntime = .none;
var source: W.AssetSource = .none;

/// Lists what's asked, off Unity's main thread but for what has to be on it.
var listing: W.TaskGroup = .none;

var working: bool = false;

/// Unity's main thread has run a listing step, so catalogs can be read. The listing task's.
var started: bool = false;

/// What's asked for, under `asked_lock`. The lists allocate only past the most they've held.
var want_objects: bool = true;

var want_bundles: bool = true;
var want_catalogs: bool = true;

/// By instance id, as the game may let an object go before it's listed.
var new_objects: std.ArrayList(New) = .empty;

var asked_arena: std.heap.ArenaAllocator = .init(gpa);
var asked_lock: u32 = 0;

/// Bundles already listed, by name. The listing task's.
var known: std.StringHashMapUnmanaged(void) = .empty;

var known_arena: std.heap.ArenaAllocator = .init(gpa);

/// What a round of listing works in, its memory kept for the next.
var round: std.heap.ArenaAllocator = .init(gpa);

/// The last catalogs read, with bundle files by path and assets by path and name. Under `files_lock`.
var catalog: ?Addressables.Catalog = null;

var files: std.StringHashMapUnmanaged([]const u8) = .empty;
var by_path: CaseIgnored.Map(Spot) = .empty;
var by_name: CaseIgnored.Map(std.ArrayList(Spot)) = .empty;
var files_arena: std.heap.ArenaAllocator = .init(gpa);
var files_lock: u32 = 0;

/// A loaded object's instance id and where it came from.
const New = struct { id: u64, origin: Origin };

/// The bundle or `Resources` an object came from, and its path there.
pub const Origin = struct { scope: []const u8 = "", path: []const u8 = "" };

/// Where an asset is in the catalog.
const Spot = struct { bundle: u32, asset: u32 };

const CaseIgnored = struct {
    fn Map(comptime V: type) type {
        return std.HashMapUnmanaged([]const u8, V, CaseIgnored, std.hash_map.default_max_load_percentage);
    }

    pub fn hash(_: CaseIgnored, s: []const u8) u64 {
        var h: u64 = 14695981039346656037;
        for (s) |c| h = (h ^ std.ascii.toLower(c)) *% 1099511628211;
        return h;
    }

    pub fn eql(_: CaseIgnored, a: []const u8, b: []const u8) bool {
        return std.ascii.eqlIgnoreCase(a, b);
    }
};

/// After `Engine.init`.
pub fn start(l: *Listing, given: W.Api, game: W.ManagedRuntime) void {
    api = given;
    runtime = game;
    if (Declared.loadedBundles_find() == null and Declared.allOf_find() == null) log.write(.info, "This Unity has no list of its bundles or objects, so only Addressables' are listed", .{});
    source = given.assets().addSource(.from("Unity"), .{}, .from(readOne));
    if (source.table == null) return;
    Records.start(gpa);
    lock(&asked_lock);
    new_objects.ensureTotalCapacity(gpa, 64) catch {};
    unlock(&asked_lock);
    l.loads.start(given, game, source);
    listing = given.tasks().group();
    kick();
}

/// Waits for what it's listing.
pub fn stop(l: *Listing) void {
    if (listing.table != null) listing.drop();
    listing = .none;
    working = false;
    started = false;
    l.loads.stop();
    if (source.table != null) source.drop();
    source = .none;
    Records.stop();
    lock(&asked_lock);
    new_objects.deinit(gpa);
    new_objects = .empty;
    asked_arena.deinit();
    asked_arena = .init(gpa);
    want_objects = true;
    want_bundles = true;
    want_catalogs = true;
    unlock(&asked_lock);
    known.deinit(gpa);
    known = .empty;
    known_arena.deinit();
    known_arena = .init(gpa);
    round.deinit();
    round = .init(gpa);
    lock(&files_lock);
    if (catalog) |*c| c.deinit();
    catalog = null;
    files.deinit(gpa);
    files = .empty;
    by_path.deinit(gpa);
    by_path = .empty;
    by_name.deinit(gpa);
    by_name = .empty;
    files_arena.deinit();
    files_arena = .init(gpa);
    unlock(&files_lock);
    l.* = .{};
}

fn lock(word: *u32) void {
    while (@cmpxchgWeak(u32, word, 0, 1, .acquire, .monotonic) != null) {}
}

fn unlock(word: *u32) void {
    @atomicStore(u32, word, 0, .release);
}

// What's asked, from any thread

/// A scene's loaded, so there are new objects, and maybe new catalogs.
pub fn sceneLoaded() void {
    lock(&asked_lock);
    want_objects = true;
    want_catalogs = true;
    unlock(&asked_lock);
    kick();
}

/// A bundle the game's loaded, which may come from new catalogs.
pub fn bundleLoaded(bundle: Handle) void {
    if (bundle == .none) return;
    lock(&asked_lock);
    // Unity's own list of them is read again, where each is still there
    want_bundles = true;
    want_catalogs = true;
    unlock(&asked_lock);
    kick();
}

/// An object the game's loaded from a bundle or `Resources`.
pub fn objectLoaded(object: Handle, origin: Origin) void {
    const id = Engine.idOf(object);
    if (id == 0) return;
    lock(&asked_lock);
    if (copyOf(asked_arena.allocator(), origin)) |copy| new_objects.append(gpa, .{ .id = id, .origin = copy }) catch {} else |_| {}
    unlock(&asked_lock);
    kick();
}

fn copyOf(a: std.mem.Allocator, origin: Origin) error{OutOfMemory}!Origin {
    return .{ .scope = try a.dupe(u8, origin.scope), .path = try a.dupe(u8, origin.path) };
}

fn kick() void {
    if (@atomicRmw(bool, &working, .Xchg, true, .acq_rel)) return;
    if (listing.table == null or !listing.start(.init(&listing, run))) @atomicStore(bool, &working, false, .release);
}

// Listing

/// What a round lists.
const Round = struct {
    objects: bool = false,
    bundles: bool = false,
    catalogs: bool = false,
    new_objects: std.ArrayList(New) = .empty,

    fn empty(r: *const Round) bool {
        return !r.objects and !r.bundles and !r.catalogs and r.new_objects.items.len == 0;
    }
};

/// A task, till nothing more's asked.
fn run(_: *W.TaskGroup) void {
    while (true) {
        defer _ = round.reset(.{ .retain_with_limit = 1 << 20 });
        const a = round.allocator();
        var r: Round = .{};
        {
            lock(&asked_lock);
            defer unlock(&asked_lock);
            r = .{ .objects = want_objects, .bundles = want_bundles, .catalogs = want_catalogs };
            want_objects = false;
            want_bundles = false;
            want_catalogs = false;
            r.new_objects.ensureTotalCapacity(a, new_objects.items.len) catch {};
            for (new_objects.items) |n| {
                const origin = copyOf(a, n.origin) catch break;
                r.new_objects.append(a, .{ .id = n.id, .origin = origin }) catch break;
            }
            new_objects.clearRetainingCapacity();
            _ = asked_arena.reset(.{ .retain_with_limit = 1 << 16 });
            if (r.empty()) {
                @atomicStore(bool, &working, false, .release);
                return;
            }
        }
        // Objects first, as catalogs can't be read until Unity's main thread has run
        if (r.objects or r.new_objects.items.len > 0 or (r.catalogs and !started)) {
            if (!listOnMain(a, &r, .objects)) return @atomicStore(bool, &working, false, .release);
        }
        if (r.catalogs and started) listCatalogs(a) catch |err| if (err == error.Canceled) return @atomicStore(bool, &working, false, .release) else if (err == error.NotRunning) log.write(.debug, "Addressables' catalogs weren't listed, as the game's exiting", .{}) else log.write(.warn, "Can't list Addressables' catalogs: {t}", .{err});
        // Bundles last, so ones in a catalog are skipped
        if (r.bundles) if (!listOnMain(a, &r, .bundles)) return @atomicStore(bool, &working, false, .release);
    }
}

/// Lists part of a round on Unity's main thread. False if cancelled.
fn listOnMain(a: std.mem.Allocator, r: *const Round, part: Found.Part) bool {
    var found: Found = .{ .a = a, .round = r, .part = part };
    onMain(&found, Found.onMain) catch |err| {
        log.write(.debug, "Can't list Unity's {t}, as {s}", .{ part, whyNot(err) });
        return err != error.Cancelled;
    };
    started = true;
    if (found.failed) |_| {
        if (found.entries.items.len > 0) say(a, found.entries.items) catch |err| log.write(.warn, "Can't list Unity's {t}: {t}", .{ part, err });
        for (found.new.items) |name| known.put(gpa, known_arena.allocator().dupe(u8, name) catch continue, {}) catch {};
        if (part == .objects and r.objects) log.write(.debug, "Listed {d} of Unity's objects", .{found.objects});
    } else |err| log.write(.warn, "Can't list Unity's {t}: {t}", .{ part, err });
    return true;
}

/// Addressables' catalogs, when they've changed.
fn listCatalogs(a: std.mem.Allocator) !void {
    const known_key = if (catalog) |c| c.key else 0;
    const fresh = switch (try Addressables.read(gpa, runtime, api.tasks(), known_key)) {
        .none, .same => return,
        .fresh => |c| c,
    };
    lock(&files_lock);
    var old = catalog;
    catalog = fresh;
    const indexed = index(&catalog.?);
    unlock(&files_lock);
    if (old) |*o| o.deinit();
    try indexed;
    const c = &catalog.?;
    var entries: std.ArrayList(W.AssetEntry) = .empty;
    for (c.bundles.items) |*b| {
        // Also by its file, as the load hooks report it
        const file: []const W.AssetId = &.{ .{ .kind = .name, .scope = .from(bundle_scope), .text = .from(std.fs.path.basename(b.file)), .value = 0 }, .{ .kind = .path, .scope = .from(bundle_scope), .text = .from(b.file), .value = 0 } };
        try entries.append(a, .{ .kind = .container, .ids = try ids(a, &.{ bundleId(b), file[0], file[1] }), .type = .from("AssetBundle"), .from = .empty, .size = .from(null), .key = 0 });
        for (b.assets.items) |*asset| try entries.append(a, try assetEntry(a, asset, b.path));
    }
    for (c.loose.items) |*asset| try entries.append(a, try assetEntry(a, asset, ""));
    try say(a, entries.items);
}

/// Lists entries under their keys from `Records`, and removes the keys they replaced.
fn say(a: std.mem.Allocator, entries: []const W.AssetEntry) error{OutOfMemory}!void {
    var keyed: std.ArrayList(W.AssetEntry) = try .initCapacity(a, entries.len);
    var replaced: std.ArrayList(u64) = .empty;
    for (entries) |e| {
        const placed = try Records.place(a, e.kind, e.ids.slice(), e.type.slice(), e.from.slice(), e.size.get(), true);
        keyed.appendAssumeCapacity(placed.record.entry(placed.key));
        try replaced.appendSlice(a, placed.replaced);
    }
    source.list(.from(keyed.items));
    if (replaced.items.len > 0) source.remove(.from(replaced.items));
}

/// Reports a use under its key from `Records`. Returns the id for `finished`.
pub fn used(use: W.AssetUse) u64 {
    var held: std.heap.ArenaAllocator = .init(gpa);
    defer held.deinit();
    const placed = Records.place(held.allocator(), use.kind, use.ids.slice(), use.type.slice(), use.from.slice(), null, false) catch return 0;
    var keyed = use;
    keyed.key = placed.key;
    keyed.ids = .from(placed.record.ids);
    const id = source.used(keyed);
    if (placed.lists) source.list(.from(&[_]W.AssetEntry{placed.record.entry(placed.key)}));
    if (placed.replaced.len > 0) source.remove(.from(placed.replaced));
    return id;
}

/// Builds the catalog lookups. Under `files_lock`.
fn index(c: *const Addressables.Catalog) error{OutOfMemory}!void {
    files.clearRetainingCapacity();
    by_path.clearRetainingCapacity();
    by_name.clearRetainingCapacity();
    _ = files_arena.reset(.retain_capacity);
    for (c.bundles.items, 0..) |*b, bi| {
        try files.put(gpa, b.path, b.file);
        for (b.assets.items, 0..) |*asset, ai| {
            const spot: Spot = .{ .bundle = @intCast(bi), .asset = @intCast(ai) };
            try by_path.put(gpa, asset.id, spot);
            const named = try by_name.getOrPut(gpa, stemOf(asset.id));
            if (!named.found_existing) named.value_ptr.* = .empty;
            try named.value_ptr.append(files_arena.allocator(), spot);
        }
    }
}

/// The file name without its extension, as Unity names assets.
fn stemOf(path: []const u8) []const u8 {
    const base = std.fs.path.basenamePosix(path);
    return base[0 .. base.len - std.fs.path.extension(base).len];
}

fn bundleId(b: *const Addressables.Bundle) W.AssetId {
    return .{ .kind = .path, .scope = .from(addressables_scope), .text = .from(b.path), .value = 0 };
}

/// Its path in its bundle, scoped by the bundle's name, which is its file's as Unity has it.
fn assetEntry(a: std.mem.Allocator, asset: *const Addressables.Asset, from: []const u8) !W.AssetEntry {
    var given: [2]W.AssetId = undefined;
    return .{
        .kind = .object,
        .ids = try ids(a, idsOf(asset, from, &given)),
        .type = .from(asset.type),
        .from = .from(from),
        .size = .from(null),
        .key = 0,
    };
}

/// A catalog asset's ids, its address first if it has one, in `into`.
fn idsOf(asset: *const Addressables.Asset, from: []const u8, into: *[2]W.AssetId) []const W.AssetId {
    const path: W.AssetId = .{ .kind = .path, .scope = .from(if (from.len > 0) std.fs.path.basenamePosix(from) else addressables_scope), .text = .from(asset.id), .value = 0 };
    if (asset.address.len == 0) {
        into[0] = path;
        return into[0..1];
    }
    into.* = .{ .{ .kind = .key, .scope = .from(addressables_scope), .text = .from(asset.address), .value = 0 }, path };
    return into;
}

/// Whether a catalog has an asset at `path`, case ignored.
fn inCatalog(path: []const u8) bool {
    lock(&files_lock);
    defer unlock(&files_lock);
    return by_path.contains(path);
}

/// A catalog asset in a bundle file.
pub const Named = struct { file: []const u8, id: []const u8 };

/// Catalog assets called `name`, case ignored, of `type_name` first. Only ones in local files.
pub fn catalogNamed(a: std.mem.Allocator, name: []const u8, type_name: []const u8) error{OutOfMemory}![]const Named {
    lock(&files_lock);
    defer unlock(&files_lock);
    const c = if (catalog) |*c| c else return &.{};
    const spots = by_name.get(name) orelse return &.{};
    var out: std.ArrayList(Named) = .empty;
    for ([_]bool{ true, false }) |same_first| for (spots.items) |s| {
        const b = &c.bundles.items[s.bundle];
        const asset = &b.assets.items[s.asset];
        const same = type_name.len == 0 or asset.type.len == 0 or std.mem.eql(u8, asset.type, type_name);
        if (same != same_first or std.mem.indexOf(u8, b.file, "://") != null) continue;
        try out.append(a, .{ .file = try a.dupe(u8, b.file), .id = try a.dupe(u8, asset.id) });
    };
    return out.items;
}

fn ids(a: std.mem.Allocator, of: []const W.AssetId) error{OutOfMemory}!skry.ConstSlice(W.AssetId) {
    return .from(try a.dupe(W.AssetId, of));
}

/// What the main thread found, in `a`.
const Found = struct {
    a: std.mem.Allocator,
    round: *const Round,
    part: Part,
    entries: std.ArrayList(W.AssetEntry) = .empty,
    failed: error{OutOfMemory}!void = {},
    objects: usize = 0,

    /// The names of bundles that weren't known.
    new: std.ArrayList([]const u8) = .empty,

    /// Class names by an object's first word, its class or vtable, so each is asked once.
    classes: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,

    const Part = enum { objects, bundles };

    fn onMain(f: *Found) void {
        f.failed = f.add(f.round);
    }

    fn add(f: *Found, r: *const Round) error{OutOfMemory}!void {
        if (f.part == .bundles) {
            const loaded = Declared.loadedBundles_find() orelse return;
            var all: std.ArrayList(Handle) = .empty;
            for (loaded().slice()) |b| try all.append(f.a, Scene.handle(b));
            for (all.items) |b| try f.bundle(b);
            return;
        }
        if (r.objects) {
            if (Declared.allOf_find()) |all_of| {
                const all = all_of(.from("UnityEngine.Object")).slice();
                try f.entries.ensureUnusedCapacity(f.a, all.len);
                for (all) |o| try f.object(Scene.handle(o), .{});
                f.objects = all.len;
            }
        }
        // Also after the full list, to add where they came from
        for (r.new_objects.items) |n| {
            const h = byId(n.id);
            if (Engine.alive(h)) try f.object(h, n.origin);
        }
    }

    /// Adds an object with its name, class, size and origin.
    fn object(f: *Found, h: Handle, origin: Origin) error{OutOfMemory}!void {
        const id = Engine.idOf(h);
        if (id == 0) return;
        const name = try nameOf(f.a, h);
        var given: [3]W.AssetId = undefined;
        var n: usize = 0;
        given[n] = .{ .kind = .number, .scope = .from(object_scope), .text = .empty, .value = id };
        n += 1;
        if (name.len > 0) {
            given[n] = .{ .kind = .name, .scope = .from(object_scope), .text = .from(name), .value = 0 };
            n += 1;
        }
        if (origin.path.len > 0) {
            given[n] = .{ .kind = Loads.idKindOf(origin.path), .scope = .from(origin.scope), .text = .from(origin.path), .value = 0 };
            n += 1;
        }
        const size: i64 = if (Declared.sizeOf_find()) |size| size(Scene.ptr(U.Object, h)) else 0;
        try f.entries.append(f.a, .{
            .kind = .object,
            .ids = try ids(f.a, given[0..n]),
            .type = .from(try f.classOf(h)),
            .from = .from(origin.scope),
            .size = .from(if (size > 0) @as(u64, @intCast(size)) else null),
            .key = 0,
        });
    }

    /// Adds a new bundle and its contents, unless a catalog lists them.
    fn bundle(f: *Found, b: Handle) error{OutOfMemory}!void {
        const name = try nameOf(f.a, b);
        if (name.len == 0 or known.contains(name)) return;
        for (f.new.items) |n| if (std.mem.eql(u8, n, name)) return;
        try f.new.append(f.a, name);
        const assets = try f.names(b, "UnityEngine.AssetBundle:GetAllAssetNames");
        if (assets.len > 0 and inCatalog(assets[0])) return;
        try f.entries.append(f.a, .{ .kind = .container, .ids = try ids(f.a, &.{.{ .kind = .name, .scope = .from(bundle_scope), .text = .from(name), .value = 0 }}), .type = .from("AssetBundle"), .from = .empty, .size = .from(null), .key = 0 });
        try f.listIn(assets, name, .object);
        try f.listIn(try f.names(b, "UnityEngine.AssetBundle:GetAllScenePaths"), name, .scene);
    }

    fn listIn(f: *Found, paths: []const []const u8, from: []const u8, kind: W.AssetKind) error{OutOfMemory}!void {
        for (paths) |path| try f.entries.append(f.a, .{
            .kind = kind,
            .ids = try ids(f.a, &.{.{ .kind = .path, .scope = .from(from), .text = .from(path), .value = 0 }}),
            .type = .from(typeByExtension(path)),
            .from = .from(from),
            .size = .from(null),
            .key = 0,
        });
    }

    /// The `string[]` a bundle's `method` gives, in `a`.
    fn names(f: *Found, bundle_: Handle, comptime method: []const u8) error{OutOfMemory}![]const []const u8 {
        // Older Unity lacks some. Log that once
        const Missing = struct {
            var is = false;
        };
        if (Missing.is) return &.{};
        const got = Engine.invoke(method, bundle_, .{}) catch |err| {
            if (err == error.NotFound) {
                Missing.is = true;
                log.write(.debug, "This Unity has no {s}", .{method});
            } else log.write(.debug, "No {s}: {t}", .{ method, err });
            return &.{};
        };
        const array = switch (got) {
            .object => |at| at,
            else => return &.{},
        };
        if (array == 0) return &.{};
        // Still, as reading each string can run the collector
        const held = runtime.hold(array).get() catch return &.{};
        defer held.drop();
        var out: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (true) : (i += 1) {
            const items = Engine.arrayItems(held.address());
            if (i >= items.len) break;
            if (items[i] == 0) continue;
            const text = runtime.textOf(items[i]).get() catch continue;
            try out.append(f.a, try f.a.dupe(u8, text.slice()));
        }
        return out.items;
    }

    /// Its class's short name, asked once a class.
    fn classOf(f: *Found, h: Handle) error{OutOfMemory}![]const u8 {
        const object_ = Engine.objectOf(h);
        if (object_ == 0) return "";
        const class_word = @as(*const usize, @ptrFromInt(object_)).*;
        if (f.classes.get(class_word)) |n| return n;
        const full = runtime.classOf(object_).get() catch return "";
        const short = try f.a.dupe(u8, Engine.shortName(full.slice()));
        try f.classes.put(f.a, class_word, short);
        return short;
    }
};

/// The loaded bundle called `name`, case ignored, as Unity names them by their files. On the main thread.
pub fn loadedBundle(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}!Handle {
    const loaded = Declared.loadedBundles_find() orelse return .none;
    var all: std.ArrayList(Handle) = .empty;
    for (loaded().slice()) |b| try all.append(a, Scene.handle(b));
    for (all.items) |b| if (std.ascii.eqlIgnoreCase(try nameOf(a, b), name)) return b;
    return .none;
}

/// The game's loaded bundle that has `asset`, whatever it's called. Main thread.
pub fn bundleWith(a: std.mem.Allocator, asset: []const u8) error{OutOfMemory}!Handle {
    const loaded = Declared.loadedBundles_find() orelse return .none;
    var all: std.ArrayList(Handle) = .empty;
    for (loaded().slice()) |b| try all.append(a, Scene.handle(b));
    const text: W.ManagedValue.Value = .{ .text = .from(asset) };
    for (all.items) |b| switch (Engine.invoke("UnityEngine.AssetBundle:Contains", b, .{text}) catch continue) {
        .flag => |has| if (has) return b,
        else => {},
    };
    return .none;
}

/// The object with instance id `id`, if it's still there. On the main thread.
pub fn byId(id: u64) Handle {
    if (Engine.generation() == .entity) return @fromBackingInt(id);
    const f = U.Scene.fromInstanceId_find() orelse return .none;
    return Scene.handle(f(@bitCast(@as(u32, @truncate(id)))));
}

/// A copy, in `a`. On the main thread.
pub fn nameOf(a: std.mem.Allocator, h: Handle) error{OutOfMemory}![]const u8 {
    const f = U.Object.get_name_find() orelse return "";
    return a.dupe(u8, f(Scene.ptr(U.Object, h)).slice());
}

pub const ReadError = error{ NotFound, Unsupported, Failed };

/// For the `AssetSource`: a bundle's file, or a loaded TextAsset's bytes.
fn readOne(given_ids: skry.ConstSlice(W.AssetId), offset: u64, given_into: skry.Slice(u8)) ReadError!u64 {
    const r = api.runtime();
    const into = given_into.slice();
    for (given_ids.slice()) |id| {
        const scope = id.scope.slice();
        if (id.kind == .path and std.mem.eql(u8, scope, addressables_scope)) {
            const file = fileOf(id.text.slice()) orelse continue;
            defer gpa.free(file);
            return readFile(file, offset, into);
        }
        if (std.mem.eql(u8, scope, bundle_scope)) {
            const file = switch (id.kind) {
                .path => gpa.dupe(u8, id.text.slice()) catch return error.Failed,
                .name => Loads.fileOf(gpa, id.text.slice()) orelse continue,
                else => continue,
            };
            defer gpa.free(file);
            return readFile(file, offset, into);
        }
        if (id.kind == .number and std.mem.eql(u8, scope, object_scope)) {
            var bytes: Bytes = .{ .id = id.value, .offset = offset, .into = into };
            onMain(&bytes, Bytes.read) catch |err| return rt.explain(r, error.Failed, "{s}", .{whyNot(err)});
            return bytes.result catch |err| rt.explain(r, err, "{s}", .{bytes.why});
        }
    }
    return rt.explain(r, error.Unsupported, "only TextAssets and bundles Unity's loaded or Addressables knows can be read so far", .{});
}

/// A copy, allocated with `gpa`, or null if it's no bundle of Addressables' or not a file.
pub fn fileOf(path: []const u8) ?[]const u8 {
    lock(&files_lock);
    defer unlock(&files_lock);
    const file = files.get(path) orelse return null;
    if (std.mem.indexOf(u8, file, "://") != null) return null;
    return gpa.dupe(u8, file) catch null;
}

/// Like `fileOf`, for a bundle Addressables knows called `name`, as Unity names loaded ones.
pub fn fileNamed(a: std.mem.Allocator, name: []const u8) ?[]const u8 {
    lock(&files_lock);
    defer unlock(&files_lock);
    var it = files.iterator();
    while (it.next()) |e| {
        if (!std.ascii.eqlIgnoreCase(std.fs.path.basenamePosix(e.key_ptr.*), name)) continue;
        if (std.mem.indexOf(u8, e.value_ptr.*, "://") != null) return null;
        return a.dupe(u8, e.value_ptr.*) catch null;
    }
    return null;
}

fn readFile(path: []const u8, offset: u64, into: []u8) ReadError!u64 {
    const r = api.runtime();
    const file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |err| return switch (err) {
        error.FileNotFound => rt.explain(r, error.NotFound, "{s} doesn't exist", .{path}),
        else => rt.explain(r, error.Failed, "can't open {s}: {t}", .{ path, err }),
    };
    defer file.close(io);
    return file.readPositionalAll(io, into, offset) catch |err| rt.explain(r, error.Failed, "can't read {s}: {t}", .{ path, err });
}

/// Runs `work(ctx)` on Unity's main thread after its next `Update`, and waits for it.
pub fn onMain(ctx: anytype, comptime work: fn (@TypeOf(ctx)) void) W.PhaseError.Error!void {
    return api.tasks().within(W.Update, .after, .init(ctx, work)).check();
}

/// Why Unity's main thread didn't run what was asked.
pub fn whyNot(err: W.PhaseError.Error) []const u8 {
    return switch (err) {
        error.NoFrames => "Unity's main thread hasn't run yet",
        error.CantMove => "it was asked on Unity's main thread",
        error.Cancelled => "it was cancelled",
        error.Unexpected => "of an unknown error",
    };
}

/// A TextAsset's bytes, read on the main thread.
const Bytes = struct {
    /// The object's instance id.
    id: u64,

    offset: u64,
    into: []u8,
    result: ReadError!u64 = 0,

    /// Why it failed, lasting as long as its error's explanation.
    why: []const u8 = "",

    fn read(b: *Bytes) void {
        // It may be long gone since it was listed
        const object = byId(b.id);
        if (!Engine.alive(object)) return b.fail(error.NotFound, "Unity's let it go");
        const class = Engine.classOf(object) orelse return b.fail(error.NotFound, "Unity's let it go");
        if (!std.mem.eql(u8, class, "UnityEngine.TextAsset")) return b.fail(error.Unsupported, "only TextAssets can be read so far");
        const got = Engine.invoke("UnityEngine.TextAsset:get_bytes", object, .{}) catch |err| return b.fail(error.Failed, log.explain(err));
        const array = switch (got) {
            .object => |at| at,
            else => return,
        };
        const bytes = Engine.arrayOf(u8, array);
        const from = bytes[@min(b.offset, bytes.len)..];
        const n = @min(from.len, b.into.len);
        @memcpy(b.into[0..n], from[0..n]);
        b.result = n;
    }

    fn fail(b: *Bytes, err: ReadError, why: []const u8) void {
        b.result = err;
        b.why = why;
    }
};

/// What an asset path's extension says it is, as Unity imports it.
fn typeByExtension(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const kinds = [_][2][]const u8{
        .{ ".prefab", "Prefab" },                                 .{ ".unity", "Scene" },        .{ ".mat", "Material" },
        .{ ".png", "Texture" },                                   .{ ".jpg", "Texture" },        .{ ".tga", "Texture" },
        .{ ".psd", "Texture" },                                   .{ ".exr", "Texture" },        .{ ".fbx", "Model" },
        .{ ".obj", "Model" },                                     .{ ".anim", "AnimationClip" }, .{ ".controller", "AnimatorController" },
        .{ ".overridecontroller", "AnimatorOverrideController" }, .{ ".asset", "Asset" },        .{ ".wav", "AudioClip" },
        .{ ".ogg", "AudioClip" },                                 .{ ".mp3", "AudioClip" },      .{ ".shader", "Shader" },
        .{ ".txt", "TextAsset" },                                 .{ ".json", "TextAsset" },     .{ ".bytes", "TextAsset" },
        .{ ".ttf", "Font" },                                      .{ ".otf", "Font" },           .{ ".spriteatlas", "SpriteAtlas" },
        .{ ".mp4", "VideoClip" },                                 .{ ".playable", "Timeline" },
    };
    for (kinds) |k| if (std.ascii.eqlIgnoreCase(ext, k[0])) return k[1];
    return "";
}
