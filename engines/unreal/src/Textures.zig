//! Opens textures, and those materials, sprites and fonts show. From wraith1's.

const std = @import("std");
const rt = @import("skry_rt_zig");
const Assets = @import("Assets.zig");
const Gpu = @import("Gpu.zig");
const log = @import("log.zig");
const Mem = @import("Mem.zig");
const memory = @import("memory.zig");
const Reflection = @import("Reflection.zig");
const wraith = @import("wraith");
const U = @import("unreal").Unreal;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const math = @import("wraith_math").Wraith.Math;
const gpa = memory.allocator;
const io = @import("io.zig").io;
const P = Mem.ptr_size;

/// How long it waits for streamed mips before taking what's there.
const stream_wait_s = 3;

/// How long a texture's asked to keep all its mips.
const resident_s = 10;

/// A font's pages are items `Page 0` on.
const page_prefix = "Page ";

var api: W.Api = .none;
var ue: *const Reflection = undefined;
var handler: Skry.Owned = .none;
var modules: Gpu.Modules = undefined;
var classes: Classes = .{};

const Classes = struct {
    texture2d: usize = 0,
    render_target: usize = 0,
    dynamic: usize = 0,
    instance: usize = 0,
    param: usize = 0,
    material: usize = 0,
    info: usize = 0,
    brush_asset: usize = 0,
    font: usize = 0,
    sprite: usize = 0,
    image: usize = 0,
};

/// After the loop's started. Walks the objects once for the classes.
pub fn start(given: W.Api, reflection: *const Reflection) void {
    api = given;
    ue = reflection;
    var engine: [9]usize = undefined;
    ue.findIn("/Script/Engine", &.{ "Texture2D", "TextureRenderTarget2D", "Texture2DDynamic", "MaterialInstance", "TextureParameterValue", "Material", "MaterialTextureInfo", "SlateBrushAsset", "Font" }, &engine);
    var sprite: [1]usize = undefined;
    ue.findIn("/Script/Paper2D", &.{"PaperSprite"}, &sprite);
    var image: [1]usize = undefined;
    ue.findIn("/Script/UMG", &.{"Image"}, &image);
    classes = .{
        .texture2d = engine[0],
        .render_target = engine[1],
        .dynamic = engine[2],
        .instance = engine[3],
        .param = engine[4],
        .material = engine[5],
        .info = engine[6],
        .brush_asset = engine[7],
        .font = engine[8],
        .sprite = sprite[0],
        .image = image[0],
    };
    if (classes.texture2d == 0) return log.write(.info, "Unreal's Texture2D class isn't there, so textures can't be opened", .{});
    modules = .find(given.memory());
    const types = [_]W.AssetType{
        .{ .name = .from("Texture2D"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("LightMapTexture2D"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("ShadowMapTexture2D"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("TextureRenderTarget2D"), .label = .from("Render textures"), .icon = .from("image") },
        .{ .name = .from("Texture2DDynamic"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("Material"), .label = .from("Materials"), .icon = .from("image") },
        .{ .name = .from("MaterialInstanceConstant"), .label = .from("Materials"), .icon = .from("image") },
        .{ .name = .from("MaterialInstanceDynamic"), .label = .from("Materials"), .icon = .from("image") },
        .{ .name = .from("PaperSprite"), .label = .from("Sprites"), .icon = .from("image") },
        .{ .name = .from("SlateBrushAsset"), .label = .from("Brushes"), .icon = .from("image") },
        .{ .name = .from("Font"), .label = .from("Fonts"), .icon = .from("image") },
    };
    handler = given.assets().handle(.from(&types), .from(open), .from(items));
}

/// Before the loop stops, waiting out opens.
pub fn stop() void {
    if (handler.table != null) handler.drop();
    handler = .none;
    classes = .{};
}

const AssetError = W.AssetError.Error;

/// For `Assets.handle`, in a task.
fn open(asset: W.Asset, item: u64, _: u32) AssetError!W.Image {
    const r = api.runtime();
    if (modules.d3d11 == null and modules.d3d12[0] == null) return rt.explain(r, error.Unsupported, "only D3D11 and D3D12 games' textures can be opened", .{});
    var step: Step = .{ .key = asset.key, .item = item };
    const time = api.time();
    const began = time.real();
    const got = while (true) {
        step.as_is = time.real() - began > stream_wait_s;
        api.tasks().within(W.Update, .after, .init(&step, Step.run)).check() catch |err| return rt.explain(r, error.Failed, "{s}", .{whyNot(err)});
        switch (step.outcome) {
            .texture => |t| break t,
            .again => if (!api.tasks().sleep(50 * std.time.ns_per_ms)) return rt.explain(r, error.Failed, "the open was cancelled", .{}),
            .missing => |why| return rt.explain(r, error.NotFound, "{s}", .{why}),
            .unsupported => |why| return rt.explain(r, error.Unsupported, "{s}", .{why}),
            .failed => |why| return rt.explain(r, error.Failed, "{s}", .{why}),
        }
    };
    defer Gpu.release(@intCast(got.handle));
    const read = rt.await(io, api.graphics().read(got)) catch return rt.explain(r, error.Failed, "the read was cancelled", .{});
    return read.get() catch |err| rt.explain(r, if (err == error.Unsupported) error.Unsupported else error.Failed, "{s}", .{log.explain(err)});
}

/// One try at a texture, on the game thread.
const Step = struct {
    key: u64,
    item: u64,

    /// Done waiting for streamed mips.
    as_is: bool = false,

    /// A base material's texture known only by name, once found.
    named: ?At = null,

    outcome: Outcome = .{ .missing = "" },

    const At = struct { object: usize, slot: u32 };

    const Outcome = union(enum) {
        /// With a reference taken, which the caller releases.
        texture: W.GameTexture,

        /// Its mips are streaming in.
        again,

        missing: []const u8,
        unsupported: []const u8,
        failed: []const u8,
    };

    fn run(s: *Step) void {
        s.outcome = s.texture() catch .{ .failed = "out of memory" };
    }

    fn texture(s: *Step) error{OutOfMemory}!Outcome {
        const obj = Assets.loaded(s.key) orelse return .{ .missing = "it isn't loaded, and the asset registry can't load it" };
        const source = resolve(obj, s.item, 0) orelse return .{ .missing = "it shows no texture" };
        const tex = if (source.named) |name| named: {
            if (s.named) |n| if (ue.objects.isAt(n.object, n.slot)) break :named n.object;
            const found = textureNamed(name) orelse return .{ .missing = "its texture isn't loaded" };
            s.named = .{ .object = found, .slot = ue.objects.slotOf(found) };
            break :named found;
        } else source.texture;
        const kind = kindOf(tex) orelse return .{ .unsupported = "only 2D textures, render targets and dynamic textures can be opened" };
        const width, const height = sizeOf(tex, kind);
        const streams = kind == .texture2d;
        if (streams and !s.as_is and U.Texture2D.SetForceMipLevelsToBeResident_find() != null) U.Texture2D.SetForceMipLevelsToBeResident(@ptrFromInt(tex), resident_s).check() catch {};
        const class_size: usize = @intCast(@max(ue.structSize(ue.classOf(tex) orelse 0) orelse 0, 0));
        const found = try Gpu.find(gpa, ue.mem, &modules, tex, ue.objectSize(), class_size, width, height) orelse {
            // Its resource is made on the render thread, a frame after loading
            return if (s.as_is) .{ .missing = "it has no GPU copy" } else .again;
        };
        if (streams and !s.as_is and width != 0 and found.width < width) {
            Gpu.release(found.handle);
            return .again;
        }
        return .{ .texture = .{
            .handle = found.handle,
            .size = .{ .width = found.width, .height = found.height },
            .levels = @max(found.mips, 1),
            .region = .from(source.crop),
        } };
    }
};

const Kind = enum { texture2d, render_target, dynamic };

fn kindOf(obj: usize) ?Kind {
    if (ue.isLive(obj, classes.texture2d)) return .texture2d;
    if (classes.render_target != 0 and ue.isLive(obj, classes.render_target)) return .render_target;
    if (classes.dynamic != 0 and ue.isLive(obj, classes.dynamic)) return .dynamic;
    return null;
}

/// At its biggest, or 0 if it can't say.
fn sizeOf(obj: usize, kind: Kind) [2]u32 {
    return switch (kind) {
        .texture2d => if (U.Texture2D.Blueprint_GetSizeX_find() == null or U.Texture2D.Blueprint_GetSizeY_find() == null) .{ 0, 0 } else .{
            positive(U.Texture2D.Blueprint_GetSizeX(@ptrFromInt(obj)).get() catch 0),
            positive(U.Texture2D.Blueprint_GetSizeY(@ptrFromInt(obj)).get() catch 0),
        },
        .render_target => fieldSize(obj, U.Textures.targetWidth_find, U.Textures.targetHeight_find),
        .dynamic => fieldSize(obj, U.Textures.dynamicWidth_find, U.Textures.dynamicHeight_find),
    };
}

fn fieldSize(obj: usize, width: anytype, height: anytype) [2]u32 {
    const w = declared(width) orelse return .{ 0, 0 };
    const h = declared(height) orelse return .{ 0, 0 };
    return .{ positive(ue.mem.live(i32, obj + w)), positive(ue.mem.live(i32, obj + h)) };
}

fn positive(v: i32) u32 {
    return @intCast(@max(v, 0));
}

/// The texture an asset shows, and which part of it.
const Source = struct {
    texture: usize = 0,
    crop: ?math.Rect = null,

    /// A base material's texture, known only by name.
    named: ?Reflection.FName = null,
};

/// How many hops it follows, like a brush to a sprite to its texture.
const most_hops = 4;

/// `item` picks a material's texture or a font's page, else the likeliest.
fn resolve(obj: usize, item: u64, hops: usize) ?Source {
    if (obj == 0 or hops > most_hops) return null;
    if (kindOf(obj) != null) return .{ .texture = obj };
    if (is(obj, classes.instance)) {
        if (instanceTexture(obj, item)) |tex| return resolve(tex, 0, hops + 1);
        const parent = ue.mem.ptr(obj + (declared(U.Textures.parent_find) orelse return null)) orelse return null;
        return resolve(parent, item, hops + 1);
    }
    if (is(obj, classes.material)) return materialTexture(obj, item);
    if (is(obj, classes.sprite)) {
        const tex = ue.mem.ptr(obj + (declared(U.Textures.spriteTexture_find) orelse return null)) orelse return null;
        var s = resolve(tex, 0, hops + 1) orelse return null;
        const corner = declared(U.Textures.spriteCorner_find) orelse return s;
        const size = declared(U.Textures.spriteSize_find) orelse return s;
        const at = vector2(obj + corner);
        const wh = vector2(obj + size);
        if (wh[0] >= 1 and wh[1] >= 1) s.crop = .{ .x = @intFromFloat(@round(@max(at[0], 0))), .y = @intFromFloat(@round(@max(at[1], 0))), .width = @intFromFloat(@round(wh[0])), .height = @intFromFloat(@round(wh[1])) };
        return s;
    }
    if (brushOf(obj)) |brush| {
        const resource = ue.mem.ptr(brush + (declared(U.Textures.brushResource_find) orelse return null)) orelse return null;
        return resolve(resource, item, hops + 1);
    }
    if (is(obj, classes.font)) {
        const pages = listAt(obj, U.Textures.fontPages_find) orelse return null;
        const page: usize = if (item > 0) @intCast(item - 1) else 0;
        if (page >= pages.num) return null;
        return resolve(ue.mem.ptr(pages.data + page * P) orelse return null, 0, hops + 1);
    }
    return null;
}

fn is(obj: usize, class: usize) bool {
    return class != 0 and ue.isLive(obj, class);
}

/// A brush asset's or UMG image's `SlateBrush`.
fn brushOf(obj: usize) ?usize {
    if (is(obj, classes.brush_asset)) return obj + (declared(U.Textures.brushAsset_find) orelse return null);
    if (is(obj, classes.image)) return obj + (declared(U.Textures.imageBrush_find) orelse return null);
    return null;
}

/// A material instance's parameter by `item`, or the one most like a base colour.
fn instanceTexture(obj: usize, item: u64) ?usize {
    const params = listAt(obj, U.Textures.params_find) orelse return null;
    const stride = structSize(classes.param) orelse return null;
    const name_at = declared(U.Textures.paramName_find) orelse return null;
    const value_at = declared(U.Textures.paramValue_find) orelse return null;
    var buf: [Reflection.Names.text_most]u8 = undefined;
    var best: usize = 0;
    var best_score: u8 = 0;
    for (0..params.num) |i| {
        const at = params.data + i * stride;
        const tex = ue.mem.ptr(at + value_at) orelse continue;
        const name = ue.fname(at + name_at, &buf) orelse continue;
        const score = scoreOf(name, item);
        if (score > best_score) {
            best = tex;
            best_score = score;
        }
    }
    return if (best != 0) best else null;
}

/// A base material's texture by `item`, else the likeliest base colour.
fn materialTexture(obj: usize, item: u64) ?Source {
    var buf: [Reflection.Names.text_most]u8 = undefined;
    var best: usize = 0;
    var best_score: u8 = 0;
    if (referenced(obj)) |refs| for (0..refs.num) |i| {
        const tex = ue.mem.ptr(refs.data + i * P) orelse continue;
        if (kindOf(tex) == null) continue;
        const score = scoreOf(ue.nameOf(tex, &buf) orelse continue, item);
        if (score > best_score) {
            best = tex;
            best_score = score;
        }
    };
    if (best != 0) return .{ .texture = best };
    const infos = listAt(obj, U.Textures.streaming_find) orelse return null;
    const stride = structSize(classes.info) orelse return null;
    const name_at = declared(U.Textures.infoName_find) orelse return null;
    var best_name: ?Reflection.FName = null;
    for (0..infos.num) |i| {
        const at = infos.data + i * stride + name_at;
        const score = scoreOf(ue.fname(at, &buf) orelse continue, item);
        if (score > best_score) {
            best_name = ue.readName(at);
            best_score = score;
        }
    }
    return .{ .named = best_name orelse return null };
}

fn referenced(obj: usize) ?List {
    const cached = declared(U.Textures.cached_find) orelse return null;
    const refs = declared(U.Textures.referenced_find) orelse return null;
    return listAtOffset(obj + cached + refs);
}

/// A loaded 2D texture by name, in one look through the objects.
fn textureNamed(name: Reflection.FName) ?usize {
    for (0..ue.objects.countPlain()) |i| {
        const obj = ue.objects.getPlain(i);
        if (obj == 0) continue;
        const n = ue.readName(obj + Reflection.object.name) orelse continue;
        if (n.index != name.index or n.number != name.number) continue;
        if (kindOf(obj) != null) return obj;
    }
    return null;
}

/// By name, only the item's, else how much it sounds like a base colour.
fn scoreOf(name: []const u8, item: u64) u8 {
    if (item != 0) return if (idOf(name) == item) 1 else 0;
    return colourScore(name);
}

/// An item's id, by its name.
fn idOf(name: []const u8) u64 {
    return std.hash.Wyhash.hash(0, name) | 1;
}

/// 0 for no texture, 1 for any, up to 4 for a base colour.
fn colourScore(name: []const u8) u8 {
    for ([_][]const u8{ "basecolor", "base_color", "base color", "albedo", "diffuse" }) |w| if (std.ascii.findIgnoreCase(name, w) != null) return 4;
    for ([_][]const u8{ "color", "colour", "main" }) |w| if (std.ascii.findIgnoreCase(name, w) != null) return 3;
    for ([_][]const u8{ "normal", "mask", "rough", "metal", "orm", "noise" }) |w| if (std.ascii.findIgnoreCase(name, w) != null) return 1;
    return 2;
}

const List = struct { data: usize, num: usize };

fn listAt(obj: usize, find: anytype) ?List {
    return listAtOffset(obj + (declared(find) orelse return null));
}

fn listAtOffset(at: usize) ?List {
    const a = ue.mem.read(Mem.TArray, at) orelse return null;
    const data = @intFromPtr(a.data orelse return null);
    if (a.num <= 0) return null;
    return .{ .data = data, .num = @intCast(a.num) };
}

fn structSize(strct: usize) ?usize {
    if (strct == 0) return null;
    const size = ue.structSize(strct) orelse return null;
    return if (size > 0) @intCast(size) else null;
}

fn vector2(at: usize) [2]f64 {
    if (ue.layout.doubles) return ue.mem.read([2]f64, at) orelse .{ 0, 0 };
    const v = ue.mem.read([2]f32, at) orelse return .{ 0, 0 };
    return .{ v[0], v[1] };
}

// Items

/// For `Assets.handle`, in a task: a material's textures, or a font's pages.
fn items(asset: W.Asset, into: W.AssetItems) AssetError!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var listing: Listing = .{ .a = arena.allocator(), .key = asset.key };
    api.tasks().within(W.Update, .after, .init(&listing, Listing.run)).check() catch |err| return rt.explain(api.runtime(), error.Failed, "{s}", .{whyNot(err)});
    if (listing.failed) return rt.explain(api.runtime(), error.Failed, "out of memory", .{});
    into.add(.from(@as([]const W.AssetItem, listing.found.items)));
}

/// What's inside one, read on the game thread.
const Listing = struct {
    a: std.mem.Allocator,
    key: u64,
    found: std.ArrayList(W.AssetItem) = .empty,
    failed: bool = false,

    fn run(l: *Listing) void {
        l.list() catch {
            l.failed = true;
        };
    }

    fn list(l: *Listing) error{OutOfMemory}!void {
        const obj = Assets.loaded(l.key) orelse return;
        var buf: [Reflection.Names.text_most]u8 = undefined;
        if (is(obj, classes.instance)) {
            const params = listAt(obj, U.Textures.params_find) orelse return;
            const stride = structSize(classes.param) orelse return;
            const name_at = declared(U.Textures.paramName_find) orelse return;
            const value_at = declared(U.Textures.paramValue_find) orelse return;
            for (0..params.num) |i| {
                const at = params.data + i * stride;
                if ((ue.mem.ptr(at + value_at) orelse 0) == 0) continue;
                try l.add(ue.fname(at + name_at, &buf) orelse continue);
            }
        } else if (is(obj, classes.material)) {
            if (referenced(obj)) |refs| for (0..refs.num) |i| {
                const tex = ue.mem.ptr(refs.data + i * P) orelse continue;
                if (kindOf(tex) == null) continue;
                try l.add(ue.nameOf(tex, &buf) orelse continue);
            };
            if (l.found.items.len > 0) return;
            const infos = listAt(obj, U.Textures.streaming_find) orelse return;
            const stride = structSize(classes.info) orelse return;
            const name_at = declared(U.Textures.infoName_find) orelse return;
            for (0..infos.num) |i| try l.add(ue.fname(infos.data + i * stride + name_at, &buf) orelse continue);
        } else if (is(obj, classes.font)) {
            const pages = listAt(obj, U.Textures.fontPages_find) orelse return;
            for (0..pages.num) |i| try l.found.append(l.a, .{ .id = i + 1, .name = .from(try std.fmt.allocPrint(l.a, page_prefix ++ "{d}", .{i})) });
        }
    }

    /// Once by its name.
    fn add(l: *Listing, name: []const u8) error{OutOfMemory}!void {
        const id = idOf(name);
        for (l.found.items) |x| if (x.id == id) return;
        try l.found.append(l.a, .{ .id = id, .name = .from(try l.a.dupe(u8, name)) });
    }
};

/// Why the game thread didn't run what was asked.
fn whyNot(err: W.PhaseError.Error) []const u8 {
    return switch (err) {
        error.NoFrames => "Unreal's update hasn't run yet",
        error.CantMove => "it was asked where it can't wait for the game thread",
        error.Cancelled => "it was cancelled",
        error.Unexpected => "of an unknown error",
    };
}

fn declared(find: anytype) ?usize {
    const o = find() orelse return null;
    return if (o.* == 0) null else o.*;
}

test "base colours first, else by name" {
    try std.testing.expect(colourScore("BaseColor_Tex") > colourScore("Normal"));
    try std.testing.expect(colourScore("Albedo") > colourScore("Tint Color"));
    try std.testing.expect(colourScore("Detail") > colourScore("ORM"));
    try std.testing.expectEqual(1, scoreOf("T_Sky", idOf("T_Sky")));
    try std.testing.expectEqual(0, scoreOf("T_Clouds", idOf("T_Sky")));
}
