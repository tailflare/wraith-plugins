//! FName text, from a pool (4.23 on) or chunks, found by `None`.

const std = @import("std");

const Mem = @import("Mem.zig");

const P = Mem.ptr_size;

pub const Names = struct {
    mem: *const Mem,
    kind: Kind,

    /// The pool's `Blocks`, or the array's `Chunks`.
    table: usize,

    /// For the array, where an entry's text starts.
    text_at: usize = 2 * P,

    /// The pool's index step and entry header layout.
    pool: Pool = .stock,

    pub const Kind = enum { pool, array };

    /// A pool's entry layout: stock, padded, or hashed in 4 byte steps.
    pub const Pool = struct {
        step: usize,
        header_at: usize,

        /// Where ByteProperty's header is in the first block, after None
        byte_property: []const usize,

        pub const stock: Pool = .{ .step = 2, .header_at = 0, .byte_property = &.{ 6, 8 } };
        pub const hashed: Pool = .{ .step = 4, .header_at = 4, .byte_property = &.{16} };
        const all = [_]Pool{ stock, hashed };
    };

    /// Pool blocks hold 64K entries of 2 byte steps, array chunks 16K entries.
    const pool_block_bits = 16;

    const array_chunk = 16384;
    const max_len = 1024;

    /// The longest a name's text can be, with its number, in UTF-8.
    pub const text_most = max_len * 3 + "_4294967295".len;

    /// The pool or array in `words`, the game's data.
    pub fn find(mem: *const Mem, words: []const usize) ?Names {
        for (words, 0..) |v, i| {
            if (v % 2 != 0 or !mem.readable(v, 16)) continue;
            const at = @intFromPtr(&words[i]);
            if (i >= 8 / P) if (poolAt(mem, words, i)) |pool| return .{ .mem = mem, .kind = .pool, .table = at, .pool = pool };
            if (v % P != 0) continue;
            // The array's in the data in some games, a pointer to it in others
            if (arrayText(mem, v)) |t| return .{ .mem = mem, .kind = .array, .table = at, .text_at = t };
            if (mem.ptr(v)) |chunk0| if (arrayText(mem, chunk0)) |t| return .{ .mem = mem, .kind = .array, .table = v, .text_at = t };
        }
        return null;
    }

    /// `words[i]` as `Blocks[0]`, and how its entries are laid out.
    fn poolAt(mem: *const Mem, words: []const usize, i: usize) ?Pool {
        const block0 = words[i];
        const pool = pools: for (Pool.all) |p| {
            if (!entryIs(mem, block0 + p.header_at, "None")) continue;
            for (p.byte_property) |b| if (entryIs(mem, block0 + b, "ByteProperty")) break :pools p;
        } else return null;
        // Before Blocks, after a pointer-sized lock, how many there are beyond the first
        const current = @as(*const u32, @ptrFromInt(@intFromPtr(&words[i]) - 8)).*;
        if (current >= 8192) return null;
        for (1..@min(current, 4) + 1) |b| {
            if (i + b >= words.len or !mem.readable(words[i + b], 8)) return null;
        }
        return pool;
    }

    fn entryIs(mem: *const Mem, entry: usize, want: []const u8) bool {
        var buf: [16]u8 = undefined;
        const n = 2 + want.len;
        if (!mem.bytes(entry, buf[0..n])) return false;
        const header = std.mem.readInt(u16, buf[0..2], .little);
        return header & 1 == 0 and header >> 6 == want.len and std.mem.eql(u8, buf[2..n], want);
    }

    /// Where the text sits in the array's entries, if `chunk0` is its first chunk.
    fn arrayText(mem: *const Mem, chunk0: usize) ?usize {
        var first: [2]usize = undefined;
        if (!mem.bytes(chunk0, std.mem.asBytes(&first))) return null;
        const none = first[0];
        const byte = first[1];
        if (none % P != 0 or byte % P != 0 or !mem.readable(none, 0x18) or !mem.readable(byte, 0x18)) return null;
        // After the index and hash link, either way round
        const at = if (P == 8) [_]usize{ 0x10, 0xC } else [_]usize{0x8};
        for (at) |t| {
            if (cstrIs(mem, none + t, "None") and cstrIs(mem, byte + t, "ByteProperty")) return t;
        }
        return null;
    }

    fn cstrIs(mem: *const Mem, at: usize, want: []const u8) bool {
        var buf: [16]u8 = undefined;
        const n = want.len + 1;
        return mem.bytes(at, buf[0..n]) and std.mem.eql(u8, buf[0..want.len], want) and buf[want.len] == 0;
    }

    /// The text for an FName's comparison index, in `buf`.
    pub fn text(self: *const Names, index: u32, buf: []u8) ?[]const u8 {
        return switch (self.kind) {
            .pool => self.poolText(index, buf),
            .array => self.arrayEntryText(index, buf),
        };
    }

    /// `text`, plainly, for a live object's name. Game thread only.
    pub fn textPlain(self: *const Names, index: u32, buf: []u8) ?[]const u8 {
        return switch (self.kind) {
            .pool => {
                const block = plainPtr(self.table + (index >> pool_block_bits) * P);
                if (block == 0) return null;
                const entry = block + (index & 0xFFFF) * self.pool.step + self.pool.header_at;
                const header = @as(*align(1) const u16, @ptrFromInt(entry)).*;
                const len: usize = header >> 6;
                const at: [*]const u8 = @ptrFromInt(entry + 2);
                if (header & 1 == 0) {
                    if (len > buf.len) return null;
                    @memcpy(buf[0..len], at[0..len]);
                    return buf[0..len];
                }
                var wide: [max_len]u16 = undefined;
                if (len > wide.len) return null;
                @memcpy(std.mem.sliceAsBytes(wide[0..len]), at[0 .. len * 2]);
                return utf8(wide[0..len], buf);
            },
            .array => {
                const chunk = plainPtr(self.table + (index / array_chunk) * P);
                if (chunk == 0) return null;
                const entry = plainPtr(chunk + (index % array_chunk) * P);
                if (entry == 0) return null;
                const flags = @as(*align(1) const i32, @ptrFromInt(entry)).*;
                const at = entry + self.text_at;
                if (flags & 1 == 0) {
                    const narrow: [*]const u8 = @ptrFromInt(at);
                    var n: usize = 0;
                    while (n < buf.len and narrow[n] != 0) : (n += 1) buf[n] = narrow[n];
                    return buf[0..n];
                }
                const wide: [*]align(1) const u16 = @ptrFromInt(at);
                var copy: [max_len]u16 = undefined;
                var n: usize = 0;
                while (n < copy.len and wide[n] != 0) : (n += 1) copy[n] = wide[n];
                return utf8(copy[0..n], buf);
            },
        };
    }

    fn plainPtr(at: usize) usize {
        return @as(*align(1) const usize, @ptrFromInt(at)).*;
    }

    fn poolText(self: *const Names, index: u32, buf: []u8) ?[]const u8 {
        const block = self.mem.ptr(self.table + (index >> pool_block_bits) * P) orelse return null;
        const entry = block + (index & 0xFFFF) * self.pool.step + self.pool.header_at;
        const header = self.mem.read(u16, entry) orelse return null;
        const len: usize = header >> 6;
        if (header & 1 == 0) {
            if (len > buf.len or !self.mem.bytes(entry + 2, buf[0..len])) return null;
            return buf[0..len];
        }
        var wide: [max_len]u16 = undefined;
        if (len > wide.len or !self.mem.bytes(entry + 2, std.mem.sliceAsBytes(wide[0..len]))) return null;
        return utf8(wide[0..len], buf);
    }

    fn arrayEntryText(self: *const Names, index: u32, buf: []u8) ?[]const u8 {
        const chunk = self.mem.ptr(self.table + (index / array_chunk) * P) orelse return null;
        const entry = self.mem.ptr(chunk + (index % array_chunk) * P) orelse return null;
        const flags = self.mem.read(i32, entry) orelse return null;
        const at = entry + self.text_at;
        if (flags & 1 == 0) {
            var n: usize = 0;
            while (n < buf.len) : (n += 1) {
                const c = self.mem.read(u8, at + n) orelse return null;
                if (c == 0) break;
                buf[n] = c;
            }
            return buf[0..n];
        }
        var wide: [max_len]u16 = undefined;
        var n: usize = 0;
        while (n < wide.len) : (n += 1) {
            const c = self.mem.read(u16, at + n * 2) orelse return null;
            if (c == 0) break;
            wide[n] = c;
        }
        return utf8(wide[0..n], buf);
    }

    fn utf8(wide: []const u16, buf: []u8) ?[]const u8 {
        var n: usize = 0;
        var it = std.unicode.Utf16LeIterator.init(wide);
        while (it.nextCodepoint() catch null) |c| {
            const len = std.unicode.utf8CodepointSequenceLength(c) catch return null;
            if (n + len > buf.len) return null;
            n += std.unicode.utf8Encode(c, buf[n..]) catch return null;
        }
        return buf[0..n];
    }
};

/// An object's or field's name. `number` above 0 adds `_` and number - 1.
pub const FName = extern struct {
    index: u32,
    number: u32,
};

const tests = struct {
    const Layout = enum { stock, terminated, hashed };

    /// A pool's first block with None, ByteProperty and a wide name, in each layout.
    fn poolBlock(buf: []align(8) u8, layout: Layout) void {
        @memset(buf, 0);
        const before: usize = if (layout == .hashed) 4 else 0;
        const end: usize = if (layout == .stock) 0 else 1;
        const step: usize = if (layout == .hashed) 4 else 2;
        var at: usize = 0;
        for ([_][]const u8{ "None", "ByteProperty", "Kai" }) |s| {
            std.mem.writeInt(u16, buf[at + before ..][0..2], @intCast(s.len << 6), .little);
            @memcpy(buf[at + before + 2 ..][0..s.len], s);
            at += std.mem.alignForward(usize, before + 2 + s.len + end, step);
        }
        // "Füße", wide
        const wide = [_]u16{ 'F', 0xFC, 0xDF, 'e' };
        std.mem.writeInt(u16, buf[at + before ..][0..2], @intCast((wide.len << 6) | 1), .little);
        @memcpy(buf[at + before + 2 ..][0..8], std.mem.sliceAsBytes(&wide));
    }

    test "the pool" {
        var mem = try Mem.init(std.testing.allocator, Mem.local);
        defer mem.deinit();
        var block: [64]u8 align(8) = undefined;
        poolBlock(&block, .stock);
        // Some data, then the pool: lock, current block and cursor, the blocks
        var data = [_]usize{ 7, 0x1234, 0, 0, @intFromPtr(&block), 0, 0 };
        try mem.refresh();

        const names = Names.find(&mem, &data).?;
        try std.testing.expectEqual(.pool, names.kind);
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("None", names.text(0, &buf).?);
        try std.testing.expectEqualStrings("None", names.textPlain(0, &buf).?);
        try std.testing.expectEqualStrings("ByteProperty", names.text(3, &buf).?);
        try std.testing.expectEqualStrings("ByteProperty", names.textPlain(3, &buf).?);
        try std.testing.expectEqualStrings("Kai", names.text(10, &buf).?);
        try std.testing.expectEqualStrings("Kai", names.textPlain(10, &buf).?);
        try std.testing.expectEqualStrings("Füße", names.text(13, &buf).?);
        try std.testing.expectEqualStrings("Füße", names.textPlain(13, &buf).?);
    }

    test "a pool whose names end in a 0, like FF7 Remake's" {
        var mem = try Mem.init(std.testing.allocator, Mem.local);
        defer mem.deinit();
        var block: [64]u8 align(8) = undefined;
        poolBlock(&block, .terminated);
        var data = [_]usize{ 7, 0x1234, 0, 0, @intFromPtr(&block), 0, 0 };
        try mem.refresh();

        const names = Names.find(&mem, &data).?;
        try std.testing.expectEqual(.pool, names.kind);
        var buf: [64]u8 = undefined;
        // Indexes are 2 byte steps, so ByteProperty's 4 and Kai's 12
        try std.testing.expectEqualStrings("ByteProperty", names.text(4, &buf).?);
        try std.testing.expectEqualStrings("ByteProperty", names.textPlain(4, &buf).?);
        try std.testing.expectEqualStrings("Kai", names.text(12, &buf).?);
        try std.testing.expectEqualStrings("Kai", names.textPlain(12, &buf).?);
    }

    test "a pool with a hash before each name, like FF7 Rebirth's" {
        var mem = try Mem.init(std.testing.allocator, Mem.local);
        defer mem.deinit();
        var block: [96]u8 align(8) = undefined;
        poolBlock(&block, .hashed);
        var data = [_]usize{ 7, 0x1234, 0, 0, @intFromPtr(&block), 0, 0 };
        try mem.refresh();

        const names = Names.find(&mem, &data).?;
        try std.testing.expectEqual(.pool, names.kind);
        var buf: [64]u8 = undefined;
        // 4 byte steps: ByteProperty's at 12, Kai's at 32, Füße at 44
        try std.testing.expectEqualStrings("None", names.text(0, &buf).?);
        try std.testing.expectEqualStrings("None", names.textPlain(0, &buf).?);
        try std.testing.expectEqualStrings("ByteProperty", names.text(3, &buf).?);
        try std.testing.expectEqualStrings("ByteProperty", names.textPlain(3, &buf).?);
        try std.testing.expectEqualStrings("Kai", names.text(8, &buf).?);
        try std.testing.expectEqualStrings("Kai", names.textPlain(8, &buf).?);
        try std.testing.expectEqualStrings("Füße", names.text(11, &buf).?);
        try std.testing.expectEqualStrings("Füße", names.textPlain(11, &buf).?);
    }

    const Entry = extern struct {
        index: i32,
        next: usize = 0,
        text: [16]u8,
    };

    fn entry(s: []const u8) Entry {
        var e: Entry = .{ .index = 0, .text = @splat(0) };
        @memcpy(e.text[0..s.len], s);
        return e;
    }

    test "the old array, through a pointer" {
        var mem = try Mem.init(std.testing.allocator, Mem.local);
        defer mem.deinit();
        var none = entry("None");
        var byte = entry("ByteProperty");
        var kai = entry("Kai");
        var chunk = [_]usize{ @intFromPtr(&none), @intFromPtr(&byte), @intFromPtr(&kai) };
        var array = [_]usize{ @intFromPtr(&chunk), 0 };
        var data = [_]usize{ 3, @intFromPtr(&array) };
        try mem.refresh();

        const names = Names.find(&mem, &data).?;
        try std.testing.expectEqual(.array, names.kind);
        try std.testing.expectEqual(@intFromPtr(&array), names.table);
        var buf: [64]u8 = undefined;
        try std.testing.expectEqualStrings("Kai", names.text(2, &buf).?);
        try std.testing.expectEqualStrings("Kai", names.textPlain(2, &buf).?);
    }
};

test {
    _ = tests;
}
