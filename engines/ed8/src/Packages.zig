//! The packages in an `assets.pka`, most of Cold Steel III, IV and Reverie's. The list of files they share, sorted by hash, is after them.

const std = @import("std");
const sdk = @import("wraith_sdk");

const wraith = @import("wraith");
const Package = @import("Package.zig");

const W = wraith.Wraith;

const Packages = @This();

stream: W.ByteStream,

/// How many are left.
left: u32,

/// `Unreadable` if it's not one of these, or cut short.
pub const Error = sdk.reading.Error;

const magic = 0x7FF7CF0D;
const name_size = 32;

/// Each of a package's files has a name and a hash of what's in it.
const entry_size = 96;

/// Reads `stream` from where it is, which stays the caller's.
pub fn open(stream: W.ByteStream) Error!Packages {
    var p: Packages = .{ .stream = stream, .left = 0 };
    if (try p.int() != magic) return error.Unreadable;
    p.left = try p.int();
    return p;
}

pub const Next = struct {
    /// Like `C_CHR000.pkg`.
    name: []const u8,

    place: Place,
};

/// Where one's list of files is.
pub const Place = struct { at: u64, count: u32 };

/// The next one, with its name in `into`. Null after the last.
pub fn next(p: *Packages, into: *[name_size]u8) Error!?Next {
    if (p.left == 0) return null;
    p.left -= 1;
    try p.fill(into);
    const count = try p.int();
    const at = p.stream.position();
    const end = at + @as(u64, count) * entry_size;
    if (p.stream.size()) |size| if (end > size) return error.Unreadable;
    p.stream.seek(end);
    return .{ .name = std.mem.sliceTo(into, 0), .place = .{ .at = at, .count = count } };
}

/// The list of files by hash, after the last package.
pub fn files(p: *Packages) Error!Place {
    std.debug.assert(p.left == 0);
    const count = try p.int();
    return .{ .at = p.stream.position(), .count = count };
}

fn int(p: *Packages) Error!u32 {
    var bytes: [4]u8 = undefined;
    try p.fill(&bytes);
    return std.mem.readInt(u32, &bytes, .little);
}

fn fill(p: *Packages, into: []u8) Error!void {
    const blob = p.stream.read(into.len) catch return error.Failed;
    defer sdk.reading.drop(blob);
    if (blob.bytes.slice().len != into.len) return error.Unreadable;
    @memcpy(into, blob.bytes.slice());
}

/// How to put a package together from what's in here, as a `.pkg` with the same.
pub const Plan = struct {
    entries: []Package.Entry,

    /// Where each is in the `.pka`.
    from: []u64,

    size: u64,

    /// All in `arena`. `list` is what `files` gave.
    pub fn make(arena: std.mem.Allocator, file: W.ByteReader, list: Place, place: Place) (Error || error{OutOfMemory})!Plan {
        const names = try arena.alloc([entry_size]u8, place.count);
        try sdk.reading.into(file, place.at, std.mem.sliceAsBytes(names));
        var plan: Plan = .{ .entries = try arena.alloc(Package.Entry, names.len), .from = try arena.alloc(u64, names.len), .size = Package.header_size + @as(u64, names.len) * Package.entry_size };
        for (names, plan.entries, plan.from) |*name, *e, *from| {
            const one = try find(file, list, name[hash_at..]);
            from.* = std.mem.readInt(u64, one[32..40], .little);
            const packed_size = std.mem.readInt(u32, one[40..44], .little);
            e.* = .{
                .name = std.mem.sliceTo(name[0..hash_at], 0),
                .packed_size = packed_size,
                .size = std.mem.readInt(u32, one[44..48], .little),
                .start = std.math.cast(u32, plan.size) orelse return error.Unreadable,
                .compression = @fromBackingInt(std.mem.readInt(u32, one[48..52], .little)),
            };
            plan.size += packed_size;
        }
        return plan;
    }

    /// `into` is `size` long.
    pub fn write(p: Plan, file: W.ByteReader, into: []u8) Error!void {
        std.mem.writeInt(u32, into[0..4], 0, .little);
        std.mem.writeInt(u32, into[4..8], @intCast(p.entries.len), .little);
        for (p.entries, p.from, 0..) |e, from, i| {
            Package.writeEntry(into[Package.header_size + i * Package.entry_size ..][0..Package.entry_size], e);
            try sdk.reading.into(file, from, into[e.start..][0..e.packed_size]);
        }
    }
};

const hash_at = 64;

/// A file in the list: its hash, where it is, its size there and unpacked, and its compression.
const file_size = 52;

fn find(file: W.ByteReader, list: Place, hash: *const [32]u8) Error![file_size]u8 {
    var low: u64 = 0;
    var high: u64 = list.count;
    while (low < high) {
        const middle = low + (high - low) / 2;
        var one: [file_size]u8 = undefined;
        try sdk.reading.into(file, list.at + middle * file_size, &one);
        switch (std.mem.order(u8, one[0..32], hash)) {
            .eq => return one,
            .lt => low = middle + 1,
            .gt => high = middle,
        }
    }
    return error.Unreadable;
}

const tests = struct {
    /// Reads `bytes` in order, for tests.
    const Stream = struct {
        of: sdk.reading.OfBytes,
        at: u64 = 0,

        pub fn drop(_: *Stream) void {}

        pub fn size(s: *Stream) ?u64 {
            return s.of.size();
        }

        pub fn position(s: *Stream) u64 {
            return s.at;
        }

        pub fn seek(s: *Stream, to: u64) void {
            s.at = to;
        }

        pub fn read(s: *Stream, count: u64) W.BytesError.Error!wraith.Skry.Blob {
            const blob = try s.of.read(s.at, count);
            s.at += blob.bytes.slice().len;
            return blob;
        }

        pub fn readAsync(s: *Stream, count: u64) @TypeOf(s.of.readAsync(0, count)) {
            return .none;
        }
    };

    test Packages {
        const testing = std.testing;
        var bytes: [8 + 2 * (name_size + 4) + 3 * entry_size]u8 = @splat(0);
        std.mem.writeInt(u32, bytes[0..4], magic, .little);
        std.mem.writeInt(u32, bytes[4..8], 2, .little);
        @memcpy(bytes[8..][0..5], "A.pkg");
        std.mem.writeInt(u32, bytes[8 + name_size ..][0..4], 3, .little);
        const second = 8 + name_size + 4 + 3 * entry_size;
        @memcpy(bytes[second..][0..5], "B.pkg");
        var name: [name_size]u8 = undefined;
        for ([_]usize{ bytes.len, second + 4 }) |len| {
            var stream: Stream = .{ .of = .{ .bytes = bytes[0..len] } };
            var x: Packages = try .open(.from(&stream));
            try testing.expectEqualStrings("A.pkg", (try x.next(&name)).?.name);
            if (len < bytes.len) {
                try testing.expectError(error.Unreadable, x.next(&name));
                continue;
            }
            try testing.expectEqualStrings("B.pkg", (try x.next(&name)).?.name);
            try testing.expectEqual(null, try x.next(&name));
        }
        var other: Stream = .{ .of = .{ .bytes = "something else" } };
        try testing.expectError(error.Unreadable, open(.from(&other)));
    }

    test Plan {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        // One package with two files, whose hashes are all 7s and all 3s
        var out: std.ArrayList(u8) = .empty;
        try out.appendNTimes(a, 0, 8 + name_size + 4 + 2 * entry_size + 4 + 2 * file_size);
        const b = out.items;
        std.mem.writeInt(u32, b[0..4], magic, .little);
        std.mem.writeInt(u32, b[4..8], 1, .little);
        @memcpy(b[8..][0..5], "A.pkg");
        std.mem.writeInt(u32, b[8 + name_size ..][0..4], 2, .little);
        const entries = 8 + name_size + 4;
        for ([_][]const u8{ "one", "two" }, [_]u8{ 7, 3 }, 0..) |name, hash, i| {
            @memcpy(b[entries + i * entry_size ..][0..3], name);
            @memset(b[entries + i * entry_size + hash_at ..][0..32], hash);
        }
        const list = entries + 2 * entry_size;
        std.mem.writeInt(u32, b[list..][0..4], 2, .little);
        for ([_]u8{ 3, 7 }, [_]u32{ 0, 3 }, 0..) |hash, start, i| {
            const one = b[list + 4 + i * file_size ..][0..file_size];
            @memset(one[0..32], hash);
            std.mem.writeInt(u64, one[32..40], b.len + start, .little);
            for ([_]u32{ 3, 9, 4 }, 0..) |x, n| std.mem.writeInt(u32, one[40 + n * 4 ..][0..4], x, .little);
        }
        try out.appendSlice(a, "TWOONE");
        var name: [name_size]u8 = undefined;
        var stream: Stream = .{ .of = .{ .bytes = out.items } };
        var x: Packages = try .open(.from(&stream));
        const place = (try x.next(&name)).?.place;
        try testing.expectEqual(null, try x.next(&name));
        const plan: Plan = try .make(a, .from(&stream.of), try x.files(), place);
        const into = try a.alloc(u8, @intCast(plan.size));
        try plan.write(.from(&stream.of), into);
        try testing.expectEqual(2, Package.countIn(into[0..Package.header_size]));
        for ([_][]const u8{ "one", "two" }, [_][]const u8{ "ONE", "TWO" }, 0..) |called, has, i| {
            const e = Package.entryAt(into[Package.header_size + i * Package.entry_size ..][0..Package.entry_size]);
            try testing.expectEqualStrings(called, e.name);
            try testing.expectEqual(.{ 9, Package.Compression.lz4 }, .{ e.size, e.compression });
            try testing.expectEqualStrings(has, into[e.start..][0..e.packed_size]);
        }
    }
};

test {
    _ = tests;
}
