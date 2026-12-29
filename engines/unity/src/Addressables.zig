//! Addressables' catalogs, read through their public interfaces, with what's used across calls held.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = @import("wraith").Wraith;

const Value = W.ManagedValue.Value;

const enumerable = "System.Collections.IEnumerable";
const enumerator = "System.Collections.IEnumerator";
const locator_trait = "UnityEngine.AddressableAssets.ResourceLocators.IResourceLocator";
const location_trait = "UnityEngine.ResourceManagement.ResourceLocations.IResourceLocation";
const location_map = "UnityEngine.AddressableAssets.ResourceLocators.ResourceLocationMap";

pub const Asset = struct {
    /// Its address, the key it's loaded by.
    address: []const u8,

    /// Where its provider finds it, like its path in its bundle.
    id: []const u8,

    /// Its type's short name.
    type: []const u8,
};

pub const Bundle = struct {
    /// Like `aa/StandaloneWindows64/chars.bundle`.
    path: []const u8,

    /// Where it's loaded from, a file or a URL.
    file: []const u8,

    assets: std.ArrayList(Asset) = .empty,
};

/// Its `arena`'s, which `deinit` frees.
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    bundles: std.ArrayList(Bundle) = .empty,

    /// Assets without a bundle, like ones from Resources or scenes in the build.
    loose: std.ArrayList(Asset) = .empty,

    /// The catalogs it's from, by their locators' ids, so it's read again only when they change.
    key: u64 = 0,

    pub fn deinit(c: *Catalog) void {
        c.arena.deinit();
    }
};

pub const Read = union(enum) {
    /// The game hasn't Addressables.
    none,

    /// Its catalogs are the ones `known` came from.
    same,

    fresh: Catalog,
};

/// The catalogs, unless they're keyed `known`. One runtime job, as it's thousands of calls, stopping if cancelled.
pub fn read(gpa: std.mem.Allocator, runtime: W.ManagedRuntime, tasks: W.Tasks, known: u64) anyerror!Read {
    if (tasks.checkCancel()) return error.Canceled;
    const Job = struct {
        gpa: std.mem.Allocator,
        runtime: W.ManagedRuntime,
        tasks: W.Tasks,
        known: u64,
        result: anyerror!Read = .none,

        fn run(j: *@This()) void {
            j.result = readHere(j.gpa, j.runtime, j.tasks, j.known);
        }
    };
    var job: Job = .{ .gpa = gpa, .runtime = runtime, .tasks = tasks, .known = known };
    try runtime.within(.init(&job, Job.run));
    return job.result;
}

fn readHere(gpa: std.mem.Allocator, runtime: W.ManagedRuntime, tasks: W.Tasks, known: u64) anyerror!Read {
    var r: Reader = .{ .gpa = gpa, .runtime = runtime, .tasks = tasks };
    defer r.deinit();
    const locators = r.holdValue(r.static("UnityEngine.AddressableAssets.Addressables:get_ResourceLocators") catch return .none) catch return .none;
    defer locators.drop();
    const ids = try r.locatorIds(locators);
    if (ids.count == 0) return .none;
    if (ids.key == known) return .same;
    sdk.log.write(.debug, "Addressables: reading {d} catalogs", .{ids.count});
    const progress = tasks.progress("Listing Addressables' assets");
    defer if (progress.table != null) progress.drop();
    var next: Catalog = .{ .arena = .init(gpa), .key = ids.key };
    errdefer next.deinit();
    var b: Builder = .{ .r = &r, .catalog = &next, .progress = progress };
    defer b.deinit();
    try r.each(locators, null, &b, Builder.locator);
    sdk.log.write(.debug, "Addressables: {d} bundles from {d} catalogs", .{ next.bundles.items.len, ids.count });
    return .{ .fresh = next };
}

/// Calls into the game's C#, any thread.
const Reader = struct {
    gpa: std.mem.Allocator,
    runtime: W.ManagedRuntime,

    /// Whose cancel stops it.
    tasks: W.Tasks,

    /// Its type names, in the catalog's arena, by the `System.Type`'s address.
    types: std.AutoHashMapUnmanaged(usize, []const u8) = .empty,

    fn deinit(r: *Reader) void {
        r.types.deinit(r.gpa);
    }

    fn static(r: *Reader, comptime method: []const u8) !Value {
        const got = try r.runtime.invoke(method, &.{});
        return got.get() orelse error.Unreadable;
    }

    /// `method` on an object.
    fn call(r: *Reader, comptime method: []const u8, object: usize) !Value {
        const args = [_]W.ManagedValue{.of(.{ .object = object })};
        const got = try r.runtime.invoke(method, &args);
        return got.get() orelse error.Unreadable;
    }

    /// `method` on a held object.
    fn on(r: *Reader, comptime method: []const u8, held: W.ManagedHold) !Value {
        const at = held.address();
        if (at == 0) return error.NotRunning;
        return r.call(method, at);
    }

    fn holdValue(r: *Reader, v: Value) !W.ManagedHold {
        const at = switch (v) {
            .object => |at| at,
            else => return error.Null,
        };
        if (at == 0) return error.Null;
        return r.runtime.hold(at);
    }

    /// A string property, copied into `a`.
    fn text(r: *Reader, a: std.mem.Allocator, comptime method: []const u8, held: W.ManagedHold) error{OutOfMemory}![]const u8 {
        const v = r.on(method, held) catch return "";
        return switch (v) {
            .text => |t| try a.dupe(u8, t.slice()),
            else => "",
        };
    }

    /// `f(ctx, item)` for each item, held while it runs, of a held `IEnumerable`. Those in `met` are skipped, the rest added.
    fn each(r: *Reader, list: W.ManagedHold, met: ?*Met, ctx: anytype, comptime f: fn (@TypeOf(ctx), W.ManagedHold) anyerror!void) !void {
        const it = try r.holdValue(try r.on(enumerable ++ ":GetEnumerator", list));
        defer it.drop();
        while (true) {
            if (r.tasks.checkCancel()) return error.Canceled;
            const more = try r.on(enumerator ++ ":MoveNext", it);
            if (more != .flag or !more.flag) return;
            const current = try r.on(enumerator ++ ":get_Current", it);
            if (met) |m| if (current == .object and (try m.getOrPut(r.gpa, current.object)).found_existing) continue;
            const item = r.holdValue(current) catch continue;
            defer item.drop();
            try f(ctx, item);
        }
    }

    /// Objects by address, for ones that stay alive and don't move.
    const Met = std.AutoHashMapUnmanaged(usize, void);

    const Ids = struct { key: u64, count: u32 };

    fn locatorIds(r: *Reader, locators: W.ManagedHold) !Ids {
        const Ctx = struct {
            r: *Reader,
            hash: std.hash.Wyhash = .init(0),
            count: u32 = 0,

            fn add(c: *@This(), locator: W.ManagedHold) !void {
                const id = try c.r.text(c.r.gpa, locator_trait ++ ":get_LocatorId", locator);
                defer c.r.gpa.free(id);
                c.hash.update(id);
                c.hash.update("\x00");
                c.count += 1;
            }
        };
        var ctx: Ctx = .{ .r = r };
        try r.each(locators, null, &ctx, Ctx.add);
        return .{ .key = ctx.hash.final() ^ ctx.count, .count = ctx.count };
    }

    /// A held location's type's short name in `a`, asked once a type.
    fn typeName(r: *Reader, a: std.mem.Allocator, location: W.ManagedHold) error{OutOfMemory}![]const u8 {
        const t = r.on(location_trait ++ ":get_ResourceType", location) catch return "";
        const at = switch (t) {
            .object => |at| at,
            else => return "",
        };
        if (at == 0) return "";
        if (r.types.get(at)) |n| return n;
        const name = r.call("System.Type:get_Name", at) catch return "";
        if (name != .text) return "";
        const n = try a.dupe(u8, name.text.slice());
        try r.types.put(r.gpa, at, n);
        return n;
    }
};

/// Fills a catalog from each locator's locations.
const Builder = struct {
    r: *Reader,
    catalog: *Catalog,
    progress: W.Progress,

    /// Locations read.
    done: u64 = 0,

    /// Bundles by their files.
    by_file: std.StringHashMapUnmanaged(u32) = .empty,

    /// Each set of dependencies' bundle, by its hash, so each set's looked through once.
    by_deps: std.AutoHashMapUnmanaged(i64, ?u32) = .empty,

    /// What's been added, for catalogs that list a location under each of its keys.
    seen: std.StringHashMapUnmanaged(void) = .empty,

    /// The locations met in the map being read, which has each under all of its keys.
    met: Reader.Met = .empty,

    fn deinit(b: *Builder) void {
        b.by_file.deinit(b.r.gpa);
        b.by_deps.deinit(b.r.gpa);
        b.seen.deinit(b.r.gpa);
        b.met.deinit(b.r.gpa);
    }

    fn a(b: *Builder) std.mem.Allocator {
        return b.catalog.arena.allocator();
    }

    fn locator(b: *Builder, held: W.ManagedHold) !void {
        const class = b.r.runtime.classOf(held.address()) catch return;
        const is_map = std.mem.eql(u8, class, location_map);
        // A map keeps its locations alive, others may make them as they're listed. Only IL2CPP's never move
        b.met.clearRetainingCapacity();
        const met = if (is_map and b.r.runtime.info().kind == .il2cpp) &b.met else null;
        // Addressables 1.21 and up list them all
        if (b.r.on(locator_trait ++ ":get_AllLocations", held)) |all| {
            const list = b.r.holdValue(all) catch return;
            defer list.drop();
            return b.r.each(list, met, b, location);
        } else |_| {}
        // Before, a map of keys to the locations they find
        if (!is_map) return sdk.log.write(.debug, "Addressables: can't list a {s}", .{class});
        const map = b.r.holdValue(b.r.on(location_map ++ ":get_Locations", held) catch return) catch return;
        defer map.drop();
        const values = b.r.holdValue(b.r.on("System.Collections.IDictionary:get_Values", map) catch return) catch return;
        defer values.drop();
        const Lists = struct {
            b: *Builder,
            met: ?*Reader.Met,

            fn list(l: *@This(), items: W.ManagedHold) !void {
                try l.b.r.each(items, l.met, l.b, location);
            }
        };
        var lists: Lists = .{ .b = b, .met = met };
        try b.r.each(values, null, &lists, Lists.list);
    }

    fn location(b: *Builder, held: W.ManagedHold) !void {
        const r = b.r;
        b.done += 1;
        if (b.done % 256 == 0 and b.progress.table != null) b.progress.set(b.seen.count(), null);
        const al = b.a();
        const provider = try r.text(al, location_trait ++ ":get_ProviderId", held);
        const id = try r.text(al, location_trait ++ ":get_InternalId", held);
        if (id.len == 0) return;
        if (isBundle(provider)) {
            _ = try b.bundle(id);
            return;
        }
        const t = try r.typeName(al, held);
        // Under each of its keys before 1.21
        const key = try std.mem.concat(al, u8, &.{ id, "\x00", t });
        const gop = try b.seen.getOrPut(r.gpa, key);
        if (gop.found_existing) return;
        const asset: Asset = .{ .address = try r.text(al, location_trait ++ ":get_PrimaryKey", held), .id = id, .type = t };
        if (try b.bundleOf(held)) |i| {
            try b.catalog.bundles.items[i].assets.append(al, asset);
        } else try b.catalog.loose.append(al, asset);
    }

    /// The bundle at `file`, added if it's new.
    fn bundle(b: *Builder, file: []const u8) !u32 {
        if (b.by_file.get(file)) |i| return i;
        const n: u32 = @intCast(b.catalog.bundles.items.len);
        // Folders go by `/`
        const path = try b.a().dupe(u8, relative(file));
        std.mem.replaceScalar(u8, path, '\\', '/');
        try b.catalog.bundles.append(b.a(), .{ .path = path, .file = file });
        try b.by_file.put(b.r.gpa, file, n);
        return n;
    }

    /// The bundle among a location's dependencies.
    fn bundleOf(b: *Builder, held: W.ManagedHold) !?u32 {
        const r = b.r;
        const has = r.on(location_trait ++ ":get_HasDependencies", held) catch return null;
        if (has != .flag or !has.flag) return null;
        const hash: i64 = switch (r.on(location_trait ++ ":get_DependencyHashCode", held) catch Value.none) {
            .integer => |i| i,
            else => 0,
        };
        if (b.by_deps.get(hash)) |i| return i;
        const deps = r.holdValue(r.on(location_trait ++ ":get_Dependencies", held) catch return null) catch return null;
        defer deps.drop();
        const Find = struct {
            b: *Builder,
            found: ?u32 = null,

            fn dep(f: *@This(), d: W.ManagedHold) !void {
                if (f.found != null) return;
                const al = f.b.a();
                if (!isBundle(try f.b.r.text(al, location_trait ++ ":get_ProviderId", d))) return;
                const file = try f.b.r.text(al, location_trait ++ ":get_InternalId", d);
                if (file.len > 0) f.found = try f.b.bundle(file);
            }
        };
        var find: Find = .{ .b = b };
        try r.each(deps, null, &find, Find.dep);
        try b.by_deps.put(r.gpa, hash, find.found);
        return find.found;
    }
};

/// Addressables' bundle providers, and games' own built on them.
fn isBundle(provider: []const u8) bool {
    return std.mem.endsWith(u8, provider, "AssetBundleProvider");
}

/// A bundle's file from its build folder, `aa/` on, else from StreamingAssets, else its name.
pub fn relative(file: []const u8) []const u8 {
    var i = file.len;
    while (i > 0) : (i -= 1) {
        const rest = file[i - 1 ..];
        if (rest.len > 4 and (rest[0] == '/' or rest[0] == '\\') and std.ascii.startsWithIgnoreCase(rest[1..], "aa") and (rest[3] == '/' or rest[3] == '\\')) return file[i..];
    }
    for ([_][]const u8{ "StreamingAssets/", "StreamingAssets\\" }) |marker| {
        if (std.mem.indexOf(u8, file, marker)) |at| return file[at + marker.len ..];
    }
    return std.fs.path.basename(file);
}

const tests = struct {
    test "bundles are named from their build folder on" {
        const t = std.testing;
        try t.expectEqualStrings("aa/StandaloneWindows64/chars.bundle", relative("C:/Games/Example/Example_Data/StreamingAssets/aa/StandaloneWindows64/chars.bundle"));
        try t.expectEqualStrings("aa\\StandaloneWindows64\\ui.bundle", relative("D:\\Example_Data\\StreamingAssets\\aa\\StandaloneWindows64\\ui.bundle"));
        try t.expectEqualStrings("remote/ui.bundle", relative("C:/Example_Data/StreamingAssets/remote/ui.bundle"));
        try t.expectEqualStrings("ui.bundle", relative("https://example.com/content/ui.bundle"));
        try t.expect(isBundle("UnityEngine.ResourceManagement.ResourceProviders.AssetBundleProvider"));
        try t.expect(!isBundle("UnityEngine.ResourceManagement.ResourceProviders.BundledAssetProvider"));
    }
};

test {
    _ = tests;
}
