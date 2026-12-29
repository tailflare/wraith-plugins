//! The files in a `.bra`, Tokyo Xanadu's archives. The list of them is at its end.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");

const W = wraith.Wraith;

const Bra = @This();

/// What's left of the list.
rest: []const u8,

/// How many files that is.
left: u32,

/// `Unreadable` if it's not one of these, or cut short.
pub const Error = sdk.reading.Error;

const header_size = 16;

/// Before its name.
const entry_size = 24;

/// Before each file's data.
const lead_size = 16;

/// Where one's data is, in deflate.
pub const Place = struct { at: u64, packed_size: u32, size: u32 };

pub const Next = struct {
    /// Like `C_PLY000.pkg` or `dlc\asset\D3D11\C_PLY000_C01.pkg`.
    name: []const u8,

    place: Place,
};

/// Its list is in `arena`, and names point into that.
pub fn open(arena: std.mem.Allocator, file: W.ByteReader) (Error || error{OutOfMemory})!Bra {
    var header: [header_size]u8 = undefined;
    try sdk.reading.into(file, 0, &header);
    if (!std.mem.eql(u8, header[0..4], "PDA\x00") or intAt(&header, 4) != 2) return error.Unreadable;
    const at = intAt(&header, 8);
    const size = file.size() orelse return error.Unreadable;
    if (at > size) return error.Unreadable;
    const list = try arena.alloc(u8, std.math.cast(usize, size - at) orelse return error.OutOfMemory);
    try sdk.reading.into(file, at, list);
    return .{ .rest = list, .left = intAt(&header, 12) };
}

/// Null after the last.
pub fn next(b: *Bra) Error!?Next {
    if (b.left == 0) return null;
    if (b.rest.len < entry_size) return error.Unreadable;
    const name_size = std.mem.readInt(u16, b.rest[16..18], .little);
    if (b.rest.len - entry_size < name_size) return error.Unreadable;
    const packed_size = intAt(b.rest, 8);
    // Some are empty
    const lead = @min(packed_size, lead_size);
    defer b.rest = b.rest[entry_size + name_size ..];
    b.left -= 1;
    return .{
        .name = std.mem.sliceTo(b.rest[entry_size..][0..name_size], 0),
        .place = .{ .at = @as(u64, intAt(b.rest, 20)) + lead, .packed_size = packed_size - lead, .size = intAt(b.rest, 12) },
    };
}

fn intAt(bytes: []const u8, at: usize) u32 {
    return std.mem.readInt(u32, bytes[at..][0..4], .little);
}

const tests = struct {
    test Bra {
        const testing = std.testing;
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const names = [_][]const u8{ "A.pkg", "dlc\\B.pkg\x00" };
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "PDA\x00");
        for ([_]u32{ 2, 50, names.len }) |x| try out.appendSlice(a, std.mem.asBytes(&x));
        try out.appendNTimes(a, 0, 34);
        // The time, a hash, its size there and unpacked, its name's and flags, and where it is
        for (names, [_]u32{ 16, 33 }) |name, start| {
            for ([_]u32{ 1, 2, 17, 9, @as(u32, @intCast(name.len)) | 0x20_0000, start }) |x| try out.appendSlice(a, std.mem.asBytes(&x));
            try out.appendSlice(a, name);
        }
        var bytes: sdk.reading.OfBytes = .{ .bytes = out.items };
        var x: Bra = try .open(a, .from(&bytes));
        for ([_][]const u8{ "A.pkg", "dlc\\B.pkg" }, [_]u64{ 32, 49 }) |name, at| {
            const one = (try x.next()).?;
            try testing.expectEqualStrings(name, one.name);
            try testing.expectEqual(Place{ .at = at, .packed_size = 1, .size = 9 }, one.place);
        }
        try testing.expectEqual(null, try x.next());
        // Cut short, and something else
        bytes.bytes = out.items[0 .. out.items.len - 3];
        var short: Bra = try .open(a, .from(&bytes));
        _ = try short.next();
        try testing.expectError(error.Unreadable, short.next());
        bytes.bytes = "something else, longer";
        try testing.expectError(error.Unreadable, open(a, .from(&bytes)));
    }
};

test {
    _ = tests;
}
