//! The texture in a PhyreEngine file. Its pixels are as in a DDS, at its end.

const std = @import("std");

const Phyre = @This();

format: Format,
width: u32,
height: u32,
levels: u32,

/// Six for a cube, each with its levels.
sides: u32,

/// Each side's, the biggest level first.
pixels: []const u8,

/// As the file names them.
pub const Format = enum {
    DXT1,
    DXT3,
    DXT5,
    BC7,
    RGBA8,

    /// The bytes in 4 by 4 pixels, or in one.
    fn unit(f: Format) struct { side: u32, bytes: u32 } {
        return switch (f) {
            .DXT1 => .{ .side = 4, .bytes = 8 },
            .DXT3, .DXT5, .BC7 => .{ .side = 4, .bytes = 16 },
            .RGBA8 => .{ .side = 1, .bytes = 4 },
        };
    }
};

pub const Error = error{
    /// Not one of these, cut short, or with no texture.
    Unreadable,
};

/// Null for a format this doesn't have. `unknown` gets its name, from `file`.
pub fn read(file: []const u8, unknown: *[]const u8) Error!?Phyre {
    if (file.len < 84 or !std.mem.eql(u8, file[0..4], "RYHP")) return error.Unreadable;
    const lists = try at(file, 0x10);
    if (lists == 0 or lists > 1024) return error.Unreadable;
    // The header, the names of types, and what there is of each
    const list = @as(usize, try at(file, 4)) + try at(file, 8);
    const objects = list + @as(usize, lists) * list_size;
    var end = objects;
    var last: usize = objects;
    for (0..lists) |i| {
        last = end;
        end += try at(file, list + i * list_size + 8);
    }
    const names_size = try at(file, 0x34);
    if (end > file.len or names_size > file.len - end) return error.Unreadable;
    // The texture's type and format
    var names = std.mem.splitScalar(u8, file[end..][0..names_size], 0);
    const of = names.first();
    const is_cube = std.mem.eql(u8, of, "PTextureCubeMap");
    if (!is_cube and !std.mem.eql(u8, of, "PTexture2D")) return error.Unreadable;
    const format_name = names.next() orelse return error.Unreadable;
    const format = std.meta.stringToEnum(Format, format_name) orelse {
        unknown.* = format_name;
        return null;
    };
    // Cold Steel I and II have the whole object, the rest only its values
    const whole = end - last >= 0x24;
    const width = try at(file, last + @as(usize, if (whole) 0x1C else 14));
    const x: Phyre = .{
        .format = format,
        .width = width,
        .height = if (is_cube) width else try at(file, last + @as(usize, if (whole) 0x20 else 18)),
        .levels = (try at(file, last + @as(usize, if (whole) 0xC else 2))) +| 1,
        .sides = if (is_cube) 6 else 1,
        .pixels = undefined,
    };
    if (x.width == 0 or x.height == 0 or x.width > 1 << 14 or x.height > 1 << 14 or x.levels > 15) return error.Unreadable;
    const size = x.sideSize() * x.sides;
    if (size > file.len - end - names_size) return error.Unreadable;
    var out = x;
    out.pixels = file[file.len - size ..];
    return out;
}

/// The biggest level of every side, one under the other. The caller's.
pub fn column(x: Phyre, a: std.mem.Allocator) error{OutOfMemory}![]u8 {
    const biggest = x.levelSize(0);
    const out = try a.alloc(u8, biggest * x.sides);
    for (0..x.sides) |i| @memcpy(out[biggest * i ..][0..biggest], x.pixels[x.sideSize() * i ..][0..biggest]);
    return out;
}

fn sideSize(x: Phyre) usize {
    var size: usize = 0;
    for (0..x.levels) |i| size += x.levelSize(i);
    return size;
}

fn levelSize(x: Phyre, i: usize) usize {
    const unit = x.format.unit();
    const across = std.math.divCeil(usize, @max(x.width >> @intCast(i), 1), unit.side) catch unreachable;
    const down = std.math.divCeil(usize, @max(x.height >> @intCast(i), 1), unit.side) catch unreachable;
    return across * down * unit.bytes;
}

const list_size = 36;

fn at(file: []const u8, offset: usize) Error!u32 {
    if (offset > file.len or file.len - offset < 4) return error.Unreadable;
    return std.mem.readInt(u32, file[offset..][0..4], .little);
}

const testing = std.testing;

/// A file with a texture whose object is `object`.
fn made(a: std.mem.Allocator, object: []const u8, names: []const u8, pixels: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(a, 0, 84);
    @memcpy(out.items[0..4], "RYHP");
    for ([_][2]u32{ .{ 4, 84 }, .{ 8, 3 }, .{ 0x10, 2 }, .{ 0x34, @intCast(names.len) } }) |x| std.mem.writeInt(u32, out.items[x[0]..][0..4], x[1], .little);
    try out.appendSlice(a, "abc");
    for ([_]u32{ 5, @intCast(object.len) }) |size| {
        const from = out.items.len;
        try out.appendNTimes(a, 0, list_size);
        std.mem.writeInt(u32, out.items[from + 8 ..][0..4], size, .little);
    }
    try out.appendSlice(a, "other");
    try out.appendSlice(a, object);
    try out.appendSlice(a, names);
    try out.appendNTimes(a, 9, 37);
    for (0..pixels) |i| try out.append(a, @truncate(i));
    return out.items;
}

fn put(object: []u8, values: []const [2]u32) void {
    @memset(object, 0);
    for (values) |x| std.mem.writeInt(u32, object[x[0]..][0..4], x[1], .little);
}

test Phyre {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var unknown: []const u8 = "";
    // Cold Steel II's
    var whole: [116]u8 = undefined;
    put(&whole, &.{ .{ 0xC, 3 }, .{ 0x1C, 8 }, .{ 0x20, 4 } });
    const old = (try read(try made(a, &whole, "PTexture2D\x00DXT1\x00", 16 + 8 * 3), &unknown)).?;
    try testing.expectEqual(.{ Format.DXT1, 8, 4, 4, 1, 40 }, .{ old.format, old.width, old.height, old.levels, old.sides, old.pixels.len });
    try testing.expectEqual(0, old.pixels[0]);
    // Later ones'
    var values: [22]u8 = undefined;
    put(&values, &.{ .{ 2, 1 }, .{ 14, 2 }, .{ 18, 2 } });
    const new = try made(a, &values, "PTexture2D\x00RGBA8\x00", 20);
    try testing.expectEqual(20, (try read(new, &unknown)).?.pixels.len);
    try testing.expectError(error.Unreadable, read(new[0 .. new.len - 60], &unknown));
    // A cube has one size
    var cube: [18]u8 = undefined;
    put(&cube, &.{ .{ 2, 1 }, .{ 14, 4 } });
    const sides = (try read(try made(a, &cube, "PTextureCubeMap\x00BC7\x00", 6 * 32), &unknown)).?;
    try testing.expectEqual(.{ 6, 4, 4 }, .{ sides.sides, sides.width, sides.height });
    const column_ = try sides.column(a);
    try testing.expectEqual(96, column_.len);
    try testing.expectEqual(64, column_[32]);
    try testing.expectEqual(null, try read(try made(a, &values, "PTexture2D\x00Other\x00", 20), &unknown));
    try testing.expectEqualStrings("Other", unknown);
    try testing.expectError(error.Unreadable, read("something else", &unknown));
}
