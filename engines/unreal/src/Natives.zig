//! A UFunction's native code, and what it reaches that touches a field.

const std = @import("std");
const log = @import("log.zig");
const Reflection = @import("Reflection.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const io = @import("io.zig").io;
const W = wraith.Wraith;

const P = @import("Mem.zig").ptr_size;

/// Bytes of a UFunction after its flags, where its native function is.
const func_room = 0x40;

/// Instructions read of a thunk.
const thunk_most = 256;

/// A UFunction's native function, the first pointer to code after its flags.
pub fn of(api: W.Api, ue: *const Reflection, function: usize) ?usize {
    const flags_at = ue.functionFlagsOffset() orelse return null;
    var at = std.mem.alignForward(usize, function + flags_at + 4, P);
    while (at < function + flags_at + func_room) : (at += P) {
        const p = ue.mem.ptr(at) orelse continue;
        const region = api.memory().regionAt(p).get() catch continue;
        if (region.executable) return p;
    }
    return null;
}

/// From the thunk's last call first, skipping VM helpers. Depths count from the thunk.
pub fn accessPast(api: W.Api, thunk: usize, search: W.AccessSearch) ?W.FoundAccess {
    if (lastCall(api, thunk)) |native| if (accessFrom(api, native, search)) |found|
        return .{ .address = found.address, .function = found.function, .depth = found.depth + 1 };
    return accessFrom(api, thunk, search);
}

/// The last direct call before the thunk's first ret.
fn lastCall(api: W.Api, thunk: usize) ?usize {
    const got = api.code().disassemble(thunk, thunk_most, .live).get() catch return null;
    var last: ?usize = null;
    for (got.slice()) |x| switch (x.flow) {
        .call => if (x.branch.get()) |t| {
            last = t;
        },
        .ret => break,
        else => {},
    };
    return last;
}

/// What `findAccess` finds from `start`, waited for in this task.
pub fn accessFrom(api: W.Api, start: usize, search: W.AccessSearch) ?W.FoundAccess {
    const result = rt.await(io, api.code().findAccess(start, search)) catch |err| {
        log.write(.debug, "Stopped following 0x{x}: {t}", .{ start, err });
        return null;
    };
    const found = result.get() catch |err| {
        log.write(.warn, "Can't follow 0x{x}: {s}", .{ start, log.explain(err) });
        return null;
    };
    return found.get();
}

/// A class's vtable, from its default object, for following virtual calls.
pub fn vtableOf(ue: *const Reflection, class: usize) usize {
    if (class == 0) return 0;
    const default = ue.defaultOf(class) orelse return 0;
    return ue.mem.ptr(default) orelse 0;
}
