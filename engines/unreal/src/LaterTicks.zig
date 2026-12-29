//! Finds a component's other ticks that wait for its main one, like FF7 Rebirth's, which finishes a mesh's bones.

const std = @import("std");
const Mem = @import("Mem.zig");

const TArray = Mem.TArray;

/// `FTickPrerequisite`, what has to tick first.
const Prerequisite = extern struct { object: [2]i32, tick: usize };

/// The most a tick can wait for before it's taken as not a list.
const most_prerequisites = 64;

/// The furthest a tick's prerequisites are from its start.
const most_before = 0x80;

/// Each tick's offset in the component, given its size, its main tick's offset and where vtables are.
pub fn find(a: std.mem.Allocator, mem: *const Mem, component: usize, size: usize, main: usize, vtables: Mem.Range, out: *std.ArrayList(u32)) error{OutOfMemory}!void {
    var o: usize = 0;
    while (o + @sizeOf(TArray) <= size) : (o += @alignOf(TArray)) {
        const list = mem.live(TArray, component + o);
        if (list.num <= 0 or list.num > most_prerequisites or list.max < list.num or list.data == null) continue;
        if (!waitsFor(mem, @intFromPtr(list.data), @intCast(list.num), component + main)) continue;
        const start = startOf(mem, component, o, vtables) orelse continue;
        if (start != main) try out.append(a, @intCast(start));
    }
}

fn waitsFor(mem: *const Mem, data: usize, n: usize, tick: usize) bool {
    for (0..n) |i| {
        const p = mem.read(Prerequisite, data + i * @sizeOf(Prerequisite)) orelse return false;
        if (p.tick == tick) return true;
    }
    return false;
}

/// The tick with its prerequisites at `o`: from the nearest vtable before them.
fn startOf(mem: *const Mem, component: usize, o: usize, vtables: Mem.Range) ?usize {
    var at = o;
    while (at >= @sizeOf(usize) and o - at < most_before) {
        at -= @sizeOf(usize);
        const v = mem.live(usize, component + at);
        if (vtables.contains(v)) return at;
    }
    return null;
}

const tests = struct {
    test "finds the tick that waits for the main one" {
        const a = std.testing.allocator;
        var mem = try Mem.init(a, Mem.local);
        defer mem.deinit();
        const words = 64;
        var component: [words]usize = @splat(0);
        const at = @intFromPtr(&component);
        const main = 4;
        const later = 20;
        const other = 40;
        const list_at = 2;
        var waits: [2]Prerequisite = .{ .{ .object = .{ 1, 1 }, .tick = 0x1234 }, .{ .object = .{ 1, 1 }, .tick = at + main * @sizeOf(usize) } };
        var others: [1]Prerequisite = .{.{ .object = .{ 1, 1 }, .tick = 0x1234 }};
        for ([_]usize{ main, later, other }) |i| component[i] = 0x5000;
        std.mem.bytesAsValue(TArray, std.mem.sliceAsBytes(component[later + list_at ..])).* = .{ .data = @ptrCast(&waits), .num = 2, .max = 2 };
        std.mem.bytesAsValue(TArray, std.mem.sliceAsBytes(component[other + list_at ..])).* = .{ .data = @ptrCast(&others), .num = 1, .max = 1 };
        var out: std.ArrayList(u32) = .empty;
        defer out.deinit(a);
        try find(a, &mem, at, @sizeOf(@TypeOf(component)), main * @sizeOf(usize), .{ .start = 0x5000, .end = 0x6000 }, &out);
        try std.testing.expectEqualSlices(u32, &.{later * @sizeOf(usize)}, out.items);
    }
};

test {
    _ = tests;
}
