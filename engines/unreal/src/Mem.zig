//! Reads the game's memory safely, with a snapshot of readable regions.

const std = @import("std");
const W = @import("wraith").Wraith;

const Mem = @This();

a: std.mem.Allocator,
source: Source,
ranges: std.ArrayList(Range) = .empty,

pub const Range = struct { start: usize, end: usize };

/// Where reads go: Wraith's `Memory`, or the test's own.
pub const Source = struct {
    ctx: *anyopaque,

    /// Every readable region, in order.
    regions: *const fn (ctx: *anyopaque, a: std.mem.Allocator, out: *std.ArrayList(Range)) error{OutOfMemory}!void,

    /// The region `address` is in, now, if it's readable.
    regionAt: *const fn (ctx: *anyopaque, address: usize) ?Range,

    /// All of `into`, or false.
    read: *const fn (ctx: *anyopaque, address: usize, into: []u8) bool,

    /// All of `bytes`, or false.
    write: *const fn (ctx: *anyopaque, address: usize, bytes: []const u8) bool,
};

/// A pointer's size, 4 in 32-bit games.
pub const ptr_size = @sizeOf(usize);

/// A TArray or FString's header, whatever it holds.
pub const TArray = @import("unreal").Unreal.TArray(u8);

/// User addresses on Windows. 32-bit games are mostly large address aware, so nearly 4GB.
const lowest = 0x10000;

const highest = if (ptr_size == 8) 0x7FFF_FFFF_FFFF else 0xFFFE_FFFF;

/// Freed with `deinit`.
pub fn init(a: std.mem.Allocator, source: Source) error{OutOfMemory}!Mem {
    var m: Mem = .{ .a = a, .source = source };
    try m.refresh();
    return m;
}

pub fn deinit(m: *Mem) void {
    m.ranges.deinit(m.a);
}

/// Takes the snapshot again, for memory the game's made since.
pub fn refresh(m: *Mem) error{OutOfMemory}!void {
    var found: std.ArrayList(Range) = .empty;
    defer found.deinit(m.a);
    try m.source.regions(m.source.ctx, m.a, &found);
    m.ranges.clearRetainingCapacity();
    for (found.items) |r| {
        // Neighbours merge, which keeps lookups short
        if (m.ranges.items.len > 0 and m.ranges.items[m.ranges.items.len - 1].end == r.start) {
            m.ranges.items[m.ranges.items.len - 1].end = r.end;
        } else try m.ranges.append(m.a, r);
    }
}

pub fn readable(m: *const Mem, address: usize, len: usize) bool {
    if (address < lowest or address > highest) return false;
    const items = m.ranges.items;
    // The last range starting at or before it
    var lo: usize = 0;
    var hi: usize = items.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        if (items[mid].start <= address) lo = mid + 1 else hi = mid;
    }
    if (lo == 0) return false;
    return address + len <= items[lo - 1].end;
}

/// `readable`, else asks Windows, for memory made since the snapshot.
pub fn readableNow(m: *const Mem, address: usize, len: usize) bool {
    if (m.readable(address, len)) return true;
    if (address < lowest or address > highest) return false;
    const r = m.source.regionAt(m.source.ctx, address) orelse return false;
    return r.start <= address and address + len <= r.end;
}

pub fn read(m: *const Mem, comptime T: type, address: usize) ?T {
    if (!m.readableNow(address, @sizeOf(T))) return null;
    var value: T = undefined;
    if (!m.source.read(m.source.ctx, address, std.mem.asBytes(&value))) return null;
    return value;
}

/// A non-null, aligned pointer to somewhere readable.
pub fn ptr(m: *const Mem, address: usize) ?usize {
    const p = m.read(usize, address) orelse return null;
    if (p % ptr_size != 0 or !m.readableNow(p, ptr_size)) return null;
    return p;
}

pub fn bytes(m: *const Mem, address: usize, out: []u8) bool {
    if (!m.readableNow(address, out.len)) return false;
    return m.source.read(m.source.ctx, address, out);
}

/// Plain values in objects the game's using, like a float in its world settings.
pub fn write(m: *const Mem, comptime T: type, address: usize, value: T) bool {
    if (!m.readableNow(address, @sizeOf(T))) return false;
    return m.source.write(m.source.ctx, address, std.mem.asBytes(&value));
}

/// Unchecked, on an object in use now. Game thread only.
pub fn live(_: *const Mem, comptime T: type, address: usize) T {
    return @as(*align(1) const T, @ptrFromInt(address)).*;
}

/// The same for writing a plain value.
pub fn setLive(_: *const Mem, comptime T: type, address: usize, value: T) void {
    @as(*align(1) T, @ptrFromInt(address)).* = value;
}

/// Reads through Wraith's `Memory`.
pub fn wraith(memory: *const W.Memory) Source {
    return .{ .ctx = @constCast(memory), .regions = Wraith.regions, .regionAt = Wraith.regionAt, .read = Wraith.read, .write = Wraith.write };
}

const Wraith = struct {
    fn of(ctx: *anyopaque) W.Memory {
        return @as(*const W.Memory, @ptrCast(@alignCast(ctx))).*;
    }

    fn regions(ctx: *anyopaque, a: std.mem.Allocator, out: *std.ArrayList(Range)) error{OutOfMemory}!void {
        const all = of(ctx).regions(.empty, false).get() catch return;
        for (all.slice()) |r| if (r.readable) try out.append(a, .{ .start = r.start, .end = r.start + r.size });
    }

    fn regionAt(ctx: *anyopaque, address: usize) ?Range {
        const r = of(ctx).regionAt(address).get() catch return null;
        return if (r.readable) .{ .start = r.start, .end = r.start + r.size } else null;
    }

    fn read(ctx: *anyopaque, address: usize, into: []u8) bool {
        of(ctx).read(address, .from(into)).check() catch return false;
        return true;
    }

    fn write(ctx: *anyopaque, address: usize, from: []const u8) bool {
        of(ctx).write(address, .from(from)).check() catch return false;
        return true;
    }
};

/// The test's own memory, through Windows.
pub const local: Source = if (@import("builtin").is_test) .{ .ctx = undefined, .regions = Local.regions, .regionAt = Local.regionAt, .read = Local.read, .write = Local.write } else undefined;

const Local = struct {
    /// `MEMORY_BASIC_INFORMATION`, whose `PartitionId` is only in 64-bit builds.
    const Info = extern struct {
        base: usize,
        allocation_base: usize,
        allocation_protect: u32,
        partition: if (ptr_size == 8) u16 else void,
        size: usize,
        state: u32,
        protect: u32,
        type: u32,
    };

    extern "kernel32" fn VirtualQuery(address: usize, info: *Info, length: usize) callconv(.winapi) usize;

    const committed = 0x1000;
    const no_access = 0x01;
    const guard = 0x100;

    fn regionOf(address: usize) ?struct { Range, bool } {
        var info: Info = undefined;
        if (VirtualQuery(address, &info, @sizeOf(Info)) == 0) return null;
        const can = info.state == committed and info.protect & (no_access | guard) == 0 and info.protect != 0;
        return .{ .{ .start = info.base, .end = info.base + info.size }, can };
    }

    fn regions(_: *anyopaque, a: std.mem.Allocator, out: *std.ArrayList(Range)) error{OutOfMemory}!void {
        var at: usize = lowest;
        while (regionOf(at)) |found| {
            const r, const can = found;
            if (can) try out.append(a, r);
            if (r.end <= at) break;
            at = r.end;
        }
    }

    fn regionAt(_: *anyopaque, address: usize) ?Range {
        const r, const can = regionOf(address) orelse return null;
        return if (can) r else null;
    }

    fn read(_: *anyopaque, address: usize, into: []u8) bool {
        const r = regionAt(undefined, address) orelse return false;
        if (address + into.len > r.end) return false;
        @memcpy(into, @as([*]const u8, @ptrFromInt(address))[0..into.len]);
        return true;
    }

    fn write(_: *anyopaque, address: usize, from: []const u8) bool {
        const r = regionAt(undefined, address) orelse return false;
        if (address + from.len > r.end) return false;
        @memcpy(@as([*]u8, @ptrFromInt(address))[0..from.len], from);
        return true;
    }
};

test "pointers into our own memory" {
    var mem = try Mem.init(std.testing.allocator, local);
    defer mem.deinit();
    var target: u64 = 42;
    var holder: usize = @intFromPtr(&target);
    try std.testing.expectEqual(42, mem.read(u64, @intFromPtr(&target)).?);
    try std.testing.expectEqual(@intFromPtr(&target), mem.ptr(@intFromPtr(&holder)).?);
    holder = 0x1234;
    try std.testing.expectEqual(null, mem.ptr(@intFromPtr(&holder)));
    try std.testing.expect(!mem.readable(0, 8));
    // The exe's own data, high up
    try std.testing.expect(mem.readable(@intFromPtr(&global), 8));

    // Made after the snapshot
    const later = try std.testing.allocator.alloc(u64, 1 << 16);
    defer std.testing.allocator.free(later);
    later[0] = 9;
    try std.testing.expectEqual(9, mem.read(u64, @intFromPtr(later.ptr)).?);
    try std.testing.expect(mem.write(u64, @intFromPtr(later.ptr), 10));
    try std.testing.expectEqual(10, later[0]);
}

var global: u64 = 7;
