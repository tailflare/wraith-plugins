//! Games made with Unreal Engine 4 or 5, its reflection found without per-version signatures.

const std = @import("std");
const Camera = @import("Camera.zig");
const Declarations = @import("Declarations.zig");
const Finding = @import("Finding.zig");
const io = @import("io.zig").io;
const log = @import("log.zig");
const Loop = @import("Loop.zig");
const Mem = @import("Mem.zig");
const memory = @import("memory.zig");
const process_event = @import("process_event.zig");
const Reflection = @import("Reflection.zig");
const Scene = @import("Scene.zig");
const Speed = @import("Speed.zig");
const Assets = @import("Assets.zig");
const Textures = @import("Textures.zig");
const Console = @import("Console.zig");
const Hdr = @import("Hdr.zig");
const Hud = @import("Hud.zig");
const Posing = @import("Posing.zig");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const panic = std.debug.FullPanic(panicked);

/// A crash whose report says it.
fn panicked(message: []const u8, _: ?usize) noreturn {
    if (log.api.table != null) log.api.panic(.from(message));
    @trap();
}

const Unreal = struct {
    api: W.Api = .none,

    /// What `mem` reads through.
    memory: W.Memory = .none,

    /// Waits for the engine, then starts the rest.
    finding: W.TaskGroup = .none,

    mem: ?Mem = null,
    found: ?Reflection = null,
    finder: Finding = .{},
    declarations: Declarations = .{},
    loop: Loop = .{},
    scene: Scene = .{},

    /// How many looks before it gives up, each half a second apart.
    const most_tries = 240;

    pub fn apiLevel(_: *Unreal) u32 {
        return W.api_level;
    }

    pub fn start(u: *Unreal, given: W.Api) Skry.Promise(W.StartError) {
        u.api = given;
        memory.heap = .{ .heap = given.heap() };
        @import("io.zig").tasks = .{ .tasks = given.tasks() };
        log.api = given;
        u.memory = given.memory();
        u.finder.start(given);
        u.finding = given.tasks().group();
        if (u.finding.table != null) _ = u.finding.start(.init(u, find));
        return rt.settled(given.runtime(), Skry.Promise(W.StartError), .from(@as(W.StartError.Error!void, {}))) catch .none;
    }

    pub fn stop(u: *Unreal) Skry.Done {
        if (u.finding.table != null) u.finding.drop();
        Textures.stop();
        Camera.stop();
        Console.stop();
        Hdr.stop();
        Hud.stop();
        Speed.stop();
        Posing.stop();
        u.loop.stop();
        Posing.deinit();
        u.scene.stop();
        Assets.stop();
        u.finder.stop();
        u.declarations.stop();
        u.found = null;
        if (u.mem) |*m| m.deinit();
        u.mem = null;
        return rt.settled(u.api.runtime(), Skry.Done, {}) catch .none;
    }

    /// Waits for the engine's objects as it boots. A task.
    fn find(u: *Unreal) void {
        const tasks = u.api.tasks();
        const a = memory.allocator;
        u.mem = Mem.init(a, Mem.wraith(&u.memory)) catch return log.write(.err, "Out of memory looking for Unreal", .{});
        const mem = &u.mem.?;
        var data: std.ArrayList([]const usize) = .empty;
        defer data.deinit(a);
        dataSections(u.memory, a, &data) catch return log.write(.err, "Out of memory looking for Unreal", .{});

        const began = std.Io.Clock.awake.now(io);
        log.write(.info, "Looking for Unreal's names and objects", .{});
        var missing: []const u8 = "";
        var tries: usize = 0;
        u.found = while (true) : (tries += 1) {
            const try_began = std.Io.Clock.awake.now(io);
            const result = Reflection.find(mem, data.items, &missing);
            const try_ms = @divTrunc(try_began.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms);
            if (result) |found| {
                // Too few and it's still booting, with CoreUObject's bits maybe not all there yet
                if (found.objects.count() > 1000) break found;
                missing = "more than 1000 objects";
            } else |err| if (tries == most_tries) {
                return log.write(.err, "Can't find {s} ({t}), so there's nothing to do", .{ missing, err });
            }
            if (tries % 20 == 0) log.write(.info, "Still looking for {s} (a look takes {d}ms)", .{ missing, try_ms });
            if (!tasks.sleep(500 * std.time.ns_per_ms)) return;
            mem.refresh() catch return log.write(.err, "Out of memory looking for Unreal", .{});
        };
        const found = &u.found.?;
        const took = @divTrunc(began.durationTo(std.Io.Clock.awake.now(io)).nanoseconds, std.time.ns_per_ms);
        const l = found.layout;
        const version = engineVersion(u.memory, a) catch null;
        defer if (version) |v| a.free(v);
        log.write(.info, "{s}: {d} objects, names in {s}{s}, properties as {s}, {s} vectors (found in {d}ms)", .{
            version orelse if (l.doubles) "UE5" else "UE4",
            found.objects.count(),
            if (found.names.kind == .pool) "a pool (4.23+)" else "an array (before 4.23)",
            if (found.name_size > @sizeOf(Reflection.FName)) ", case preserving" else "",
            if (l.child_properties != null) "FField (4.25+)" else "UProperty (before 4.25)",
            if (l.doubles) "double" else "float",
            took,
        });
        log.write(.debug, "Layout: {any}", .{l});
        u.finder.ready(found);
        u.declarations.start(u.api, found);
        // `Update` first, so what the rest posts to it waits for the game thread
        if (process_event.find(found)) |at| u.loop.start(u.api, at) else log.write(.err, "Can't find ProcessEvent, so Unreal's functions can't be called", .{});
        Assets.start(u.api, found);
        Textures.start(u.api, found);
        u.scene.start(u.api, found, &u.declarations);
        Camera.start(u.api, found);
        Posing.start(u.api, found);
        Speed.start(u.api, found);
        Hud.start(u.api, found);
        Hdr.start(u.api);
        Console.start(found);
    }
};

/// The exe's writable data, where the engine's globals are.
fn dataSections(m: W.Memory, a: std.mem.Allocator, out: *std.ArrayList([]const usize)) error{OutOfMemory}!void {
    const regions = m.regions(m.main().name, false).get() catch return;
    for (regions.slice()) |r| {
        if (!r.writable or r.executable or !r.readable) continue;
        const start = std.mem.alignForward(usize, r.start, @sizeOf(usize));
        const end = r.start + r.size;
        if (end <= start + @sizeOf(usize)) continue;
        const words: [*]const usize = @ptrFromInt(start);
        try out.append(a, words[0 .. (end - start) / @sizeOf(usize)]);
    }
}

/// Like `UE 4.27`, from the exe's build string. Allocated with `a`.
fn engineVersion(m: W.Memory, a: std.mem.Allocator) error{OutOfMemory}!?[]u8 {
    const regions = m.regions(m.main().name, false).get() catch return null;
    for (regions.slice()) |r| {
        if (r.executable or r.writable or !r.readable) continue;
        const bytes = @as([*]const u8, @ptrFromInt(r.start))[0..r.size];
        inline for (.{ "++UE5+Release-", "++UE4+Release-" }) |marker| {
            if (std.mem.indexOf(u8, bytes, marker)) |i| return try versionAt(a, bytes[i + 2 ..], 1);
            const wide = comptime widen(marker);
            if (std.mem.indexOf(u8, bytes, &wide)) |i| return try versionAt(a, bytes[i + 4 ..], 2);
        }
    }
    return null;
}

fn widen(comptime s: []const u8) [s.len * 2]u8 {
    var out: [s.len * 2]u8 = @splat(0);
    for (s, 0..) |c, i| out[i * 2] = c;
    return out;
}

/// "UE4+Release-4.27" to "UE 4.27", reading every `step`th byte.
fn versionAt(a: std.mem.Allocator, bytes: []const u8, step: usize) error{OutOfMemory}!?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "UE ");
    var i: usize = "UE4+Release-".len * step;
    while (i < bytes.len) : (i += step) {
        const c = bytes[i];
        if (!std.ascii.isDigit(c) and c != '.') break;
        try out.append(a, c);
    }
    if (out.items.len == 3) {
        out.deinit(a);
        return null;
    }
    return try out.toOwnedSlice(a);
}

var unreal: Unreal = .{};

export fn wraith_plugin() callconv(.c) W.PluginMain {
    return .from(&unreal);
}

comptime {
    const entry: W.Entry = &wraith_plugin;
    _ = entry;
}

test {
    _ = Mem;
    _ = Loop;
    _ = Finding;
    _ = @import("Strings.zig");
    _ = Declarations;
    _ = @import("Listeners.zig");
    _ = Scene;
    _ = Camera;
    _ = Textures;
    _ = @import("Gpu.zig");
    _ = Speed;
    _ = Posing;
    _ = Hud;
    _ = Hdr;
    _ = Console;
    _ = Assets;
    _ = @import("Animation.zig");
    _ = @import("Bones.zig");
    _ = @import("PostEvaluate.zig");
    _ = process_event;
    _ = @import("names.zig");
    _ = @import("objects.zig");
    _ = Reflection;
}

test "version from the build string" {
    const a = std.testing.allocator;
    const plain = (try versionAt(a, "UE4+Release-4.27-CL-0", 1)).?;
    defer a.free(plain);
    try std.testing.expectEqualStrings("UE 4.27", plain);
    const wide = widen("UE5+Release-5.3");
    const from_wide = (try versionAt(a, &wide, 2)).?;
    defer a.free(from_wide);
    try std.testing.expectEqualStrings("UE 5.3", from_wide);
}
