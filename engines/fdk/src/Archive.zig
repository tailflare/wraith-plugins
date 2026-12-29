//! What's in one of the games' archives: PH3's `.p3a`, or Falcom's `.pac`.

const std = @import("std");
const sdk = @import("wraith_sdk");

const Allocator = std.mem.Allocator;
const W = @import("wraith").Wraith;

const Archive = @This();

kind: Kind,

/// Its files, as it has them.
index: []const u8,

count: usize,

pub const Kind = enum { p3a, pac };

pub const Entry = struct {
    path: []const u8,

    /// Where it is in the archive, and how much of it.
    start: u64,
    packed_size: u64,

    /// Unpacked. A `.pac` doesn't say if a file's packed.
    size: u64,
};

pub const Error = error{
    OutOfMemory,

    /// Not one of these, or cut short.
    Unreadable,

    /// An unknown version.
    Unsupported,

    Failed,
};

const p3a_magic = "PH3ARCV\x00";
const p3a_header = 48;
const p3a_entry = 304;
const p3a_name = 256;
const pac_header = 16;
const pac_entry = 32;

/// `file` stays the caller's.
pub fn open(a: Allocator, file: W.ByteReader) Error!Archive {
    const length = file.size() orelse return error.Failed;
    var start: [p3a_header]u8 = undefined;
    const got: usize = @intCast(@min(length, start.len));
    try sdk.reading.into(file, 0, start[0..got]);
    if (got == start.len and std.mem.startsWith(u8, &start, p3a_magic)) {
        if (int(u32, &start, 12) != 1200 or int(u32, &start, 44) != p3a_entry) return error.Unsupported;
        const count = int(u64, &start, 16);
        if (count > (length - p3a_header) / p3a_entry) return error.Unreadable;
        return .{ .kind = .p3a, .count = @intCast(count), .index = try part(a, file, p3a_header, @intCast(count * p3a_entry)) };
    }
    if (got < pac_header or !std.mem.startsWith(u8, &start, "FPAC")) return error.Unreadable;
    const count: usize = int(u32, &start, 4);
    const size: usize = int(u32, &start, 8);
    if (size > length or size < pac_header or count > (size - pac_header) / pac_entry) return error.Unreadable;
    return .{ .kind = .pac, .count = count, .index = try part(a, file, 0, size) };
}

pub fn deinit(x: Archive, a: Allocator) void {
    a.free(x.index);
}

/// Null for one that isn't right.
pub fn at(x: Archive, i: usize) ?Entry {
    const entry: Entry = switch (x.kind) {
        .p3a => p3a: {
            const e = x.index[i * p3a_entry ..][0..p3a_entry];
            break :p3a .{ .path = textIn(e[0..p3a_name]), .packed_size = int(u64, e, p3a_name + 8), .size = int(u64, e, p3a_name + 16), .start = int(u64, e, p3a_name + 24) };
        },
        .pac => pac: {
            const e = x.index[pac_header + i * pac_entry ..][0..pac_entry];
            const name = int(u64, e, 8);
            if (name >= x.index.len) return null;
            const size = int(u64, e, 16);
            break :pac .{ .path = textIn(x.index[@intCast(name)..]), .packed_size = size, .size = size, .start = int(u64, e, 24) };
        },
    };
    return if (entry.path.len == 0) null else entry;
}

fn part(a: Allocator, file: W.ByteReader, start: u64, size: usize) Error![]const u8 {
    const bytes = try a.alloc(u8, size);
    errdefer a.free(bytes);
    try sdk.reading.into(file, start, bytes);
    return bytes;
}

fn textIn(bytes: []const u8) []const u8 {
    return bytes[0 .. std.mem.findScalar(u8, bytes, 0) orelse bytes.len];
}

fn int(comptime T: type, bytes: []const u8, from: usize) T {
    return std.mem.readInt(T, bytes[from..][0..@sizeOf(T)], .little);
}

const tests = struct {
    const testing = std.testing;

    fn opened(bytes: []const u8) Error!Archive {
        var of: sdk.reading.OfBytes = .{ .bytes = bytes };
        return open(testing.allocator, .from(&of));
    }

    test "a p3a's files" {
        const a = testing.allocator;
        var bytes: [p3a_header + 2 * p3a_entry]u8 = @splat(0);
        @memcpy(bytes[0..8], p3a_magic);
        std.mem.writeInt(u32, bytes[12..16], 1200, .little);
        std.mem.writeInt(u64, bytes[16..24], 2, .little);
        std.mem.writeInt(u32, bytes[44..48], p3a_entry, .little);
        const e = bytes[p3a_header..][0..p3a_entry];
        @memcpy(e[0..12], "table/a.json");
        for ([_]u64{ 3, 10, 40, 1000 }, 0..) |value, i| std.mem.writeInt(u64, e[p3a_name + i * 8 ..][0..8], value, .little);
        const x = try opened(&bytes);
        defer x.deinit(a);
        try testing.expectEqual(2, x.count);
        const first = x.at(0).?;
        try testing.expectEqualStrings("table/a.json", first.path);
        try testing.expectEqual([3]u64{ 10, 40, 1000 }, [3]u64{ first.packed_size, first.size, first.start });
        try testing.expectEqual(null, x.at(1));

        try testing.expectError(error.Unreadable, opened(bytes[0 .. bytes.len - 1]));
        std.mem.writeInt(u32, bytes[12..16], 1100, .little);
        try testing.expectError(error.Unsupported, opened(&bytes));
    }

    test "a pac's files" {
        const a = testing.allocator;
        const names = "table/a.tbl\x00";
        var bytes: [pac_header + 2 * pac_entry + names.len]u8 = @splat(0);
        @memcpy(bytes[0..4], "FPAC");
        std.mem.writeInt(u32, bytes[4..8], 2, .little);
        std.mem.writeInt(u32, bytes[8..12], bytes.len, .little);
        for ([_]u64{ 5, bytes.len - names.len, 40, 1000, 6, 0xffff, 1, 1 }, 0..) |value, i| std.mem.writeInt(u64, bytes[pac_header + i * 8 ..][0..8], value, .little);
        @memcpy(bytes[bytes.len - names.len ..], names);
        const x = try opened(&bytes);
        defer x.deinit(a);
        try testing.expectEqualStrings("table/a.tbl", x.at(0).?.path);
        try testing.expectEqual([2]u64{ 40, 1000 }, [2]u64{ x.at(0).?.size, x.at(0).?.start });
        // Its name is outside it
        try testing.expectEqual(null, x.at(1));

        try testing.expectError(error.Unreadable, opened("not one of them at all"));
    }
};

test {
    _ = tests;
}
