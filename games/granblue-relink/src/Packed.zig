//! Where a packed file's bytes are in the game's `data` files, from its archive's index, a FlatBuffer.

const Packed = @This();

/// The number of its `data` file.
file: u16,

/// Its chunk, which is all that can be unpacked of it.
chunk: u64,

packed_size: u32,
chunk_size: u32,

/// Where it starts in its unpacked chunk.
start: u32,

size: u32,

/// File `i` of `index`. Null for an empty one, which is nowhere, or one there isn't.
pub fn at(index: usize, i: u32) ?Packed {
    const files = vector(index, 4) orelse return null;
    if (i >= at32(files)) return null;
    const f = files + 4 + @as(usize, i) * 12;
    const n = at32(f);
    const chunks = vector(index, 5) orelse return null;
    if (n >= at32(chunks)) return null;
    const c = chunks + 4 + @as(usize, n) * 24;
    return .{ .file = @as(*align(1) const u16, @ptrFromInt(c + 0x16)).*, .chunk = at64(c), .packed_size = at32(c + 8), .chunk_size = at32(c + 12), .start = at32(f + 8), .size = at32(f + 4) };
}

/// Its chunk isn't compressed, so any part of it can be read alone.
pub fn isStored(p: Packed) bool {
    return p.packed_size == p.chunk_size;
}

/// Where a field of its root is, a vector with its length first.
pub fn vector(buffer: usize, field: usize) ?usize {
    const root = buffer + at32(buffer);
    const table = root -% @as(usize, @bitCast(@as(isize, @as(i32, @bitCast(at32(root))))));
    const entry = 4 + 2 * field;
    if (entry + 2 > @as(*align(1) const u16, @ptrFromInt(table)).*) return null;
    const offset = @as(*align(1) const u16, @ptrFromInt(table + entry)).*;
    if (offset == 0) return null;
    return root + offset + at32(root + offset);
}

pub fn at64(address: usize) u64 {
    return @as(*align(1) const u64, @ptrFromInt(address)).*;
}

pub fn at32(address: usize) u32 {
    return @as(*align(1) const u32, @ptrFromInt(address)).*;
}

const tests = struct {
    const std = @import("std");

    const testing = std.testing;

    test "where one is, from the index" {
        var buffer: [256]u8 = @splat(0);
        const put = struct {
            fn put(b: []u8, to: usize, value: anytype) void {
                std.mem.writeInt(@TypeOf(value), b[to..][0..@sizeOf(@TypeOf(value))], value, .little);
            }
        }.put;
        // The root's at 32 and its table of fields at 8, with the files at 64 and chunks at 128
        put(&buffer, 0, @as(u32, 32));
        put(&buffer, 8, @as(u16, 16));
        put(&buffer, 8 + 12, @as(u16, 4));
        put(&buffer, 8 + 14, @as(u16, 8));
        put(&buffer, 32, @as(i32, 24));
        put(&buffer, 36, @as(u32, 64 - 36));
        put(&buffer, 40, @as(u32, 128 - 40));
        put(&buffer, 64, @as(u32, 2));
        for ([_]u32{ 1, 9, 16 }, 0..) |value, i| put(&buffer, 68 + i * 4, value);
        put(&buffer, 68 + 12, @as(u32, 0x80000000));
        put(&buffer, 128, @as(u32, 2));
        const chunk = 128 + 4 + 24;
        put(&buffer, chunk, @as(u64, 0x100000000));
        put(&buffer, chunk + 8, @as(u32, 20));
        put(&buffer, chunk + 12, @as(u32, 40));
        put(&buffer, chunk + 0x16, @as(u16, 11));
        const is: Packed = .{ .file = 11, .chunk = 0x100000000, .packed_size = 20, .chunk_size = 40, .start = 16, .size = 9 };
        try testing.expectEqual(is, at(@intFromPtr(&buffer), 0));
        try testing.expect(!is.isStored());
        for (1..3) |i| try testing.expectEqual(null, at(@intFromPtr(&buffer), @intCast(i)));
    }
};

test {
    _ = tests;
}
