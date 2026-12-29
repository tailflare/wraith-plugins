//! A camera's post-processing as the engine blends it, with edits put on by our camera modifier while it's drawn.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Reflection = @import("Reflection.zig");
const Loop = @import("Loop.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = @import("skry").skry;

const gpa = sdk.allocator;
const Vec3d = @import("wraith_math").Wraith.Math.Vec3d;
const Settings = U.PostProcessSettings;
const View = U.MinimalViewInfo;

/// Each turns a kind of depth of field off at 0: cinematic, Gaussian, then the old Bokeh.
const dof_settings = [_][:0]const u8{ "DepthOfFieldFocalDistance", "DepthOfFieldNearBlurSize", "DepthOfFieldFarBlurSize", "DepthOfFieldScale" };

/// Some games' depth of field wins over ours, so this goes to 0 too.
const dof_quality = "r.DepthOfFieldQuality";

/// The engine's default, for when the game's can't be read.
const dof_quality_default = 2;

/// For depth of field turned on where the game has no distance, in centimetres.
const first_focus = 1000;

/// One of the settings that's numbers, and the bit that says it counts.
const Prop = struct {
    at: usize,
    size: u8,
    doubles: bool = false,
    override: Reflection.Bit,

    fn in(p: Prop, bytes: Bytes) []u8 {
        return bytes[p.at..][0..p.size];
    }

    /// `to` goes toward `from` by `w`.
    fn blend(p: Prop, to: Bytes, from: [*]const u8, w: f32) void {
        if (p.doubles) lerp(f64, p.in(to), from[p.at..][0..p.size], w) else lerp(f32, p.in(to), from[p.at..][0..p.size], w);
    }
};

/// Laid out as the engine's `PostProcessSettings`, with only what `props` are.
const Bytes = []align(16) u8;

/// A camera's, blended and with its edits.
const Copy = struct {
    bytes: Bytes,

    /// Which `blended` it's from.
    round: u64 = 0,

    /// Depth of field's turned off, over any distance.
    is_off: bool = false,

    fn settings(x: *const Copy) *Settings {
        return @ptrCast(x.bytes.ptr);
    }
};

const Volume = union(enum) {
    actor: *U.PostProcessVolume,
    component: *U.PostProcessComponent,
};

const Listed = struct { volume: Volume, priority: f32 = 0 };

var ue: *const Reflection = undefined;
var map: W.ComponentMap(U.CameraLook) = .none;
var finding: Skry.Owned = .none;
var props: std.ArrayList(Prop) = .empty;

/// The settings' size.
var size: usize = 0;

/// Cameras have it. Read on any thread.
var ready: bool = false;

/// `BlueprintModifyPostProcess`, or 0.
var modify: usize = 0;

/// `PostProcessVolume` and `PostProcessComponent`, or 0.
var volume_classes: [2]usize = @splat(0);

// Game thread only, like everything below

/// The scene's, by priority, as of Scene's `listed`.
var volumes: std.ArrayList(Listed) = .empty;

var volumes_of: ?u64 = null;

/// With no volumes, once the engine's handed us its defaults.
var defaults: ?Bytes = null;

/// The last one drawn, and from where.
var drawn: ?W.EntityId = null;

var drawn_from: Vec3d = .init(0, 0, 0);

/// What the game blended for the drawn one.
var blended: ?Bytes = null;

/// Goes up as it's blended again.
var round: u64 = 0;

/// It's from before the camera was last placed.
var is_old: bool = true;

/// Cameras' that are read or edited.
var copies: std.AutoHashMapUnmanaged(W.EntityId, Copy) = .empty;

/// The game's depth of field quality while ours is 0.
var quality_was: ?i32 = null;

/// After `Camera.start`, with `CameraModifier`.
pub fn start(api: W.Api, reflection: *const Reflection, modifier_class: usize) void {
    ue = reflection;
    const P = U.Camera.ModifyPostProcess;
    if (modifier_class != 0 and P.PostProcessBlendWeight_place_find() != null and P.PostProcessSettings_place_find() != null)
        modify = ue.functionNamed(modifier_class, "BlueprintModifyPostProcess") orelse 0;
    var found: [3]usize = undefined;
    ue.findIn("/Script/Engine", &.{ "PostProcessSettings", "PostProcessVolume", "PostProcessComponent" }, &found);
    volume_classes = found[1..].*;
    if (modify != 0 and found[0] != 0) listProps(found[0]) catch return sdk.log.write(.warn, "Out of memory for the camera's post-processing", .{});
    if (props.items.len == 0) return sdk.log.write(.info, "Unreal's camera has no post-processing to change", .{});
    sdk.log.write(.info, "Unreal's post-processing has {d} settings to change", .{props.items.len});
    const scene = api.scene();
    finding = scene.objects(Settings).find(.from(settingsOf));
    map = scene.components(U.CameraLook).map(.none);
    if (map.table != null) follow() catch |err| sdk.log.write(.warn, "The camera's post-processing can't be changed: {s}", .{sdk.log.explain(err)});
    @atomicStore(bool, &ready, true, .release);
}

/// On from the camera to its post-processing, which comes right after.
fn follow() W.SceneError.Error!void {
    try map.apply(U.WriteCamera, .on, .none);
    try map.rollback(U.WriteCamera, .before, .none);
}

/// Each that's numbers and can be overridden.
fn listProps(class: usize) error{OutOfMemory}!void {
    size = @intCast(@max(ue.structSize(class) orelse return, 0));
    var field = ue.firstField(class);
    while (field) |f| : (field = ue.nextField(f)) {
        var p = numbersOf(f) orelse continue;
        if (p.at + p.size > size) continue;
        var buffer: [Reflection.Names.text_most]u8 = undefined;
        var flag: [Reflection.Names.text_most + 16]u8 = undefined;
        const name = ue.fieldName(f, &buffer) orelse continue;
        p.override = ue.bitOf(class, std.fmt.bufPrint(&flag, "bOverride_{s}", .{name}) catch continue) orelse continue;
        if (p.override.offset < size) try props.append(gpa, p);
    }
}

fn numbersOf(field: usize) ?Prop {
    var buffer: [Reflection.Names.text_most]u8 = undefined;
    const kind = ue.fieldKind(field, &buffer) orelse return null;
    const is_struct = std.mem.eql(u8, kind, "StructProperty");
    if (!is_struct and !std.mem.eql(u8, kind, "FloatProperty")) return null;
    const p = ue.property(field) orelse return null;
    if (p.offset < 0 or p.count != 1) return null;
    var out: Prop = .{ .at = @intCast(p.offset), .size = 4, .override = undefined };
    if (!is_struct) return out;
    const name = ue.nameOf(p.type orelse return null, &buffer) orelse return null;
    const is_color = std.mem.eql(u8, name, "LinearColor");
    const n: u8 = if (is_color or std.mem.eql(u8, name, "Vector4")) 4 else if (std.mem.eql(u8, name, "Vector")) 3 else if (std.mem.eql(u8, name, "Vector2D")) 2 else return null;
    out.doubles = !is_color and ue.layout.doubles;
    out.size = n * @as(u8, if (out.doubles) 8 else 4);
    return if (p.size >= out.size) out else null;
}

/// Has `entity`, a camera, show its settings.
pub fn add(entity: W.EntityId) void {
    if (@atomicLoad(bool, &ready, .acquire) and map.table != null) map.add(entity, .{ .held = .onTop }) catch {};
}

fn canSetQuality() bool {
    return U.KismetSystemLibrary.ExecuteConsoleCommand_find() != null;
}

/// Before `Camera.stop`, as the game's own goes back on the game thread.
pub fn stop(api: W.Api) void {
    @atomicStore(bool, &ready, false, .release);
    sdk.drop(&map);
    sdk.drop(&finding);
    api.tasks().within(W.Update, .after, .from(leave)) catch |err| if (quality_was != null)
        sdk.log.write(.warn, "The game's depth of field is left off, as {t}", .{err});
    var each = copies.valueIterator();
    while (each.next()) |x| gpa.free(x.bytes);
    copies.clearAndFree(gpa);
    for ([_]*?Bytes{ &defaults, &blended }) |x| {
        if (x.*) |bytes| gpa.free(bytes);
        x.* = null;
    }
    is_old = true;
    drawn = null;
    volumes.clearAndFree(gpa);
    volumes_of = null;
    volume_classes = @splat(0);
    props.clearAndFree(gpa);
    modify = 0;
    quality_was = null;
}

fn leave() void {
    setQuality(Scene.worldNow(), false);
}

// Drawing it

/// `camera` is about to be drawn from `from`, and its last edits are off. Game thread only.
pub fn prepare(camera: W.EntityId, from: Vec3d) void {
    drawn = camera;
    drawn_from = from;
    is_old = true;
}

/// `UnrealPlugin.Api.settings`. Any camera has the drawn one's but for its edits.
pub fn settingsOf(camera: W.EntityId) ?*Settings {
    if (!@atomicLoad(bool, &ready, .acquire) or !Loop.onGameThread() or drawn == null) return null;
    if (is_old and !blendNow()) return null;
    const got = copies.getOrPut(gpa, camera) catch return null;
    const x = got.value_ptr;
    if (!got.found_existing) x.* = .{ .bytes = made() orelse {
        _ = copies.remove(camera);
        return null;
    } };
    if (x.round != round) {
        @memcpy(x.bytes, blended.?);
        x.round = round;
        x.is_off = false;
    }
    return x.settings();
}

fn made() ?Bytes {
    const bytes = gpa.alignedAlloc(u8, .@"16", size) catch return null;
    @memset(bytes, 0);
    return bytes;
}

/// The drawn one's, if it's been read or edited since it was placed.
fn copyNow() ?*Copy {
    const x = copies.getPtr(drawn orelse return null) orelse return null;
    return if (!is_old and x.round == round) x else null;
}

/// After our modifier's called, right after its camera. Game thread only.
pub fn called(function: usize, params: ?*anyopaque) void {
    if (function != modify or modify == 0 or !@atomicLoad(bool, &ready, .acquire)) return;
    const at: *U.Camera.ModifyPostProcess = @ptrCast(params orelse return);
    if (defaults == null) takeDefaults(at.PostProcessSettings());
    if (putChanged(at.PostProcessSettings(), copyNow() orelse return)) at.PostProcessBlendWeight_set(1);
}

/// What `from` has changed of the game's, with its overrides. False if that's nothing.
fn putChanged(settings: *Settings, from: *Copy) bool {
    if (from.is_off) inline for (dof_settings) |name| if (@field(Settings, name ++ "_place_find")() != null) @field(Settings, name ++ "_set")(from.settings(), 0);
    const to: [*]u8 = @ptrCast(settings);
    var any = false;
    for (props.items) |p| {
        const now = p.in(from.bytes);
        if (std.mem.eql(u8, now, p.in(blended.?))) continue;
        @memcpy(to[p.at..][0..p.size], now);
        to[p.override.offset] |= p.override.mask;
        any = true;
    }
    return any;
}

/// After the scene's look, game thread.
pub fn step(world: *U.World) void {
    setQuality(world, if (copyNow()) |x| x.is_off else false);
}

fn setQuality(world: ?*U.World, off: bool) void {
    if (off == (quality_was != null) or !canSetQuality()) return;
    var buffer: [64]u8 = undefined;
    const to: i32 = if (off) 0 else quality_was.?;
    const was = if (off) variableOf(dof_quality) orelse dof_quality_default else 0;
    const command = std.fmt.bufPrint(&buffer, "{s} {d}", .{ dof_quality, to }) catch return;
    U.KismetSystemLibrary.ExecuteConsoleCommand(@ptrCast(world), .from(command), null).check() catch return;
    quality_was = if (off) was else null;
}

// What the engine blends

/// The game's, as the engine blends it for the view: volumes by priority, then the camera's. False till it's drawn once.
fn blendNow() bool {
    const from = defaults orelse return false;
    const view = @import("Camera.zig").viewNow() orelse return false;
    const to = blended orelse made() orelse return false;
    blended = to;
    @memcpy(to, from);
    listVolumes();
    for (volumes.items) |*v| switch (v.volume) {
        inline else => |x| if (isLive(v.volume)) over(to, x.Settings(), weightOf(v.volume)),
    };
    if (View.PostProcessBlendWeight_place_find() != null and View.PostProcessSettings_place_find() != null)
        over(to, view.PostProcessSettings(), view.PostProcessBlendWeight());
    is_old = false;
    round += 1;
    return true;
}

/// The overridden ones of `settings`, by `weight`.
fn over(to: Bytes, settings: *Settings, weight: f32) void {
    if (!(weight > 0)) return;
    const from: [*]const u8 = @ptrCast(settings);
    for (props.items) |p| if (from[p.override.offset] & p.override.mask != 0) p.blend(to, from, @min(weight, 1));
}

fn lerp(comptime F: type, to: []u8, from: []const u8, w: f32) void {
    for (std.mem.bytesAsSlice(F, to), std.mem.bytesAsSlice(F, from)) |*x, y| x.* += (y - x.*) * w;
}

fn isLive(v: Volume) bool {
    const at, const class = switch (v) {
        .actor => |x| .{ @intFromPtr(x), volume_classes[0] },
        .component => |x| .{ @intFromPtr(x), volume_classes[1] },
    };
    return ue.objects.isObjectPlain(at) and ue.isLive(at, class);
}

/// Less outside it, by how far, as the engine has it.
fn weightOf(v: Volume) f32 {
    switch (v) {
        inline else => |x| {
            if (!x.bEnabled()) return 0;
            if (x.bUnbound()) return x.BlendWeight();
            const shape = (if (v == .actor) U.Actor.RootComponent(@ptrCast(x)) else U.SceneComponent.AttachParent(@ptrCast(x))) orelse return 0;
            var nearest: Vec3d = .init(0, 0, 0);
            const away = U.PrimitiveComponent.GetClosestPointOnCollision(@ptrCast(shape), drawn_from, &nearest, .from("None")).get() catch return 0;
            return faded(x.BlendWeight(), away, x.BlendRadius());
        },
    }
}

/// `away` is under 0 for a shape that can't say.
fn faded(weight: f32, away: f32, radius: f32) f32 {
    if (away < 0) return 0;
    if (away == 0) return weight;
    return if (away < radius) weight * (1 - away / radius) else 0;
}

/// Only looks again once the scene's changed.
fn listVolumes() void {
    const now = Scene.listed();
    if (volumes_of == null or volumes_of.? != now) {
        volumes.clearRetainingCapacity();
        list(U.PostProcessVolume, "actor", volume_classes[0]) catch return;
        list(U.PostProcessComponent, "component", volume_classes[1]) catch return;
        volumes_of = now;
    }
    // A game can change it any time
    for (volumes.items) |*v| v.priority = if (!isLive(v.volume)) 0 else switch (v.volume) {
        inline else => |x| x.Priority(),
    };
    std.sort.insertion(Listed, volumes.items, {}, struct {
        fn less(_: void, a: Listed, b: Listed) bool {
            return a.priority < b.priority;
        }
    }.less);
}

fn list(comptime T: type, comptime kind: []const u8, class: usize) error{OutOfMemory}!void {
    if (class == 0) return;
    inline for (.{ "Settings", "Priority", "BlendRadius", "BlendWeight", "bEnabled", "bUnbound" }) |name| if (@field(T, name ++ "_place_find")() == null) return;
    var found: std.ArrayList(usize) = .empty;
    defer found.deinit(gpa);
    try Scene.every(gpa, class, &found);
    for (found.items) |at| try volumes.append(gpa, .{ .volume = @unionInit(Volume, kind, @ptrFromInt(at)) });
}

/// A console variable's value, which Unreal gives from 4.22.
fn variableOf(name: []const u8) ?i32 {
    if (U.KismetSystemLibrary.GetConsoleVariableIntValue_find() == null) return null;
    return U.KismetSystemLibrary.GetConsoleVariableIntValue(.from(name)).get() catch null;
}

/// From our modifier's params, before anything's put in them.
fn takeDefaults(settings: *Settings) void {
    const out = made() orelse return;
    const from: [*]const u8 = @ptrCast(settings);
    for (props.items) |p| @memcpy(p.in(out), from[p.at..][0..p.size]);
    const to: *Settings = @ptrCast(out.ptr);
    // A project can turn these off
    if (Settings.BloomIntensity_place_find() != null and variableOf("r.DefaultFeature.Bloom") == 0) to.BloomIntensity_set(0);
    if (Settings.MotionBlurAmount_place_find() != null and variableOf("r.DefaultFeature.MotionBlur") == 0) to.MotionBlurAmount_set(0);
    defaults = out;
}

// `CameraLook`'s that aren't a number of their own

comptime {
    for (.{ "Saturation", "Contrast", "Gamma", "Gain" }, .{ "saturation", "contrast", "gamma", "gain" }) |name, field| {
        const All = AllOf("Color" ++ name);
        @field(Settings, field).give(All.get);
        @field(Settings, "set" ++ name).give(All.set);
    }
    Settings.depthOfField.give(depthOfField);
    Settings.setDepthOfField.give(setDepthOfField);
}

/// A `Vector4`'s w, which is all of it. Older Unreals have a `Vector` in its place.
fn AllOf(comptime name: []const u8) type {
    return struct {
        fn at(settings: *Settings) ?*anyopaque {
            const place = @field(Settings, name ++ "_place_find")() orelse return null;
            const is_whole = for (props.items) |p| {
                if (p.at == place.offset) break p.size == @as(u8, if (p.doubles) 32 else 16);
            } else false;
            return if (is_whole) @field(Settings, name)(settings) else null;
        }

        fn get(settings: *Settings) callconv(.c) skry.Opt(f32) {
            return .from(@as(?f32, @floatCast(ue.vector(4, at(settings) orelse return .none)[3])));
        }

        fn set(settings: *Settings, to: f32) callconv(.c) void {
            const v = at(settings) orelse return;
            var all = ue.vector(4, v);
            all[3] = to;
            ue.setVector(4, v, all);
        }
    };
}

fn depthOfField(settings: *Settings) callconv(.c) skry.Opt(bool) {
    if (Settings.DepthOfFieldFocalDistance_place_find() != null) return .from(@as(?bool, settings.DepthOfFieldFocalDistance() > 0));
    return if (canSetQuality()) .from(@as(?bool, false)) else .none;
}

fn setDepthOfField(settings: *Settings, to: bool) callconv(.c) void {
    var each = copies.valueIterator();
    while (each.next()) |x| if (x.settings() == settings) {
        x.is_off = !to;
    };
    if (to and Settings.DepthOfFieldFocalDistance_place_find() != null and settings.DepthOfFieldFocalDistance() <= 0) settings.DepthOfFieldFocalDistance_set(first_focus);
}

const tests = struct {
    const testing = std.testing;

    test "settings blend by weight, and only what's changed goes in, with its override" {
        const at = [_]Prop{
            .{ .at = 16, .size = 4, .override = .{ .offset = 0, .mask = 1 } },
            .{ .at = 32, .size = 16, .override = .{ .offset = 0, .mask = 2 } },
            .{ .at = 64, .size = 32, .doubles = true, .override = .{ .offset = 1, .mask = 4 } },
        };
        try props.appendSlice(testing.allocator, &at);
        defer props.clearAndFree(testing.allocator);
        var game: [96]u8 align(16) = @splat(0);
        var now: [96]u8 align(16) = @splat(0);
        std.mem.bytesAsValue(f32, game[16..20]).* = 3;
        std.mem.bytesAsValue([4]f32, game[32..48]).* = .{ 1, 2, 3, 4 };
        std.mem.bytesAsValue([4]f64, game[64..96]).* = .{ 1, 2, 3, 8 };
        game[0] = 1;
        game[1] = 4;
        over(&now, @ptrCast(&game), 0.5);
        try testing.expectEqual(1.5, std.mem.bytesToValue(f32, now[16..20]));
        // Not overridden
        try testing.expectEqual([4]f32{ 0, 0, 0, 0 }, std.mem.bytesToValue([4]f32, now[32..48]));
        try testing.expectEqual([4]f64{ 0.5, 1, 1.5, 4 }, std.mem.bytesToValue([4]f64, now[64..96]));
        over(&now, @ptrCast(&game), 0);
        try testing.expectEqual(1.5, std.mem.bytesToValue(f32, now[16..20]));

        blended = &now;
        defer blended = null;
        var edited: [96]u8 align(16) = now;
        var copy: Copy = .{ .bytes = &edited };
        var params: [96]u8 align(16) = @splat(0);
        try testing.expect(!putChanged(@ptrCast(&params), &copy));
        try testing.expectEqual(0, params[0] | params[1]);
        std.mem.bytesAsValue([4]f32, edited[32..48])[3] = 0.25;
        try testing.expect(putChanged(@ptrCast(&params), &copy));
        try testing.expectEqual(2, params[0]);
        try testing.expectEqual(0, params[1]);
        try testing.expectEqual([4]f32{ 0, 0, 0, 0.25 }, std.mem.bytesToValue([4]f32, params[32..48]));
        try testing.expectEqual(0, std.mem.bytesToValue(f32, params[16..20]));
    }

    test "a volume fades outside it" {
        try testing.expectEqual(0.8, faded(0.8, 0, 100));
        try testing.expectEqual(0.5, faded(1, 50, 100));
        try testing.expectEqual(0, faded(1, 100, 100));
        try testing.expectEqual(0, faded(1, 5, 0));
        try testing.expectEqual(0, faded(1, -1, 100));
    }
};

test {
    _ = tests;
}
