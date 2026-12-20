//! The asset registry, for what's on disk and loading it. From wraith1's.

const std = @import("std");
const log = @import("log.zig");
const Loop = @import("Loop.zig");
const Mem = @import("Mem.zig");
const memory = @import("memory.zig");
const Reflection = @import("Reflection.zig");

const gpa = memory.allocator;
const P = Mem.ptr_size;

const Registry = @This();

/// `AssetRegistryHelpers`' default object, which its static functions are called on.
helpers: usize,

/// Any object of this class is the registry, where the helpers can't give it.
impl_class: usize,

get_registry: ?Call,
get_all: Call,
on_disk: Reflection.Bit,
out_at: usize,
get_asset: ?Call,

/// `FAssetData`'s size, and where its names are.
stride: usize,

package_at: usize,
asset_at: usize,

/// The class's short name: `AssetClass`, or `AssetClassPath`'s asset name from 5.1.
class_at: usize,

const Call = struct { function: usize, size: usize };

/// Walks every object, so in a task. Null if this Unreal hasn't one, logged.
pub fn find(ue: *const Reflection) ?Registry {
    var classes: [5]usize = undefined;
    ue.findIn("/Script/AssetRegistry", &.{ "AssetRegistry", "AssetRegistryImpl", "AssetRegistryHelpers", "Default__AssetRegistryHelpers", "AssetData" }, &classes);
    // Newer engines keep AssetData in CoreUObject
    var data: [1]usize = .{classes[4]};
    if (data[0] == 0) ue.findIn("/Script/CoreUObject", &.{"AssetData"}, &data);
    for ([_]usize{ classes[0], data[0] }, [_][]const u8{ "AssetRegistry", "AssetData" }) |c, n| if (c == 0) {
        log.write(.info, "Unreal's {s} isn't there, so only loaded assets are listed", .{n});
        return null;
    };
    const asset_data = data[0];
    const get_all = callOf(ue, classes[0], "GetAllAssets") orelse return missing("AssetRegistry has no GetAllAssets");
    const on_disk = ue.bitOf(get_all.function, "bIncludeOnlyOnDiskAssets") orelse return missing("GetAllAssets has no bIncludeOnlyOnDiskAssets");
    const out_at = ue.offsetOf(get_all.function, "OutAssetData") orelse return missing("GetAllAssets has no OutAssetData");
    const package_at = ue.offsetOf(asset_data, "PackageName") orelse return missing("AssetData has no PackageName");
    const asset_at = ue.offsetOf(asset_data, "AssetName") orelse return missing("AssetData has no AssetName");
    const class_at = if (ue.offsetOf(asset_data, "AssetClassPath")) |at| at + ue.name_size else ue.offsetOf(asset_data, "AssetClass") orelse return missing("AssetData has no AssetClass");
    const stride: usize = @intCast(@max(ue.structSize(asset_data) orelse 0, 0));
    if (stride == 0) return missing("AssetData's size can't be read");
    const has_helpers = classes[2] != 0 and classes[3] != 0;
    return .{
        .helpers = classes[3],
        .impl_class = classes[1],
        .get_registry = if (has_helpers) callOf(ue, classes[2], "GetAssetRegistry") else null,
        .get_all = get_all,
        .on_disk = on_disk,
        .out_at = out_at,
        .get_asset = if (has_helpers) callOf(ue, classes[2], "GetAsset") else null,
        .stride = stride,
        .package_at = package_at,
        .asset_at = asset_at,
        .class_at = class_at,
    };
}

fn missing(what: []const u8) ?Registry {
    log.write(.info, "{s}, so only loaded assets are listed", .{what});
    return null;
}

fn callOf(ue: *const Reflection, class: usize, name: []const u8) ?Call {
    const function = ue.functionNamed(class, name) orelse return null;
    const size: usize = @intCast(@max(ue.structSize(function) orelse return null, 0));
    return .{ .function = function, .size = size };
}

/// Each `FAssetData` on disk, in the engine's array, which is never freed. Game thread.
pub fn all(r: *const Registry, ue: *const Reflection) error{OutOfMemory}!?Mem.TArray {
    const registry = r.object(ue) orelse return null;
    const params = try gpa.alignedAlloc(u8, .@"16", @max(r.get_all.size, 1));
    defer gpa.free(params);
    @memset(params, 0);
    params[r.on_disk.offset] |= r.on_disk.mask;
    Loop.call(registry, r.get_all.function, params.ptr);
    return std.mem.bytesToValue(Mem.TArray, params[r.out_at..][0..@sizeOf(Mem.TArray)]);
}

/// From the helpers, else any object of the impl's class.
fn object(r: *const Registry, ue: *const Reflection) ?usize {
    if (r.get_registry) |c| {
        const params = gpa.alignedAlloc(u8, .@"16", @max(c.size, P)) catch return null;
        defer gpa.free(params);
        @memset(params, 0);
        Loop.call(r.helpers, c.function, params.ptr);
        // A `TScriptInterface`, its object first
        const got = std.mem.readInt(usize, params[0..P], .little);
        if (got != 0) return got;
    }
    if (r.impl_class == 0) return null;
    for (0..ue.objects.countPlain()) |i| {
        const obj = ue.objects.getPlain(i);
        if (obj != 0 and ue.mem.live(usize, obj + Reflection.object.class) == r.impl_class) return obj;
    }
    return null;
}

/// Loads an asset by its record, as `GetAsset` does, or 0. Game thread.
pub fn load(r: *const Registry, ue: *const Reflection, record: usize) usize {
    const c = r.get_asset orelse return 0;
    const data_at = ue.offsetOf(c.function, "InAssetData") orelse return 0;
    const result_at = ue.offsetOf(c.function, "ReturnValue") orelse return 0;
    const params = gpa.alignedAlloc(u8, .@"16", @max(c.size, data_at + r.stride, result_at + P)) catch return 0;
    defer gpa.free(params);
    @memset(params, 0);
    @memcpy(params[data_at..][0..r.stride], @as([*]const u8, @ptrFromInt(record))[0..r.stride]);
    Loop.call(r.helpers, c.function, params.ptr);
    return std.mem.readInt(usize, params[result_at..][0..P], .little);
}
