//! The plugin's heap, as Zig has one.

const sdk = @import("wraith_sdk");

/// Set before anything else starts.
pub var heap: sdk.Heap = .{ .heap = .none };

pub const allocator = heap.allocator();
