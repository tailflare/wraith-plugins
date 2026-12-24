//! The game's depth of field and color filters. Edits come off before each update, so what its scripts set still eases.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const places = @import("places.zig");
const F = @import("fdkplugin");
const Camera = @import("camera.zig").Camera;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Vec3f = @import("wraith_math").Wraith.Math.Vec3f;
const Ease = F.FdkPlugin.Ease;
const Picture = F.FdkPlugin.CameraLook;
const io = sdk.io;

pub fn Look(comptime tag: F.FalcomFdk) type {
    if (tag == .YsX) return struct {
        pub fn start(_: W.Api) void {}
        pub fn stop() void {}
        pub fn join(_: W.EntityId) void {}
        pub fn putBack() void {}
        pub fn note(_: *const F.FdkPlugin.Camera(tag)) void {}
    };
    return struct {
        const Renderer = F.FdkPlugin.Renderer(tag);
        const DepthOfField = F.FdkPlugin.DepthOfField(tag);

        /// Daybreak's just sets its values.
        const eases = tag != .Kuro;

        const has_monotone = @hasField(Renderer, "monotone");
        const SavedDepth = places.Saved(DepthOfField, &([_][]const u8{ "focusMode", "target", "targetNode", "focus", "on" } ++ (if (eases)
            [_][]const u8{ "blur", "sharp", "falloff", "focusFrom", "focusTo", "focusTime", "focusElapsed" }
        else
            [_][]const u8{ "blurNow", "sharpNow", "falloffNow" })));
        const SavedNegative = places.Saved(F.FdkPlugin.NegativeFilter, &.{"amount"});
        const SavedMonotone = places.Saved(F.FdkPlugin.MonotoneFilter, &.{"amount"});

        var scene: W.Scene = .none;
        var map: W.ComponentMap(Picture) = .none;
        var lacking: Skry.Owned = .none;

        // What's edited, on the game's thread
        var depth: ?SavedDepth = null;
        var negative: ?SavedNegative = null;
        var monotone: ?SavedMonotone = null;

        /// As it was last placed. Under `lock`.
        var drawn: ?Picture = null;

        var lock: std.Io.Mutex = .init;

        pub fn start(given: W.Api) void {
            if (F.FdkPlugin.graphics_find(tag) == null) return given.log().write(.warn, "the game's renderer wasn't found, so its depth of field and filters can't be changed");
            scene = given.scene();
            map = scene.components(Picture).map(.from(read));
            if (!has_monotone) lacking = scene.components(Picture).lacks(&.{skry.String.from("blackAndWhite")});
        }

        pub fn join(camera: W.EntityId) void {
            if (map.table == null) return;
            map.apply(F.FdkPlugin.WriteCamera, .on, .from(write)) catch return;
            map.add(camera, .{ .held = .onTop }) catch {};
        }

        pub fn stop() void {
            sdk.drop(&map);
            sdk.drop(&lacking);
            putBack();
            drawn = null;
        }

        /// The game's again, before its update.
        pub fn putBack() void {
            const r = renderer();
            if (depth) |x| if (r != null and r.?.depthOfField == x.at) x.putBack();
            if (negative) |x| if (r != null and r.?.negative == x.at) x.putBack();
            if (has_monotone) if (monotone) |x| if (r != null and r.?.monotone == x.at) x.putBack();
            depth = null;
            negative = null;
            monotone = null;
        }

        fn renderer() ?*Renderer {
            const at = F.FdkPlugin.graphics_find(tag) orelse return null;
            return (at.* orelse return null).renderer;
        }

        /// While the camera's placed it's the game's, and else as that left it.
        fn read(_: W.EntityId, into: *Picture) bool {
            if (Camera(tag).placingNow()) |camera| {
                into.* = inGame(camera) orelse return false;
                return true;
            }
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            if (drawn == null) return false;
            into.* = drawn.?;
            return true;
        }

        /// Has it read as each frame's camera is placed, once its edits are on.
        pub fn note(camera: *const F.FdkPlugin.Camera(tag)) void {
            const is = inGame(camera);
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            drawn = is;
        }

        fn inGame(camera: *const F.FdkPlugin.Camera(tag)) ?Picture {
            const r = renderer() orelse return null;
            const dof = r.depthOfField orelse return null;
            const sharp = valueOf(dof, "sharp");
            var out: Picture = .{
                .depthOfField = dof.on != 0,
                .focusOnTarget = dof.focusMode == 0,
                .focusDistance = (if (dof.focusMode == 0) camera.target else dof.focus).sub(camera.eye).length(),
                .sharpRange = sharp * 2,
                .blurOver = valueOf(dof, "falloff") - sharp,
                .blur = valueOf(dof, "blur"),
            };
            if (r.negative) |x| out.negative = x.amount.now;
            if (has_monotone) if (r.monotone) |x| {
                out.blackAndWhite = x.amount.now;
            };
            return out;
        }

        fn valueOf(dof: *const DepthOfField, comptime name: []const u8) f32 {
            return if (eases) @field(dof, name).now else @field(dof, name ++ "Now");
        }

        fn set(dof: *DepthOfField, comptime name: []const u8, to: f32) void {
            if (eases) hold(&@field(dof, name), to) else @field(dof, name ++ "Now") = to;
        }

        /// There now, with no easing.
        fn hold(x: *Ease, to: f32) void {
            x.* = .{ .from = to, .to = to, .now = to, .time = 0, .elapsed = 0, .curve = x.curve };
        }

        /// Only what differs, as the game's still ease.
        fn write(_: W.EntityId, to: Picture) W.SceneError.Error!void {
            const camera = Camera(tag).placingNow() orelse return error.NotFound;
            const is = inGame(camera) orelse return error.NotFound;
            const r = renderer().?;
            if (to.negative != is.negative) if (r.negative) |x| {
                negative = negative orelse .init(x);
                hold(&x.amount, to.negative);
                negative.?.now = x.*;
            };
            if (has_monotone) if (to.blackAndWhite != is.blackAndWhite) if (r.monotone) |x| {
                monotone = monotone orelse .init(x);
                hold(&x.amount, to.blackAndWhite);
                monotone.?.now = x.*;
            };
            var rest = to;
            rest.negative = is.negative;
            rest.blackAndWhite = is.blackAndWhite;
            if (std.meta.eql(rest, is)) return;
            const dof = r.depthOfField.?;
            depth = depth orelse .init(dof);
            dof.on = @intFromBool(to.depthOfField);
            if (to.focusOnTarget != is.focusOnTarget or to.focusDistance != is.focusDistance) focus(dof, camera, to);
            const half = to.sharpRange / 2;
            if (to.blur != is.blur) set(dof, "blur", to.blur);
            if (to.sharpRange != is.sharpRange) set(dof, "sharp", half);
            if (to.sharpRange != is.sharpRange or to.blurOver != is.blurOver) set(dof, "falloff", half + to.blurOver);
            depth.?.now = dof.*;
        }

        fn focus(dof: *DepthOfField, camera: *const F.FdkPlugin.Camera(tag), to: Picture) void {
            dof.target = 0;
            dof.targetNode = 0;
            dof.focusMode = if (to.focusOnTarget) 0 else 2;
            if (to.focusOnTarget) return;
            const at: Vec3f = camera.eye.add(camera.target.sub(camera.eye).normalize().scale(to.focusDistance));
            dof.focus = at;
            if (!eases) return;
            dof.focusFrom = at;
            dof.focusTo = at;
            dof.focusTime = 0;
            dof.focusElapsed = 0;
        }
    };
}
