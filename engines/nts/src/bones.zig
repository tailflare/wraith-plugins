//! What the engine's bones are, by their id in every model. The files only have numbers.

const std = @import("std");

/// Creatures have it, and nothing else does.
pub const root = 0x2912;

const known = [_]struct { u32, []const u8 }{
    .{ 0x2912, "Root" },
    .{ 0x286A, "Hips" },
    .{ 0x28CF, "Spine 1" },
    .{ 0x28D0, "Spine 2" },
    .{ 0x28AD, "Neck" },
    .{ 0x287F, "Head" },
    .{ 0x2886, "Pelvis" },
    .{ 0x1F79A, "Head attachment" },
    .{ 0x28CD, "Left shoulder" },
    .{ 0x28CE, "Right shoulder" },
    .{ 0x2868, "Left upper arm" },
    .{ 0x2869, "Right upper arm" },
    .{ 0x287B, "Left forearm" },
    .{ 0x287C, "Right forearm" },
    .{ 0x287D, "Left hand" },
    .{ 0x287E, "Right hand" },
    .{ 0x28D6, "Left thigh" },
    .{ 0x28D7, "Right thigh" },
    .{ 0x28AB, "Left shin" },
    .{ 0x28AC, "Right shin" },
    .{ 0x2879, "Left foot" },
    .{ 0x287A, "Right foot" },
    .{ 0x28D1, "Left toe" },
    .{ 0x28D2, "Right toe" },
    .{ 0x289F, "Left shoulder twist" },
    .{ 0x28A0, "Right shoulder twist" },
    .{ 0x28A1, "Left elbow twist" },
    .{ 0x28A2, "Right elbow twist" },
    .{ 0x28A3, "Left wrist twist" },
    .{ 0x28A4, "Right wrist twist" },
    .{ 0x28A5, "Left knee twist" },
    .{ 0x28A6, "Right knee twist" },
    .{ 0x28A7, "Left forearm twist" },
    .{ 0x28A8, "Right forearm twist" },
    .{ 0x28A9, "Left thigh twist" },
    .{ 0x28AA, "Right thigh twist" },
    .{ 0x1F7CF, "Left wrist attachment" },
    .{ 0x1F7D0, "Right wrist attachment" },
    .{ 0x1F7D1, "Left shoulder attachment" },
    .{ 0x1F7D2, "Right shoulder attachment" },
    .{ 0x2914, "Left weapon" },
    .{ 0x2915, "Right weapon" },
    .{ 0x2880, "Left index 1" },
    .{ 0x2881, "Right index 1" },
    .{ 0x2882, "Left index 2" },
    .{ 0x2883, "Right index 2" },
    .{ 0x2884, "Left index 3" },
    .{ 0x2885, "Right index 3" },
    .{ 0x2887, "Left middle 1" },
    .{ 0x2888, "Right middle 1" },
    .{ 0x2889, "Left middle 2" },
    .{ 0x288A, "Right middle 2" },
    .{ 0x288B, "Left middle 3" },
    .{ 0x288C, "Right middle 3" },
    .{ 0x288D, "Left pinky 1" },
    .{ 0x288E, "Right pinky 1" },
    .{ 0x288F, "Left pinky 2" },
    .{ 0x2890, "Right pinky 2" },
    .{ 0x2891, "Left pinky 3" },
    .{ 0x2892, "Right pinky 3" },
    .{ 0x2893, "Left ring 1" },
    .{ 0x2894, "Right ring 1" },
    .{ 0x2895, "Left ring 2" },
    .{ 0x2896, "Right ring 2" },
    .{ 0x2897, "Left ring 3" },
    .{ 0x2898, "Right ring 3" },
    .{ 0x2899, "Left thumb 1" },
    .{ 0x289A, "Right thumb 1" },
    .{ 0x289B, "Left thumb 2" },
    .{ 0x289C, "Right thumb 2" },
    .{ 0x289D, "Left thumb 3" },
    .{ 0x289E, "Right thumb 3" },
};

/// Enough for `nameOf`.
pub const Text = [16]u8;

/// Unique in its model, as ids are. Others are numbers of the model's own.
pub fn nameOf(id: u32, text: *Text) []const u8 {
    for (&known) |x| if (x[0] == id) return x[1];
    return std.fmt.bufPrint(text, "Bone {d}", .{id}) catch unreachable;
}

const tests = struct {
    test nameOf {
        var text: Text = undefined;
        try std.testing.expectEqualStrings("Left hand", nameOf(0x287D, &text));
        try std.testing.expectEqualStrings("Right thumb 3", nameOf(0x289E, &text));
        try std.testing.expectEqualStrings("Bone 4294967295", nameOf(std.math.maxInt(u32), &text));
    }
};

test {
    _ = tests;
}
