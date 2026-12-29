//! Keeps the game's particles to what it can draw, as the world's slowed or stopped.
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const Time = @import("time.zig").Time;
const Mat4f = @import("wraith_math").Wraith.Math.Mat4f;
const N = @import("ntsplugin");
const W = wraith.Wraith;

pub fn Particles(comptime tag: N.BandaiNts) type {
    return struct {
        const Emit = sdk.hooks.FnOf(@TypeOf(N.NtsPlugin.Emitter.emit_find()));
        const Draw = sdk.hooks.FnOf(@TypeOf(N.NtsPlugin.drawIndexed_find()));

        /// What the game's index buffer holds, in whole quads. It never checks.
        const most_indices = 0x10000 / 6 * 6;

        /// D3DPT_TRIANGLELIST
        const triangles = 4;

        // Hooks run with no context, so there's one of each

        var emit: W.Detour(Emit) = .{ .hook = .none, .original = undefined };
        var draw: W.Detour(Draw) = .{ .hook = .none, .original = undefined };

        pub fn start(_: W.Api) void {
            _ = sdk.hooks.add(Emit, N.NtsPlugin.Emitter.emit_find(), emitted, &emit, "particles pile up as the world's slowed", .{});
            _ = sdk.hooks.add(Draw, N.NtsPlugin.drawIndexed_find(), drawn, &draw, "too many particles can crash the game", .{});
        }

        pub fn stop() void {
            sdk.drop(&emit.hook);
            sdk.drop(&draw.hook);
        }

        fn emitted(emitter: *N.NtsPlugin.Emitter, steps: f32, world: *Mat4f, parent: ?*N.NtsPlugin.Emitter) callconv(.winapi) void {
            const before = emitter.count;
            emit.original(emitter, steps, world, parent);
            if (parent == null and emitter.count > before) emitter.wait = waitOf(emitter.wait, steps, Time(tag).unslowed());
        }

        fn drawn(vertices: *u8, indices: *u16, format: u32, vertex_count: u32, index_count: u32, topology: u32) callconv(.c) void {
            const count = if (topology == triangles) @min(index_count, most_indices) else index_count;
            draw.original(vertices, indices, format, vertex_count, count, topology);
        }
    };
}

/// At least the rest of a frame at full speed.
fn waitOf(wait: f32, steps: f32, whole: f32) f32 {
    return @max(wait, whole - steps);
}

const tests = struct {
    const std = @import("std");

    test waitOf {
        // At full speed the game's own stays
        try std.testing.expectEqual(0, waitOf(0, 2, 2));
        try std.testing.expectEqual(5, waitOf(5, 2, 2));
        // Slowed ten times, one frame in ten makes some
        var wait: f32 = 0;
        var made: u32 = 0;
        for (0..100) |_| {
            if (wait == 0) {
                made += 1;
                wait = waitOf(0, 0.25, 2.5);
            } else wait = @max(wait - 0.25, 0);
        }
        try std.testing.expectEqual(10, made);
        // Stopped, never again
        wait = waitOf(0, 2e-9, 2);
        for (0..1000) |_| wait = @max(wait - 2e-9, 0);
        try std.testing.expectEqual(2, wait);
    }
};

test {
    _ = tests;
}
