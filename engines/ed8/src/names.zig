//! Characters' names, like "Rean", from t_name.

const std = @import("std");
const sdk = @import("wraith_sdk");
const F = @import("ed8plugin");
const Ed8 = F.Ed8Plugin;

/// The game keeps flags in counts' top bit and in texts' lowest.
pub fn count(x: u32) usize {
    return x & 0x7FFF_FFFF;
}

pub fn textAt(tagged: ?*const u8) []const u8 {
    const at = @intFromPtr(tagged) & ~@as(usize, 1);
    return if (at == 0) "" else std.mem.span(@as([*:0]const u8, @ptrFromInt(at)));
}

/// As `textAt`, for text that's shown. Cold Steel I and II's Japanese is Shift-JIS, which only lasts till the next call.
pub fn shownAt(comptime tag: F.FalcomEd8, tagged: ?*const u8) []const u8 {
    const text = textAt(tagged);
    if (tag != .Cs1Jp and tag != .Cs2Jp) return text;
    return sdk.api.memory().decode(text, .shiftJis) catch text;
}

/// Null till the table's loaded, and for one without a name. Lasts as `shownAt`'s.
pub fn nameOf(comptime tag: F.FalcomEd8, id: i16) ?[]const u8 {
    if (id == -1) return null;
    const app = (Ed8.app_find(tag) orelse return null).* orelse return null;
    const table = app.names orelse return null;
    const rows: [*]const Ed8.NameRow(tag) = @ptrCast(table.rows orelse return null);
    for (rows[0..count(table.count)]) |*row| if (row.id == id) {
        const text = shownAt(tag, row.name);
        return if (text.len > 0) text else null;
    };
    return null;
}

const tests = struct {
    test textAt {
        try std.testing.expectEqualStrings("", textAt(null));
        const text: [5]u8 align(2) = "Rean".* ++ .{0};
        try std.testing.expectEqualStrings("Rean", textAt(&text[0]));
        try std.testing.expectEqualStrings("Rean", textAt(@ptrFromInt(@intFromPtr(&text) | 1)));
    }
};

test {
    _ = tests;
}
