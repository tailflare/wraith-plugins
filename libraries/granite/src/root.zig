//! Reads Graphine's Granite texture files for game plugins. Hooks and draws nothing.

const std = @import("std");
const rt = @import("skry_rt_zig");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const Api = @import("granite").Granite;
const Set = @import("Set.zig");
const W = wraith.Wraith;
const Gpu = @import("wraith_gpu").Wraith.Gpu;
const Skry = wraith.Skry;
const skry = wraith.skry;
const allocator = sdk.allocator;
const io = sdk.io;

pub const panic = sdk.panic;

const Plugin = struct {
    wraith: W.Api = .none,
    provided: Skry.Owned = .none,

    pub fn start(p: *Plugin, given: W.Api) Skry.Promise(W.StartError) {
        p.wraith = given;
        sdk.start(given);
        p.provided = given.plugins().provide(Api.TileSets, .from(p));
        return .ready(given.runtime(), {});
    }

    pub fn stop(p: *Plugin) Skry.Done {
        p.provided.drop();
        return .ready(p.wraith.runtime());
    }

    /// For `Granite`.
    pub fn open(p: *Plugin, opens: Opens) Api.TileError.Error!Api.TileSet {
        return Tiles.create(p.wraith, opens) catch |err| p.fail(err);
    }

    /// For `Granite`.
    pub fn show(p: *Plugin, layout: Api.TileLayout, opens: ShowOpens) Skry.Owned {
        return Shown.create(p.wraith, layout, opens) catch .none;
    }

    fn fail(p: *const Plugin, err: Set.Error) Api.TileError.Error {
        return explained(p.wraith, err);
    }
};

const Opens = @typeInfo(@TypeOf(Api.TileSets.open)).@"fn".param_types[1].?;

const ShowOpens = @typeInfo(@TypeOf(Api.TileSets.show)).@"fn".param_types[2].?;

const AssetError = W.AssetError.Error;

/// What `show` gives.
const Shown = struct {
    wraith: W.Api,
    layout: Api.TileLayout,
    opens: ShowOpens,
    handler: Skry.Owned = .none,

    /// Guards the fields below.
    lock: std.Io.Mutex = .init,

    /// The last opened, as the next is often the same.
    last: ?*Opened = null,

    is_over: bool = false,

    /// Takes over `opens`, even if it fails.
    fn create(given: W.Api, layout: Api.TileLayout, opens: ShowOpens) error{OutOfMemory}!Skry.Owned {
        const s = allocator.create(Shown) catch |err| {
            opens.drop();
            return err;
        };
        s.* = .{ .wraith = given, .layout = layout, .opens = opens };
        s.handler = given.assets().handle(&[_]W.AssetType{
            .{ .name = .from("gts"), .label = .from("Texture sets"), .icon = .from("images") },
            // The same textures again, by the file that has their tiles
            .{ .name = .from("gtp"), .label = .from("Texture set pages"), .icon = .from("layers"), .isShown = false },
        }, .init(s, picture), .init(s, items), .none);
        return .from(s);
    }

    pub fn drop(s: *Shown) void {
        s.handler.drop();
        s.lock.lockUncancelable(io);
        s.is_over = true;
        if (s.last) |o| o.destroy();
        s.last = null;
        s.lock.unlock(io);
        s.opens.drop();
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
    fn items(s: *Shown, asset: W.Asset, _: W.ByteReader, into: W.AssetItems) AssetError!void {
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

    fn picture(s: *Shown, asset: W.Asset, _: W.ByteReader, item: u64, layer: u32) AssetError!W.Image {
        const path = try s.pathOf(asset);
        s.lock.lockUncancelable(io);
        defer s.lock.unlock(io);
        const set = (try s.setOf(path)).set;
        return set.open(std.math.cast(u32, item) orelse return error.NotFound, layer) catch |err| assetError(s.wraith, err);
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
        o.set = Tiles.create(s.wraith, .init(o, opens)) catch |err| return assetError(s.wraith, explained(s.wraith, err));
        return o;
    }

    fn destroy(o: *Opened) void {
        o.set.drop();
        allocator.free(o.path);
        allocator.destroy(o);
    }

    fn opens(o: *Opened, file: []const u8) Api.TileError.Error!W.ByteReader {
        const path = if (file.len == 0) o.path else std.mem.concat(allocator, u8, &.{ o.path[0 .. o.path.len - std.fs.path.basenamePosix(o.path).len], file }) catch return explained(o.shown.wraith, error.OutOfMemory);
        defer if (file.len != 0) allocator.free(path);
        return o.shown.opens.call(.{path}) catch |err| switch (err) {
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
    const textures = set.textures();
    const there = try arena.alloc(bool, textures.len);
    @memset(there, true);
    if (!std.ascii.endsWithIgnoreCase(path, ".gts")) {
        const name = std.fs.path.basenamePosix(path);
        const file = for (set.files(), 0..) |f, i| {
            if (std.ascii.eqlIgnoreCase(f.slice(), name)) break i;
        } else return error.NotFound;
        try set.findIn(@intCast(file), there);
    }
    const gts = std.fs.path.basenamePosix(o.path);
    const layers = try layerNames(arena, gts[0 .. gts.len - std.fs.path.extension(gts).len], set.layers());
    var all: std.ArrayList(W.AssetItem) = .empty;
    for (textures, there, 0..) |x, is, i| if (is) try all.append(arena, .{ .id = i, .name = x.name, .size = .from(x.size), .layers = .from(layers) });
    into.add(@as([]const W.AssetItem, all.items));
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
    opens: Opens,
    set: Set,
    arena: std.heap.ArenaAllocator,

    /// Guards the fields below.
    lock: std.Io.Mutex = .init,

    gts: ?W.ByteReader = null,

    /// The last page file, as the next tile's often in the same.
    page: ?W.ByteReader = null,

    /// Of the set's names.
    page_file: []const u8 = "",

    // What its lists give
    its_textures: []const Api.TileTexture = &.{},
    its_layers: []const Gpu.Format = &.{},
    its_files: []const skry.String = &.{},

    /// Takes over `opens`, even if it fails.
    fn create(given: W.Api, opens: Opens) Set.Error!Api.TileSet {
        const t = allocator.create(Tiles) catch |err| {
            opens.drop();
            return err;
        };
        t.* = .{ .wraith = given, .opens = opens, .set = undefined, .arena = .init(allocator) };
        errdefer {
            t.close();
            t.arena.deinit();
            t.opens.drop();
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
        t.close();
        t.set.deinit();
        t.arena.deinit();
        t.opens.drop();
        allocator.destroy(t);
    }

    fn close(t: *Tiles) void {
        for ([_]?W.ByteReader{ t.gts, t.page }) |r| if (r) |one| one.drop();
    }

    fn readSome(context: *anyopaque, file: []const u8, offset: u64, into: []u8) Set.Error!usize {
        const t: *Tiles = @ptrCast(@alignCast(context));
        t.lock.lockUncancelable(io);
        defer t.lock.unlock(io);
        const reader = try t.readerOf(file);
        const runtime = t.wraith.runtime();
        const blob = reader.read(offset, into.len) catch |err| {
            const as: Set.Error = switch (err) {
                error.Corrupt => error.Unreadable,
                error.Unsupported => error.Unsupported,
                else => error.Failed,
            };
            return rt.explain(runtime, as, "{s}", .{rt.explanation(runtime, err)});
        };
        defer blob.owner.drop();
        const some = blob.bytes.slice();
        const n = @min(some.len, into.len);
        @memcpy(into[0..n], some[0..n]);
        return n;
    }

    /// Under `lock`.
    fn readerOf(t: *Tiles, file: []const u8) Set.Error!W.ByteReader {
        const is_page = file.len > 0;
        if (if (is_page) t.page else t.gts) |r| if (!is_page or std.mem.eql(u8, t.page_file, file)) return r;
        const r = t.opens.call(.{file}) catch |err| return switch (err) {
            error.Unexpected => error.Failed,
            else => |e| e,
        };
        if (is_page) {
            if (t.page) |old| old.drop();
            t.page = r;
            t.page_file = file;
        } else t.gts = r;
        return r;
    }

    pub fn textures(t: *Tiles) []const Api.TileTexture {
        return t.its_textures;
    }

    pub fn layers(t: *Tiles) []const Gpu.Format {
        return t.its_layers;
    }

    pub fn files(t: *Tiles) []const skry.String {
        return t.its_files;
    }

    pub fn findIn(t: *Tiles, file: u32, into: []bool) Api.TileError.Error!void {
        return t.find(file, into);
    }

    fn find(t: *Tiles, file: u32, into: []bool) Api.TileError.Error!void {
        const found = t.set.texturesIn(allocator, file) catch |err| return explained(t.wraith, err);
        defer allocator.free(found);
        @memset(into, false);
        for (found) |i| if (i < into.len) {
            into[i] = true;
        };
    }

    pub fn open(t: *Tiles, texture: u32, layer: u32) Api.TileError.Error!W.Image {
        return t.make(texture, layer);
    }

    fn make(t: *Tiles, texture: u32, layer: u32) Api.TileError.Error!W.Image {
        const x = t.set.picture(allocator, texture, layer) catch |err| return explained(t.wraith, err);
        defer allocator.free(x.bytes);
        const made = t.wraith.images().make(.{ .size = .{ .width = x.width, .height = x.height }, .format = formatOf(x.format), .levels = x.levels }, x.bytes);
        const runtime = t.wraith.runtime();
        return made catch |err| rt.explain(runtime, error.Failed, "{s}", .{rt.explanation(runtime, err)});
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

var plugin: Plugin = .{};

comptime {
    W.entry.give(&plugin);
}

const tests = struct {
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
};

test {
    _ = tests;
    _ = Set;
}
