//! Keys for what Unity lists or uses, so one asset has one key. Paths ignore case and slash direction. Any thread.

const std = @import("std");
const sdk = @import("wraith_sdk");
const W = @import("wraith").Wraith;

const io = sdk.io;
const prime = 1099511628211;

/// Object names repeat, so they don't identify an asset.
pub const object_scope = "Object";

pub const Record = struct {
    kind: W.AssetKind,

    /// Every id it has, there until `stop`.
    ids: []const W.AssetId,

    type: []const u8,
    from: []const u8,
    size: ?u64,

    /// It was listed, not only used.
    listed: bool,

    pub fn entry(r: *const Record, key: u64) W.AssetEntry {
        return .{ .kind = r.kind, .ids = .from(r.ids), .type = .from(r.type), .from = .from(r.from), .size = .from(r.size), .key = key };
    }
};

// Under `lock`. Text lives in `arena` until `stop`
var gpa: std.mem.Allocator = undefined;
var next: u64 = 1;
var records: std.AutoHashMapUnmanaged(u64, Record) = .empty;
var by_id: std.HashMapUnmanaged(W.AssetId, u64, Same, std.hash_map.default_max_load_percentage) = .empty;
var words: std.StringHashMapUnmanaged(void) = .empty;
var arena: ?std.heap.ArenaAllocator = null;
var lock: std.Io.Mutex = .init;

/// Call before `place`. Allocates with `a` until `stop`.
pub fn start(a: std.mem.Allocator) void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    gpa = a;
    arena = .init(a);
}

/// Forgets them all.
pub fn stop() void {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    const held = if (arena) |*x| x else return;
    records.deinit(gpa);
    records = .empty;
    by_id.deinit(gpa);
    by_id = .empty;
    words.deinit(gpa);
    words = .empty;
    held.deinit();
    arena = null;
    next = 1;
}

pub const Placed = struct {
    key: u64,

    /// The merged record.
    record: Record,

    /// Keys merged into this one, to remove. In `place`'s allocator.
    replaced: []const u64,

    /// It was only used, and took in a listed one, so list it.
    lists: bool,
};

/// The key for `ids`, merging matches into the oldest. A use only fills in what's missing.
pub fn place(a: std.mem.Allocator, kind: W.AssetKind, ids: []const W.AssetId, type_name: []const u8, from: []const u8, size: ?u64, listing: bool) error{OutOfMemory}!Placed {
    lock.lockUncancelable(io);
    defer lock.unlock(io);
    if (arena == null) return error.OutOfMemory;
    var keys: std.ArrayList(u64) = .empty;
    for (ids) |id| if (tells(id)) if (by_id.get(id)) |k| if (std.mem.indexOfScalar(u64, keys.items, k) == null) try keys.append(a, k);
    if (keys.items.len == 0) {
        const key = next;
        next += 1;
        const r: Record = .{ .kind = kind, .ids = try copyOf(ids), .type = try word(type_name), .from = try word(from), .size = size, .listed = listing };
        try records.put(gpa, key, r);
        try point(r.ids, key);
        return .{ .key = key, .record = r, .replaced = &.{}, .lists = false };
    }
    const oldest = std.mem.min(u64, keys.items);
    const r = records.getPtr(oldest).?;
    var all: std.ArrayList(W.AssetId) = .empty;
    try all.appendSlice(a, r.ids);
    var replaced: std.ArrayList(u64) = .empty;
    var lists = false;
    for (keys.items) |k| if (k != oldest) {
        const other = records.fetchRemove(k).?.value;
        try replaced.append(a, k);
        try add(a, &all, other.ids);
        if (other.listed and !r.listed) lists = true;
        r.listed = r.listed or other.listed;
        if (r.type.len == 0) r.type = other.type;
        if (r.from.len == 0) r.from = other.from;
        if (r.size == null) r.size = other.size;
    };
    try add(a, &all, ids);
    if (all.items.len != r.ids.len) {
        r.ids = try copyOf(all.items);
        try point(r.ids, oldest);
    }
    if (listing) {
        r.kind = kind;
        r.listed = true;
        if (type_name.len > 0) r.type = try word(type_name);
        if (from.len > 0) r.from = try word(from);
        if (size != null) r.size = size;
    } else {
        if (r.type.len == 0) r.type = try word(type_name);
        if (r.from.len == 0) r.from = try word(from);
    }
    return .{ .key = oldest, .record = r.*, .replaced = replaced.items, .lists = lists };
}

/// Whether an id names one asset. Object names and addresses repeat.
fn tells(id: W.AssetId) bool {
    if (id.kind == .key) return false;
    return id.kind != .name or !std.mem.eql(u8, id.scope.slice(), object_scope);
}

/// Appends the ids of `more` that `all` lacks.
fn add(a: std.mem.Allocator, all: *std.ArrayList(W.AssetId), more: []const W.AssetId) error{OutOfMemory}!void {
    for (more) |id| {
        const has = for (all.items) |h| {
            if ((Same{}).eql(h, id)) break true;
        } else false;
        if (!has) try all.append(a, id);
    }
}

fn point(ids: []const W.AssetId, key: u64) error{OutOfMemory}!void {
    for (ids) |id| if (tells(id)) try by_id.put(gpa, id, key);
}

fn copyOf(ids: []const W.AssetId) error{OutOfMemory}![]const W.AssetId {
    const into = arena.?.allocator();
    const out = try into.alloc(W.AssetId, ids.len);
    for (ids, out) |id, *to| to.* = .{ .kind = id.kind, .scope = .from(try word(id.scope.slice())), .text = .from(try into.dupe(u8, id.text.slice())), .value = id.value };
    return out;
}

/// One copy of repeated text, like types and scopes.
fn word(text: []const u8) error{OutOfMemory}![]const u8 {
    if (text.len == 0) return "";
    const got = try words.getOrPut(gpa, text);
    if (!got.found_existing) got.key_ptr.* = try arena.?.allocator().dupe(u8, text);
    return got.key_ptr.*;
}

const Same = struct {
    pub fn hash(_: Same, id: W.AssetId) u64 {
        var h: u64 = 14695981039346656037;
        h ^= @as(u32, @bitCast(@backingInt(id.kind)));
        for (id.scope.slice()) |c| h = (h ^ fold(c)) *% prime;
        h = (h ^ 0xff) *% prime;
        for (id.text.slice()) |c| h = (h ^ fold(c)) *% prime;
        return (h ^ id.value) *% prime;
    }

    pub fn eql(_: Same, a: W.AssetId, b: W.AssetId) bool {
        return a.kind == b.kind and a.value == b.value and same(a.scope.slice(), b.scope.slice()) and same(a.text.slice(), b.text.slice());
    }
};

fn fold(c: u8) u8 {
    return if (c == '\\') '/' else std.ascii.toLower(c);
}

fn same(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (fold(x) != fold(y)) return false;
    return true;
}

const tests = struct {
    fn pathIn(scope: []const u8, text: []const u8) W.AssetId {
        return .{ .kind = .path, .scope = .from(scope), .text = .from(text), .value = 0 };
    }

    test "what shares an id is one, its oldest key kept, and a name others share tells nothing" {
        start(std.testing.allocator);
        defer stop();
        var held: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer held.deinit();
        const a = held.allocator();
        const number: W.AssetId = .{ .kind = .number, .scope = .from(object_scope), .text = .empty, .value = 7 };
        const named: W.AssetId = .{ .kind = .name, .scope = .from(object_scope), .text = .from("Hero"), .value = 0 };
        const object = try place(a, .object, &.{ number, named }, "Texture2D", "", 4, true);
        const asset = try place(a, .object, &.{pathIn("chars.bundle", "assets/hero.png")}, "", "", null, false);
        try std.testing.expect(object.key != asset.key);
        const other = try place(a, .object, &.{ .{ .kind = .number, .scope = .from(object_scope), .text = .empty, .value = 8 }, named }, "", "", null, true);
        try std.testing.expect(other.key != object.key);

        // The same path in another case and slash
        const loaded = try place(a, .object, &.{ number, named, pathIn("Chars.bundle", "Assets\\Hero.png") }, "Texture2D", "chars.bundle", null, true);
        try std.testing.expectEqual(object.key, loaded.key);
        try std.testing.expectEqualSlices(u64, &.{asset.key}, loaded.replaced);
        try std.testing.expectEqual(3, loaded.record.ids.len);
        try std.testing.expectEqual(4, loaded.record.size.?);
        try std.testing.expect(!loaded.lists);

        // Listed again without the path, it keeps it
        const again = try place(a, .object, &.{ number, named }, "Texture2D", "", 4, true);
        try std.testing.expectEqual(object.key, again.key);
        try std.testing.expectEqual(3, again.record.ids.len);
        try std.testing.expectEqual(0, again.replaced.len);
    }

    test "one only used, found listed, is listed" {
        start(std.testing.allocator);
        defer stop();
        var held: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer held.deinit();
        const a = held.allocator();
        const used = try place(a, .container, &.{pathIn("AssetBundle", "C:/Example/aa/ui.bundle")}, "AssetBundle", "", null, false);
        const listed = try place(a, .container, &.{pathIn("Addressables", "aa/ui.bundle")}, "AssetBundle", "", null, true);
        const both = try place(a, .container, &.{ pathIn("AssetBundle", "c:\\example\\aa\\ui.bundle"), pathIn("Addressables", "aa/ui.bundle") }, "", "", null, false);
        try std.testing.expectEqual(used.key, both.key);
        try std.testing.expectEqualSlices(u64, &.{listed.key}, both.replaced);
        try std.testing.expect(both.lists and both.record.listed);
    }
};

test {
    _ = tests;
}
