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

const tests = struct {
    const std = @import("std");

    test placeOf {
        const place: W.Transform = .{ .position = .init(1, 2, 3), .rotation = .fromAxisAngle(.init(0, 1, 0), 0.7), .scale = .init(2, 2, 2) };
        const same = placeOf(matrixOf(place));
        try std.testing.expect(same.position.approxEql(place.position, 1e-9) and same.scale.approxEql(place.scale, 1e-9) and matrixOf(same).approxEql(matrixOf(place), 1e-9));
    }
};

test {
    _ = tests;
}
