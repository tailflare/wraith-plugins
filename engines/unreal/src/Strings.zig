//! Skry strings to and from `FString`, `FName` and `FText`. Game thread only.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Loop = @import("Loop.zig");
const Reflection = @import("Reflection.zig");
const U = @import("unrealplugin").UnrealPlugin;

const gpa = sdk.allocator;
const FString = U.TArray(u16);

pub const Kind = enum { string, name, text };

/// What a property of `kind` holds as text, if it's text.
pub fn kindOf(kind: []const u8) ?Kind {
    if (std.mem.eql(u8, kind, "StrProperty")) return .string;
    if (std.mem.eql(u8, kind, "NameProperty")) return .name;
    if (std.mem.eql(u8, kind, "TextProperty")) return .text;
    return null;
}

/// Whether a property of `kind` holds engine memory, freed as it's assigned over.
pub fn allocates(kind: []const u8) bool {
    for ([_][]const u8{ "StrProperty", "TextProperty", "ArrayProperty", "MapProperty", "SetProperty" }) |k| {
        if (std.mem.eql(u8, kind, k)) return true;
    }
    return false;
}

/// A UFunction converting a value, like `Conv_StringToName`. Each result's freed on the next.
pub const Convert = struct {
    function: usize,
    object: usize,
    in_at: u32,
    in_size: u32,
    out_at: u32,
    out_size: u32,
    params: []align(16) u8,

    /// `class`'s function `name`, with an `InText` or `InString` param.
    pub fn init(ue: *const Reflection, class: usize, name: []const u8) error{ OutOfMemory, Unreadable, NoDefault }!Convert {
        const function = ue.functionNamed(class, name) orelse return error.Unreadable;
        const in = ue.fieldNamed(function, "InString") orelse ue.fieldNamed(function, "InText") orelse return error.Unreadable;
        const out = ue.fieldNamed(function, "ReturnValue") orelse return error.Unreadable;
        const i = ue.property(in) orelse return error.Unreadable;
        const o = ue.property(out) orelse return error.Unreadable;
        const size = ue.structSize(function) orelse return error.Unreadable;
        if (i.offset < 0 or o.offset < 0 or i.size <= 0 or o.size <= 0 or size <= 0) return error.Unreadable;
        const params = try gpa.alignedAlloc(u8, .@"16", @intCast(size));
        @memset(params, 0);
        return .{
            .function = function,
            .object = ue.defaultOf(class) orelse {
                gpa.free(params);
                return error.NoDefault;
            },
            .in_at = @intCast(i.offset),
            .in_size = @intCast(i.size),
            .out_at = @intCast(o.offset),
            .out_size = @intCast(o.size),
            .params = params,
        };
    }

    pub fn deinit(c: *Convert) void {
        gpa.free(c.params);
    }

    /// What `in` converts to, until the next call.
    pub fn run(c: *Convert, in: []const u8) []const u8 {
        @memcpy(c.params[c.in_at..][0..c.in_size], in[0..c.in_size]);
        Loop.call(c.object, c.function, c.params.ptr);
        return c.params[c.out_at..][0..c.out_size];
    }
};

/// An `FString` of `text`, in `units`, grown with `a`. Valid till they change.
pub fn fstring(a: std.mem.Allocator, units: *std.ArrayList(u16), text: []const u8) error{ OutOfMemory, InvalidUtf8 }!FString {
    const len = std.unicode.calcUtf16LeLen(text) catch return error.InvalidUtf8;
    try units.resize(a, len + 1);
    _ = try std.unicode.utf8ToUtf16Le(units.items, text);
    units.items[len] = 0;
    return .{ .data = @ptrCast(units.items.ptr), .num = @intCast(len + 1), .max = @intCast(len + 1) };
}

/// The text of the `FString` at `at`, allocated with `a`.
pub fn ofFString(a: std.mem.Allocator, at: []const u8) error{OutOfMemory}![]const u8 {
    const s = std.mem.bytesToValue(FString, at[0..@sizeOf(FString)]);
    const data: [*]const u16 = @ptrCast(@alignCast(s.data orelse return ""));
    if (s.num <= 1) return "";
    return std.unicode.wtf16LeToWtf8Alloc(a, data[0..@intCast(s.num - 1)]);
}

/// The text of the `FName` at `at`, allocated with `a`.
pub fn ofFName(ue: *const Reflection, a: std.mem.Allocator, at: []const u8) error{OutOfMemory}![]const u8 {
    var buf: [Reflection.Names.text_most]u8 = undefined;
    return a.dupe(u8, ue.fname(@intFromPtr(at.ptr), &buf) orelse "");
}

const tests = struct {
    test "an FString is its text in UTF-16, ended by a 0" {
        var units: std.ArrayList(u16) = .empty;
        defer units.deinit(std.testing.allocator);
        const s = try fstring(std.testing.allocator, &units, "héllo");
        try std.testing.expectEqual(6, s.num);
        const back = try ofFString(std.testing.allocator, std.mem.asBytes(&s));
        defer std.testing.allocator.free(back);
        try std.testing.expectEqualStrings("héllo", back);
    }
};

test {
    _ = tests;
}
