//! The game's matrices as places, and back.

const std = @import("std");
const math = @import("wraith_math").Wraith.Math;
const W = @import("wraith").Wraith;
const Mat4d = math.Mat4d;
const Vec3d = math.Vec3d;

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

/// A camera's view, which has right, up and ahead as its x, y and z.
pub fn viewOf(aim: W.Aim) ?Mat4d {
    const ahead = aim.target.sub(aim.eye).normalize();
    const right = ahead.cross(aim.up).normalize();
    return Mat4d.fromRows(right.withW(0), right.cross(ahead).withW(0), ahead.withW(0), aim.eye.withW(1)).inverse();
}

/// Where a camera with this `view` is, by Wraith.
pub fn placeOfView(scene: W.Scene, camera: W.EntityId, view: Mat4d) ?W.Transform {
    const at = view.inverse() orelse return null;
    const eye = at.getTranslation();
    return scene.placeOf(camera, eye, eye.add(at.row(2).xyz()), at.row(1).xyz(), 0);
}

/// From top to bottom, in radians. Null for one that isn't in perspective.
pub fn fovOf(projection: Mat4d) ?f64 {
    const y = projection.at(1, 1);
    return if (y > 0) 2 * std.math.atan(1 / y) else null;
}

/// `projection` with another field of view.
pub fn withFov(projection: Mat4d, fov: f64) Mat4d {
    const was = projection.at(1, 1);
    if (!(was > 0)) return projection;
    const by = 1 / @tan(fov / 2) / was;
    return .fromRows(projection.row(0).scale(by), projection.row(1).scale(by), projection.row(2), projection.row(3));
}

const tests = struct {
    test placeOf {
        const place: W.Transform = .{ .position = .init(1, 2, 3), .rotation = .fromAxisAngle(.init(0, 1, 0), 0.7), .scale = .init(2, 2, 2) };
        const same = placeOf(matrixOf(place));
        try std.testing.expect(same.position.approxEql(place.position, 1e-9) and same.scale.approxEql(place.scale, 1e-9) and matrixOf(same).approxEql(matrixOf(place), 1e-9));
    }

    test viewOf {
        // Ahead is into the picture, and Z up is up in it. X is to the right of +Y
        const view = viewOf(.{ .eye = .init(1, 2, 3), .target = .init(1, 5, 3), .up = .init(0, 0, 1), .roll = 0 }).?;
        try std.testing.expect(view.transformPoint(.init(1, 12, 3)).approxEql(.init(0, 0, 10), 1e-9));
        try std.testing.expect(view.transformPoint(.init(3, 2, 4)).approxEql(.init(2, 1, 0), 1e-9));
    }

    test withFov {
        const was: Mat4d = .fromRows(.init(1, 0, 0, 0), .init(0, 1.5, 0, 0), .init(0, 0, 1, 1), .init(0, 0, -0.1, 0));
        const now = withFov(was, 0.6);
        try std.testing.expectApproxEqAbs(0.6, fovOf(now).?, 1e-9);
        try std.testing.expectApproxEqAbs(was.at(0, 0) / was.at(1, 1), now.at(0, 0) / now.at(1, 1), 1e-9);
    }
};

test {
    _ = tests;
}
