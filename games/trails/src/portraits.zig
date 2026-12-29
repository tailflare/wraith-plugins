//! Someone who's never in a party has only a bust, in an `fc_`. Their face in a ring and strips of their eyes are made from it.

const std = @import("std");
const wraith = @import("wraith");
const Math = @import("wraith_math").Wraith.Math;
const W = wraith.Wraith;

const Rect = Math.Rect;

/// Where one's made from, in the picture, and where it goes.
const Part = struct { from: Rect, to: Rect };

const ring: Part = .{ .from = .{ .x = 120, .y = 123, .width = 111, .height = 128 }, .to = .{ .x = 21, .y = 14, .width = 97, .height = 111 } };
const eyes: Rect = .{ .x = 120, .y = 164, .width = 110, .height = 55 };

/// Sky 1st's are 256 wide, Sky 2nd's 512.
const narrow = [_]Part{ring} ++ .{Part{ .from = eyes, .to = .{ .x = 145, .y = 33, .width = 80, .height = 40 } }};
const wide = [_]Part{ring} ++ .{
    Part{ .from = eyes, .to = .{ .x = 9, .y = 210, .width = 80, .height = 40 } },
    Part{ .from = .{ .x = 120, .y = 176, .width = 110, .height = 30 }, .to = .{ .x = 141, .y = 4, .width = 320, .height = 88 } },
};

const Texel = [4]u8;

/// `image` with what's blank made from its bust, or null if nothing is. It's `rgba8`.
pub fn filled(a: std.mem.Allocator, images: W.Images, image: W.Image) !?W.Image {
    const size = image.info().size;
    if (size.height != 256) return null;
    const parts: []const Part = switch (size.width) {
        256 => &narrow,
        512 => &wide,
        else => return null,
    };
    const texels: []const Texel = @ptrCast(image.pixels()[0 .. @as(usize, size.width) * size.height * 4]);
    if (isBlank(texels, size.width, ring.from)) return null;
    var out: ?[]Texel = null;
    defer if (out) |x| a.free(x);
    for (parts, 0..) |part, i| {
        if (!isBlank(texels, size.width, part.to)) continue;
        if (out == null) out = try a.dupe(Texel, texels);
        if (i == 0) drawRing(out.?, size.width);
        const cut = try image.cropped(part.from);
        defer cut.drop();
        const piece = try cut.resized(.{ .width = part.to.width, .height = part.to.height });
        defer piece.drop();
        const same = try piece.convert(.r8g8b8a8_unorm);
        defer same.drop();
        put(out.?, size.width, @ptrCast(same.pixels()), part.to);
    }
    return try images.make(.{ .size = size, .format = .r8g8b8a8_unorm }, @ptrCast(out orelse return null));
}

fn isBlank(texels: []const Texel, width: usize, rect: Rect) bool {
    for (0..rect.height) |y| {
        const row = texels[(@as(usize, @intCast(rect.y)) + y) * width + @as(usize, @intCast(rect.x)) ..][0..rect.width];
        for (row) |t| if (t[3] > 8) return false;
    }
    return true;
}

fn drawRing(texels: []Texel, width: usize) void {
    const middle: [2]f32 = .{ 69, 75 };
    for (24..127) |y| for (18..121) |x| {
        const from = std.math.hypot(@as(f32, @floatFromInt(x)) + 0.5 - middle[0], @as(f32, @floatFromInt(y)) + 0.5 - middle[1]);
        const inside = std.math.clamp(49.5 - from, 0, 1);
        const metal = std.math.clamp(from - 44.5, 0, 1);
        const colour = std.math.lerp(@Vector(3, f32){ 86, 88, 84 }, @Vector(3, f32){ 186, 186, 168 }, @as(@Vector(3, f32), @splat(metal)));
        texels[y * width + x] = over(texels[y * width + x], .{ @round(colour[0]), @round(colour[1]), @round(colour[2]), @round(inside * 255) });
    };
}

fn put(texels: []Texel, width: usize, piece: []const Texel, to: Rect) void {
    for (0..to.height) |y| {
        const row = texels[(@as(usize, @intCast(to.y)) + y) * width + @as(usize, @intCast(to.x)) ..][0..to.width];
        for (row, piece[y * to.width ..][0..to.width]) |*t, p| t.* = over(t.*, p);
    }
}

fn over(below: Texel, above: Texel) Texel {
    const a = @as(f32, @floatFromInt(above[3])) / 255;
    const b = @as(f32, @floatFromInt(below[3])) / 255 * (1 - a);
    if (a + b == 0) return below;
    var out: Texel = undefined;
    for (out[0..3], below[0..3], above[0..3]) |*o, x, y| o.* = @round((@as(f32, @floatFromInt(y)) * a + @as(f32, @floatFromInt(x)) * b) / (a + b));
    out[3] = @round((a + b) * 255);
    return out;
}

const tests = struct {
    test over {
        const red: Texel = .{ 255, 0, 0, 255 };
        try std.testing.expectEqual(red, over(.{ 1, 2, 3, 0 }, red));
        try std.testing.expectEqual(red, over(red, .{ 1, 2, 3, 0 }));
        try std.testing.expectEqual(Texel{ 127, 128, 0, 255 }, over(red, .{ 0, 255, 0, 128 }));
    }

    test drawRing {
        var texels: [512 * 256]Texel = @splat(@splat(0));
        try std.testing.expect(isBlank(&texels, 512, ring.to));
        drawRing(&texels, 512);
        try std.testing.expect(!isBlank(&texels, 512, ring.to));
        try std.testing.expect(isBlank(&texels, 512, ring.from));
        for (wide[1..]) |part| try std.testing.expect(isBlank(&texels, 512, part.to));
    }
};

test {
    _ = tests;
}
