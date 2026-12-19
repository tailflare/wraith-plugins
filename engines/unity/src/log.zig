//! The plugin's log, formatted.

const std = @import("std");
const rt = @import("skry_rt_zig");
const memory = @import("memory.zig");
const W = @import("wraith").Wraith;

/// There before anything else starts.
pub var api: W.Api = .none;

pub fn write(level: W.Level, comptime format: []const u8, args: anytype) void {
    const text = std.fmt.allocPrint(memory.allocator, format, args) catch return;
    defer memory.allocator.free(text);
    api.log().write(level, .from(text));
}

/// What went wrong in a call of Wraith's, as it explains it, or else the error's name.
pub fn explain(err: anyerror) []const u8 {
    const said = rt.explanation(api.runtime(), err);
    return if (said.len > 0) said else @errorName(err);
}
