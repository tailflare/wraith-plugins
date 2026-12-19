//! Opens Unity's textures, and those sprites, UI images and materials show, for `Graphics.read`.

const std = @import("std");
const rt = @import("skry_rt_zig");
const Engine = @import("Engine.zig");
const Listing = @import("Listing.zig");
const Loads = @import("Loads.zig");
const log = @import("log.zig");
const memory = @import("memory.zig");
const wraith = @import("wraith");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Rect = @import("wraith_math").Wraith.Math.Rect;
const Handle = Engine.Handle;
const gpa = memory.allocator;

const Textures = @This();

handler: Skry.Owned = .none,

/// How long it waits for streamed mips before taking what's there.
const stream_wait_s = 3;

// Used by `open`, which can run as it stops
var api: W.Api = .none;
var runtime: W.ManagedRuntime = .none;

/// Opens running.
var opens: u32 = 0;

// The main thread's: what it streamed in and opened, by instance id, till the last open's done.
var streamed: u64 = 0;
var opened: u64 = 0;
var opened_file: std.ArrayList(u8) = .empty;

pub fn start(t: *Textures, given: W.Api, game: W.ManagedRuntime) void {
    api = given;
    runtime = game;
    const types = [_]W.AssetType{
        .{ .name = .from("Texture2D"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("Texture"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("RenderTexture"), .label = .from("Render textures"), .icon = .from("image") },
        .{ .name = .from("Sprite"), .label = .from("Sprites"), .icon = .from("image") },
        .{ .name = .from("Image"), .label = .from("UI images"), .icon = .from("image") },
        .{ .name = .from("RawImage"), .label = .from("UI images"), .icon = .from("image") },
        .{ .name = .from("Material"), .label = .from("Materials"), .icon = .from("image") },
    };
    t.handler = given.assets().handle(.from(&types), .from(open), .none);
}

/// What it asked of the game stays till the game lets it go.
pub fn stop(t: *Textures) void {
    if (t.handler.table != null) t.handler.drop();
    streamed = 0;
    opened = 0;
    opened_file.deinit(gpa);
    opened_file = .empty;
    t.* = .{};
}

pub const ReadError = error{ NotFound, Unsupported, Failed };

/// For `Assets.handle`, in a task.
fn open(asset: W.Asset, _: u64, _: u32) ReadError!W.Image {
    _ = @atomicRmw(u32, &opens, .Add, 1, .acq_rel);
    defer done();
    const r = api.runtime();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var step: Step = .{ .a = arena.allocator() };
    try step.name(asset);
    step.api = api.graphics().api().get() orelse return rt.explain(r, error.Failed, "the game hasn't drawn a frame yet", .{});
    const time = api.time();
    const tasks = api.tasks();
    const began = time.real();
    const got = while (true) {
        step.as_is = time.real() - began > stream_wait_s;
        step.outcome = .{ .missing = "Unity's let it go" };
        Listing.onMain(&step, Step.run) catch |err| return rt.explain(r, error.Failed, "{s}", .{Listing.whyNot(err)});
        switch (step.outcome) {
            .texture => |t| break t,
            .again => if (!tasks.sleep(50 * std.time.ns_per_ms)) return rt.explain(r, error.Failed, "the open was cancelled", .{}),
            .missing => |why| return rt.explain(r, error.NotFound, "{s}", .{why}),
            .unsupported => |why| return rt.explain(r, error.Unsupported, "{s}", .{why}),
            .failed => |why| return rt.explain(r, error.Failed, "{s}", .{why}),
        }
    };
    defer if (got.counted) release(got.texture.handle);
    const io = @import("io.zig").io;
    const read = rt.await(io, api.graphics().read(got.texture)) catch return rt.explain(r, error.Failed, "the read was cancelled", .{});
    return read.get() catch |err| rt.explain(r, if (err == error.Unsupported) error.Unsupported else error.Failed, "{s}", .{log.explain(err)});
}

/// One try at a texture, on the main thread.
const Step = struct {
    a: std.mem.Allocator,
    api: W.GraphicsApi = .d3d11,

    /// An object by instance id, else an asset in a bundle, bundle file or `Resources`.
    id: u64 = 0,

    object: Handle = .none,
    bundle: []const u8 = "",
    file: []const u8 = "",
    asset: []const u8 = "",
    resource: bool = false,

    /// Done waiting for streamed mips.
    as_is: bool = false,

    /// Why `load` found nothing.
    why: []const u8 = "Unity's let it go",

    /// The object's name and class, to load it again by name.
    named: []const u8 = "",

    type: []const u8 = "",

    outcome: Outcome = .{ .missing = "" },

    const Outcome = union(enum) {
        texture: Got,

        /// Its mips are streaming in.
        again,

        missing: []const u8,
        unsupported: []const u8,
        failed: []const u8,
    };

    /// With a D3D texture `counted`, which the caller releases.
    const Got = struct { texture: W.GameTexture, counted: bool };

    /// Which object or asset `asset` is, by its ids.
    fn name(s: *Step, asset: W.Asset) ReadError!void {
        const ids = asset.ids.slice();
        for (ids) |id| if (id.kind == .number and std.mem.eql(u8, id.scope.slice(), Listing.object_scope)) {
            s.id = id.value;
            s.type = asset.type.slice();
            for (ids) |n| {
                if (n.kind != .name and n.kind != .path) continue;
                const scope = n.scope.slice();
                if (std.mem.eql(u8, scope, Listing.object_scope)) {
                    s.named = n.text.slice();
                    continue;
                }
                s.asset = n.text.slice();
                s.resource = std.mem.eql(u8, scope, Loads.resources_scope);
                if (!s.resource) s.bundle = scope;
            }
            return;
        };
        for (ids) |id| if (id.kind == .path and std.mem.eql(u8, id.scope.slice(), Loads.resources_scope)) {
            s.asset = id.text.slice();
            s.resource = true;
            return;
        };
        const from = asset.from.slice();
        if (from.len > 0) {
            // Addressables' are scoped by the bundle file's name, the rest by the bundle's
            const file = Listing.fileOf(from);
            defer if (file) |f| gpa.free(f);
            const scope = if (file != null) std.fs.path.basenamePosix(from) else from;
            for (ids) |id| if ((id.kind == .path or id.kind == .name) and std.mem.eql(u8, id.scope.slice(), scope)) {
                s.asset = id.text.slice();
                if (file) |f| s.file = s.a.dupe(u8, f) catch return rt.explain(api.runtime(), error.Failed, "out of memory", .{}) else s.bundle = from;
                return;
            };
        }
        return rt.explain(api.runtime(), error.Unsupported, "it isn't loaded, and isn't in a bundle or Resources", .{});
    }

    fn run(s: *Step) void {
        s.outcome = s.texture() catch |err| .{ .failed = switch (err) {
            error.OutOfMemory => "out of memory",
            else => s.a.dupe(u8, log.explain(err)) catch "out of memory",
        } };
    }

    fn texture(s: *Step) !Outcome {
        if (s.id != 0) {
            s.object = Listing.byId(s.id);
            if (!Engine.alive(s.object)) {
                s.object = try s.again();
                // Keep the new one while its mips stream in
                if (s.object != .none) s.id = Engine.idOf(s.object);
            }
        } else s.object = try s.load();
        if (!Engine.alive(s.object)) return .{ .missing = s.why };
        var region: ?Rect = null;
        const shown = try behind(s.a, s.object, &region);
        if (!Engine.alive(shown)) return .{ .missing = "it shows no texture" };
        const class = try classOf(s.a, shown);
        const is_2d = std.mem.eql(u8, class, "UnityEngine.Texture2D");
        if (!is_2d and !std.mem.eql(u8, class, "UnityEngine.RenderTexture")) return .{ .unsupported = "only 2D and render textures can be opened" };
        if (is_2d and !s.as_is and streams(shown)) {
            const loaded = try Engine.invoke("UnityEngine.Texture2D:IsRequestedMipmapLevelLoaded", shown, .{});
            const requested = try Engine.invoke("UnityEngine.Texture2D:get_requestedMipmapLevel", shown, .{});
            if (integer(requested) != 0 or !flag(loaded)) {
                if (streamed != Engine.idOf(shown)) unstream();
                _ = try Engine.invoke("UnityEngine.Texture2D:set_requestedMipmapLevel", shown, .{W.ManagedValue.Value{ .integer = 0 }});
                streamed = Engine.idOf(shown);
                return .again;
            }
        }
        const native: usize = @intCast(integer(try Engine.invoke("UnityEngine.Texture:GetNativeTexturePtr", shown, .{})));
        if (native == 0) return .{ .missing = "it has no GPU copy" };
        const counted = switch (s.api) {
            .d3d9, .d3d11, .d3d12 => true,
            else => false,
        };
        const handle: u64 = switch (s.api) {
            // A pointer to the `VkImage`
            .vulkan => @as(*const u64, @ptrFromInt(native)).*,
            else => native,
        };
        if (counted) addRef(native);
        return .{
            .texture = .{
                .counted = counted,
                .texture = .{
                    .handle = handle,
                    // Vulkan can't be asked, so it's Unity's `GraphicsFormat` as a `VkFormat`. Older Unity has none
                    .format = if (s.api == .vulkan) vulkanFormat(integer(Engine.invoke("UnityEngine.Texture:get_graphicsFormat", shown, .{}) catch .{ .integer = 0 })) else 0,
                    .size = .{
                        .width = @intCast(@max(integer(try Engine.invoke("UnityEngine.Texture:get_width", shown, .{})), 0)),
                        .height = @intCast(@max(integer(try Engine.invoke("UnityEngine.Texture:get_height", shown, .{})), 0)),
                    },
                    .levels = @intCast(@max(integer(Engine.invoke("UnityEngine.Texture:get_mipmapCount", shown, .{}) catch .{ .integer = 1 }), 1)),
                    .region = .from(region),
                },
            },
        };
    }

    /// Loads a let-go object again, from its origin, else by name.
    fn again(s: *Step) !Handle {
        if (madeWhileRunning(s.id)) {
            s.why = "Unity's let it go, and the game made it while running, so it can't be loaded again";
            return .none;
        }
        var first: []const u8 = "";
        if (s.asset.len > 0) {
            const got = try s.load();
            if (got != .none) return got;
            first = s.why;
        }
        if (s.named.len > 0) {
            const got = try s.loadNamed();
            if (got != .none) return got;
        }
        s.why = if (first.len > 0 and s.named.len > 0)
            try std.fmt.allocPrint(s.a, "Unity's let it go: {s}, and nothing else has {s}", .{ first, s.named })
        else if (first.len > 0)
            try std.fmt.allocPrint(s.a, "Unity's let it go: {s}", .{first})
        else if (s.named.len > 0)
            try std.fmt.allocPrint(s.a, "Unity's let it go, and no loaded bundle, Addressables catalog or Resources has {s}", .{s.named})
        else
            "Unity's let it go, and it has no name to load it again by";
        return .none;
    }

    /// Loads by name from a loaded bundle, then the catalogs' bundles, then `Resources`.
    fn loadNamed(s: *Step) !Handle {
        const text: W.ManagedValue.Value = .{ .text = .from(s.named) };
        const holding = try Listing.bundleWith(s.a, s.named);
        if (holding != .none) {
            const got = Engine.objectIn(try Engine.invoke("UnityEngine.AssetBundle:LoadAsset", holding, .{text}));
            if (got != .none) return got;
        }
        // Several can share a name, so try each, same type first
        const named = try Listing.catalogNamed(s.a, s.named, s.type);
        for (named) |n| {
            s.file = n.file;
            s.asset = n.id;
            s.bundle = "";
            s.resource = false;
            const got = try s.load();
            if (got == .none) continue;
            if (named.len > 1) log.write(.debug, "Loaded {s} again as {s}, of {d} with its name", .{ s.named, n.id, named.len });
            return got;
        }
        return Engine.objectIn(try Engine.call("UnityEngine.Resources:Load", .{text}));
    }

    fn load(s: *Step) !Handle {
        const text: W.ManagedValue.Value = .{ .text = .from(s.asset) };
        if (s.resource) {
            const got = Engine.objectIn(try Engine.call("UnityEngine.Resources:Load", .{text}));
            if (got == .none) s.why = try std.fmt.allocPrint(s.a, "Resources has no {s}", .{s.asset});
            return got;
        }
        const bundle = if (s.file.len > 0) found: {
            const loaded = try Listing.loadedBundle(s.a, std.fs.path.basename(s.file));
            if (loaded != .none) break :found loaded;
            const holding = try Listing.bundleWith(s.a, s.asset);
            if (holding != .none) break :found holding;
            const opened_now = try openBundle(s.file);
            if (opened_now == .none) s.why = try std.fmt.allocPrint(s.a, "no loaded bundle has {s}, and Unity couldn't open {s}", .{ s.asset, s.file });
            break :found opened_now;
        } else found: {
            const loaded = try Listing.loadedBundle(s.a, s.bundle);
            if (loaded != .none) break :found loaded;
            const holding = try Listing.bundleWith(s.a, s.asset);
            if (holding != .none) break :found holding;
            // The game's let it go since, so it's opened again from where it was loaded
            const file = Listing.fileNamed(s.a, s.bundle) orelse Loads.fileOf(s.a, s.bundle) orelse {
                s.why = if (Loads.fromBytes(s.bundle))
                    try std.fmt.allocPrint(s.a, "{s} isn't loaded now, and Unity can't load it again, as the game gave it to Unity itself, not as a file. Perhaps it's encrypted or a custom format", .{s.bundle})
                else
                    try std.fmt.allocPrint(s.a, "no loaded bundle has {s}, and {s}'s file isn't known", .{ s.asset, s.bundle });
                break :found .none;
            };
            const opened_now = try openBundle(file);
            if (opened_now == .none) s.why = try std.fmt.allocPrint(s.a, "no loaded bundle has {s}, and Unity couldn't open {s}", .{ s.asset, file });
            break :found opened_now;
        };
        if (bundle == .none) return .none;
        const got = Engine.objectIn(try Engine.invoke("UnityEngine.AssetBundle:LoadAsset", bundle, .{text}));
        if (got == .none) s.why = try std.fmt.allocPrint(s.a, "the bundle {s} has no asset {s}", .{ try Listing.nameOf(s.a, bundle), s.asset });
        return got;
    }
};

/// Before Unity 7, objects made at runtime have negative instance ids.
fn madeWhileRunning(id: u64) bool {
    const gen = Engine.generation() orelse return false;
    return gen != .entity and @as(i32, @bitCast(@as(u32, @truncate(id)))) < 0;
}

/// The texture a sprite, UI image or material shows, else itself. A sprite's part of it goes in `region`.
fn behind(a: std.mem.Allocator, h: Handle, region: *?Rect) !Handle {
    const class = try classOf(a, h);
    if (std.mem.eql(u8, class, "UnityEngine.Sprite")) return spriteTexture(h, region);
    if (std.mem.eql(u8, class, "UnityEngine.UI.Image")) {
        // What it shows: its override, else its own
        const override = Engine.objectIn(try Engine.invoke("UnityEngine.UI.Image:get_overrideSprite", h, .{}));
        return spriteTexture(if (override != .none) override else Engine.objectIn(try Engine.invoke("UnityEngine.UI.Image:get_sprite", h, .{})), region);
    }
    if (std.mem.eql(u8, class, "UnityEngine.UI.RawImage")) return Engine.objectIn(try Engine.invoke("UnityEngine.UI.RawImage:get_texture", h, .{}));
    if (std.mem.eql(u8, class, "UnityEngine.Material")) return Engine.objectIn(try Engine.invoke("UnityEngine.Material:get_mainTexture", h, .{}));
    return h;
}

/// Its texture, and where it is in it. Tightly packed ones have no rect, so all of it's shown.
fn spriteTexture(sprite: Handle, region: *?Rect) !Handle {
    if (sprite == .none) return .none;
    const texture = Engine.objectIn(try Engine.invoke("UnityEngine.Sprite:get_texture", sprite, .{}));
    const box = switch (Engine.invoke("UnityEngine.Sprite:get_textureRect", sprite, .{}) catch return texture) {
        .object => |at| at,
        else => return texture,
    };
    if (box == 0) return texture;
    var got: [4]f64 = undefined;
    // From the bottom row, which the GPU keeps first as Unity uploads them
    for (&got, [_][]const u8{ "m_XMin", "m_YMin", "m_Width", "m_Height" }) |*o, field| {
        const v = (runtime.get(box, .from(field)).get() catch return texture).get() orelse return texture;
        o.* = switch (v) {
            .number => |n| @max(@round(n), 0),
            else => return texture,
        };
    }
    if (got[2] > 0 and got[3] > 0) region.* = .{ .x = @intFromFloat(got[0]), .y = @intFromFloat(got[1]), .width = @intFromFloat(got[2]), .height = @intFromFloat(got[3]) };
    return texture;
}

/// Its class's full name, in `a`.
fn classOf(a: std.mem.Allocator, h: Handle) ![]const u8 {
    const object = Engine.objectOf(h);
    if (object == 0) return "";
    const full = runtime.classOf(object).get() catch return "";
    return a.dupe(u8, full.slice());
}

fn streams(h: Handle) bool {
    return flag(Engine.invoke("UnityEngine.Texture2D:get_streamingMipmaps", h, .{}) catch return false);
}

fn integer(v: W.ManagedValue.Value) i64 {
    return switch (v) {
        .integer => |i| i,
        .object => |at| @intCast(at),
        else => 0,
    };
}

fn flag(v: W.ManagedValue.Value) bool {
    return switch (v) {
        .flag => |f| f,
        else => false,
    };
}

/// A bundle the game hasn't loaded, opened from its file till what's loaded from it has been read.
fn openBundle(file: []const u8) !Handle {
    if (opened != 0 and std.mem.eql(u8, opened_file.items, file)) {
        const h = Listing.byId(opened);
        if (Engine.alive(h)) return h;
    }
    closeOpened();
    const got = Engine.objectIn(try Engine.call("UnityEngine.AssetBundle:LoadFromFile", .{W.ManagedValue.Value{ .text = .from(file) }}));
    if (got == .none) return .none;
    opened_file.clearRetainingCapacity();
    try opened_file.appendSlice(gpa, file);
    opened = Engine.idOf(got);
    log.write(.debug, "Opened {s} to load a texture from it", .{file});
    return got;
}

/// The last open lets go of what was asked of the game for them.
fn done() void {
    if (@atomicRmw(u32, &opens, .Sub, 1, .acq_rel) != 1) return;
    var nothing: u8 = 0;
    Listing.onMain(&nothing, letGo) catch {};
}

fn letGo(_: *u8) void {
    // Another may have begun meanwhile
    if (@atomicLoad(u32, &opens, .acquire) != 0) return;
    unstream();
    closeOpened();
}

/// Unloads the bundle opened for a texture, with what was loaded from it.
fn closeOpened() void {
    if (opened == 0) return;
    if (streamed != 0) unstream();
    const h = Listing.byId(opened);
    if (Engine.alive(h)) _ = Engine.invoke("UnityEngine.AssetBundle:Unload", h, .{W.ManagedValue.Value{ .flag = true }}) catch {};
    opened = 0;
}

/// Lets the game's streaming have its mips back.
fn unstream() void {
    if (streamed == 0) return;
    const h = Listing.byId(streamed);
    if (Engine.alive(h)) _ = Engine.invoke("UnityEngine.Texture2D:ClearRequestedMipmapLevel", h, .{}) catch {};
    streamed = 0;
}

/// `IUnknown`'s, so a D3D texture outlives Unity letting it go till it's read.
fn addRef(object: usize) void {
    _ = unknown(object)[1](@ptrFromInt(object));
}

fn release(object: u64) void {
    const at: usize = @intCast(object);
    _ = unknown(at)[2](@ptrFromInt(at));
}

fn unknown(object: usize) *const [3]*const fn (*anyopaque) callconv(.winapi) u32 {
    return @as(*const *const [3]*const fn (*anyopaque) callconv(.winapi) u32, @ptrFromInt(object)).*;
}

/// Unity's `GraphicsFormat` as the `VkFormat` it makes, for ones DXGI has too. 0 for the rest.
fn vulkanFormat(format: i64) u32 {
    return switch (format) {
        4 => 43, // R8G8B8A8_SRGB
        5 => 9, // R8_UNorm
        6 => 16, // R8G8_UNorm
        8 => 37, // R8G8B8A8_UNorm
        9 => 10, // R8_SNorm
        10 => 17, // R8G8_SNorm
        12 => 38, // R8G8B8A8_SNorm
        21 => 70, // R16_UNorm
        22 => 77, // R16G16_UNorm
        24 => 91, // R16G16B16A16_UNorm
        45 => 76, // R16_SFloat
        46 => 83, // R16G16_SFloat
        48 => 97, // R16G16B16A16_SFloat
        49 => 100, // R32_SFloat
        50 => 103, // R32G32_SFloat
        52 => 109, // R32G32B32A32_SFloat
        57 => 50, // B8G8R8A8_SRGB
        59 => 44, // B8G8R8A8_UNorm
        68 => 4, // R5G6B5_UNormPack16
        73 => 123, // E5B9G9R9_UFloatPack32
        74 => 122, // B10G11R11_UFloatPack32
        75 => 64, // A2B10G10R10_UNormPack32
        96 => 134, // RGBA_DXT1_SRGB
        97 => 133, // RGBA_DXT1_UNorm
        98 => 136, // RGBA_DXT3_SRGB
        99 => 135, // RGBA_DXT3_UNorm
        100 => 138, // RGBA_DXT5_SRGB
        101 => 137, // RGBA_DXT5_UNorm
        102 => 139, // R_BC4_UNorm
        103 => 140, // R_BC4_SNorm
        104 => 141, // RG_BC5_UNorm
        105 => 142, // RG_BC5_SNorm
        106 => 143, // RGB_BC6H_UFloat
        107 => 144, // RGB_BC6H_SFloat
        108 => 146, // RGBA_BC7_SRGB
        109 => 145, // RGBA_BC7_UNorm
        else => 0,
    };
}

test "Unity's graphics formats are Vulkan's" {
    try std.testing.expectEqual(@as(u32, 37), vulkanFormat(8));
    try std.testing.expectEqual(@as(u32, 146), vulkanFormat(108));
    try std.testing.expectEqual(@as(u32, 0), vulkanFormat(3));
}
