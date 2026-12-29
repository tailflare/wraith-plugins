//! What's in a `.pkg`, from its bytes, and the compression of the older games' files.

const std = @import("std");

pub const header_size = 8;
pub const entry_size = 80;
const name_size = 64;

pub const Compression = enum(u32) {
    none = 0,

    /// Cold Steel I and II's.
    lzss = 1,

    lz4 = 4,
    _,
};

pub const Entry = struct {
    name: []const u8,

    /// Decompressed.
    size: u32,

    /// In the package, from `start`.
    packed_size: u32,
    start: u32,
    compression: Compression,
};

/// How many files are in it, from its first bytes.
pub fn countIn(header: *const [header_size]u8) u32 {
    return std.mem.readInt(u32, header[4..8], .little);
}

/// `name` points into `bytes`.
pub fn entryAt(bytes: *const [entry_size]u8) Entry {
    return .{
        .name = std.mem.sliceTo(bytes[0..name_size], 0),
        .size = std.mem.readInt(u32, bytes[64..68], .little),
        .packed_size = std.mem.readInt(u32, bytes[68..72], .little),
        .start = std.mem.readInt(u32, bytes[72..76], .little),
        .compression = @fromBackingInt(std.mem.readInt(u32, bytes[76..80], .little)),
    };
}

pub fn writeEntry(into: *[entry_size]u8, e: Entry) void {
    @memset(into, 0);
    @memcpy(into[0..e.name.len], e.name);
    for ([_]u32{ e.size, e.packed_size, e.start, @backingInt(e.compression) }, 0..) |x, i| std.mem.writeInt(u32, into[name_size + i * 4 ..][0..4], x, .little);
}

/// Fills `into` with what `from` has. A marker byte comes before each copy of earlier bytes.
pub fn unpackLzss(from: []const u8, into: []u8) error{Unreadable}!void {
    const header = 12;
    if (from.len < header or std.mem.readInt(u32, from[0..4], .little) != into.len) return error.Unreadable;
    const marker = from[8];
    var at: usize = header;
    var n: usize = 0;
    while (n < into.len) {
        if (at >= from.len) return error.Unreadable;
        const one = from[at];
        at += 1;
        if (one == marker) {
            if (at >= from.len) return error.Unreadable;
            const back = from[at];
            at += 1;
            if (back != marker) {
                if (at >= from.len) return error.Unreadable;
                const len = from[at];
                at += 1;
                // The marker itself can't be a distance
                const distance: usize = if (back > marker) back - 1 else back;
                if (distance == 0 or distance > n or len > into.len - n) return error.Unreadable;
                for (0..len) |i| into[n + i] = into[n + i - distance];
                n += len;
                continue;
            }
        }
        into[n] = one;
        n += 1;
    }
}

const tests = struct {
    const testing = std.testing;

    test unpackLzss {
        // "ab", then 5 from 2 back, then the marker itself
        const from = "\x08\x00\x00\x00\x15\x00\x00\x00\x01\x00\x00\x00" ++ "ab" ++ "\x01\x03\x05" ++ "\x01\x01";
        var into: [8]u8 = undefined;
        try unpackLzss(from, &into);
        try testing.expectEqualStrings("abababa\x01", &into);
        try testing.expectError(error.Unreadable, unpackLzss(from[0 .. from.len - 1], &into));
        // Further back than there is
        try testing.expectError(error.Unreadable, unpackLzss("\x08\x00\x00\x00\x15\x00\x00\x00\x01\x00\x00\x00" ++ "a\x01\x09\x05", &into));
        var small: [4]u8 = undefined;
        try testing.expectError(error.Unreadable, unpackLzss(from, &small));
    }

    test entryAt {
        var bytes: [entry_size]u8 = undefined;
        writeEntry(&bytes, .{ .name = "a.dds.phyre", .size = 5, .packed_size = 4, .start = 88, .compression = .lz4 });
        const e = entryAt(&bytes);
        try testing.expectEqualStrings("a.dds.phyre", e.name);
        try testing.expectEqual(.{ 5, 4, 88, Compression.lz4 }, .{ e.size, e.packed_size, e.start, e.compression });
    }
};

test {
    _ = tests;
}
