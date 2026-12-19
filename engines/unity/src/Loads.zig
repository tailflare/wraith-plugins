//! What the game loads, as assets' use, from hooks on Unity's engine calls. What a load gives is listed too.

const std = @import("std");
const Engine = @import("Engine.zig");
const Listing = @import("Listing.zig");
const log = @import("log.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const U = @import("unity").Unity;
const W = wraith.Wraith;

const Handle = Engine.Handle;
const Span = U.Assets.Span;
const gpa = memory.allocator;
const word = @sizeOf(usize);

const Loads = @This();

hooks: std.ArrayList(W.Hook) = .empty,

/// Ids' scopes, as `Listing` has them. What's in a bundle is scoped by the bundle's name.
pub const bundle_scope = "AssetBundle";

pub const resources_scope = "Resources";
pub const scene_scope = "Scene";

// There before the detours' first calls, till `stop`
var source: W.AssetSource = .none;
var runtime: W.ManagedRuntime = .none;
var entity = false;

/// Under `lock`: names of bundles and types, bundle files, and uses still asked.
var bundles: std.AutoHashMapUnmanaged(u64, []const u8) = .empty;

var types: std.AutoHashMapUnmanaged(usize, []const u8) = .empty;
var files: std.StringHashMapUnmanaged([]const u8) = .empty;
var asked: std.AutoHashMapUnmanaged(u64, u64) = .empty;

/// Names of bundles the game loaded from memory or a stream, not a file.
var from_bytes: std.StringHashMapUnmanaged(void) = .empty;

var arena: std.heap.ArenaAllocator = .init(gpa);
var lock_word: u32 = 0;

/// After `Engine.init`.
pub fn start(l: *Loads, given: W.Api, game: W.ManagedRuntime, said: W.AssetSource) void {
    source = said;
    runtime = game;
    const gen = Engine.generation() orelse return;
    entity = gen == .entity;
    if (entity) l.hookUnity7(given) else if (gen == .native) l.hookAll(given, true) else l.hookAll(given, false);
    log.write(.debug, "Watching {d} of Unity's loading calls", .{l.hooks.items.len});
}

/// Waits for the detours running.
pub fn stop(l: *Loads) void {
    for (l.hooks.items) |h| h.drop();
    l.hooks.deinit(gpa);
    lock();
    bundles.deinit(gpa);
    types.deinit(gpa);
    files.deinit(gpa);
    asked.deinit(gpa);
    from_bytes.deinit(gpa);
    from_bytes = .empty;
    bundles = .empty;
    types = .empty;
    files = .empty;
    asked = .empty;
    arena.deinit();
    arena = .init(gpa);
    unlock();
    source = .none;
    l.* = .{};
}

fn lock() void {
    while (@cmpxchgWeak(u32, &lock_word, 0, 1, .acquire, .monotonic) != null) {}
}

fn unlock() void {
    @atomicStore(u32, &lock_word, 0, .release);
}

/// Whether the game loaded bundle `name` from memory or a stream, as with encrypted ones.
pub fn fromBytes(name: []const u8) bool {
    lock();
    defer unlock();
    return from_bytes.contains(name);
}

/// Records a bundle loaded from memory or a stream. On the game's thread.
fn rememberBytes(bundle: Handle) void {
    if (bundle == .none) return;
    const name = Listing.nameOf(gpa, bundle) catch return;
    defer gpa.free(name);
    if (name.len == 0) return;
    lock();
    defer unlock();
    if (from_bytes.contains(name)) return;
    from_bytes.put(gpa, arena.allocator().dupe(u8, name) catch return, {}) catch {};
}

fn isBytes(what: []const u8) bool {
    return std.mem.eql(u8, what, "memory") or std.mem.eql(u8, what, "stream");
}

/// The file a bundle called `name` was loaded from, as Unity names bundles by their files, copied into `a`.
pub fn fileOf(a: std.mem.Allocator, name: []const u8) ?[]const u8 {
    lock();
    defer unlock();
    var it = files.iterator();
    while (it.next()) |e| {
        const base = e.key_ptr.*;
        const stem = base[0 .. base.len - std.fs.path.extension(base).len];
        if (std.ascii.eqlIgnoreCase(base, name) or std.ascii.eqlIgnoreCase(stem, name)) return a.dupe(u8, e.value_ptr.*) catch null;
    }
    return null;
}

fn hookAll(l: *Loads, given: W.Api, comptime injected: bool) void {
    const sfx = if (injected) "_Injected" else "";
    const ab = "UnityEngine.AssetBundle";
    _ = l.hook(given, Bundle(ab, "LoadFromFile_Internal" ++ sfx, injected, false));
    _ = l.hook(given, Bundle(ab, "LoadFromFileAsync_Internal" ++ sfx, injected, true));
    _ = l.hook(given, Memory(ab, "LoadFromMemory_Internal" ++ sfx, injected, false));
    _ = l.hook(given, Memory(ab, "LoadFromMemoryAsync_Internal" ++ sfx, injected, true));
    _ = l.hook(given, Stream(ab, "LoadFromStreamInternal" ++ sfx, injected, false));
    _ = l.hook(given, Stream(ab, "LoadFromStreamAsyncInternal" ++ sfx, injected, true));
    _ = l.hook(given, Asset(ab, "LoadAsset_Internal" ++ sfx, injected, false));
    _ = l.hook(given, Asset(ab, "LoadAssetAsync_Internal" ++ sfx, injected, true));
    _ = l.hook(given, Asset(ab, "LoadAssetWithSubAssets_Internal" ++ sfx, injected, false));
    _ = l.hook(given, Asset(ab, "LoadAssetWithSubAssetsAsync_Internal" ++ sfx, injected, true));
    _ = l.hook(given, Request("UnityEngine.AssetBundleCreateRequest", "get_assetBundle" ++ sfx, injected));
    // Newer Unity has them in ResourcesAPIInternal, older in Resources
    const load = if (injected) "Load_Injected" else "Load";
    if (!l.hook(given, Resource("UnityEngine.ResourcesAPIInternal", load, injected, false))) _ = l.hook(given, Resource("UnityEngine.Resources", load, injected, false));
    if (!l.hook(given, Resource("UnityEngine.ResourcesAPIInternal", "LoadAsyncInternal" ++ sfx, injected, true))) _ = l.hook(given, Resource("UnityEngine.Resources", "LoadAsyncInternal" ++ sfx, injected, true));
    // `_Injected` in every version, for its struct, but its string's a span only in Unity 6
    _ = l.hook(given, Scene("UnityEngine.SceneManagement.SceneManagerAPIInternal", "LoadSceneAsyncNameIndexInternal_Injected", injected));
}

fn hookUnity7(l: *Loads, given: W.Api) void {
    const ab = "UnityEngine.AssetBundle";
    l.hook7(given, Bundle7(ab, "LoadFromFile_Internal_Injected", false));
    l.hook7(given, Bundle7(ab, "LoadFromFileAsync_Internal_Injected", true));
    l.hook7(given, Memory7(ab, "LoadFromMemory_Internal_Injected", false));
    l.hook7(given, Memory7(ab, "LoadFromMemoryAsync_Internal_Injected", true));
    l.hook7(given, Stream7(ab, "LoadFromStreamInternal_Injected", false));
    l.hook7(given, Stream7(ab, "LoadFromStreamAsyncInternal_Injected", true));
    l.hook7(given, Asset7(ab, "LoadAsset_Internal_Injected", .one));
    l.hook7(given, Asset7(ab, "LoadAssetAsync_Internal_Injected", .later));
    l.hook7(given, Asset7(ab, "LoadAssetWithSubAssets_Internal_Injected", .many));
    l.hook7(given, Asset7(ab, "LoadAssetWithSubAssetsAsync_Internal_Injected", .later));
    l.hook7(given, Request7);
    l.hook7(given, Resource7("Load_Injected", false));
    l.hook7(given, Resource7("LoadAsyncInternal_Injected", true));
    l.hook7(given, Scene7);
}

/// From its metadata, which IL2CPP strips from calls the game never makes, so those aren't watched.
fn hook7(l: *Loads, given: W.Api, comptime H: type) void {
    const takes = Engine.takesPending(runtime, H.class, H.method);
    if (takes == null and runtime.info().kind != .coreclr) return;
    H.pending = takes orelse true;
    _ = l.hook(given, H);
}

/// False if this Unity hasn't got it, or it couldn't be hooked.
fn hook(l: *Loads, given: W.Api, comptime H: type) bool {
    const at = Engine.addressOf(runtime, H.class ++ "::" ++ H.method) orelse return false;
    const h = given.hooks().add(at, @intFromPtr(&H.detour), .{ .original = &H.original, .direct = true }).get() catch |err| {
        log.write(.debug, "Can't watch {s}::{s}: {s}", .{ H.class, H.method, log.explain(err) });
        return false;
    };
    l.hooks.append(gpa, h) catch {
        h.drop();
        return false;
    };
    return true;
}

/// An object a call gave or took: a C# object, a native one, or an `EntityId`.
fn objectOf(comptime injected: bool, given: u64) Handle {
    if (given == 0) return .none;
    if (entity or !injected) return @fromBackingInt(given);
    const id = Engine.idOfNative(@intCast(given));
    if (id == 0) return .none;
    const f = U.Scene.fromInstanceId_find() orelse return .none;
    return @fromBackingInt(@as(u64, @intFromPtr(f(@bitCast(@as(u32, @truncate(id)))))));
}

const Id = struct { kind: W.AssetIdKind, scope: []const u8 = "", text: []const u8 = "", value: u64 = 0 };

/// Says the game asked for one, and gives the use's id.
fn report(kind: W.AssetKind, ids: []const Id, type_name: []const u8, from: []const u8, outcome: W.AssetOutcome) u64 {
    var given: [2]W.AssetId = undefined;
    return Listing.used(.{ .kind = kind, .ids = .from(assetIds(ids, &given)), .type = .from(type_name), .from = .from(from), .outcome = outcome, .key = 0 });
}

fn assetIds(ids: []const Id, into: *[2]W.AssetId) []const W.AssetId {
    for (ids, into[0..ids.len]) |id, *to| to.* = .{ .kind = id.kind, .scope = .from(id.scope), .text = .from(id.text), .value = id.value };
    return into[0..ids.len];
}

/// A bundle loaded from `path`, by its file's name first, as Unity names its bundles.
fn reportBundle(path: []const u8, key: u64, outcome: W.AssetOutcome) u64 {
    const name = std.fs.path.basename(path);
    remember(key, name);
    rememberFile(name, path);
    const ids = [_]Id{ .{ .kind = .name, .scope = bundle_scope, .text = name }, .{ .kind = .path, .scope = bundle_scope, .text = path } };
    return report(.container, if (name.len > 0) &ids else ids[1..], "AssetBundle", "", outcome);
}

fn reportUnnamed(what: []const u8, value: u64, key: u64, outcome: W.AssetOutcome) u64 {
    remember(key, what);
    return report(.container, &.{.{ .kind = .number, .scope = what, .value = value }}, "AssetBundle", "", outcome);
}

/// A path if it has a slash, else a name.
pub fn idKindOf(name: []const u8) W.AssetIdKind {
    return if (std.mem.indexOfScalar(u8, name, '/') != null) .path else .name;
}

/// An asset from a bundle.
fn reportAsset(name: []const u8, from: []const u8, type_name: []const u8, outcome: W.AssetOutcome) void {
    _ = report(.object, &.{.{ .kind = idKindOf(name), .scope = from, .text = name }}, type_name, from, outcome);
}

fn reportResource(path: []const u8, type_name: []const u8, outcome: W.AssetOutcome) void {
    _ = report(.object, &.{.{ .kind = .path, .scope = resources_scope, .text = path }}, type_name, "", outcome);
}

fn reportScene(name: []const u8, index: i32) void {
    if (name.len > 0) {
        _ = report(.scene, &.{.{ .kind = .name, .scope = scene_scope, .text = name }}, "", "", .asked);
    } else {
        _ = report(.scene, &.{.{ .kind = .number, .scope = scene_scope, .value = @intCast(@max(index, 0)) }}, "", "", .asked);
    }
}

/// An async load's use, finished once its request gives what it loaded.
fn rememberAsked(request: u64, use: u64) void {
    if (request == 0) return;
    lock();
    defer unlock();
    asked.put(gpa, request, use) catch {};
}

fn finishAsked(request: u64, got: u64) void {
    lock();
    const use = asked.fetchRemove(request);
    unlock();
    if (use) |u| source.finished(u.value, if (got != 0) .loaded else .missing);
}

fn remember(object: u64, name: []const u8) void {
    if (object == 0) return;
    lock();
    defer unlock();
    const copy = arena.allocator().dupe(u8, name) catch return;
    bundles.put(gpa, object, copy) catch {};
}

fn rememberFile(name: []const u8, path: []const u8) void {
    if (name.len == 0) return;
    lock();
    defer unlock();
    if (files.contains(name)) return;
    const a = arena.allocator();
    files.put(gpa, a.dupe(u8, name) catch return, a.dupe(u8, path) catch return) catch {};
}

/// A copy, in `gpa`.
fn knownBundle(object: u64) ?[]const u8 {
    lock();
    defer unlock();
    const name = bundles.get(object) orelse return null;
    return gpa.dupe(u8, name) catch null;
}

/// The name of a bundle, asked of Unity if it wasn't seen loading, in `gpa`. On the game's thread.
fn bundleOf(comptime injected: bool, object: u64) []const u8 {
    if (knownBundle(object)) |n| return n;
    const h = objectOf(injected, object);
    if (h == .none) return "";
    const f = U.Object.get_name_find() orelse return "";
    const text = f(@ptrFromInt(@as(usize, @intCast(@backingInt(h))))).slice();
    if (text.len == 0) return "";
    const n = gpa.dupe(u8, text) catch return "";
    remember(object, n);
    return n;
}

/// A type's short name, asked of the runtime once a type. Lasts till `stop`.
fn typeName(type_object: usize) []const u8 {
    if (type_object == 0) return "";
    {
        lock();
        defer unlock();
        if (types.get(type_object)) |n| return n;
    }
    const full = if (entity)
        (runtime.classOfType(type_object).get() catch return "").slice()
    else full: {
        const args = [_]W.ManagedValue{.of(.{ .object = type_object })};
        const got = (runtime.invoke(.from("System.Type:get_FullName"), .from(&args)).get() catch return "").get() orelse return "";
        break :full if (got == .text) got.text.slice() else return "";
    };
    lock();
    defer unlock();
    const n = arena.allocator().dupe(u8, Engine.shortName(full)) catch return "";
    types.put(gpa, type_object, n) catch {};
    return n;
}

/// A string argument: a C# string's address before Unity 6, a span from it.
fn Text(comptime injected: bool) type {
    return if (injected) ?*const Span else usize;
}

/// A string argument as UTF-8, in `gpa`.
fn textOf(comptime injected: bool, t: Text(injected)) error{OutOfMemory}![]const u8 {
    if (injected) {
        const s = t orelse return "";
        if (s.begin == 0) return "";
        const chars: [*]align(1) const u16 = @ptrFromInt(s.begin);
        return wide(chars[0..@intCast(@max(s.length, 0))]);
    }
    if (t == 0) return "";
    // A C# string: the header, its length, then UTF-16
    const len: *align(1) const i32 = @ptrFromInt(t + 2 * word);
    const chars: [*]align(1) const u16 = @ptrFromInt(t + 2 * word + 4);
    return wide(chars[0..@intCast(@max(len.*, 0))]);
}

fn wide(chars: []align(1) const u16) error{OutOfMemory}![]const u8 {
    const copy = try gpa.alloc(u16, chars.len);
    defer gpa.free(copy);
    for (copy, chars) |*c, ch| c.* = ch;
    return std.unicode.wtf16LeToWtf8Alloc(gpa, copy);
}

fn freeText(text: []const u8) void {
    if (text.len > 0) gpa.free(text);
}

fn outcomeOf(comptime later: bool, got: usize) W.AssetOutcome {
    if (later) return .asked;
    return if (got != 0) .loaded else .missing;
}

/// A bundle from a file. An async one's finished as its request gives the bundle.
fn Bundle(comptime c: []const u8, comptime m: []const u8, comptime injected: bool, comptime later: bool) type {
    return struct {
        const class = c;
        const method = m;
        var original: usize = 0;

        fn detour(path: Text(injected), crc: u32, offset: u64) callconv(.c) usize {
            const got = @as(*const fn (Text(injected), u32, u64) callconv(.c) usize, @ptrFromInt(original))(path, crc, offset);
            const p = textOf(injected, path) catch return got;
            defer freeText(p);
            const use = reportBundle(p, got, outcomeOf(later, got));
            if (later) rememberAsked(got, use) else Listing.bundleLoaded(objectOf(injected, got));
            return got;
        }
    };
}

/// A bundle from bytes, a C# `byte[]` before Unity 6, a span from it.
fn Memory(comptime c: []const u8, comptime m: []const u8, comptime injected: bool, comptime later: bool) type {
    const Bytes = if (injected) ?*const Span else usize;
    return struct {
        const class = c;
        const method = m;
        var original: usize = 0;

        fn detour(bytes: Bytes, crc: u32) callconv(.c) usize {
            const got = @as(*const fn (Bytes, u32) callconv(.c) usize, @ptrFromInt(original))(bytes, crc);
            const len: u64 = if (injected)
                (if (bytes) |s| @intCast(@max(s.length, 0)) else 0)
            else if (bytes != 0) @as(*align(1) const usize, @ptrFromInt(bytes + 3 * word)).* else 0;
            const use = reportUnnamed("memory", len, got, outcomeOf(later, got));
            if (later) rememberAsked(got, use) else {
                rememberBytes(objectOf(injected, got));
                Listing.bundleLoaded(objectOf(injected, got));
            }
            return got;
        }
    };
}

/// A bundle from a C# `Stream`.
fn Stream(comptime c: []const u8, comptime m: []const u8, comptime injected: bool, comptime later: bool) type {
    return struct {
        const class = c;
        const method = m;
        var original: usize = 0;

        fn detour(stream: usize, crc: u32, size: u32) callconv(.c) usize {
            const got = @as(*const fn (usize, u32, u32) callconv(.c) usize, @ptrFromInt(original))(stream, crc, size);
            const use = reportUnnamed("stream", size, got, outcomeOf(later, got));
            if (later) rememberAsked(got, use) else {
                rememberBytes(objectOf(injected, got));
                Listing.bundleLoaded(objectOf(injected, got));
            }
            return got;
        }
    };
}

/// An asset from a bundle, by name, with the type it's loaded as.
fn Asset(comptime c: []const u8, comptime m: []const u8, comptime injected: bool, comptime later: bool) type {
    const many = std.mem.indexOf(u8, m, "SubAssets") != null;
    return struct {
        const class = c;
        const method = m;
        var original: usize = 0;

        fn detour(bundle: usize, name: Text(injected), type_object: usize) callconv(.c) usize {
            const got = @as(*const fn (usize, Text(injected), usize) callconv(.c) usize, @ptrFromInt(original))(bundle, name, type_object);
            const from = bundleOf(injected, bundle);
            defer freeText(from);
            const n = textOf(injected, name) catch return got;
            defer freeText(n);
            reportAsset(n, from, typeName(type_object), outcomeOf(later, got));
            if (!later and !many) Listing.objectLoaded(objectOf(injected, got), .{ .scope = from, .path = n });
            return got;
        }
    };
}

/// An async bundle load's bundle, once it's there, named after what was asked for.
fn Request(comptime c: []const u8, comptime m: []const u8, comptime injected: bool) type {
    return struct {
        const class = c;
        const method = m;
        var original: usize = 0;

        fn detour(request: usize) callconv(.c) usize {
            const got = @as(*const fn (usize) callconv(.c) usize, @ptrFromInt(original))(request);
            if (got != 0) if (knownBundle(request)) |n| {
                defer gpa.free(n);
                remember(got, n);
                if (isBytes(n)) rememberBytes(objectOf(injected, got));
            };
            finishAsked(request, got);
            if (got != 0) Listing.bundleLoaded(objectOf(injected, got));
            return got;
        }
    };
}

/// `Resources.Load`, by path, with the type it's loaded as.
fn Resource(comptime c: []const u8, comptime m: []const u8, comptime injected: bool, comptime later: bool) type {
    return struct {
        const class = c;
        const method = m;
        var original: usize = 0;

        fn detour(path: Text(injected), type_object: usize) callconv(.c) usize {
            const got = @as(*const fn (Text(injected), usize) callconv(.c) usize, @ptrFromInt(original))(path, type_object);
            const p = textOf(injected, path) catch return got;
            defer freeText(p);
            reportResource(p, typeName(type_object), outcomeOf(later, got));
            if (!later) Listing.objectLoaded(objectOf(injected, got), .{ .scope = resources_scope, .path = p });
            return got;
        }
    };
}

/// A scene, by name or build index. Always async underneath.
fn Scene(comptime c: []const u8, comptime m: []const u8, comptime injected: bool) type {
    return struct {
        const class = c;
        const method = m;
        var original: usize = 0;

        fn detour(name: Text(injected), index: i32, params: usize, now: bool) callconv(.c) usize {
            const got = @as(*const fn (Text(injected), i32, usize, bool) callconv(.c) usize, @ptrFromInt(original))(name, index, params, now);
            const n = textOf(injected, name) catch return got;
            defer freeText(n);
            reportScene(n, index);
            return got;
        }
    };
}

/// Unity 7's: where a call put its `ref` result, after `has_pending_exception` or in its place.
fn slot(comptime T: type, pending: bool, hpe: ?*u8, ret: ?*T) ?*T {
    return if (pending) ret else @ptrCast(@alignCast(hpe));
}

fn idIn(pending: bool, hpe: ?*u8, ret: ?*u64) u64 {
    return if (slot(u64, pending, hpe, ret)) |r| r.* else 0;
}

fn found(id: u64) W.AssetOutcome {
    return if (id != 0) .loaded else .missing;
}

/// Unity 7's bundle from a file. Async ones give back their request.
fn Bundle7(comptime c: []const u8, comptime m: []const u8, comptime later: bool) type {
    return struct {
        const class = c;
        const method = m;
        var pending = true;
        var original: usize = 0;

        const detour = if (later) detourLater else detourNow;

        fn detourNow(path: ?*const Span, crc: u32, offset: u64, hpe: ?*u8, ret: ?*u64) callconv(.c) void {
            @as(*const fn (?*const Span, u32, u64, ?*u8, ?*u64) callconv(.c) void, @ptrFromInt(original))(path, crc, offset, hpe, ret);
            const id = idIn(pending, hpe, ret);
            const p = textOf(true, path) catch return;
            defer freeText(p);
            _ = reportBundle(p, id, found(id));
            Listing.bundleLoaded(@fromBackingInt(id));
        }

        fn detourLater(path: ?*const Span, crc: u32, offset: u64, hpe: ?*u8) callconv(.c) usize {
            const got = @as(*const fn (?*const Span, u32, u64, ?*u8) callconv(.c) usize, @ptrFromInt(original))(path, crc, offset, hpe);
            const p = textOf(true, path) catch return got;
            defer freeText(p);
            rememberAsked(got, reportBundle(p, got, .asked));
            return got;
        }
    };
}

/// Unity 7's bundle from bytes, which come as a `MarshalledArray`.
fn Memory7(comptime c: []const u8, comptime m: []const u8, comptime later: bool) type {
    const Bytes = ?*const Engine.MarshalledArray;
    return struct {
        const class = c;
        const method = m;
        var pending = true;
        var original: usize = 0;

        const detour = if (later) detourLater else detourNow;

        fn detourNow(bytes: Bytes, crc: u32, hpe: ?*u8, ret: ?*u64) callconv(.c) void {
            @as(*const fn (Bytes, u32, ?*u8, ?*u64) callconv(.c) void, @ptrFromInt(original))(bytes, crc, hpe, ret);
            const id = idIn(pending, hpe, ret);
            _ = reportUnnamed("memory", sizeOf(bytes), id, found(id));
            rememberBytes(@fromBackingInt(id));
            Listing.bundleLoaded(@fromBackingInt(id));
        }

        fn detourLater(bytes: Bytes, crc: u32, hpe: ?*u8) callconv(.c) usize {
            const got = @as(*const fn (Bytes, u32, ?*u8) callconv(.c) usize, @ptrFromInt(original))(bytes, crc, hpe);
            rememberAsked(got, reportUnnamed("memory", sizeOf(bytes), got, .asked));
            return got;
        }

        fn sizeOf(bytes: Bytes) u64 {
            return if (bytes) |b| @intCast(@max(b.size, 0)) else 0;
        }
    };
}

/// Unity 7's bundle from a C# `Stream`.
fn Stream7(comptime c: []const u8, comptime m: []const u8, comptime later: bool) type {
    return struct {
        const class = c;
        const method = m;
        var pending = true;
        var original: usize = 0;

        const detour = if (later) detourLater else detourNow;

        fn detourNow(stream: usize, crc: u32, size: u32, hpe: ?*u8, ret: ?*u64) callconv(.c) void {
            @as(*const fn (usize, u32, u32, ?*u8, ?*u64) callconv(.c) void, @ptrFromInt(original))(stream, crc, size, hpe, ret);
            const id = idIn(pending, hpe, ret);
            _ = reportUnnamed("stream", size, id, found(id));
            rememberBytes(@fromBackingInt(id));
            Listing.bundleLoaded(@fromBackingInt(id));
        }

        fn detourLater(stream: usize, crc: u32, size: u32, hpe: ?*u8) callconv(.c) usize {
            const got = @as(*const fn (usize, u32, u32, ?*u8) callconv(.c) usize, @ptrFromInt(original))(stream, crc, size, hpe);
            rememberAsked(got, reportUnnamed("stream", size, got, .asked));
            return got;
        }
    };
}

/// Unity 7's asset from a bundle: one, with its sub-assets, or later.
fn Asset7(comptime c: []const u8, comptime m: []const u8, comptime how: enum { one, many, later }) type {
    return struct {
        const class = c;
        const method = m;
        var pending = true;
        var original: usize = 0;
        const Ret = if (how == .many) Engine.MarshalledArray else u64;

        const detour = if (how == .later) detourLater else detourNow;

        fn detourNow(bundle: u64, asset: ?*const Span, type_handle: usize, hpe: ?*u8, ret: ?*Ret) callconv(.c) void {
            @as(*const fn (u64, ?*const Span, usize, ?*u8, ?*Ret) callconv(.c) void, @ptrFromInt(original))(bundle, asset, type_handle, hpe, ret);
            const r = slot(Ret, pending, hpe, ret);
            const got = if (r) |x| (if (how == .many) x.size > 0 else x.* != 0) else false;
            const loaded: Handle = if (how == .one) (if (r) |x| @fromBackingInt(x.*) else .none) else .none;
            say(bundle, asset, type_handle, if (got) .loaded else .missing, loaded);
        }

        fn detourLater(bundle: u64, asset: ?*const Span, type_handle: usize, hpe: ?*u8) callconv(.c) usize {
            const got = @as(*const fn (u64, ?*const Span, usize, ?*u8) callconv(.c) usize, @ptrFromInt(original))(bundle, asset, type_handle, hpe);
            say(bundle, asset, type_handle, .asked, .none);
            return got;
        }

        fn say(bundle: u64, asset: ?*const Span, type_handle: usize, outcome: W.AssetOutcome, loaded: Handle) void {
            const from = bundleOf(true, bundle);
            defer freeText(from);
            const n = textOf(true, asset) catch return;
            defer freeText(n);
            reportAsset(n, from, typeName(type_handle), outcome);
            Listing.objectLoaded(loaded, .{ .scope = from, .path = n });
        }
    };
}

/// Unity 7's async bundle load's bundle, once it's there, named after what was asked for.
const Request7 = struct {
    const class = "UnityEngine.AssetBundleCreateRequest";
    const method = "get_assetBundle_Injected";
    var pending = true;
    var original: usize = 0;

    fn detour(request: usize, hpe: ?*u8, ret: ?*u64) callconv(.c) void {
        @as(*const fn (usize, ?*u8, ?*u64) callconv(.c) void, @ptrFromInt(original))(request, hpe, ret);
        const id = idIn(pending, hpe, ret);
        if (id != 0) if (knownBundle(request)) |n| {
            defer gpa.free(n);
            remember(id, n);
            if (isBytes(n)) rememberBytes(@fromBackingInt(id));
        };
        finishAsked(request, id);
        Listing.bundleLoaded(@fromBackingInt(id));
    }
};

/// Unity 7's `Resources.Load`, by path, with the type it's loaded as.
fn Resource7(comptime m: []const u8, comptime later: bool) type {
    return struct {
        const class = "UnityEngine.ResourcesAPIInternal";
        const method = m;
        var pending = true;
        var original: usize = 0;

        const detour = if (later) detourLater else detourNow;

        fn detourNow(path: ?*const Span, type_handle: usize, hpe: ?*u8, ret: ?*u64) callconv(.c) void {
            @as(*const fn (?*const Span, usize, ?*u8, ?*u64) callconv(.c) void, @ptrFromInt(original))(path, type_handle, hpe, ret);
            const id = idIn(pending, hpe, ret);
            say(path, type_handle, found(id), @fromBackingInt(id));
        }

        fn detourLater(path: ?*const Span, type_handle: usize, hpe: ?*u8) callconv(.c) usize {
            const got = @as(*const fn (?*const Span, usize, ?*u8) callconv(.c) usize, @ptrFromInt(original))(path, type_handle, hpe);
            say(path, type_handle, .asked, .none);
            return got;
        }

        fn say(path: ?*const Span, type_handle: usize, outcome: W.AssetOutcome, loaded: Handle) void {
            const p = textOf(true, path) catch return;
            defer freeText(p);
            reportResource(p, typeName(type_handle), outcome);
            Listing.objectLoaded(loaded, .{ .scope = resources_scope, .path = p });
        }
    };
}

/// Unity 7's scene load: Unity 6's with `has_pending_exception` last, passed on as it came, there or not.
const Scene7 = struct {
    const class = "UnityEngine.SceneManagement.SceneManagerAPIInternal";
    const method = "LoadSceneAsyncNameIndexInternal_Injected";
    var pending = true;
    var original: usize = 0;

    fn detour(scene: ?*const Span, index: i32, params: usize, now: bool, hpe: ?*u8) callconv(.c) usize {
        const got = @as(*const fn (?*const Span, i32, usize, bool, ?*u8) callconv(.c) usize, @ptrFromInt(original))(scene, index, params, now, hpe);
        const n = textOf(true, scene) catch return got;
        defer freeText(n);
        reportScene(n, index);
        return got;
    }
};
