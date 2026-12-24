//! Provides `Update` from Unity's player loop, then `ReadScene` and `WriteCamera` around where it renders.

const sdk = @import("wraith_sdk");
const Engine = @import("Engine.zig");
const skry = @import("skry").skry;
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const U = @import("unityplugin").UnityPlugin;
const Declared = U.Loop;

const Loop = @This();

api: W.Api = .none,

/// Has the scene read in `ReadScene`.
reads: Skry.Owned = .none,

hooks: [3]W.Hook = @splat(.none),

/// A player loop step's native function.
const Step = fn () callconv(.c) void;

const PreCull = sdk.hooks.FnOf(@TypeOf(Declared.fireOnPreCull_find()));
const BeginCamera = sdk.hooks.FnOf(@TypeOf(Declared.beginCameraRendering_find()));

/// `Update`, there before the detours' first calls.
var updating: W.ProvidedPhase = .none;

/// `ReadScene` and `WriteCamera`. None if there's nothing to hook, so they follow `Update`.
var reading: W.ProvidedPhase = .none;

var writing: W.ProvidedPhase = .none;

/// Each step's hook, then the cameras', there before their detours' first calls.
var steps: [3]W.Detour(Step) = undefined;
var pre_cull: W.Detour(PreCull) = undefined;
var begin_camera: W.Detour(BeginCamera) = undefined;

/// `Update` begins where it ends, as there's no step to begin it.
var together = false;

/// `Update` ends where Unity renders, so `WriteCamera`'s provided there too.
var renders_at_end = false;

/// For cameras: the last frame it ran for. Only Unity's main thread uses it.
var frame_count: ?Declared.frameCount_fn = null;

var last_frame: i32 = -1;

/// Provides `Update` from where it hooks, if it can. After `Engine.init`.
pub fn start(l: *Loop, given: W.Api) void {
    l.api = given;
    const phases = given.phases();
    updating = phases.provide(W.Update);
    if (updating.table == null) return;
    l.reads = given.scene().readIn(U.ReadScene, .on);
    reading = phases.provide(U.ReadScene);
    writing = phases.provide(U.WriteCamera);
    if (l.hookSteps()) return else |err| sdk.log.write(.info, "No player loop to hook ({s}), so plugins' updates go with the first camera's render", .{sdk.log.explain(err)});
    // One step can be hooked without the other
    l.unhook();
    unprovide();
    l.hookCameras() catch |err| {
        sdk.log.write(.err, "Nowhere to hook Unity's updates, so plugins' updates go between frames: {s}", .{sdk.log.explain(err)});
        l.stop();
    };
}

/// Waits for the current frame's calls.
pub fn stop(l: *Loop) void {
    l.unhook();
    sdk.drop(&l.reads);
    sdk.drop(&updating);
    unprovide();
    l.* = .{};
}

fn unhook(l: *Loop) void {
    for (&l.hooks) |*h| sdk.drop(h);
}

/// Has a camera's edits on while it's drawn, by `write` or its `Maps`. Without a `WriteCamera`, till the next update.
pub fn applyDrawn(map: anytype, comptime write: anytype) W.SceneError.Error!void {
    const Work = @typeInfo(@TypeOf(@TypeOf(map).apply)).@"fn".param_types[3].?;
    const work: Work = if (@TypeOf(write) == @TypeOf(null)) .none else .from(write);
    if (draws()) {
        try map.apply(U.WriteCamera, .before, work);
        return map.rollback(U.WriteCamera, .after, work);
    }
    try map.apply(W.Update, .after, work);
    return map.rollback(W.Update, .before, work);
}

/// Whether `WriteCamera` runs.
pub fn draws() bool {
    return writing.table != null;
}

/// Runs `on` as cameras are about to be drawn, and `off` once they are.
pub fn aroundDrawn(phases: W.Phases, comptime on: fn () void, comptime off: fn () void) [2]Skry.Owned {
    if (draws()) return .{ phases.before(U.WriteCamera, .from(on)), phases.after(U.WriteCamera, .from(off)) };
    return .{ phases.after(W.Update, .from(on)), phases.before(W.Update, .from(off)) };
}

fn hookSteps(l: *Loop) !void {
    const b = Engine.current() orelse return error.NotFound;
    var array: Engine.MarshalledArray = .{};
    defer Engine.freeArray(array);
    const systems: []align(1) const Declared.System = if (b.gen == .entity) native: {
        const current = Declared.current_find() orelse return error.NoPlayerLoop;
        current(&array);
        const items: [*]align(1) const Declared.System = @ptrCast(Engine.arrayData(array) orelse return error.NoPlayerLoop);
        break :native items[0..@intCast(@max(array.size, 0))];
    } else managed: {
        const current = Declared.currentArray_find() orelse return error.NoPlayerLoop;
        // It makes a C# array, so the runtime has to know the thread
        break :managed Engine.arrayOf(Declared.System, try b.runtime.callNative(@intFromPtr(current)));
    };
    const begin = first(systems, Declared.begins.slice());
    const end = first(systems, Declared.ends.slice()) orelse return error.NoSuchStep;
    together = begin == null;
    const render = first(systems, Declared.renders.slice());
    renders_at_end = render != null and render.?.update == end.update;
    l.hooks[1] = try l.hookStep(end.update, ended, &steps[1]);
    if (render) |r| if (!renders_at_end) {
        if (l.hookStep(r.update, rendered, &steps[2])) |h| l.hooks[2] = h else |err| {
            sdk.log.write(.warn, "Can't hook {s}, so cameras are steered after updates: {s}", .{ r.name, sdk.log.explain(err) });
            unprovide();
        }
    };
    if (render == null) unprovide();
    if (begin) |s| {
        l.hooks[0] = try l.hookStep(s.update, began, &steps[0]);
        sdk.log.write(.info, "Unity's updates come from its player loop, from after {s} till before {s}", .{ s.name, end.name });
    } else {
        sdk.log.write(.info, "Unity's updates come from its player loop, just before {s}", .{end.name});
    }
}

const Found = struct { update: usize, name: []const u8 };

/// The first of `names` that's one of `systems`, with its `updateFunction`.
fn first(systems: []align(1) const Declared.System, names: []const skry.String) ?Found {
    for (names) |n| {
        const want = Engine.typeArgOf(n.slice()) catch continue;
        for (systems) |s| {
            if (s.type != @backingInt(want)) continue;
            if (s.updateFunction != 0) return .{ .update = s.updateFunction, .name = n.slice() };
        }
    }
    return null;
}

/// Direct, as the whole game runs between them.
fn hookStep(l: *Loop, update_function: usize, comptime detour: Step, into: *W.Detour(Step)) !W.Hook {
    const mem = l.api.memory();
    // Where Unity calls through, or the code itself in some builds
    const at, const pointer = if (executable(mem, update_function)) .{ update_function, false } else slot: {
        const f = try mem.readPointer(update_function);
        if (!executable(mem, f)) return error.NotCode;
        break :slot .{ update_function, true };
    };
    const hooks = l.api.hooks();
    const o: W.HookOptions = .{ .direct = true };
    try (if (pointer) hooks.addSlot(Step, @ptrFromInt(at), .from(detour), into, o) else hooks.add(Step, @ptrFromInt(at), .from(detour), into, o));
    return into.hook;
}

/// Without a step to provide them at.
fn unprovide() void {
    sdk.drop(&reading);
    sdk.drop(&writing);
}

fn executable(mem: W.Memory, at: usize) bool {
    const r = mem.regionAt(at) catch return false;
    return r.executable;
}

fn began() callconv(.c) void {
    steps[0].original();
    updating.begin();
}

fn ended() callconv(.c) void {
    if (together) updating.begin();
    updating.end();
    if (renders_at_end) return draw(steps[1].original);
    steps[1].original();
}

fn rendered() callconv(.c) void {
    draw(steps[2].original);
}

/// Every camera's drawn in `step`, so the game's code never sees them moved.
fn draw(step: *const Step) void {
    if (writing.table != null) writing.begin();
    defer if (writing.table != null) writing.end();
    // Once their edits are on
    if (reading.table != null) {
        reading.begin();
        reading.end();
    }
    step();
}

/// The built-in pipeline's, then URP's and HDRP's. Some games never call the second.
fn hookCameras(l: *Loop) !void {
    frame_count = Declared.frameCount_find() orelse return error.NotFound;
    const hooks = l.api.hooks();
    if (Declared.fireOnPreCull_find()) |at| {
        if (hooks.add(PreCull, at, .from(preCull), &pre_cull, .{ .direct = true })) l.hooks[0] = pre_cull.hook else |err| sdk.log.write(.warn, "Can't hook Camera.FireOnPreCull: {s}", .{sdk.log.explain(err)});
    }
    if (Declared.beginCameraRendering_find()) |at| {
        if (hooks.add(BeginCamera, at, .from(beginCamera), &begin_camera, .{ .direct = true })) l.hooks[1] = begin_camera.hook else |err| sdk.log.write(.warn, "Can't hook RenderPipelineManager.BeginCameraRendering: {s}", .{sdk.log.explain(err)});
    }
    if (l.hooks[0].table == null and l.hooks[1].table == null) return error.NotFound;
}

fn preCull(camera: usize, info: usize) callconv(.c) void {
    pre_cull.original(camera, info);
    newFrame();
}

fn beginCamera(context: usize, camera: usize, info: usize) callconv(.c) void {
    begin_camera.original(context, camera, info);
    newFrame();
}

/// Once a frame, even if several cameras render, like for each eye in VR.
fn newFrame() void {
    const frame = frame_count.?();
    if (frame == last_frame) return;
    last_frame = frame;
    updating.begin();
    updating.end();
}
