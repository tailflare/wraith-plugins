//! Reads Graphine's Granite texture files for game plugins. Hooks and draws nothing.

const std = @import("std");
const rt = @import("skry_rt_zig");
const wraith = @import("wraith");
const Api = @import("granite").Granite;
const Set = @import("Set.zig");
const W = wraith.Wraith;
const Gpu = @import("wraith_gpu").Wraith.Gpu;
const Skry = wraith.Skry;
const skry = wraith.skry;

/// Wraith, for panics, once it starts the plugin.
var panics_to: W.Api = .none;

pub const panic = std.debug.FullPanic(panicked);

/// A crash whose report says it.
fn panicked(message: []const u8, _: ?usize) noreturn {
    if (panics_to.table != null) panics_to.panic(.from(message));
    @trap();
}

const Plugin = struct {
    wraith: W.Api = .none,
    provided: Skry.Owned = .none,

    pub fn apiLevel(_: *Plugin) u32 {
        return W.api_level;
    }

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        panics_to = given;
        heap = .{ .heap = given.heap() };
        tasks = .{ .tasks = given.tasks() };
        p.provided = given.plugins().provide(Api.TileSets, .from(p));
        return rt.settled(given.runtime(), Skry.Promise(W.StartError), .from(@as(W.StartError.Error!void, {}))) catch .none;
    }

    pub fn stop(p: *Plugin) Skry.Done {
        if (p.provided.table != null) p.provided.drop();
        return rt.settled(p.wraith.runtime(), Skry.Done, {}) catch .none;
    }

    /// For `Granite`.
    pub fn open(p: *Plugin, read: Read) skry.Result(Api.TileError, Api.TileSet) {
        return .from(Tiles.create(p.wraith, read) catch |err| p.fail(err));
    }

    /// For `Granite`.
    pub fn show(p: *Plugin, layout: Api.TileLayout, read: ShowRead) Skry.Owned {
        return Shown.create(p.wraith, layout, read) catch .none;
    }

    fn fail(p: *const Plugin, err: Set.Error) Api.TileError.Error {
        return explained(p.wraith, err);
    }
};

const Read = @typeInfo(@TypeOf(Api.TileSets.open)).@"fn".param_types[1].?;

const ShowRead = @typeInfo(@TypeOf(Api.TileSets.show)).@"fn".param_types[2].?;

const AssetError = W.AssetError.Error;

/// What `show` gives.
const Shown = struct {
    wraith: W.Api,
    layout: Api.TileLayout,
    read: ShowRead,
    handler: Skry.Owned = .none,

    /// Guards the fields below.
    lock: std.Io.Mutex = .init,

    /// The last opened, as the next is often the same.
    last: ?*Opened = null,

    is_over: bool = false,

    /// Takes over `read`, even if it fails.
    fn create(given: W.Api, layout: Api.TileLayout, read: ShowRead) error{OutOfMemory}!Skry.Owned {
        const s = allocator.create(Shown) catch |err| {
            read.drop();
            return err;
        };
        s.* = .{ .wraith = given, .layout = layout, .read = read };
        s.handler = given.assets().handle(.from(&[_]W.AssetType{
            .{ .name = .from("gts"), .label = .from("Texture sets"), .icon = .from("images") },
            // The same textures again, by the file that has their tiles
            .{ .name = .from("gtp"), .label = .from("Texture set pages"), .icon = .from("layers"), .isShown = false },
        }), .init(s, open), .init(s, items));
        return .from(s);
    }

    pub fn drop(s: *Shown) void {
        if (s.handler.table != null) s.handler.drop();
        s.lock.lockUncancelable(io);
        s.is_over = true;
        if (s.last) |o| o.destroy();
        s.last = null;
        s.lock.unlock(io);
        s.read.drop();
        allocator.destroy(s);
    }

    /// The set that file `path` is part of. Call with `lock` held.
    fn setOf(s: *Shown, path: []const u8) AssetError!*Opened {
        if (s.is_over) return error.Failed;
        const gts = (switch (s.layout) {
            .beside => std.mem.concat(allocator, u8, &.{ setName(path), ".gts" }),
            .folder => folder: {
                const folder = std.fs.path.dirnamePosix(path) orelse return error.NotFound;
                break :folder std.fmt.allocPrint(allocator, "{s}/{s}.gts", .{ folder, std.fs.path.basenamePosix(folder) });
            },
            else => return rt.explain(s.wraith.runtime(), error.Unsupported, "unknown tile set layout {d}", .{@backingInt(s.layout)}),
        }) catch return noMemory(s.wraith);
        defer allocator.free(gts);
        if (s.last) |o| {
            if (std.ascii.eqlIgnoreCase(o.path, gts)) return o;
            o.destroy();
            s.last = null;
        }
        s.last = try .create(s, gts);
        return s.last.?;
    }

    /// Everything in a set, or only what has tiles in one of its page files.
    fn items(s: *Shown, asset: W.Asset, into: W.AssetItems) AssetError!void {
        const path = try s.pathOf(asset);
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        const o = try s.setOf(path);
        var arena: std.heap.ArenaAllocator = .init(allocator);
        defer arena.deinit();
        addItems(arena.allocator(), o, path, into) catch |err| return switch (err) {
            error.OutOfMemory => noMemory(s.wraith),
            else => |e| assetError(s.wraith, e),
        };
    }

    fn open(s: *Shown, asset: W.Asset, item: u64, layer: u32) AssetError!W.Image {
        const path = try s.pathOf(asset);
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        const set = (try s.setOf(path)).set;
        return set.open(std.math.cast(u32, item) orelse return error.NotFound, layer).get() catch |err| assetError(s.wraith, err);
    }

    fn pathOf(s: *Shown, asset: W.Asset) AssetError![]const u8 {
        for (asset.ids.slice()) |id| if (id.kind == .path) return id.text.slice();
        return rt.explain(s.wraith.runtime(), error.Unsupported, "its name isn't known yet, so its other files can't be found", .{});
    }
};

/// A set `Shown` opened.
const Opened = struct {
    shown: *Shown,
    path: []const u8,
    set: Api.TileSet = .none,

    fn create(s: *Shown, path: []const u8) AssetError!*Opened {
        const o = allocator.create(Opened) catch return noMemory(s.wraith);
        errdefer allocator.destroy(o);
        o.* = .{ .shown = s, .path = allocator.dupe(u8, path) catch return noMemory(s.wraith) };
        errdefer allocator.free(o.path);
        o.set = Tiles.create(s.wraith, .init(o, read)) catch |err| return assetError(s.wraith, explained(s.wraith, err));
        return o;
    }

    fn destroy(o: *Opened) void {
        o.set.drop();
        allocator.free(o.path);
        allocator.destroy(o);
    }

    fn read(o: *Opened, file: skry.String, offset: u64, into: skry.Slice(u8)) Api.TileError.Error!u64 {
        const path = if (file.len == 0) o.path else std.mem.concat(allocator, u8, &.{ o.path[0 .. o.path.len - std.fs.path.basenamePosix(o.path).len], file.slice() }) catch return explained(o.shown.wraith, error.OutOfMemory);
        defer if (file.len != 0) allocator.free(path);
        return o.shown.read.call(.{ skry.String.from(path), offset, into }).get() catch |err| switch (err) {
            error.Unexpected => error.Failed,
            else => |e| e,
        };
    }
};

/// A file's set path with no ending, for `beside`.
fn setName(path: []const u8) []const u8 {
    const name = path[0 .. path.len - std.fs.path.extension(path).len];
    if (std.ascii.endsWithIgnoreCase(path, ".gts")) return name;
    return name[0 .. std.mem.lastIndexOfScalar(u8, name, '_') orelse name.len];
}

fn addItems(arena: std.mem.Allocator, o: *Opened, path: []const u8, into: W.AssetItems) (Api.TileError.Error || error{OutOfMemory})!void {
    const set = o.set;
    const textures = set.textures().slice();
    const there = try arena.alloc(bool, textures.len);
    @memset(there, true);
    if (!std.ascii.endsWithIgnoreCase(path, ".gts")) {
        const name = std.fs.path.basenamePosix(path);
        const file = for (set.files().slice(), 0..) |f, i| {
            if (std.ascii.eqlIgnoreCase(f.slice(), name)) break i;
        } else return error.NotFound;
        try set.findIn(@intCast(file), .from(there)).check();
    }
    const gts = std.fs.path.basenamePosix(o.path);
    const layers = try layerNames(arena, gts[0 .. gts.len - std.fs.path.extension(gts).len], set.layers().slice());
    var all: std.ArrayList(W.AssetItem) = .empty;
    for (textures, there, 0..) |x, is, i| if (is) try all.append(arena, .{ .id = i, .name = x.name, .size = .from(x.size), .layers = .from(layers) });
    into.add(.from(@as([]const W.AssetItem, all.items)));
}

/// Named by the set if it says, else by format.
fn layerNames(arena: std.mem.Allocator, set: []const u8, layers: []const Gpu.Format) error{OutOfMemory}![]const skry.String {
    const names = try arena.alloc(skry.String, layers.len);
    if (std.mem.countScalar(u8, set, '_') == layers.len) {
        var words = std.mem.splitScalar(u8, set, '_');
        for (names) |*to| to.* = .from(words.next().?);
        return names;
    }
    for (names, layers, 0..) |*to, l, i| {
        const name = switch (l) {
            .bc7_srgb => "Colour",
            .bc5_unorm => "Normals",
            else => "Values",
        };
        const before = std.mem.countScalar(Gpu.Format, layers[0..i], l);
        to.* = .from(if (std.mem.countScalar(Gpu.Format, layers, l) == 1) name else try std.fmt.allocPrint(arena, "{s} {d}", .{ name, before + 1 }));
    }
    return names;
}

fn noMemory(given: W.Api) AssetError {
    return rt.explain(given.runtime(), error.Failed, "out of memory", .{});
}

/// As an asset's error, explained.
fn assetError(given: W.Api, err: anyerror) AssetError {
    const runtime = given.runtime();
    const as: AssetError = switch (err) {
        error.NotFound => error.NotFound,
        error.Unsupported => error.Unsupported,
        else => error.Failed,
    };
    return rt.explain(runtime, as, "{s}", .{rt.explanation(runtime, err)});
}

/// A `TileSet`.
const Tiles = struct {
    wraith: W.Api,
    read: Read,
    set: Set,
    arena: std.heap.ArenaAllocator,

    // What its lists give
    its_textures: []const Api.TileTexture = &.{},
    its_layers: []const Gpu.Format = &.{},
    its_files: []const skry.String = &.{},

    /// Takes over `read`, even if it fails.
    fn create(given: W.Api, read: Read) Set.Error!Api.TileSet {
        const t = allocator.create(Tiles) catch |err| {
            read.drop();
            return err;
        };
        t.* = .{ .wraith = given, .read = read, .set = undefined, .arena = .init(allocator) };
        errdefer {
            t.arena.deinit();
            t.read.drop();
            allocator.destroy(t);
        }
        t.set = try .open(allocator, .{ .context = t, .run = readSome });
        errdefer t.set.deinit();
        const a = t.arena.allocator();
        const all = try a.alloc(Api.TileTexture, t.set.textures.len);
        for (all, t.set.textures) |*to, x| to.* = .{ .name = .from(x.name), .size = .{ .width = x.width, .height = x.height } };
        const formats = try a.alloc(Gpu.Format, t.set.layers.len);
        for (formats, t.set.layers) |*to, x| to.* = formatOf(x);
        const names = try a.alloc(skry.String, t.set.files.len);
        for (names, t.set.files) |*to, x| to.* = .from(x);
        t.its_textures = all;
        t.its_layers = formats;
        t.its_files = names;
        return .from(t);
    }

    pub fn drop(t: *Tiles) void {
        t.set.deinit();
        t.arena.deinit();
        t.read.drop();
        allocator.destroy(t);
    }

    fn readSome(context: *anyopaque, file: []const u8, offset: u64, into: []u8) Set.Error!usize {
        const t: *Tiles = @ptrCast(@alignCast(context));
        return @intCast(@min(into.len, t.read.call(.{ skry.String.from(file), offset, skry.Slice(u8).from(into) }).get() catch |err| return switch (err) {
            error.Unexpected => error.Failed,
            else => |e| e,
        }));
    }

    pub fn textures(t: *Tiles) skry.ConstSlice(Api.TileTexture) {
        return .from(t.its_textures);
    }

    pub fn layers(t: *Tiles) skry.ConstSlice(Gpu.Format) {
        return .from(t.its_layers);
    }

    pub fn files(t: *Tiles) skry.ConstSlice(skry.String) {
        return .from(t.its_files);
    }

    pub fn findIn(t: *Tiles, file: u32, into: skry.Slice(bool)) Api.TileError {
        return .from(t.find(file, into.slice()));
    }

    fn find(t: *Tiles, file: u32, into: []bool) Api.TileError.Error!void {
        const found = t.set.texturesIn(allocator, file) catch |err| return explained(t.wraith, err);
        defer allocator.free(found);
        @memset(into, false);
        for (found) |i| if (i < into.len) {
            into[i] = true;
        };
    }

    pub fn open(t: *Tiles, texture: u32, layer: u32) skry.Result(Api.TileError, W.Image) {
        return .from(t.make(texture, layer));
    }

    fn make(t: *Tiles, texture: u32, layer: u32) Api.TileError.Error!W.Image {
        const x = t.set.picture(allocator, texture, layer) catch |err| return explained(t.wraith, err);
        defer allocator.free(x.bytes);
        const made = t.wraith.images().make(.{ .size = .{ .width = x.width, .height = x.height }, .format = formatOf(x.format), .levels = x.levels }, .from(x.bytes));
        const runtime = t.wraith.runtime();
        return made.get() catch |err| rt.explain(runtime, error.Failed, "{s}", .{rt.explanation(runtime, err)});
    }
};

fn formatOf(f: Set.Format) Gpu.Format {
    return switch (f) {
        .bc3 => .bc3_unorm,
        .bc3_srgb => .bc3_srgb,
        .bc5 => .bc5_unorm,
        .bc7 => .bc7_unorm,
        .bc7_srgb => .bc7_srgb,
    };
}

/// Includes the reader's error, if that's what failed.
fn explained(given: W.Api, err: Set.Error) Api.TileError.Error {
    const runtime = given.runtime();
    const said = rt.explanation(runtime, err);
    const as: Api.TileError.Error = switch (err) {
        error.OutOfMemory => error.Failed,
        else => |e| e,
    };
    const usual = switch (err) {
        error.OutOfMemory => "out of memory",
        error.Unreadable => "not a valid Granite file, or cut short",
        error.Unsupported => "unsupported Granite version or compression",
        error.NotFound => "not in this tile set",
        error.Failed => "can't read it",
    };
    return rt.explain(runtime, as, "{s}", .{if (said.len > 0) said else usual});
}

/// The plugin's heap, as Zig has one.
var heap: @import("wraith_sdk").Heap = .{ .heap = .none };
const allocator = heap.allocator();

/// The plugin's tasks, as Zig's `std.Io`, so its locks suspend tasks. Only on threads that may block.
var tasks: @import("wraith_sdk").Io = .{ .tasks = .none };
const io = tasks.io();

var plugin: Plugin = .{};

export fn wraith_plugin() callconv(.c) W.PluginMain {
    return .from(&plugin);
}

comptime {
    const entry: W.Entry = &wraith_plugin;
    _ = entry;
}

test {
    _ = Set;
}

test layerNames {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (try layerNames(a, "Albedo_Normal_Physical_3", &.{ .bc7_srgb, .bc5_unorm, .bc7_unorm }), [_][]const u8{ "Albedo", "Normal", "Physical" }) |name, is| try std.testing.expectEqualStrings(is, name.slice());
    for (try layerNames(a, "3", &.{ .bc7_srgb, .bc5_unorm, .bc7_unorm, .bc7_unorm }), [_][]const u8{ "Colour", "Normals", "Values 1", "Values 2" }) |name, is| try std.testing.expectEqualStrings(is, name.slice());
}

test setName {
    for ([_][]const u8{ "Example/A_B_3.gts", "Example/A_B_3_0123.gtp" }) |path| try std.testing.expectEqualStrings("Example/A_B_3", setName(path));
}
