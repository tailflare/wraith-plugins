//! Opens textures, and those materials, sprites and fonts show.

const std = @import("std");
const sdk = @import("wraith_sdk");
const rt = @import("skry_rt_zig");
const Assets = @import("Assets.zig");
const Gpu = @import("Gpu.zig");
const Reflection = @import("Reflection.zig");
const wraith = @import("wraith");
const U = @import("unrealplugin").UnrealPlugin;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const math = @import("wraith_math").Wraith.Math;
const gpa = sdk.allocator;
const io = sdk.io;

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
    cube: usize = 0,
    cube_target: usize = 0,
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
    var engine: [11]usize = undefined;
    ue.findIn("/Script/Engine", &.{ "Texture2D", "TextureRenderTarget2D", "Texture2DDynamic", "MaterialInstance", "TextureParameterValue", "Material", "MaterialTextureInfo", "SlateBrushAsset", "Font", "TextureCube", "TextureRenderTargetCube" }, &engine);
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
        .cube = engine[9],
        .cube_target = engine[10],
        .sprite = ue.objectIn("/Script/Paper2D", "PaperSprite"),
        .image = ue.objectIn("/Script/UMG", "Image"),
    };
    if (classes.texture2d == 0) return sdk.log.write(.info, "Unreal's Texture2D class isn't there, so textures can't be opened", .{});
    modules = .find(given.memory());
    const types = [_]W.AssetType{
        .{ .name = .from("Texture2D"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("LightMapTexture2D"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("ShadowMapTexture2D"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("TextureRenderTarget2D"), .label = .from("Render textures"), .icon = .from("image") },
        .{ .name = .from("TextureCube"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("TextureRenderTargetCube"), .label = .from("Render textures"), .icon = .from("image") },
        .{ .name = .from("Texture2DDynamic"), .label = .from("Textures"), .icon = .from("image") },
        .{ .name = .from("Material"), .label = .from("Materials"), .icon = .from("image") },
        .{ .name = .from("MaterialInstanceConstant"), .label = .from("Materials"), .icon = .from("image") },
        .{ .name = .from("MaterialInstanceDynamic"), .label = .from("Materials"), .icon = .from("image") },
        .{ .name = .from("PaperSprite"), .label = .from("Sprites"), .icon = .from("image") },
        .{ .name = .from("SlateBrushAsset"), .label = .from("Brushes"), .icon = .from("image") },
        .{ .name = .from("Font"), .label = .from("Fonts"), .icon = .from("image") },
    };
    handler = given.assets().handle(&types, .from(picture), .from(items), .none);
}

/// Before the loop stops, waiting out opens.
pub fn stop() void {
    sdk.drop(&handler);
    classes = .{};
}

const AssetError = W.AssetError.Error;

/// For `Assets.handle`, in a task.
fn picture(asset: W.Asset, _: W.ByteReader, item: u64, _: u32) AssetError!W.Image {
    const r = api.runtime();
    if (modules.d3d11 == null and modules.d3d12[0] == null) return rt.explain(r, error.Unsupported, "only D3D11 and D3D12 games' textures can be opened", .{});
    var step: Step = .{ .key = asset.key, .item = item };
    const time = api.time();
    const began = time.real();
    const got = while (true) {
        step.as_is = time.real() - began > stream_wait_s;
        api.tasks().within(W.Update, .after, .init(&step, Step.run)) catch |err| return rt.explain(r, error.Failed, "{s}", .{whyNot(err)});
        switch (step.outcome) {
            .texture => |t| break t,
            .again => if (!api.tasks().sleep(50 * std.time.ns_per_ms)) return rt.explain(r, error.Failed, "the open was cancelled", .{}),
            .missing => |why| return rt.explain(r, error.NotFound, "{s}", .{why}),
            .unsupported => |why| return rt.explain(r, error.Unsupported, "{s}", .{why}),
            .failed => |why| return rt.explain(r, error.Failed, "{s}", .{why}),
        }
    };
    defer Gpu.release(@intCast(got.handle));
    return rt.await(io, api.graphics().read(got)) catch |err| if (rt.isFailure(err)) rt.explain(r, error.Failed, "the read was cancelled", .{}) else rt.explain(r, if (err == error.Unsupported) error.Unsupported else error.Failed, "{s}", .{sdk.log.explain(err)});
}

/// One try at a texture, on the game thread.
const Step = struct {
    key: u64,
    item: u64,

    /// Done waiting for streamed mips.
    as_is: bool = false,

    /// A base material's texture known only by name, once found.
    named: ?Reflection.Live = null,

    outcome: Outcome = .{ .missing = "" },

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
            if (s.named) |n| if (ue.objects.has(n)) break :named n.object;
            const found = textureNamed(name) orelse return .{ .missing = "its texture isn't loaded" };
            s.named = ue.objects.liveOf(found);
            break :named found;
        } else source.texture;
        const kind = kindOf(tex) orelse return .{ .unsupported = "only 2D textures, cubes, render targets and dynamic textures can be opened" };
        const width, const height = sizeOf(tex, kind);
        const streams = kind == .texture2d;
        if (streams and !s.as_is and U.Texture2D.SetForceMipLevelsToBeResident_find() != null) U.Texture2D.SetForceMipLevelsToBeResident(@ptrFromInt(tex), resident_s).check() catch {};
        const class_size: usize = @intCast(@max(ue.structSize(ue.classOf(tex) orelse 0) orelse 0, 0));
        const is_cube = kind == .cube or kind == .cube_target;
        const found = try Gpu.find(gpa, ue.mem, &modules, tex, ue.objectSize(), class_size, width, height, if (is_cube) 6 else 1) orelse {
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
            .cube = is_cube,
        } };
    }
};

const Kind = enum { texture2d, render_target, dynamic, cube, cube_target };

fn kindOf(obj: usize) ?Kind {
    if (ue.isLive(obj, classes.texture2d)) return .texture2d;
    if (is(obj, classes.render_target)) return .render_target;
    if (is(obj, classes.dynamic)) return .dynamic;
    if (is(obj, classes.cube)) return .cube;
    if (is(obj, classes.cube_target)) return .cube_target;
    return null;
}

/// At its biggest, or 0 if it can't say.
fn sizeOf(obj: usize, kind: Kind) [2]u32 {
    return switch (kind) {
        .texture2d => if (U.Texture2D.Blueprint_GetSizeX_find() == null or U.Texture2D.Blueprint_GetSizeY_find() == null) .{ 0, 0 } else .{
            positive(U.Texture2D.Blueprint_GetSizeX(@ptrFromInt(obj)).get() catch 0),
            positive(U.Texture2D.Blueprint_GetSizeY(@ptrFromInt(obj)).get() catch 0),
        },
        .render_target => fieldSize(@as(*U.TextureRenderTarget2D, @ptrFromInt(obj))),
        .dynamic => fieldSize(@as(*U.Texture2DDynamic, @ptrFromInt(obj))),
        .cube => .{ 0, 0 },
        .cube_target => target: {
            if (U.TextureRenderTargetCube.SizeX_place_find() == null) break :target .{ 0, 0 };
            const side = positive(U.TextureRenderTargetCube.SizeX(@ptrFromInt(obj)));
            break :target .{ side, side };
        },
    };
}

fn fieldSize(of: anytype) [2]u32 {
    const T = @typeInfo(@TypeOf(of)).pointer.child;
    if (T.SizeX_place_find() == null or T.SizeY_place_find() == null) return .{ 0, 0 };
    return .{ positive(of.SizeX()), positive(of.SizeY()) };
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
        if (U.MaterialInstance.Parent_place_find() == null) return null;
        return resolve(@intFromPtr(U.MaterialInstance.Parent(@ptrFromInt(obj))), item, hops + 1);
    }
    if (is(obj, classes.material)) return materialTexture(obj, item);
    if (is(obj, classes.sprite)) {
        const S = U.PaperSprite;
        const sprite: *S = @ptrFromInt(obj);
        if (S.BakedSourceTexture_place_find() == null) return null;
        var s = resolve(@intFromPtr(sprite.BakedSourceTexture()), 0, hops + 1) orelse return null;
        if (S.BakedSourceUV_place_find() == null or S.BakedSourceDimension_place_find() == null) return s;
        const at = ue.vector(2, sprite.BakedSourceUV());
        const wh = ue.vector(2, sprite.BakedSourceDimension());
        if (wh[0] >= 1 and wh[1] >= 1) s.crop = .{ .x = @intFromFloat(@round(@max(at[0], 0))), .y = @intFromFloat(@round(@max(at[1], 0))), .width = @intFromFloat(@round(wh[0])), .height = @intFromFloat(@round(wh[1])) };
        return s;
    }
    if (brushOf(obj)) |brush| {
        if (U.SlateBrush.ResourceObject_place_find() == null) return null;
        return resolve(@intFromPtr(brush.ResourceObject()), item, hops + 1);
    }
    if (is(obj, classes.font)) {
        const pages = pagesOf(obj);
        const page: usize = if (item > 0) @intCast(item - 1) else 0;
        if (page >= pages.len) return null;
        return resolve(@intFromPtr(pages[page]), 0, hops + 1);
    }
    return null;
}

fn is(obj: usize, class: usize) bool {
    return class != 0 and ue.isLive(obj, class);
}

/// A brush asset's or UMG image's `SlateBrush`.
fn brushOf(obj: usize) ?*U.SlateBrush {
    if (is(obj, classes.brush_asset)) return if (U.SlateBrushAsset.Brush_place_find() != null) U.SlateBrushAsset.Brush(@ptrFromInt(obj)) else null;
    if (is(obj, classes.image)) return if (U.Image.Brush_place_find() != null) U.Image.Brush(@ptrFromInt(obj)) else null;
    return null;
}

/// A material instance's parameter by `item`, or the one most like a base colour.
fn instanceTexture(obj: usize, item: u64) ?usize {
    const params = paramsOf(obj);
    var buf: [Reflection.Names.text_most]u8 = undefined;
    var best: usize = 0;
    var best_score: u8 = 0;
    for (0..params.num) |i| {
        const tex = @intFromPtr(params.at(i).ParameterValue() orelse continue);
        const name = ue.fname(@intFromPtr(params.at(i).ParameterInfo()), &buf) orelse continue;
        const score = @min(scoreOf(name, item), most(tex, item));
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
    for (referenced(obj)) |ref| {
        const tex = @intFromPtr(ref orelse continue);
        if (kindOf(tex) == null) continue;
        const score = @min(scoreOf(ue.nameOf(tex, &buf) orelse continue, item), most(tex, item));
        if (score > best_score) {
            best = tex;
            best_score = score;
        }
    }
    if (best != 0) return .{ .texture = best };
    const infos = infosOf(obj);
    var best_name: ?Reflection.FName = null;
    for (0..infos.num) |i| {
        const at = @intFromPtr(infos.at(i).TextureName());
        const score = scoreOf(ue.fname(at, &buf) orelse continue, item);
        if (score > best_score) {
            best_name = ue.readName(at);
            best_score = score;
        }
    }
    return .{ .named = best_name orelse return null };
}

fn referenced(obj: usize) []const ?*U.Texture {
    if (U.Material.CachedExpressionData_place_find() == null or U.MaterialCachedExpressionData.ReferencedTextures_place_find() == null) return &.{};
    return Reflection.itemsOf(U.Material.CachedExpressionData(@ptrFromInt(obj)).ReferencedTextures());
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

/// The best score a texture can have. A cube's hardly a base colour.
fn most(tex: usize, item: u64) u8 {
    return if (item == 0 and (is(tex, classes.cube) or is(tex, classes.cube_target))) 1 else 4;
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

fn pagesOf(font: usize) []const ?*U.Texture {
    return if (U.Font.Textures_place_find() != null) Reflection.itemsOf(U.Font.Textures(@ptrFromInt(font))) else &.{};
}

/// A material instance's, or none.
fn paramsOf(instance: usize) Structs(U.TextureParameterValue) {
    const V = U.TextureParameterValue;
    if (V.ParameterInfo_place_find() == null or V.ParameterValue_place_find() == null or U.MaterialInstance.TextureParameterValues_place_find() == null) return .{};
    return .of(U.MaterialInstance.TextureParameterValues(@ptrFromInt(instance)), classes.param);
}

fn infosOf(material: usize) Structs(U.MaterialTextureInfo) {
    if (U.MaterialTextureInfo.TextureName_place_find() == null or U.MaterialInterface.TextureStreamingData_place_find() == null) return .{};
    return .of(U.MaterialInterface.TextureStreamingData(@ptrFromInt(material)), classes.info);
}

/// A list of structs, whose size differs between games.
fn Structs(comptime T: type) type {
    return struct {
        data: usize = 0,
        num: usize = 0,
        size: usize = 0,

        fn of(list: U.TArray(T), strct: usize) @This() {
            const data = list.data orelse return .{};
            return .{ .data = @intFromPtr(data), .num = @intCast(@max(list.num, 0)), .size = structSize(strct) orelse return .{} };
        }

        fn at(l: @This(), i: usize) *T {
            return @ptrFromInt(l.data + i * l.size);
        }
    };
}

fn structSize(strct: usize) ?usize {
    if (strct == 0) return null;
    const size = ue.structSize(strct) orelse return null;
    return if (size > 0) @intCast(size) else null;
}

// Items

/// For `Assets.handle`, in a task: a material's textures, or a font's pages.
fn items(asset: W.Asset, _: W.ByteReader, into: W.AssetItems) AssetError!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var listing: Listing = .{ .a = arena.allocator(), .key = asset.key };
    api.tasks().within(W.Update, .after, .init(&listing, Listing.run)) catch |err| return rt.explain(api.runtime(), error.Failed, "{s}", .{whyNot(err)});
    if (listing.failed) return rt.explain(api.runtime(), error.Failed, "out of memory", .{});
    into.add(@as([]const W.AssetItem, listing.found.items));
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
            const params = paramsOf(obj);
            for (0..params.num) |i| {
                if (params.at(i).ParameterValue() == null) continue;
                try l.add(ue.fname(@intFromPtr(params.at(i).ParameterInfo()), &buf) orelse continue);
            }
        } else if (is(obj, classes.material)) {
            for (referenced(obj)) |ref| {
                const tex = @intFromPtr(ref orelse continue);
                if (kindOf(tex) == null) continue;
                try l.add(ue.nameOf(tex, &buf) orelse continue);
            }
            if (l.found.items.len > 0) return;
            const infos = infosOf(obj);
            for (0..infos.num) |i| try l.add(ue.fname(@intFromPtr(infos.at(i).TextureName()), &buf) orelse continue);
        } else if (is(obj, classes.font)) {
            for (0..pagesOf(obj).len) |i| try l.found.append(l.a, .{ .id = i + 1, .name = .from(try std.fmt.allocPrint(l.a, page_prefix ++ "{d}", .{i})) });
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
        error.Deadlock => "it was asked where it can't wait for the game thread",
        error.Cancelled => "it was cancelled",
        error.Unexpected => "of an unknown error",
    };
}

const tests = struct {
    test "base colours first, else by name" {
        try std.testing.expect(colourScore("BaseColor_Tex") > colourScore("Normal"));
        try std.testing.expect(colourScore("Albedo") > colourScore("Tint Color"));
        try std.testing.expect(colourScore("Detail") > colourScore("ORM"));
        try std.testing.expectEqual(1, scoreOf("T_Sky", idOf("T_Sky")));
        try std.testing.expectEqual(0, scoreOf("T_Clouds", idOf("T_Sky")));
    }
};

test {
    _ = tests;
}
