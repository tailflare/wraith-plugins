//! A UFunction's native code, and what it reaches that touches a field.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Reflection = @import("Reflection.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;

const io = sdk.io;
const P = @import("Mem.zig").ptr_size;

/// Bytes of a UFunction after its flags, where its native function is.
const func_room = 0x40;

/// Instructions read of a thunk.
const thunk_most = 256;

/// A UFunction's native function, the first pointer to code after its flags.
pub fn of(ue: *const Reflection, function: usize) ?usize {
    const flags_at = ue.functionFlagsOffset() orelse return null;
    var at = std.mem.alignForward(usize, function + flags_at + 4, P);
    while (at < function + flags_at + func_room) : (at += P) {
        const p = ue.mem.ptr(at) orelse continue;
        const region = sdk.api.memory().regionAt(p) catch continue;
        if (region.executable) return p;
    }
    return null;
}

/// From the thunk's last call first, skipping VM helpers. Depths count from the thunk.
pub fn accessPast(thunk: usize, search: W.AccessSearch) ?W.FoundAccess {
    if (lastCall(thunk)) |native| if (accessFrom(native, search)) |found|
        return .{ .address = found.address, .function = found.function, .depth = found.depth + 1 };
    return accessFrom(thunk, search);
}

/// The last direct call before the thunk's first ret.
fn lastCall(thunk: usize) ?usize {
    const got = sdk.api.code().disassemble(thunk, thunk_most, .live) catch return null;
    var last: ?usize = null;
    for (got) |x| switch (x.flow) {
        .call => if (x.branch.get()) |t| {
            last = t;
        },
        .ret => break,
        else => {},
    };
    return last;
}

/// What `findAccess` finds from `start`, waited for in this task.
pub fn accessFrom(start: usize, search: W.AccessSearch) ?W.FoundAccess {
    return rt.await(io, sdk.api.code().findAccess(start, search)) catch |err| {
        if (rt.isFailure(err)) sdk.log.write(.debug, "Stopped following 0x{x}: {t}", .{ start, err }) else sdk.log.write(.warn, "Can't follow 0x{x}: {s}", .{ start, sdk.log.explain(err) });
        return null;
    };
}

/// Past the jump some builds go through first.
pub fn past(ue: *const Reflection, function: usize) ?usize {
    if (ue.mem.read(u8, function) != 0xE9) return function;
    return targetOf(function, ue.mem.read(i32, function + 1) orelse return null);
}

/// Where the 5-byte `call` or `jmp` at `address` goes.
pub fn targetOf(address: usize, rel: i32) usize {
    return address +% 5 +% @as(usize, @bitCast(@as(isize, rel)));
}

/// Fills `buf` with the code at `at`, or half of it and so on down to `least` bytes, as it can end soon after.
pub fn read(ue: *const Reflection, at: usize, buf: []u8, least: usize) ?[]const u8 {
    var len = buf.len;
    while (len >= least) : (len /= 2) {
        if (ue.mem.bytes(at, buf[0..len])) return buf[0..len];
    }
    return null;
}

/// A class's vtable, from its default object, for following virtual calls.
pub fn vtableOf(ue: *const Reflection, class: usize) usize {
    if (class == 0) return 0;
    const default = ue.defaultOf(class) orelse return 0;
    return ue.mem.ptr(default) orelse 0;
}

const tests = struct {
    test "calls go from their end, back too" {
        try std.testing.expectEqual(0x1015, targetOf(0x1000, 0x10));
        try std.testing.expectEqual(0xF05, targetOf(0x1000, -0x100));
    }
};

test {
    _ = tests;
}
