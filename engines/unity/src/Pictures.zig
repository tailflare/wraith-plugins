//! Draws the cameras live pictures show, each through a hidden camera of ours that's a copy of it, so the game's are left alone.

const std = @import("std");
const sdk = @import("wraith_sdk");
const Added = @import("Added.zig");
const Camera = @import("Camera.zig");
const CameraLook = @import("CameraLook.zig");
const Engine = @import("Engine.zig");
const Loop = @import("Loop.zig");
const Scene = @import("Scene.zig");
const wraith = @import("wraith");
const Declared = U.Loop;
const math = @import("wraith_math").Wraith.Math;
const U = @import("unityplugin").UnityPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Handle = Engine.Handle;
const V = W.ManagedValue.Value;
const gpa = sdk.allocator;

/// Hidden, never saved, and there across scene loads.
const hide_and_dont_save = 61;

/// Before any of the game's, each of ours one later.
const first_depth: i32 = -1_000_000;

/// After all of the game's, while its code runs.
const last_depth = 1_000_000;

const Texture = struct {
    handle: Handle,
    hold: W.ManagedHold,
    size: math.Size,

    /// As the graphics API has it.
    native: u64,
};

const One = struct {
    picture: u32,

    /// The Unity camera it copies.
    of: u64,

    entity: W.EntityId,

    /// To be drawn this frame.
    on: bool = false,

    object: Handle,
    object_hold: W.ManagedHold,
    camera: Handle,
    camera_id: u64,
    camera_hold: W.ManagedHold,
    texture: ?Texture = null,
};

var api: W.Api = .none;
var drawing: W.CameraPictures = .none;
var around: [2]Skry.Owned = @splat(.none);

const PostRender = sdk.hooks.FnOf(@TypeOf(Declared.fireOnPostRender_find()));
const OfPipeline = sdk.hooks.FnOf(@TypeOf(Declared.endCameraRendering_find()));

/// Heard as each camera's volumes have been read.
var hook: W.Hook = .none;
var post_render: W.Detour(PostRender) = undefined;
var of_pipeline: W.Detour(OfPipeline) = undefined;

// The main thread's

var all: std.ArrayList(One) = .empty;

/// Whose post-processing the game has on.
var game_look: ?W.EntityId = null;

/// Scene's hooks pass over what's made and destroyed here.
var making: bool = false;

/// After Scene and `CameraLook` have started.
pub fn start(given: W.Api) void {
    if (!Scene.following()) return;
    if (U.Camera.CopyFrom_find() == null or U.Camera.set_targetTexture_find() == null or U.Camera.set_depth_find() == null or U.Behaviour.set_enabled_find() == null)
        return sdk.log.write(.info, "This Unity can't copy its cameras, so only the game's own picture can be shown", .{});
    api = given;
    drawing = given.cameras().drawPictures();
    if (drawing.table == null) return;
    const phases = given.phases();
    // Edits to cameras are on by then
    around = if (Loop.draws())
        .{ phases.after(U.ReadScene, .from(show)), phases.after(U.WriteCamera, .from(hide)) }
    else
        .{ phases.after(W.Update, .from(show)), phases.before(W.Update, .from(hide)) };
    hookReads() catch |err| sdk.log.write(.warn, "A picture has the game's post-processing, not its camera's: {s}", .{sdk.log.explain(err)});
}

fn hookReads() !void {
    const reads = CameraLook.readsBy() orelse return;
    // Without a step round the cameras, there's no telling which is first
    if (!Loop.draws()) return error.NoRenderStep;
    const hooks = api.hooks();
    if (reads == .post_render) {
        try hooks.add(PostRender, Declared.fireOnPostRender_find() orelse return error.NotFound, .from(postRender), &post_render, .{ .direct = true });
        hook = post_render.hook;
        return;
    }
    const at = if (reads == .begin_camera) Declared.beginCameraRendering_find() else Declared.endCameraRendering_find();
    try hooks.add(OfPipeline, at orelse return error.NotFound, .from(ofPipeline), &of_pipeline, .{ .direct = true });
    hook = of_pipeline.hook;
}

fn postRender(camera: usize, info: usize) callconv(.c) void {
    post_render.original(camera, info);
    wasRead(camera);
}

fn ofPipeline(context: usize, camera: usize, info: usize) callconv(.c) void {
    of_pipeline.original(context, camera, info);
    wasRead(camera);
}

/// Ours are drawn in order, then the game's.
fn wasRead(camera: usize) void {
    if (all.items.len == 0 or !Scene.isMain()) return;
    const handle: Handle = .ofObject(camera);
    for (all.items, 0..) |x, i| if (x.on and x.camera == handle) return lookOf(i + 1);
}

/// The post-processing of the next one to be drawn from `i`, or the game's.
fn lookOf(i: usize) void {
    if (hook.table == null) return;
    for (all.items[i..]) |x| if (x.on) return CameraLook.only(x.entity);
    CameraLook.only(game_look);
}

/// Before Scene stops.
pub fn stop() void {
    if (drawing.table == null) return;
    sdk.drop(&hook);
    for (&around) |*x| sdk.drop(x);
    sdk.drop(&drawing);
    api.tasks().within(W.Update, .after, .from(clear)) catch |err|
        sdk.log.write(.info, "The cameras made for pictures are still there, as {t}", .{err});
}

pub fn isMaking() bool {
    return making;
}

fn show() void {
    if (!Scene.isMain()) return;
    hide();
    const wanted = drawing.wanted();
    var i = all.items.len;
    while (i > 0) {
        i -= 1;
        const x = &all.items[i];
        const is_wanted = for (wanted) |w| {
            if (w.id == x.picture) break if (Scene.liveCamera(w.camera)) |c| c.id == x.of else false;
        } else false;
        if (is_wanted and x.camera.stillIs(x.camera_id)) continue;
        destroy(x);
        _ = all.swapRemove(i);
    }
    for (wanted) |w| {
        const c = Scene.liveCamera(w.camera) orelse continue;
        const x = for (all.items) |*x| {
            if (x.picture == w.id) break x;
        } else make(w.id, c) orelse continue;
        draw(x, c, w);
    }
    if (all.items.len == 0) return;
    for (all.items, 0..) |x, nth| {
        x.camera.as(U.Camera).set_depth(@floatFromInt(first_depth + @as(i32, @intCast(nth))));
        x.camera.as(U.Behaviour).set_enabled(x.on);
    }
    game_look = CameraLook.shown();
    lookOf(0);
}

/// Left on, as Unity forgets the last frame's view of one that's turned off, which motion blur goes by.
fn hide() void {
    if (!Scene.isMain()) return;
    var any = false;
    for (all.items) |*x| {
        if (!x.on) continue;
        any = true;
        x.on = false;
        if (x.camera.stillIs(x.camera_id)) x.camera.as(U.Camera).set_depth(last_depth);
    }
    // One may not have been drawn
    if (any) lookOf(0);
}

fn draw(x: *One, c: Scene.Viewer, w: W.CameraPicture) void {
    const at = x.camera.as(U.Camera);
    x.entity = w.camera;
    if (x.texture == null or !std.meta.eql(x.texture.?.size, w.size)) {
        const made = makeTexture(w.size) orelse return;
        if (x.texture) |old| {
            at.set_targetTexture(null);
            letGo(old);
        }
        x.texture = made;
    }
    const texture = &x.texture.?;
    // Its place too
    at.CopyFrom(c.camera.as(U.Camera));
    at.set_targetTexture(texture.handle.as(U.RenderTexture));
    if (U.Camera.set_rect_find()) |f| f(at, .{ .x = 0, .y = 0, .width = 1, .height = 1 });
    if (U.Camera.ResetAspect_find()) |f| f(at);
    Camera.resetProjection(at);
    var lens = Camera.lensOf(x.camera_id, x.camera) orelse return;
    lens.screen = .identity;
    x.on = true;
    // Unity draws into textures bottom row first
    drawing.drew(w, texture.native, lens, true);
}

fn make(picture: u32, c: Scene.Viewer) ?*One {
    const b = Engine.current() orelse return null;
    making = true;
    defer making = false;
    const object = Handle.from(Engine.call("UnityEngine.GameObject:.ctor(System.String)", .{V{ .text = .from("Wraith picture") }}) catch return null);
    if (object == .none) return null;
    const object_hold = object.hold();
    hideObject(object);
    const camera = Added.addComponent(b, object, "UnityEngine.Camera");
    if (camera == .none) {
        destroyObject(object);
        object_hold.drop();
        return null;
    }
    camera.as(U.Behaviour).set_enabled(false);
    Added.copy(b, c.camera, object, camera);
    standAlone(b, camera);
    all.append(gpa, .{
        .picture = picture,
        .of = c.id,
        .entity = c.entity,
        .object = object,
        .object_hold = object_hold,
        .camera = camera,
        .camera_id = camera.id(),
        .camera_hold = camera.hold(),
    }) catch {
        destroyObject(object);
        object_hold.drop();
        return null;
    };
    return &all.items[all.items.len - 1];
}

/// One that URP draws over another isn't drawn alone.
fn standAlone(b: *const Engine.Bindings, camera: Handle) void {
    const t = b.runtime.typeObject("UnityEngine.Rendering.Universal.UniversalAdditionalCameraData") catch return;
    const data = Handle.from(camera.invoke("UnityEngine.Component:GetComponent(System.Type)", .{V{ .object = t }}) catch return);
    const x = data.pin();
    defer x.release();
    if (x.at != 0) b.runtime.set(x.at, "m_CameraType", .of(.{ .integer = 0 })) catch {};
}

fn makeTexture(size: math.Size) ?Texture {
    making = true;
    defer making = false;
    return tryTexture(size) catch |err| {
        sdk.log.write(.warn, "Can't make a texture for a camera's picture: {s}", .{sdk.log.explain(err)});
        return null;
    };
}

fn tryTexture(size: math.Size) !Texture {
    const handle = Handle.from(try Engine.call("UnityEngine.RenderTexture:.ctor(System.Int32, System.Int32, System.Int32)", .{ V{ .integer = size.width }, V{ .integer = size.height }, V{ .integer = 24 } }));
    if (handle == .none) return error.NotFound;
    const hold = handle.hold();
    errdefer {
        destroyObject(handle);
        hold.drop();
    }
    hideObject(handle);
    _ = try handle.invoke("UnityEngine.RenderTexture:Create", .{});
    const at: usize = switch (try handle.invoke("UnityEngine.Texture:GetNativeTexturePtr", .{})) {
        .integer => |x| @intCast(x),
        else => 0,
    };
    if (at == 0) return error.NotFound;
    // Vulkan's is a pointer to its image
    const native: u64 = if (api.graphics().api() == .vulkan) @as(*const u64, @ptrFromInt(at)).* else at;
    return .{ .handle = handle, .hold = hold, .size = size, .native = native };
}

fn letGo(x: Texture) void {
    making = true;
    defer making = false;
    _ = x.handle.invoke("UnityEngine.RenderTexture:Release", .{}) catch {};
    destroyObject(x.handle);
    x.hold.drop();
}

fn destroy(x: *One) void {
    if (x.camera.stillIs(x.camera_id)) {
        x.camera.as(U.Behaviour).set_enabled(false);
        x.camera.as(U.Camera).set_targetTexture(null);
        making = true;
        defer making = false;
        destroyObject(x.object);
    }
    if (x.texture) |t| letGo(t);
    x.camera_hold.drop();
    x.object_hold.drop();
}

fn clear() void {
    if (!Scene.isMain()) return;
    for (all.items) |*x| destroy(x);
    all.deinit(gpa);
    all = .empty;
}

fn hideObject(x: Handle) void {
    _ = x.invoke("UnityEngine.Object:set_hideFlags", .{V{ .integer = hide_and_dont_save }}) catch {};
}

fn destroyObject(x: Handle) void {
    _ = x.invoke("UnityEngine.Object:Destroy(UnityEngine.Object)", .{}) catch {};
}
