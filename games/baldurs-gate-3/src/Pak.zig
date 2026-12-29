//! Reads `LSPK` paks. Big ones are split into parts, like `Textures_1.pak`.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Allocator = std.mem.Allocator;

const Pak = @This();

pub const Error = error{
    OutOfMemory,

    /// It isn't a pak, or it ends early.
    Unreadable,

    /// An unsupported version or compression.
    Unsupported,

    Failed,
};

/// Its file list, each `item_size` bytes.
list: []const u8,

/// All of it is packed as one, so no file can be read alone.
is_solid: bool,

const version = 18;
const header_size = 40;
const item_size = 272;
const path_size = 256;

/// More than any has.
const most_items = 1 << 24;

/// Where a file is, and how it's packed there.
pub const Place = struct {
    start: u64,
    packed_size: u32,

    /// As read.
    size: u32,

    part: u8,
    packing: Packing,
};

pub const Packing = enum(u4) { none, zlib, lz4, zstd, _ };

/// `file` stays the caller's.
pub fn open(a: Allocator, compression: W.Compression, file: W.ByteReader) Error!Pak {
    var h: [header_size]u8 = undefined;
    try sdk.reading.into(file, 0, &h);
    if (!std.mem.startsWith(u8, &h, "LSPK")) return error.Unreadable;
    if (int(u32, &h, 4) != version) return error.Unsupported;
    const at = int(u64, &h, 8);
    var sizes: [8]u8 = undefined;
    try sdk.reading.into(file, at, &sizes);
    const count = int(u32, &sizes, 0);
    const packed_size = int(u32, &sizes, 4);
    if (count > most_items or packed_size > int(u32, &h, 16)) return error.Unreadable;
    const block = try a.alloc(u8, packed_size);
    defer a.free(block);
    try sdk.reading.into(file, at + sizes.len, block);
    const list = try a.alloc(u8, @as(usize, count) * item_size);
    errdefer a.free(list);
    if (try decompressed(compression, .lz4, block, list) != list.len) return error.Unreadable;
    return .{ .list = list, .is_solid = h[20] & 4 != 0 };
}

pub fn deinit(p: *Pak, a: Allocator) void {
    a.free(p.list);
}

pub fn len(p: *const Pak) usize {
    return p.list.len / item_size;
}

/// In `list`.
pub fn pathAt(p: *const Pak, i: usize) []const u8 {
    const text = p.list[i * item_size ..][0..path_size];
    return text[0 .. std.mem.indexOfScalar(u8, text, 0) orelse path_size];
}

/// Null for one that a patch took out.
pub fn placeAt(p: *const Pak, i: usize) ?Place {
    const item = p.list[i * item_size ..][path_size..];
    const start = int(u32, item, 0) | (@as(u64, int(u16, item, 4)) << 32);
    if (start == 0xbeefdeadbeef) return null;
    const packing: Packing = @fromBackingInt(@as(u4, @truncate(item[7])));
    const packed_size = int(u32, item, 8);
    return .{ .start = start, .packed_size = packed_size, .size = if (packing == .none) packed_size else int(u32, item, 12), .part = item[6], .packing = packing };
}

/// Reads the file at `place` into `into`, which is its size, from the part it's in.
pub fn read(compression: W.Compression, file: W.ByteReader, place: Place, into: []u8) Error!void {
    switch (place.packing) {
        .none => try sdk.reading.into(file, place.start, into),
        .lz4, .zlib, .zstd => {
            const format: W.CompressionFormat = switch (place.packing) {
                .lz4 => .lz4,
                .zlib => .zlib,
                else => .zstd,
            };
            const block = file.read(place.start, place.packed_size) catch return error.Failed;
            defer sdk.reading.drop(block);
            if (try decompressed(compression, format, block.bytes.slice(), into) != into.len) return error.Unreadable;
        },
        else => return error.Unsupported,
    }
}

fn decompressed(compression: W.Compression, format: W.CompressionFormat, data: []const u8, into: []u8) Error!usize {
    return @intCast(compression.decompress(format, data, into) catch |err| return switch (err) {
        error.Corrupt => error.Unreadable,
        error.Unsupported => error.Unsupported,
        else => error.Failed,
    });
}

/// The caller's.
pub fn partOf(a: Allocator, path: []const u8, part: u8) error{OutOfMemory}![]const u8 {
    if (part == 0) return a.dupe(u8, path);
    const ending = std.fs.path.extension(path);
    return std.fmt.allocPrint(a, "{s}_{d}{s}", .{ path[0 .. path.len - ending.len], part, ending });
}

fn int(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

const tests = struct {
    const Skry = wraith.Skry;

    const testing = std.testing;

    /// LZ4 that packs nothing, and no other format.
    const Plain = struct {
        pub fn decompress(_: *Plain, format: W.CompressionFormat, data: []const u8, into: []u8) W.BytesError.Error!u64 {
            if (format != .lz4) return error.Unsupported;
            const n = @min(data.len, into.len);
            @memcpy(into[0..n], data[0..n]);
            return n;
        }

        pub fn decompressAll(_: *Plain, _: W.CompressionFormat, _: []const u8) W.BytesError.Error!Skry.Blob {
            return error.Failed;
        }

        pub fn sizeOf(_: *Plain, _: W.CompressionFormat, _: []const u8) ?u64 {
            return null;
        }

        pub fn compress(_: *Plain, _: W.CompressionFormat, _: []const u8, _: W.CompressionLevel) W.BytesError.Error!Skry.Blob {
            return error.Failed;
        }

        pub fn reader(_: *Plain, _: W.CompressionFormat, _: W.ByteReader) W.BytesError.Error!W.ByteReader {
            return error.Failed;
        }

        pub fn writer(_: *Plain, _: W.CompressionFormat, _: W.ByteWriter, _: W.CompressionLevel) W.BytesError.Error!W.ByteWriter {
            return error.Failed;
        }

        pub fn openZip(_: *Plain, _: W.ByteReader) W.BytesError.Error!W.Zip {
            return error.Failed;
        }

        pub fn openZipAsync(_: *Plain, _: W.ByteReader) Skry.Promise(@import("wraith").skry.Result(W.BytesError, W.Zip)) {
            return .none;
        }

        pub fn makeZip(_: *Plain, _: W.ByteWriter) W.BytesError.Error!W.ZipWriter {
            return error.Failed;
        }
    };

    test "what's in one, and in its parts" {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var plain: Plain = .{};
        const c: W.Compression = .from(&plain);
        const whole = "abcabcabcabcabcabcabcabxy";
        const block = whole.*;
        var items: [4][item_size]u8 = @splat(@splat(0));
        const starts = [_]u64{ header_size, 3, 0xbeefdeadbeef, header_size };
        for (&items, [_][]const u8{ "Public/a.lsf", "Public/b.lsf", "Public/gone.lsf", "Public/c.lsf" }, starts, [_]u8{ 0, 1, 0, 0 }, [_]u8{ 0x42, 0, 0, 0x43 }, [_]u32{ block.len, 4, 0, block.len }, [_]u32{ whole.len, 0, 0, whole.len }) |*item, path, start, part, packing, packed_size, size| {
            @memcpy(item[0..path.len], path);
            std.mem.writeInt(u48, item[256..262], @intCast(start), .little);
            item[262] = part;
            item[263] = packing;
            std.mem.writeInt(u32, item[264..268], packed_size, .little);
            std.mem.writeInt(u32, item[268..272], size, .little);
        }
        const list: []const u8 = @ptrCast(&items);
        var header: [header_size]u8 = @splat(0);
        @memcpy(header[0..4], "LSPK");
        std.mem.writeInt(u32, header[4..8], version, .little);
        std.mem.writeInt(u64, header[8..16], header_size + block.len, .little);
        std.mem.writeInt(u32, header[16..20], @intCast(list.len + 8), .little);
        var sizes: [8]u8 = undefined;
        std.mem.writeInt(u32, sizes[0..4], items.len, .little);
        std.mem.writeInt(u32, sizes[4..8], @intCast(list.len), .little);
        var first: sdk.reading.OfBytes = .{ .bytes = try std.mem.concat(a, u8, &.{ &header, &block, &sizes, list }) };
        var second: sdk.reading.OfBytes = .{ .bytes = "---part" };

        const p: Pak = try .open(a, c, .from(&first));
        try testing.expectEqual(4, p.len());
        try testing.expect(!p.is_solid);
        try testing.expectEqualStrings("Public/b.lsf", p.pathAt(1));
        try testing.expectEqual(null, p.placeAt(2));
        var into: [whole.len]u8 = undefined;
        try read(c, .from(&first), p.placeAt(0).?, &into);
        try testing.expectEqualStrings(whole, &into);
        try read(c, .from(&second), p.placeAt(1).?, into[0..4]);
        try testing.expectEqualStrings("part", into[0..4]);
        try testing.expectError(error.Unsupported, read(c, .from(&first), p.placeAt(3).?, &into));

        first.bytes = header[0..20];
        try testing.expectError(error.Unreadable, open(a, c, .from(&first)));
    }
};

test {
    _ = tests;
}
