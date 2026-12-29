//! Lists and reads the game's archives, says which files it opens, and replaces them.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Archive = @import("Archive.zig");
const Replaced = @import("Replaced.zig").Replaced;
const F = @import("fdkplugin");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const a = sdk.allocator;
const io = sdk.io;

const ReadError = error{ NotFound, Unsupported, Failed };

pub fn Assets(comptime tag: F.FalcomFdk) type {
    return struct {
        /// Falcom's own `.pac`, not PH3's `.p3a`.
        const has_pacs = switch (tag) {
            .Sora1, .Sora2 => true,
            else => false,
        };

        const folder = if (has_pacs) "pac/steam" else ".";
        const ending = if (has_pacs) ".pac" else ".p3a";

        const FileStream = F.FdkPlugin.FileStream(tag);
        const Open = sdk.hooks.FnOf(@TypeOf(FileStream.open_find()));
        const Find = if (has_pacs) sdk.hooks.FnOf(@TypeOf(F.FdkPlugin.PackFileManager.find_find(tag))) else void;
        const OpenLoose = if (has_pacs) sdk.hooks.FnOf(@TypeOf(findOpenLoose())) else void;

        var api: W.Api = .none;
        var source: W.AssetSource = .none;
        var compression: W.Compression = .none;
        var textures: Skry.Owned = .none;
        var listing: W.TaskGroup = .none;
        var is_over: bool = false;
        var open: W.Detour(Open) = undefined;
        var find: if (has_pacs) W.Detour(Find) else void = undefined;
        var open_loose: if (has_pacs) W.Detour(OpenLoose) else void = undefined;

        /// Where each file is, by `keyOf` its path.
        var places: std.hash_map.Auto(u64, Place) = .empty;

        /// The archives' whole paths.
        var archives: std.ArrayList([]const u8) = .empty;

        /// What each thread that found nothing in the archives gets as it opens the file itself.
        var next: std.ArrayList(Next) = .empty;

        /// Over the last three.
        var lock: std.Io.Mutex = .init;

        /// Enough of an LZ4 frame to have its size.
        const header_size = 18;

        const Place = struct { archive: u32, start: u64, size: u64 };

        const Next = struct { thread: std.Thread.Id, given: ?W.AssetReplacement };

        pub fn start(given: W.Api) void {
            api = given;
            compression = given.compression();
            is_over = false;
            open.hook = .none;
            if (has_pacs) {
                find.hook = .none;
                open_loose.hook = .none;
            }
            source = given.assets().addSource("Archives", .{}, .from(openOne));
            if (source.table == null) return;
            textures = given.assets().handle(&[_]W.AssetType{.{ .name = .from("dds"), .label = .from("Textures"), .icon = .from("image") }}, .from(picture), .none, .none);
            const without = "used files don't show and can't be replaced";
            _ = sdk.hooks.add(Open, FileStream.open_find(), opened, &open, without, .{});
            if (has_pacs) {
                _ = sdk.hooks.add(OpenLoose, findOpenLoose(), openedLoose, &open_loose, "files can't be replaced", .{});
                _ = sdk.hooks.add(Find, F.FdkPlugin.PackFileManager.find_find(tag), found, &find, without, .{});
            }
            listing = given.tasks().group();
            if (listing.table != null) _ = listing.start(.from(list));
        }

        pub fn stop() void {
            if (source.table == null) return;
            sdk.drop(&open.hook);
            if (has_pacs) {
                sdk.drop(&find.hook);
                sdk.drop(&open_loose.hook);
            }
            Replaced(tag).closeAll(a);
            for (next.items) |one| forget(one.given);
            next.deinit(a);
            next = .empty;
            @atomicStore(bool, &is_over, true, .monotonic);
            sdk.drop(&listing);
            sdk.drop(&textures);
            sdk.drop(&source);
            for (archives.items) |path| a.free(path);
            archives.deinit(a);
            archives = .empty;
            places.deinit(a);
            places = .empty;
        }

        // What there is

        fn list() void {
            const files = api.files();
            const all = files.list(.game, folder) catch |err| return failed(folder, rt.explanation(api.runtime(), err));
            for (all) |file| if (!file.isFolder and std.ascii.endsWithIgnoreCase(file.name.slice(), ending)) {
                var one: Listing = .{ .name = file.name.slice() };
                one.run();
                if (@atomicLoad(bool, &is_over, .monotonic)) return;
            };
        }

        /// One archive to list.
        const Listing = struct {
            name: []const u8,

            fn run(l: *Listing) void {
                l.all() catch |err| failed(l.name, switch (err) {
                    error.OutOfMemory => "out of memory",
                    error.Unsupported => "unsupported version",
                    error.Unreadable => "unknown format",
                    error.Failed => "can't read it",
                });
            }

            fn all(l: *Listing) Archive.Error!void {
                var arena: std.heap.ArenaAllocator = .init(a);
                defer arena.deinit();
                const inside = std.mem.concat(arena.allocator(), u8, &.{ folder, "/", l.name }) catch return error.OutOfMemory;
                const path = arena.allocator().dupe(u8, api.files().fullPath(.game, inside) catch return error.Failed) catch return error.OutOfMemory;
                const file = api.files().open(.game, path) catch return error.Failed;
                defer file.drop();
                const archive: Archive = try .open(arena.allocator(), file);
                const number = if (has_pacs) try add(path) else 0;
                const most = 512;
                const ids = try arena.allocator().alloc([1]W.AssetId, most);
                const entries = try arena.allocator().alloc(W.AssetEntry, most);
                var n: usize = 0;
                for (0..archive.count) |i| {
                    var one = archive.at(i) orelse continue;
                    if (has_pacs) try put(keyOf(one.path), .{ .archive = number, .start = one.start, .size = one.size });
                    if (tag == .Sora2) {
                        // Only the frame itself says how big it is unpacked
                        if (std.ascii.endsWithIgnoreCase(one.path, ".dds")) {
                            const first = file.read(one.start, header_size) catch return error.Failed;
                            defer first.owner.drop();
                            if (compression.sizeOf(.lz4Frame, first.bytes.slice())) |size| one.size = size;
                        }
                    }
                    ids[n] = idsOf(one.path);
                    entries[n] = .{ .kind = .file, .ids = .from(&ids[n]), .type = .empty, .from = .from(l.name), .size = .from(one.size), .key = keyOf(one.path) };
                    n += 1;
                    if (n < most) continue;
                    source.list(entries);
                    n = 0;
                    if (@atomicLoad(bool, &is_over, .monotonic)) return;
                }
                source.list(entries[0..n]);
            }
        };

        fn failed(what: []const u8, why: []const u8) void {
            failedTo("list", what, why);
        }

        fn failedTo(do: []const u8, what: []const u8, why: []const u8) void {
            const text = std.fmt.allocPrint(a, "can't {s} {s}: {s}", .{ do, what, why }) catch return api.log().write(.err, why);
            defer a.free(text);
            api.log().write(.err, text);
        }

        /// Its number.
        fn add(path: []const u8) error{OutOfMemory}!u32 {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            try archives.ensureUnusedCapacity(a, 1);
            archives.appendAssumeCapacity(try a.dupe(u8, path));
            return @intCast(archives.items.len - 1);
        }

        fn put(key: u64, place: Place) error{OutOfMemory}!void {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            try places.put(a, key, place);
        }

        // Reading

        fn openOne(ids: []const W.AssetId) ReadError!W.ByteReader {
            const path = for (ids) |id| {
                if (id.kind == .path) break id.text.slice();
            } else return error.NotFound;
            if (has_pacs) return openPac(path);
            var one: ByGame = .{ .path = path };
            api.tasks().blocking(.init(&one, ByGame.run));
            return one.result;
        }

        fn openPac(path: []const u8) ReadError!W.ByteReader {
            const place, const archive = where: {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                const place = places.get(keyOf(path)) orelse return explain(error.NotFound, "not in any archive listed so far", .{});
                break :where .{ place, archives.items[place.archive] };
            };
            const bytes = api.bytes();
            const file = api.files().open(.game, archive) catch |err| return explain(error.Failed, "can't open {s}: {s}", .{ archive, rt.explanation(api.runtime(), err) });
            const part = bytes.part(file, place.start, place.size) catch |err| return unread(archive, err);
            const first = part.read(0, header_size) catch |err| {
                part.drop();
                return unread(archive, err);
            };
            defer first.owner.drop();
            if (compression.sizeOf(.lz4Frame, first.bytes.slice()) == null) return part;
            return compression.reader(.lz4Frame, part) catch |err| unread(archive, err);
        }

        fn unread(path: []const u8, err: W.BytesError.Error) ReadError {
            return explain(if (err == error.Unsupported) error.Unsupported else error.Failed, "can't read {s}: {s}", .{ path, rt.explanation(api.runtime(), err) });
        }

        /// One the game finds and unpacks. It loads all of it at once itself.
        const ByGame = struct {
            path: []const u8,
            result: ReadError!W.ByteReader = error.Failed,

            fn run(r: *ByGame) void {
                r.result = r.all();
            }

            fn all(r: *ByGame) ReadError!W.ByteReader {
                const create = FileStream.create_find() orelse return explain(error.Unsupported, "the game's code isn't as expected", .{});
                const how = if (open.hook.table != null) open.original else FileStream.open_find() orelse return explain(error.Unsupported, "the game's code isn't as expected", .{});
                const path = a.dupeSentinel(u8, r.path, 0) catch return noMemory();
                defer a.free(path);
                var stream: FileStream = undefined;
                create(&stream);
                const calls: *F.FdkPlugin.FileStreamCalls = @ptrCast(&stream);
                defer calls.destroy(false);
                if (how(&stream, @ptrCast(path.ptr), 0, 0) != 0) return explain(error.NotFound, "the game can't open it, as it may be for another language", .{});
                var blob = api.runtime().blob(std.math.cast(usize, calls.size()) orelse return noMemory());
                if (blob.owner.table == null) return noMemory();
                defer blob.owner.drop();
                const into = @constCast(blob.bytes.slice());
                const got: usize = @intCast(if (into.len == 0) 0 else calls.read(&into[0], into.len));
                blob.bytes = .from(into[0..@min(got, into.len)]);
                return api.bytes().reader(blob) catch |err| unread(r.path, err);
            }
        };

        fn picture(asset: W.Asset, data: W.ByteReader, _: u64, _: u32) ReadError!W.Image {
            const there = api.bytes().readAll(data) catch |err| return unread(asset.from.slice(), err);
            defer there.owner.drop();
            return api.images().decode(there.bytes.slice(), null) catch |err| explain(if (err == error.Unsupported) error.Unsupported else error.Failed, "{s}", .{rt.explanation(api.runtime(), err)});
        }

        fn explain(err: ReadError, comptime format: []const u8, values: anytype) ReadError {
            return rt.explain(api.runtime(), err, format, values);
        }

        fn noMemory() ReadError {
            return explain(error.Failed, "out of memory", .{});
        }

        // What the game opens

        fn opened(stream: *FileStream, path: *u8, mode: i32, flags: u32) callconv(.c) i32 {
            const is_read = isRead(mode);
            if (is_read and !has_pacs) if (replacement(path)) |given| if (give(stream, path, mode, given)) |result| return result;
            const result = open.original(stream, path, mode, flags);
            // Sky's archives say so themselves, by the path in its language
            if (is_read and !has_pacs) say(path, if (result == 0) .loaded else .missing, "");
            return result;
        }

        fn isRead(mode: i32) bool {
            return mode == 0 or mode == 2;
        }

        fn findOpenLoose() ?*const fn (*F.FdkPlugin.LooseFileCalls, *u8, i32, u32) callconv(.c) i32 {
            const table = F.FdkPlugin.LooseFileCalls_table() orelse return null;
            return @ptrCast(table.open);
        }

        fn found(all: *F.FdkPlugin.PackFileManager, path: *u8, size: *u64, at: *u64) callconv(.c) ?*u8 {
            // One that's replaced isn't in any, so the game goes on to `openedLoose`
            const given = if (open_loose.hook.table != null) replacement(path) else null;
            const pack = if (given == null) find.original(all, path, size, at) else null;
            if (pack != null) say(path, .loaded, "") else if (open_loose.hook.table != null) saveForThread(given);
            return pack;
        }

        fn openedLoose(calls: *F.FdkPlugin.LooseFileCalls, path: *u8, mode: i32, share: u32) callconv(.c) i32 {
            const is_read = isRead(mode);
            const file: *F.FdkPlugin.LooseFile(tag) = @ptrCast(@alignCast(calls));
            if (is_read) if (takeForThread() orelse replacement(path)) |given| if (give(file.stream, path, mode, given)) |result| return result;
            const result = open_loose.original(calls, path, mode, share);
            if (is_read) say(path, if (result == 0) .loaded else .missing, "");
            return result;
        }

        fn saveForThread(given: ?W.AssetReplacement) void {
            forget(takeForThread() orelse null);
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            next.append(a, .{ .thread = std.Thread.getCurrentId(), .given = given }) catch forget(given);
        }

        /// Null if it hasn't looked in the archives.
        fn takeForThread() ??W.AssetReplacement {
            const thread = std.Thread.getCurrentId();
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            for (next.items, 0..) |one, i| if (one.thread == thread) return next.swapRemove(i).given;
            return null;
        }

        fn forget(given: ?W.AssetReplacement) void {
            const one = given orelse return;
            const data = one.data.get() orelse return;
            data.owner.drop();
        }

        /// What a plugin gives in place of it, if one does.
        fn replacement(path: *u8) ?W.AssetReplacement {
            var x: Path = .{};
            defer x.free();
            const text = x.of(path) orelse return null;
            const ids = idsOf(text);
            var given = source.replacement(&ids) orelse return null;
            // Sky 2nd's textures are always LZ4 frames
            if (tag == .Sora2 and std.ascii.endsWithIgnoreCase(text, ".dds")) if (given.data.get()) |data| {
                if (compression.sizeOf(.lz4Frame, data.bytes.slice()) != null) return given;
                defer forget(.{ .plugin = given.plugin, .data = .from(data) });
                given.data = .from(compression.compress(.lz4Frame, data.bytes.slice(), .fastest) catch |err| {
                    failedTo("replace", text, rt.explanation(api.runtime(), err));
                    return null;
                });
            };
            return given;
        }

        /// What the game's told. Null if it has to open its own.
        fn give(stream: *FileStream, path: *u8, mode: i32, given: W.AssetReplacement) ?i32 {
            const data = given.data.get() orelse {
                say(path, .missing, given.plugin.slice());
                return 1;
            };
            Replaced(tag).open(a, stream, mode, data) catch {
                forget(given);
                return null;
            };
            say(path, .loaded, given.plugin.slice());
            return 0;
        }

        fn say(path: *u8, outcome: W.AssetOutcome, by: []const u8) void {
            var x: Path = .{};
            defer x.free();
            const text = x.of(path) orelse return;
            const ids = idsOf(text);
            _ = source.used(.{ .kind = .file, .ids = .from(&ids), .type = .empty, .from = .empty, .outcome = outcome, .onlyChecked = false, .replacedBy = .from(by), .key = keyOf(text) });
        }
    };
}

/// One the game gave, as the archives have it.
const Path = struct {
    short: [512]u8 = undefined,

    /// One that's longer.
    long: []u8 = &.{},

    /// Null for one that can't be in them.
    fn of(p: *Path, path: *u8) ?[]const u8 {
        const given = std.mem.span(@as([*:0]const u8, @ptrCast(path)));
        if (given.len > p.short.len) p.long = a.alloc(u8, given.len) catch return null;
        return normal(given, if (given.len > p.short.len) p.long else p.short[0..given.len]);
    }

    fn free(p: *Path) void {
        a.free(p.long);
    }
};

/// As the archives have them, in `into`, which is as long. Null for a whole path, like a save's.
fn normal(given: []const u8, into: []u8) ?[]const u8 {
    if (given.len == 0 or std.fs.path.isAbsoluteWindows(given)) return null;
    for (given, into) |c, *to| to.* = if (c == '\\') '/' else c;
    return if (std.mem.startsWith(u8, into, "./")) into[2..] else into;
}

/// A hash of the path, ignoring case.
fn keyOf(path: []const u8) u64 {
    var h: u64 = 14695981039346656037;
    for (path) |c| h = (h ^ std.ascii.toLower(c)) *% 1099511628211;
    return h;
}

fn idsOf(path: []const u8) [1]W.AssetId {
    return .{.{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 }};
}

const tests = struct {
    test normal {
        var into: [64]u8 = undefined;
        for ([_][]const u8{ "asset\\dx11/image/a.dds", "./script/a.dat", "C:/Example/save.dat", "\\\\example\\a", "" }, [_]?[]const u8{ "asset/dx11/image/a.dds", "script/a.dat", null, null, null }) |given, is| {
            const got = normal(given, into[0..given.len]);
            if (is) |text| try std.testing.expectEqualStrings(text, got.?) else try std.testing.expectEqual(null, got);
        }
        try std.testing.expectEqual(keyOf("a/b.DDS"), keyOf("A/B.dds"));
    }
};

test {
    _ = tests;
}
