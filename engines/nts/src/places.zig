//! The game's matrices as places, and back.
const math = @import("wraith_math").Wraith.Math;
const W = @import("wraith").Wraith;
const Mat4d = math.Mat4d;

pub fn placeOf(world: Mat4d) W.Transform {
    return .{
        .position = world.getTranslation(),
        .rotation = world.rotation(),
        .scale = world.scale(),
    };
}

pub fn matrixOf(place: W.Transform) Mat4d {
    return .transform(place.position, place.rotation.normalize(), place.scale);
}

/// How bones kept from a model at `drawn` change, for it to go from `from` to `to`.
pub fn moveOf(drawn: Mat4d, from: Mat4d, to: Mat4d) ?Mat4d {
    return drawn.mul(from.inverse() orelse return null).mul(to).mul(drawn.inverse() orelse return null);
}

const tests = struct {
    const std = @import("std");

    test moveOf {
        const drawn: Mat4d = .transform(.init(100, 0, 50), .fromAxisAngle(.init(0, 1, 0), 1.2), .init(1, 1, 1));
        const to: Mat4d = .transform(.init(-20, 5, 0), .fromAxisAngle(.init(1, 0, 0), 0.4), .init(2, 2, 2));
        const bone: Mat4d = .transform(.init(0, 140, 3), .fromAxisAngle(.init(0, 0, 1), 0.3), .init(1, 1, 1));
        const moved = bone.mul(moveOf(drawn, drawn, to).?);
        try std.testing.expect(moved.mul(drawn).approxEql(bone.mul(to), 1e-9));
        // And back
        try std.testing.expect(moved.mul(moveOf(drawn, to, drawn).?).approxEql(bone, 1e-9));
    }
};

test {
    _ = tests;
}
