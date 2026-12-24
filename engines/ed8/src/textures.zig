//! The files in the game's packages, and its textures shown.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const rt = @import("skry_rt_zig");
const Package = @import("Package.zig");
const Phyre = @import("Phyre.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;

const a = sdk.allocator;
const Error = W.AssetError.Error;

var api: W.Api = .none;
var handler: Skry.Owned = .none;

/// `W.AssetEntry.type` of the packages.
pub const package = "package";

const ending = ".dds.phyre";

pub fn start(given: W.Api) void {
    api = given;
    handler = given.assets().handle(&[_]W.AssetType{.{ .name = .from(package), .label = .from("Packages"), .icon = .from("package") }}, .from(picture), .from(items), .from(read));
}

pub fn stop() void {
    sdk.drop(&handler);
}

fn items(_: W.Asset, data: W.ByteReader, into: W.AssetItems) Error!void {
    const table = try tableOf(data);
    defer table.owner.drop();
    const entries = std.mem.bytesAsSlice([Package.entry_size]u8, table.bytes.slice());
    var all: std.ArrayList(W.AssetItem) = .empty;
    defer all.deinit(a);
    for (entries, 0..) |*bytes, i| {
        const e = Package.entryAt(bytes);
        all.append(a, .{ .id = i, .name = .from(e.name), .hasPicture = isTexture(e), .fileSize = .from(@as(u64, e.size)) }) catch return noMemory();
    }
    into.add(@as([]const W.AssetItem, all.items));
}

fn isTexture(e: Package.Entry) bool {
    return std.ascii.endsWithIgnoreCase(e.name, ending);
}

fn read(_: W.Asset, data: W.ByteReader, item: u64) Error!Skry.Blob {
    const table = try tableOf(data);
    defer table.owner.drop();
    return unpacked(data, try entryOf(table, item));
}

/// In `table`.
fn entryOf(table: Skry.Blob, item: u64) Error!Package.Entry {
    const entries = std.mem.bytesAsSlice([Package.entry_size]u8, table.bytes.slice());
    return if (item < entries.len) Package.entryAt(&entries[@intCast(item)]) else error.NotFound;
}

/// A cube's is its six sides, one under the other.
fn picture(_: W.Asset, data: W.ByteReader, item: u64, _: u32) Error!W.Image {
    const table = try tableOf(data);
    defer table.owner.drop();
    const e = try entryOf(table, item);
    if (!isTexture(e)) return explain(error.Unsupported, "{s} isn't a texture", .{e.name});
    const file = try unpacked(data, e);
    defer file.owner.drop();
    var unknown: []const u8 = "";
    const x = (Phyre.read(file.bytes.slice(), &unknown) catch return explain(error.Failed, "{s} isn't a texture this can read", .{e.name})) orelse
        return explain(error.Unsupported, "{s} is {s}, which can't be shown yet", .{ e.name, unknown });
    const column = if (x.sides > 1) x.column(a) catch return noMemory() else null;
    defer if (column) |all| a.free(all);
    return api.images().make(.{
        .size = .{ .width = x.width, .height = x.height * x.sides },
        .format = switch (x.format) {
            .DXT1 => .bc1_rgba_unorm,
            .DXT3 => .bc2_unorm,
            .DXT5 => .bc3_unorm,
            .BC7 => .bc7_unorm,
            .RGBA8 => .r8g8b8a8_unorm,
        },
        .levels = if (column == null) x.levels else 1,
    }, column orelse x.pixels) catch |err| explain(error.Failed, "{s}", .{rt.explanation(api.runtime(), err)});
}

/// The list of what's in it, the caller's to drop.
fn tableOf(data: W.ByteReader) Error!Skry.Blob {
    const header = try part(data, 0, Package.header_size);
    defer header.owner.drop();
    return part(data, Package.header_size, @as(u64, Package.countIn(header.bytes.slice()[0..Package.header_size])) * Package.entry_size);
}

fn part(data: W.ByteReader, offset: u64, size: u64) Error!Skry.Blob {
    const all = data.size() orelse std.math.maxInt(u64);
    if (offset > all or size > all - offset) return explain(error.Failed, "it's cut short", .{});
    const blob = data.read(offset, size) catch |err| return explain(error.Failed, "{s}", .{rt.explanation(api.runtime(), err)});
    if (blob.bytes.slice().len == size) return blob;
    blob.owner.drop();
    return explain(error.Failed, "it's cut short", .{});
}

/// One of its files, the caller's to drop.
fn unpacked(data: W.ByteReader, e: Package.Entry) Error!Skry.Blob {
    const from = try part(data, e.start, e.packed_size);
    if (e.compression == .none) return from;
    defer from.owner.drop();
    const blob = api.runtime().blob(e.size);
    if (blob.owner.table == null) return noMemory();
    errdefer blob.owner.drop();
    const into = @constCast(blob.bytes.slice());
    switch (e.compression) {
        .lzss => Package.unpackLzss(from.bytes.slice(), into) catch return explain(error.Failed, "{s} is damaged", .{e.name}),
        .lz4 => {
            const n = api.compression().decompress(.lz4, from.bytes.slice(), into) catch |err| return explain(error.Failed, "{s}: {s}", .{ e.name, rt.explanation(api.runtime(), err) });
            if (n != into.len) return explain(error.Failed, "{s} is damaged", .{e.name});
        },
        else => return explain(error.Unsupported, "{s} has unknown compression {d}", .{ e.name, @backingInt(e.compression) }),
    }
    return blob;
}

fn explain(err: Error, comptime format: []const u8, values: anytype) Error {
    return rt.explain(api.runtime(), err, format, values);
}

fn noMemory() Error {
    return explain(error.Failed, "out of memory", .{});
}
