//! Each camera's `CameraLens`, by its `Maps`, and its `CameraLook`, a global volume of ours that only counts while it's drawn.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Added = @import("Added.zig");
const Camera = @import("Camera.zig");
const Engine = @import("Engine.zig");
const Loop = @import("Loop.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const skry = @import("skry").skry;
const rt = @import("skry_rt_zig");
const U = @import("unityplugin").UnityPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const Value = W.ManagedValue;
const V = Value.Value;
const gpa = sdk.allocator;

pub const Reads = enum { post_render, begin_camera, end_camera };

/// A pipeline with volumes, and what it calls their parts.
const Pipeline = struct {
    name: []const u8,

    /// Its effects' namespace.
    space: []const u8,

    volume: []const u8,

    /// Adds an effect to a profile, by its `System.Type`.
    add: []const u8,

    /// `add` also takes whether to override all of it.
    add_takes_all: bool = true,

    /// A parameter's value, and whether it overrides.
    value: []const u8 = "m_Value",
    overrides: []const u8 = "m_OverrideState",

    /// The camera's component with the layers it takes volumes from, and that field.
    camera_data: []const u8,
    layers: []const u8,

    /// What gives a camera that has its own stack.
    camera_stack: ?[]const u8 = null,

    /// Which call comes between reading a camera's volumes and the next one's.
    reads: Reads,

    /// Post-Processing v2, whose effects are off till their `enabled` is set.
    is_v2: bool = false,

    fn className(p: *const Pipeline, buffer: []u8, effect: []const u8) ?[]const u8 {
        return std.fmt.bufPrint(buffer, "{s}.{s}", .{ p.space, effect }) catch null;
    }

    fn valueIn(p: *const Pipeline, param: W.ManagedHold) ?V {
        if (param.table == null) return null;
        const runtime = (Engine.current() orelse return null).runtime;
        return (runtime.get(param.address(), p.value) catch return null).get();
    }

    /// The stack volumes blend to, or v2's layer on `camera`.
    fn blendedFor(p: *const Pipeline, runtime: W.ManagedRuntime, camera: Handle) !W.ManagedHold {
        if (p.is_v2) {
            const data = try p.dataOf(runtime, camera);
            if (data == .none) return error.NoPostProcessLayer;
            const pinned = data.pin();
            defer pinned.release();
            return runtime.hold(if (pinned.at == 0) return error.NotFound else pinned.at);
        }
        if (p.camera_stack) |of| hdrp: {
            const pinned = camera.pin();
            defer pinned.release();
            if (pinned.at == 0) break :hdrp;
            const got = runtime.invoke(of, &.{ .of(.{ .object = pinned.at }), .of(.{ .integer = 0 }) }) catch break :hdrp;
            const its = runtime.hold(objectOf(got) orelse break :hdrp) catch break :hdrp;
            defer its.drop();
            const stack = runtime.invoke("UnityEngine.Rendering.HighDefinition.HDCamera:get_volumeStack", &.{.of(.{ .object = its.address() })}) catch break :hdrp;
            return runtime.hold(objectOf(stack) orelse break :hdrp);
        }
        const manager = try runtime.hold(objectOf(try runtime.invoke("UnityEngine.Rendering.VolumeManager:get_instance", &.{})) orelse return error.NotFound);
        defer manager.drop();
        return runtime.hold(objectOf(try runtime.invoke("UnityEngine.Rendering.VolumeManager:get_stack", &.{.of(.{ .object = manager.address() })})) orelse return error.NotFound);
    }

    fn effectIn(p: *const Pipeline, runtime: W.ManagedRuntime, of: W.ManagedHold, name: []const u8) !W.ManagedHold {
        var buffer: [160]u8 = undefined;
        const t = try runtime.typeObject(p.className(&buffer, name) orelse return error.NotFound);
        const args = [_]Value{ .of(.{ .object = of.address() }), .of(.{ .object = t }) };
        if (!p.is_v2) return runtime.hold(objectOf(try runtime.invoke("UnityEngine.Rendering.VolumeStack:GetComponent(System.Type)", &args)) orelse return error.NotFound);
        const bundle = try runtime.hold(objectOf(try runtime.invoke("UnityEngine.Rendering.PostProcessing.PostProcessLayer:GetBundle(System.Type)", &args)) orelse return error.NotFound);
        defer bundle.drop();
        return runtime.hold(objectOf(try runtime.invoke("UnityEngine.Rendering.PostProcessing.PostProcessBundle:get_settings", &.{.of(.{ .object = bundle.address() })})) orelse return error.NotFound);
    }

    /// `camera`'s component of the pipeline's, or none.
    fn dataOf(p: *const Pipeline, runtime: W.ManagedRuntime, camera: Handle) !Handle {
        const t = try runtime.typeObject(p.camera_data);
        return Handle.from(try camera.invoke("UnityEngine.Component:GetComponent(System.Type)", .{V{ .object = t }}));
    }

    /// The lowest layer `camera` takes volumes from, or the default one if it doesn't say.
    fn layerOf(p: *const Pipeline, camera: Handle) !i64 {
        const runtime = (Engine.current() orelse return 0).runtime;
        const data = p.dataOf(runtime, camera) catch return 0;
        if (data == .none) return if (p.is_v2) error.NoPostProcessLayer else 0;
        const pinned = data.pin();
        defer pinned.release();
        if (pinned.at == 0) return 0;
        const at = objectOf(runtime.get(pinned.at, p.layers) catch return 0) orelse return 0;
        const mask = @as(*align(1) const u32, @ptrFromInt(at)).*;
        if (mask == 0) return error.NoVolumeLayers;
        return @ctz(mask);
    }

    /// Whether `camera`'s own switch has URP do any post-processing, to log.
    fn switchOf(p: *const Pipeline, runtime: W.ManagedRuntime, camera: Handle) []const u8 {
        const data = p.dataOf(runtime, camera) catch return "unknown";
        if (data == .none) return "unset";
        const pinned = data.pin();
        defer pinned.release();
        if (pinned.at == 0) return "unknown";
        const x = (runtime.get(pinned.at, "m_RenderPostProcessing") catch return "unknown").get() orelse return "unknown";
        return if (x == .flag) (if (x.flag) "on" else "off") else "unknown";
    }

    /// The highest priority of the game's volumes, or 0.
    fn highest(p: *const Pipeline, runtime: W.ManagedRuntime, ours: Handle) f64 {
        var found: std.ArrayList(Handle) = .empty;
        defer found.deinit(gpa);
        Scene.every(gpa, p.volume, &found) catch return 0;
        var top: f64 = 0;
        for (found.items) |h| {
            if (h == ours) continue;
            const pinned = h.pin();
            defer pinned.release();
            if (pinned.at == 0) continue;
            const value = runtime.get(pinned.at, "priority") catch runtime.get(pinned.at, "m_Priority") catch continue;
            if (value.get()) |x| if (x == .number) {
                top = @max(top, x.number);
            };
        }
        return top;
    }

    /// By its property, which newer pipelines have over a private field, else the field.
    fn setVolume(p: *const Pipeline, runtime: W.ManagedRuntime, at: usize, comptime name: []const u8, value: V) !void {
        var buffer: [128]u8 = undefined;
        if (runtime.invoke(try std.fmt.bufPrint(&buffer, "{s}:set_{s}", .{ p.volume, name }), &.{ .of(.{ .object = at }), .of(value) })) |_| return else |_| {}
        return runtime.set(at, name, .of(value));
    }

    /// A parameter of an effect's, which overrides if it's given a value.
    fn setParam(p: *const Pipeline, runtime: W.ManagedRuntime, effect: usize, name: []const u8, to: ?V) !void {
        const hold = try runtime.hold(objectOf(try runtime.get(effect, name)) orelse return error.NotFound);
        defer hold.drop();
        if (to) |x| try runtime.set(hold.address(), p.value, .of(x));
        try runtime.set(hold.address(), p.overrides, .of(.{ .flag = to != null }));
    }
};

const pipelines = [_]Pipeline{
    .{
        .name = "URP",
        .space = "UnityEngine.Rendering.Universal",
        .volume = "UnityEngine.Rendering.Volume",
        .add = "UnityEngine.Rendering.VolumeProfile:Add",
        .camera_data = "UnityEngine.Rendering.Universal.UniversalAdditionalCameraData",
        .layers = "m_VolumeLayerMask",
        .reads = .end_camera,
    },
    .{
        .name = "HDRP",
        .space = "UnityEngine.Rendering.HighDefinition",
        .volume = "UnityEngine.Rendering.Volume",
        .add = "UnityEngine.Rendering.VolumeProfile:Add",
        .camera_data = "UnityEngine.Rendering.HighDefinition.HDAdditionalCameraData",
        .layers = "volumeLayerMask",
        .reads = .begin_camera,
        .camera_stack = "UnityEngine.Rendering.HighDefinition.HDCamera:GetOrCreate",
    },
    .{
        .name = "Post-Processing v2",
        .space = "UnityEngine.Rendering.PostProcessing",
        .volume = "UnityEngine.Rendering.PostProcessing.PostProcessVolume",
        .add = "UnityEngine.Rendering.PostProcessing.PostProcessProfile:AddSettings",
        .add_takes_all = false,
        .value = "value",
        .overrides = "overrideState",
        .camera_data = "UnityEngine.Rendering.PostProcessing.PostProcessLayer",
        .layers = "volumeLayer",
        .reads = .post_render,
        .is_v2 = true,
    },
};

/// An effect's parameter, and what ours is multiplied by for it.
const Param = struct {
    effect: []const u8,
    field: []const u8,
    scale: f32 = 1,

    /// Another one set too, for a mode where `field` does nothing.
    also: ?[]const u8 = null,
    also_scale: f32 = 1,
};

/// A field of `CameraLook`, and where URP and HDRP have it, then v2.
const Item = struct {
    name: []const u8,
    srp: Param,
    v2: Param,

    fn in(x: *const Item, p: *const Pipeline) *const Param {
        return if (p.is_v2) &x.v2 else &x.srp;
    }
};

const items = [_]Item{
    // v2 has exposure only in HDR, and brightness only in LDR
    .{ .name = "exposure", .srp = .{ .effect = "ColorAdjustments", .field = "postExposure" }, .v2 = .{ .effect = "ColorGrading", .field = "postExposure", .also = "brightness", .also_scale = 20 } },
    .{ .name = "temperature", .srp = .{ .effect = "WhiteBalance", .field = "temperature" }, .v2 = .{ .effect = "ColorGrading", .field = "temperature" } },
    .{ .name = "tint", .srp = .{ .effect = "WhiteBalance", .field = "tint" }, .v2 = .{ .effect = "ColorGrading", .field = "tint" } },
    .{ .name = "saturation", .srp = .{ .effect = "ColorAdjustments", .field = "saturation" }, .v2 = .{ .effect = "ColorGrading", .field = "saturation" } },
    .{ .name = "contrast", .srp = .{ .effect = "ColorAdjustments", .field = "contrast" }, .v2 = .{ .effect = "ColorGrading", .field = "contrast" } },
    .{ .name = "hue", .srp = .{ .effect = "ColorAdjustments", .field = "hueShift" }, .v2 = .{ .effect = "ColorGrading", .field = "hueShift" } },
    .{ .name = "vignette", .srp = .{ .effect = "Vignette", .field = "intensity" }, .v2 = .{ .effect = "Vignette", .field = "intensity" } },
    .{ .name = "bloom", .srp = .{ .effect = "Bloom", .field = "intensity" }, .v2 = .{ .effect = "Bloom", .field = "intensity" } },
    .{ .name = "filmGrain", .srp = .{ .effect = "FilmGrain", .field = "intensity" }, .v2 = .{ .effect = "Grain", .field = "intensity" } },
    .{ .name = "chromaticAberration", .srp = .{ .effect = "ChromaticAberration", .field = "intensity" }, .v2 = .{ .effect = "ChromaticAberration", .field = "intensity" } },
    // v2's is the shutter's angle
    .{ .name = "motionBlur", .srp = .{ .effect = "MotionBlur", .field = "intensity" }, .v2 = .{ .effect = "MotionBlur", .field = "shutterAngle", .scale = 360 } },
    .{ .name = "lensDistortion", .srp = .{ .effect = "LensDistortion", .field = "intensity" }, .v2 = .{ .effect = "LensDistortion", .field = "intensity", .scale = 100 } },
    .{ .name = "focusDistance", .srp = .{ .effect = "DepthOfField", .field = "focusDistance" }, .v2 = .{ .effect = "DepthOfField", .field = "focusDistance" } },
    .{ .name = "aperture", .srp = .{ .effect = "DepthOfField", .field = "aperture" }, .v2 = .{ .effect = "DepthOfField", .field = "aperture" } },
    .{ .name = "focalLength", .srp = .{ .effect = "DepthOfField", .field = "focalLength" }, .v2 = .{ .effect = "DepthOfField", .field = "focalLength" } },
};

const depth_of_field = "DepthOfField";

/// URP's `mode` as Bokeh, and HDRP's `focusMode` as Manual.
const focus_on = 2;

/// Unless one of the game's is higher.
const lowest_priority = 10_000;

/// The parameters the game's volumes blend to, as long as it's the same stack.
const Blended = struct {
    of: W.ManagedHold = .none,
    params: [items.len]W.ManagedHold = @splat(.none),

    /// The mode, or v2's switch.
    dof: W.ManagedHold = .none,

    fn drop(x: *Blended) void {
        for (&x.params) |*h| sdk.drop(h);
        sdk.drop(&x.of);
        sdk.drop(&x.dof);
    }
};

const Effect = struct { name: []const u8, hold: W.ManagedHold };

/// What a camera's edits are on.
const Volume = struct {
    object: Handle,
    id: u64,

    /// The Camera it's for, and that's id.
    camera: Handle,

    camera_id: u64,
    on: bool = false,
    holds: [3]W.ManagedHold = @splat(.none),
    effects: std.ArrayList(Effect) = .empty,

    /// What's on it.
    values: [items.len]?f32 = @splat(null),
    dof: ?bool = null,

    /// What the game had under those.
    under: [items.len]f32 = @splat(0),
    dof_under: bool = false,

    const held_object = 0;
    const held_volume = 1;
    const held_profile = 2;

    /// The effect on our profile, added if it isn't there.
    fn effectOf(v: *Volume, runtime: W.ManagedRuntime, p: *const Pipeline, name: []const u8) !usize {
        for (v.effects.items) |x| if (std.mem.eql(u8, x.name, name)) return x.hold.address();
        try v.effects.ensureUnusedCapacity(gpa, 1);
        var buffer: [160]u8 = undefined;
        const t = try runtime.typeObject(p.className(&buffer, name) orelse return error.NotFound);
        const args = [_]Value{ .of(.{ .object = v.holds[Volume.held_profile].address() }), .of(.{ .object = t }), .of(.{ .flag = false }) };
        const got = try runtime.invoke(p.add, args[0..if (p.add_takes_all) 3 else 2]);
        const hold = try runtime.hold(objectOf(got) orelse return error.NotFound);
        v.effects.appendAssumeCapacity(.{ .name = name, .hold = hold });
        if (p.is_v2) try p.setParam(runtime, hold.address(), "enabled", .{ .flag = true });
        return hold.address();
    }

    /// By its weight, which is read each time a camera's drawn.
    fn turn(v: *Volume, runtime: W.ManagedRuntime, on: bool) void {
        runtime.set(v.holds[Volume.held_volume].address(), "weight", .of(.{ .number = if (on) 1 else 0 })) catch {};
        v.on = on;
    }

    /// Ours, or the game's again for null.
    fn setItem(v: *Volume, runtime: W.ManagedRuntime, p: *const Pipeline, param: *const Param, to: ?f32) !void {
        const effect = try v.effectOf(runtime, p, param.effect);
        try p.setParam(runtime, effect, param.field, if (to) |x| .{ .number = x * param.scale } else null);
        // Not every version has it
        if (param.also) |name| p.setParam(runtime, effect, name, if (to) |x| .{ .number = std.math.clamp(x * param.also_scale, -100, 100) } else null) catch {};
    }

    /// URP and HDRP's shows once its mode is on, and v2's by the effect's own switch.
    fn setDof(v: *Volume, runtime: W.ManagedRuntime, p: *const Pipeline, to: ?bool) !void {
        const effect = try v.effectOf(runtime, p, depth_of_field);
        if (p.is_v2) return p.setParam(runtime, effect, "enabled", if (to) |on| .{ .flag = on } else null);
        const mode: ?V = if (to) |on| .{ .integer = if (on) focus_on else 0 } else null;
        p.setParam(runtime, effect, "mode", mode) catch return p.setParam(runtime, effect, "focusMode", mode);
    }
};

var api: W.Api = .none;
var scene: W.Scene = .none;
var looks: W.Components(U.CameraLook) = .none;
var lenses: W.Components(U.CameraLens) = .none;

var look_map: W.ComponentMap(U.CameraLook) = .none;
var lens_map: W.ComponentMap(U.CameraLens) = .none;

/// What finds lenses, and each one's lacking fields.
var finding: Skry.Owned = .none;

var lacking: [2]Skry.Owned = @splat(.none);

/// Cameras have it. Read on the main thread.
var ready: bool = false;

// The main thread's, once started

var pipeline: ?*const Pipeline = null;

/// Items this Unity has, and will set.
var has: [items.len]bool = @splat(false);

var blended: Blended = .{};

/// Said once.
var cant_read: bool = false;

/// By their entities.
var volumes: std.array_hash_map.Auto(W.EntityId, Volume) = .empty;

/// v2 has the call that has it blend again.
var can_tell: bool = true;

/// After Scene's started.
pub fn start(given: W.Api) void {
    if (!Scene.following()) return;
    api = given;
    scene = given.scene();
    findPipeline();
    if (pipeline == null and !hasOrtho() and !hasNear()) return sdk.log.write(.info, "This Unity's cameras have no settings to change", .{});
    if (pipeline != null) {
        looks = scene.components(U.CameraLook);
        look_map = looks.map(.from(read));
        // Blended again each frame, so nothing's put back
        if (look_map.table != null) (if (Loop.draws()) look_map.apply(U.WriteCamera, .before, .from(apply)) else look_map.apply(W.Update, .after, .from(apply))) catch |err|
            sdk.log.write(.warn, "Post-processing can't be changed: {s}", .{sdk.log.explain(err)});
    }
    if (hasOrtho() or hasNear()) {
        lenses = scene.components(U.CameraLens);
        finding = scene.objects(U.Camera).find(.from(cameraOf));
        lens_map = lenses.map(.none);
        if (lens_map.table != null) Loop.applyDrawn(lens_map, null) catch |err| sdk.log.write(.warn, "Cameras' lenses can't be changed: {s}", .{sdk.log.explain(err)});
    }
    sayLacking();
    @atomicStore(bool, &ready, true, .release);
    // Those Scene found before now. It adds the rest
    const all = Scene.allCameras(gpa) catch return sdk.log.write(.warn, "Out of memory for the cameras' settings", .{});
    defer gpa.free(all);
    for (all) |c| add(c.entity);
}

/// Has `entity`, a camera, show its settings.
pub fn add(entity: W.EntityId) void {
    if (!@atomicLoad(bool, &ready, .acquire)) return;
    if (look_map.table != null) look_map.add(entity, .{ .held = .onTop }) catch {};
    if (lens_map.table != null) lens_map.add(entity, .{ .held = .onTop }) catch {};
}

pub fn remove(entity: W.EntityId) void {
    if (!@atomicLoad(bool, &ready, .acquire)) return;
    if (looks.table != null) looks.remove(entity) catch {};
    if (lenses.table != null) lenses.remove(entity) catch {};
    if (Scene.isMain()) dropVolume(entity);
}

/// Drops the volumes of cameras that are gone. Main thread.
pub fn prune() void {
    var i = volumes.count();
    while (i > 0) {
        i -= 1;
        const v = volumes.values()[i];
        if (!v.camera.stillIs(v.camera_id)) dropVolume(volumes.keys()[i]);
    }
}

/// Before Scene stops. The main thread takes the volume out.
pub fn stop() void {
    @atomicStore(bool, &ready, false, .release);
    sdk.drop(&look_map);
    sdk.drop(&lens_map);
    sdk.drop(&finding);
    for (&lacking) |*x| sdk.drop(x);
    if (volumes.count() > 0) api.tasks().within(W.Update, .after, .from(leave)) catch |err|
        sdk.log.write(.info, "Post-processing wasn't put back, as {t}", .{err});
    volumes.deinit(gpa);
    volumes = .empty;
    blended.drop();
    pipeline = null;
    has = @splat(false);
    can_tell = true;
    cant_read = false;
    looks = .none;
    lenses = .none;
    scene = .none;
}

fn leave() void {
    while (volumes.count() > 0) dropVolume(volumes.keys()[0]);
}

/// For its lens. Main thread only.
fn cameraOf(entity: W.EntityId) ?*U.Camera {
    if (!Scene.isMain()) return null;
    return (Scene.liveCamera(entity) orelse return null).camera.as(U.Camera);
}

// What this Unity has

fn hasOrtho() bool {
    const c = U.Camera;
    return c.get_orthographic_find() != null and c.set_orthographic_find() != null and c.get_orthographicSize_find() != null and c.set_orthographicSize_find() != null;
}

fn hasNear() bool {
    return U.Camera.get_nearClipPlane_find() != null and U.Camera.set_nearClipPlane_find() != null;
}

/// The first whose volumes are there, with any of the settings.
fn findPipeline() void {
    const runtime = (Engine.current() orelse return).runtime;
    for (&pipelines) |*p| {
        _ = runtime.typeHandle(p.volume) catch continue;
        for (&items, &has) |*item, *to| {
            const param = item.in(p);
            var buffer: [160]u8 = undefined;
            to.* = hasField(runtime, p.className(&buffer, param.effect) orelse continue, param.field);
        }
        if (std.mem.findScalar(bool, &has, true) == null) continue;
        pipeline = p;
        return sdk.log.write(.info, "Post-processing goes through {s}, with {d} of {d} settings", .{ p.name, std.mem.countScalar(bool, &has, true), items.len });
    }
    sdk.log.write(.info, "It has no URP, HDRP or Post-Processing v2, so cameras have no post-processing to change", .{});
}

fn hasField(runtime: W.ManagedRuntime, class: []const u8, name: []const u8) bool {
    for (runtime.fields(class) catch return false) |f| if (std.mem.eql(u8, f.name.slice(), name)) return true;
    return false;
}

/// Hides the settings there aren't.
fn sayLacking() void {
    for (&lacking) |*x| sdk.drop(x);
    var names: [items.len + 1]skry.String = undefined;
    var n: usize = 0;
    for (&items, has) |*item, there| if (!there) {
        names[n] = .from(item.name);
        n += 1;
    };
    if (dofItem() == null) {
        names[n] = .from("depthOfField");
        n += 1;
    }
    if (n > 0 and looks.table != null) lacking[0] = looks.lacks(names[0..n]);
    n = 0;
    for ([_]struct { []const u8, bool }{ .{ "orthographic", hasOrtho() }, .{ "size", hasOrtho() }, .{ "nearClip", hasNear() } }) |x| if (!x[1]) {
        names[n] = .from(x[0]);
        n += 1;
    };
    if (n > 0 and lenses.table != null) lacking[1] = lenses.lacks(names[0..n]);
}

fn dofItem() ?usize {
    for (&items, has, 0..) |*item, there, i| if (there and std.mem.eql(u8, item.srp.effect, depth_of_field)) return i;
    return null;
}

// Reading what the game's volumes blend to

/// What's on this one's volume, over the game's, which is the same for every camera. Main thread only.
fn read(entity: W.EntityId, into: *U.CameraLook) bool {
    if (!Scene.isMain()) return false;
    findBlended();
    const v = volumes.getPtr(entity);
    inline for (items, 0..) |item, i| @field(into, item.name) = (if (v) |x| x.values[i] else null) orelse gameValue(i);
    into.depthOfField = (if (v) |x| x.dof else null) orelse gameDof();
    return true;
}

/// The one that's on. A round's is all that's blended.
fn volumeOn() ?*const Volume {
    for (volumes.values()) |*v| if (v.on) return v;
    return null;
}

/// What's under ours, else what's blended, 0 if it can't be read.
fn gameValue(i: usize) f32 {
    const p = pipeline orelse return 0;
    if (volumeOn()) |v| if (v.values[i] != null) return v.under[i];
    const x: f64 = switch (p.valueIn(blended.params[i]) orelse return 0) {
        .number => |x| x,
        .integer => |x| @floatFromInt(x),
        else => return 0,
    };
    return @as(f32, @floatCast(x)) / items[i].in(p).scale;
}

fn gameDof() bool {
    const p = pipeline orelse return false;
    if (volumeOn()) |v| if (v.dof != null) return v.dof_under;
    return switch (p.valueIn(blended.dof) orelse return false) {
        .flag => |on| on,
        .integer => |mode| mode != 0,
        else => false,
    };
}

/// Looks its parameters up again if the drawn camera has another stack.
fn findBlended() void {
    const p = pipeline orelse return;
    const runtime = (Engine.current() orelse return).runtime;
    const drawn = Camera.drawn() orelse return;
    const of = p.blendedFor(runtime, drawn.handle) catch |err| {
        // It has none, like one of a menu's
        if (err == error.NoPostProcessLayer) return blended.drop();
        if (!cant_read) sdk.log.write(.warn, "The game's post-processing can't be read, so its settings start at 0: {s}", .{sdk.log.explain(err)});
        cant_read = true;
        return;
    };
    if (blended.of.table != null and blended.of.address() == of.address()) return of.drop();
    blended.drop();
    blended.of = of;
    for (&items, has, 0..) |*item, there, i| {
        if (!there) continue;
        const param = item.in(p);
        const effect = p.effectIn(runtime, of, param.effect) catch continue;
        defer effect.drop();
        blended.params[i] = paramIn(runtime, effect, param.field) catch .none;
        if (blended.dof.table != null or !std.mem.eql(u8, param.effect, depth_of_field)) continue;
        blended.dof = if (p.is_v2) paramIn(runtime, effect, "enabled") catch .none else paramIn(runtime, effect, "mode") catch paramIn(runtime, effect, "focusMode") catch .none;
    }
}

fn paramIn(runtime: W.ManagedRuntime, effect: W.ManagedHold, name: []const u8) !W.ManagedHold {
    return runtime.hold(objectOf(try runtime.get(effect.address(), name)) orelse return error.NotFound);
}

// Changing it

/// Sets its volume to what differs from the game's, and turns it on if it's drawn now. Main thread only.
fn apply(entity: W.EntityId, to: U.CameraLook) W.SceneError.Error!void {
    if (!Scene.isMain()) return error.Failed;
    const p = pipeline orelse return error.Failed;
    const runtime = (Engine.current() orelse return error.Failed).runtime;
    const c = Scene.liveCamera(entity) orelse return error.NotFound;
    if (volumes.getPtr(entity)) |v| if (v.camera_id != c.id or !v.object.stillIs(v.id)) dropVolume(entity);
    const was: ?Volume = volumes.get(entity);
    var under: [items.len]f32 = undefined;
    var values: [items.len]?f32 = @splat(null);
    const dof_under = if (was != null and was.?.dof != null) was.?.dof_under else gameDof();
    var dof: ?bool = if (to.depthOfField == dof_under) null else to.depthOfField;
    var any = dof != null;
    inline for (items, 0..) |item, i| {
        under[i] = if (was != null and was.?.values[i] != null) was.?.under[i] else gameValue(i);
        if (has[i] and @field(to, item.name) != under[i]) {
            values[i] = @field(to, item.name);
            any = true;
            // The numbers do nothing in another mode
            if (comptime std.mem.eql(u8, item.srp.effect, depth_of_field)) if (to.depthOfField) {
                dof = true;
            };
        }
    }
    if (!any) return dropVolume(entity);
    if (was == null) {
        const layer = p.layerOf(c.camera) catch |err| return rt.explain(api.runtime(), error.Failed, "this camera takes no post-processing, as {t}", .{err});
        makeVolume(runtime, p, layer, entity, c.camera, c.id) catch |err| {
            const why = sdk.log.explain(err);
            dropVolume(entity);
            pipeline = null;
            has = @splat(false);
            sayLacking();
            return rt.explain(api.runtime(), error.Failed, "can't add a volume for post-processing: {s}", .{why});
        };
        sdk.log.write(.debug, "Camera {d} has a volume for its post-processing, on layer {d}", .{ @backingInt(entity), layer });
    }
    const v = volumes.getPtr(entity).?;
    var changed = false;
    for (&items, values, 0..) |*item, value, i| {
        if (std.meta.eql(value, v.values[i])) continue;
        v.setItem(runtime, p, item.in(p), value) catch |err| return rt.explain(api.runtime(), error.Failed, "can't change its {s}: {s}", .{ item.name, sdk.log.explain(err) });
        v.under[i] = under[i];
        v.values[i] = value;
        changed = true;
    }
    if (!std.meta.eql(dof, v.dof)) {
        v.setDof(runtime, p, dof) catch |err| return rt.explain(api.runtime(), error.Failed, "can't change its depth of field: {s}", .{sdk.log.explain(err)});
        v.dof_under = dof_under;
        v.dof = dof;
        changed = true;
    }
    const drawn = if (Camera.drawn()) |x| x.id == c.id else false;
    if (drawn != v.on) {
        v.turn(runtime, drawn);
        changed = true;
        sdk.log.write(.debug, "Camera {d}'s volume is {s}, and its pipeline has post-processing {s}", .{ @backingInt(entity), if (drawn) "on" else "off", p.switchOf(runtime, c.camera) });
    }
    if (changed) tell(runtime, p);
}

/// Some games' v2 only blends again when told, like Risk of Rain 2's.
fn tell(runtime: W.ManagedRuntime, p: *const Pipeline) void {
    if (!p.is_v2 or !can_tell) return;
    _ = runtime.invoke("UnityEngine.Rendering.PostProcessing.PostProcessVolume:DispatchVolumeSettingsChangedEvent", &.{}) catch {
        can_tell = false;
    };
}

/// Whose volume is on. Main thread only.
pub fn shown() ?W.EntityId {
    for (volumes.keys(), volumes.values()) |key, *v| if (v.on) return key;
    return null;
}

/// Has only `entity`'s volume on, if it has one. Main thread only.
pub fn only(entity: ?W.EntityId) void {
    const p = pipeline orelse return;
    const runtime = (Engine.current() orelse return).runtime;
    var changed = false;
    for (volumes.keys(), volumes.values()) |key, *v| {
        const on = entity != null and key == entity.?;
        if (on == v.on or !v.object.stillIs(v.id)) continue;
        v.turn(runtime, on);
        changed = true;
    }
    if (changed) tell(runtime, p);
}

/// What Unity calls once a camera's volumes are read, before the next one's are. Null without a pipeline.
pub fn readsBy() ?Reads {
    return (pipeline orelse return null).reads;
}

/// Off till it's drawn.
fn makeVolume(runtime: W.ManagedRuntime, p: *const Pipeline, layer: i64, entity: W.EntityId, camera: Handle, camera_id: u64) !void {
    try volumes.ensureUnusedCapacity(gpa, 1);
    const object = Handle.from(try Engine.call("UnityEngine.GameObject:.ctor(System.String)", .{V{ .text = .from("Wraith camera settings") }}));
    if (object == .none) return error.NotFound;
    volumes.putAssumeCapacity(entity, .{ .object = object, .id = object.id(), .camera = camera, .camera_id = camera_id });
    const v = volumes.getPtr(entity).?;
    v.holds[Volume.held_object] = object.hold();
    // Before the volume, so it's seen there from the start
    _ = try object.invoke("UnityEngine.GameObject:set_layer", .{V{ .integer = layer }});
    _ = object.invoke("UnityEngine.Object:DontDestroyOnLoad(UnityEngine.Object)", .{}) catch {};
    // Off till it's set up, as changing a live one's priority breaks some games' pipelines
    _ = try object.invoke("UnityEngine.GameObject:SetActive", .{V{ .flag = false }});
    const made = Added.addComponent(Engine.current().?, object, p.volume);
    if (made == .none) return error.NotFound;
    const hold = made.hold();
    v.holds[Volume.held_volume] = hold;
    const at = hold.address();
    if (at == 0) return error.NotFound;
    try p.setVolume(runtime, at, "isGlobal", .{ .flag = true });
    try p.setVolume(runtime, at, "priority", .{ .number = @max(lowest_priority, p.highest(runtime, made) + 1) });
    var buffer: [128]u8 = undefined;
    const got = try runtime.invoke(try std.fmt.bufPrint(&buffer, "{s}:get_profile", .{p.volume}), &.{.of(.{ .object = at })});
    v.holds[Volume.held_profile] = try runtime.hold(objectOf(got) orelse return error.NotFound);
    try runtime.set(at, "weight", .of(.{ .number = 0 }));
    _ = try object.invoke("UnityEngine.GameObject:SetActive", .{V{ .flag = true }});
}

fn dropVolume(entity: W.EntityId) void {
    var v = (volumes.fetchSwapRemove(entity) orelse return).value;
    if (v.object.stillIs(v.id)) _ = v.object.invoke("UnityEngine.Object:Destroy(UnityEngine.Object)", .{}) catch {};
    for (v.effects.items) |x| x.hold.drop();
    v.effects.deinit(gpa);
    for (&v.holds) |*h| sdk.drop(h);
}

fn objectOf(value: Value) ?usize {
    return switch (value.get() orelse return null) {
        .object => |at| if (at == 0) null else at,
        else => null,
    };
}

const tests = struct {
    test "each setting is a field of the component, in every pipeline" {
        inline for (items) |item| try std.testing.expect(@hasField(U.CameraLook, item.name));
        try std.testing.expectEqualStrings("shutterAngle", items[10].in(&pipelines[2]).field);
        try std.testing.expectEqualStrings("FilmGrain", items[8].in(&pipelines[1]).effect);
    }
};

test {
    _ = tests;
}
