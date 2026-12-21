//! The plugin's tasks, as Zig's `std.Io`, so its locks suspend tasks.

const sdk = @import("wraith_sdk");

/// Set before anything else starts.
pub var tasks: sdk.Io = .{ .tasks = .none, .heap = .none };

pub const io = tasks.io();
