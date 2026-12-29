//! The Sky games' menus crash on someone in the party with no data, like Kurt in Sky 1st. They get what's made from a portrait they have, or a silhouette and "Unknown", and Estelle's rows.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const io = sdk.io;
const tables = @import("tables.zig");
const Routes = @import("routes.zig").Routes;
const portraits = @import("portraits.zig");
const T = @import("trails").Trails;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const skry = wraith.skry;

/// What each kind of portrait starts with, before a character like `c0100`, or `e0010` for Antoine the cat.
const kinds = [_][]const u8{ "st_", "fc_", "cn_", "sn_", "at_", "avf" };

const Picture = struct { kind: []const u8, file: []const u8 };

/// The size and format of the game's. Estelle's is used for a kind without one.
const shared = [_]Picture{
    .{ .kind = "st_", .file = @embedFile("portraits/st.dds.gz") },
    .{ .kind = "at_", .file = @embedFile("portraits/at.dds.gz") },
    .{ .kind = "avf", .file = @embedFile("portraits/avf.dds.gz") },
    .{ .kind = "sn_", .file = @embedFile("portraits/sn.dds.gz") },
};

const estelle = "c5000";
const estelle_id = 0;

pub fn StandIns(comptime tag: tables.Tag) type {
    return struct {
        const is_sky = tag == .Sora1 or tag == .Sora2;
        const found = if (tag == .Sora1) T.ResourceCache.texture_find else T.ResourceCache.textureWith_find;
        const pictures = shared ++ .{Picture{ .kind = "fc_", .file = if (tag == .Sora1) @embedFile("portraits/fc1.dds.gz") else @embedFile("portraits/fc2.dds.gz") }};
        const NameOf = if (is_sky) sdk.hooks.FnOf(@TypeOf(T.Portraits.nameOf_find(tag))) else fn () callconv(.c) void;
        const Texture = if (is_sky) sdk.hooks.FnOf(@TypeOf(found())) else fn () callconv(.c) void;

        var texture: W.Detour(Texture) = .{ .hook = .none, .original = undefined };
        var name_of: W.Detour(NameOf) = .{ .hook = .none, .original = undefined };
        var filling: Skry.Owned = .none;
        var adding: W.AskedWork = .none;
        var api: W.Api = .none;

        /// The files given so far, by portrait.
        var given_for: std.array_hash_map.String(Skry.Owned) = .empty;

        /// Over `given_for`.
        var lock: std.Io.Mutex = .init;

        pub fn start(given: W.Api) void {
            if (!is_sky) return;
            api = given;
            adding = given.phases().whenAsked(W.Update, .after, .from(addRows));
            if (sdk.hooks.add(Texture, found(), if (tag == .Sora1) looked else lookedWith, &texture, "there's no stand-ins for missing portraits", .{ .enabled = false })) texture.hook.setEnabled(true);
            if (sdk.hooks.add(NameOf, T.Portraits.nameOf_find(tag), named, &name_of, "there's no portraits for those with no name for one", .{ .enabled = false })) name_of.hook.setEnabled(true);
            const types = [_]skry.String{.from("dds")};
            filling = .from(given.assets().intercept(.{ .folder = .from("asset/dx11/image"), .types = .from(&types) }, .from(fill)));
        }

        pub fn stop() void {
            sdk.drop(&name_of.hook);
            sdk.drop(&texture.hook);
            sdk.drop(&filling);
            sdk.drop(&adding);
            for (given_for.keys(), given_for.values()) |name, *file| {
                sdk.drop(file);
                sdk.allocator.free(name);
            }
            given_for.deinit(sdk.allocator);
            given_for = .empty;
        }

        /// Someone in a party with no portrait's name gets one from their model's, like `c0530` for `chr0530`.
        fn named(all: *T.Portraits, out: *u8, character: u32, status: ?*T.StatusRow(tag), costume: ?*u8, kind: i32) callconv(.c) bool {
            if (name_of.original(all, out, character, status, costume, kind)) return true;
            var its = (status orelse return false).*;
            var ids: [Routes(tag).at_most]u32 = undefined;
            if (std.mem.findScalar(u32, Routes(tag).everyone(&ids), character) == null) return false;
            var buffer: [32]u8 = undefined;
            const portrait = portraitOf(tables.modelOf(tag, character) orelse return false, &buffer) orelse return false;
            its.portrait = @ptrCast(@constCast(portrait.ptr));
            return name_of.original(all, out, character, &its, costume, kind);
        }

        /// What's blank in an `fc_`, from the rest of it.
        fn fill(request: W.AssetRequest) W.AssetAnswer {
            for (request.ids.slice()) |*id| {
                if (id.kind == .path and std.mem.startsWith(u8, std.fs.path.basename(id.text.slice()), "fc_")) break;
            } else return .of(.nothing);
            if (request.original.table == null) return .of(.nothing);
            const made = filled(request.original) catch |err| {
                sdk.log.write(.warn, "can't fill in a portrait: {t}", .{err});
                return .of(.nothing);
            };
            return if (made) |image| .of(.{ .image = image }) else .of(.nothing);
        }

        fn filled(file: W.ByteReader) !?W.Image {
            // There's no file, which `looked` sees to
            const whole = api.bytes().readAll(file) catch return null;
            defer whole.owner.drop();
            const image = try api.images().decode(whole.bytes.slice(), .r8g8b8a8_unorm);
            defer image.drop();
            return portraits.filled(sdk.allocator, api.images(), image);
        }

        fn looked(cache: *T.ResourceCache, name: ?*u8, flags: u32) callconv(.c) usize {
            const it = texture.original(cache, name, flags);
            if (it != 0) return it;
            var plainer: Plainer = .of(name);
            while (plainer.next()) |other| {
                const found_ = texture.original(cache, other, flags);
                if (found_ != 0) return found_;
            }
            var buffer: [16]u8 = undefined;
            const other = instead(name, &buffer) orelse return 0;
            if (give(name)) {
                const ours = texture.original(cache, name, flags);
                if (ours != 0) return ours;
            }
            return texture.original(cache, other, flags);
        }

        fn lookedWith(cache: *T.ResourceCache, name: ?*u8, flags: u32, extra: u32) callconv(.c) usize {
            const it = texture.original(cache, name, flags, extra);
            if (it != 0) return it;
            var plainer: Plainer = .of(name);
            while (plainer.next()) |other| {
                const found_ = texture.original(cache, other, flags, extra);
                if (found_ != 0) return found_;
            }
            var buffer: [16]u8 = undefined;
            const other = instead(name, &buffer) orelse return 0;
            if (give(name)) {
                const ours = texture.original(cache, name, flags, extra);
                if (ours != 0) return ours;
            }
            return texture.original(cache, other, flags, extra);
        }

        /// Puts a picture in place of the missing file, for the game to load. False if there's none or it was already.
        fn give(name: ?*u8) bool {
            const text = std.mem.span(@as([*:0]const u8, @ptrCast(name orelse return false)));
            const file = for (pictures) |x| {
                if (std.mem.startsWith(u8, text, x.kind)) break x.file;
            } else return false;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            if (given_for.contains(text)) return false;
            place(text, file) catch |err| {
                api.log().write(.err, "can't give the game a stand-in portrait, so it's Estelle's");
                api.log().write(.err, @errorName(err));
                return false;
            };
            return true;
        }

        fn place(text: []const u8, file: []const u8) !void {
            const a = sdk.allocator;
            const path = try std.fmt.allocPrint(a, "asset/dx11/image/{s}.dds", .{text});
            defer a.free(path);
            const key = try a.dupe(u8, text);
            errdefer a.free(key);
            try given_for.ensureUnusedCapacity(a, 1);
            const whole = try api.compression().decompressAll(.gzip, file);
            defer whole.owner.drop();
            const reader = try api.bytes().reader(whole);
            const offer = api.assets().replace(.{ .kind = .path, .scope = .empty, .text = .from(path), .value = 0 }, .of(.{ .data = reader }));
            if (offer.table == null) return error.OutOfMemory;
            given_for.putAssumeCapacity(key, offer);
        }

        /// Someone without a portrait may not have rows either.
        fn instead(name: ?*u8, buffer: *[16]u8) ?*u8 {
            const other = estelles(std.mem.span(@as([*:0]const u8, @ptrCast(name orelse return null))), buffer) orelse return null;
            if (adding.table != null) adding.ask();
            return @ptrCast(@constCast(other.ptr));
        }

        /// For everyone in a party, on the game's thread.
        pub fn addRows() void {
            if (!is_sky) return;
            const all = (T.tables_find(tag) orelse return).* orelse return;
            var ids: [Routes(tag).at_most]u32 = undefined;
            const members = Routes(tag).everyone(&ids);
            copyRows(all.portraits, members);
            copyRows(all.results, members);
        }

        /// The table's file is shared and can't grow, so a bigger copy replaces it. The old one is left, as the game may still point in it.
        fn copyRows(holder: ?*T.TableHolder, ids: []const u32) void {
            const table = (holder orelse return).table orelse return;
            const sections: [*]const T.TableSection = @ptrCast(table.sections orelse return);
            const data: [*]const u8 = @ptrCast(table.data orelse return);
            const section = sections[table.section];
            if (section.stride < 2) return;
            const rows: Rows = .{ .bytes = data[section.offset..][0 .. @as(usize, section.count) * section.stride], .stride = section.stride };

            var missing: [Routes(tag).at_most]u16 = undefined;
            var n: usize = 0;
            for (ids) |id| {
                const short = std.math.cast(u16, id) orelse continue;
                if (rows.countOf(short) > 0 or std.mem.findScalar(u16, missing[0..n], short) != null) continue;
                missing[n] = short;
                n += 1;
            }
            const hers = rows.countOf(estelle_id);
            if (n == 0 or hers == 0) return;

            // The file is `#TBL`, how many sections it has, then those, then their rows
            const count = std.mem.readInt(u32, data[4..8], .little);
            var end: usize = 8 + count * @sizeOf(T.TableSection);
            for (sections[0..count]) |x| end = @max(end, x.offset + @as(usize, x.stride) * x.count);
            const to = std.mem.alignForward(usize, end, 16);

            const heap = (T.memory_find(tag) orelse return).* orelse return;
            if (T.GameHeap.allocate_find(tag) == null) return;
            const size = to + rows.bytes.len + hers * n * rows.stride;
            const copy = @as([*]u8, @ptrCast(heap.heap.allocate(tag, size) orelse return))[0..size];
            @memcpy(copy[0..end], data[0..end]);
            @memset(copy[end..to], 0);
            @memcpy(copy[to..][0..rows.bytes.len], rows.bytes);
            rows.copyTo(missing[0..n], copy[to + rows.bytes.len ..]);

            const copied: [*]T.TableSection = @ptrCast(@alignCast(copy.ptr + 8));
            copied[table.section].offset = @intCast(to);
            copied[table.section].count = @intCast(section.count + hers * n);
            table.start = @ptrCast(copy.ptr);
            table.sections = @ptrCast(copied);
            @atomicStore(?*u8, &table.data, @ptrCast(copy.ptr), .release);
        }
    };
}

/// A portrait's name with less and less after the character's, like `st_c0110` for `st_c0110_4k`.
const Plainer = struct {
    buffer: [64]u8 = undefined,
    len: usize = 0,

    /// Empty if it isn't a portrait's.
    fn of(name: ?*u8) Plainer {
        const text = std.mem.span(@as([*:0]const u8, @ptrCast(name orelse return .{})));
        var p: Plainer = .{};
        if (text.len >= p.buffer.len or characterIn(text) == null) return p;
        @memcpy(p.buffer[0..text.len], text);
        p.len = text.len;
        return p;
    }

    /// Lasts until the next.
    fn next(p: *Plainer) ?*u8 {
        const at = std.mem.findScalarLast(u8, p.buffer[0..p.len], '_') orelse return null;
        // `st_` itself ends in one
        if (at < 4) return null;
        p.buffer[at] = 0;
        p.len = at;
        return &p.buffer[0];
    }
};

/// `c0100` in `st_c0100`, with all that's after it. Null if it's not a portrait's.
fn characterIn(name: []const u8) ?[]const u8 {
    for (kinds) |kind| {
        if (!std.mem.startsWith(u8, name, kind)) continue;
        const rest = name[kind.len..];
        if (rest.len < 5 or (rest[0] != 'c' and rest[0] != 'e')) return null;
        for (rest[1..5]) |c| if (!std.ascii.isDigit(c)) return null;
        return rest;
    }
    return null;
}

/// `c0530` for `chr0530`, and `e0010` for `etc0010`. Null if it's not named like those.
fn portraitOf(model: []const u8, buffer: *[32]u8) ?[:0]const u8 {
    if (model.len < 7 or model.len > buffer.len or (model[0] != 'c' and model[0] != 'e')) return null;
    for (model[3..7]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.bufPrintSentinel(buffer, "{c}{s}", .{ model[0], model[3..] }, 0) catch unreachable;
}

/// A table's, each starting with its character's id.
const Rows = struct {
    bytes: []const u8,
    stride: usize,

    fn countOf(r: Rows, id: u16) usize {
        var n: usize = 0;
        var at: usize = 0;
        while (at < r.bytes.len) : (at += r.stride) n += @intFromBool(r.idAt(at) == id);
        return n;
    }

    fn idAt(r: Rows, at: usize) u16 {
        return std.mem.readInt(u16, r.bytes[at..][0..2], .little);
    }

    /// Estelle's, once for each of `ids`.
    fn copyTo(r: Rows, ids: []const u16, out: []u8) void {
        var to: usize = 0;
        for (ids) |id| {
            var at: usize = 0;
            while (at < r.bytes.len) : (at += r.stride) {
                if (r.idAt(at) != estelle_id) continue;
                @memcpy(out[to..][0..r.stride], r.bytes[at..][0..r.stride]);
                std.mem.writeInt(u16, out[to..][0..2], id, .little);
                to += r.stride;
            }
        }
    }
};

/// Estelle's portrait of the same kind as `name`. Null if it's hers or isn't one.
fn estelles(name: []const u8, buffer: *[16]u8) ?[:0]const u8 {
    const rest = characterIn(name) orelse return null;
    if (std.mem.eql(u8, rest, estelle)) return null;
    return std.fmt.bufPrintSentinel(buffer, "{s}{s}", .{ name[0 .. name.len - rest.len], estelle }, 0) catch unreachable;
}

const tests = struct {
    test estelles {
        var buffer: [16]u8 = undefined;
        try std.testing.expectEqualStrings("st_c5000", estelles("st_c0100", &buffer).?);
        try std.testing.expectEqualStrings("avfc5000", estelles("avfe0010", &buffer).?);
        try std.testing.expectEqual(null, estelles("st_c5000", &buffer));
        try std.testing.expectEqual(null, estelles("st_menu", &buffer));
        try std.testing.expectEqual(null, estelles("bg_c0100", &buffer));
    }

    test Plainer {
        var p: Plainer = .of(@ptrCast(@constCast("st_c0604_c02_4k")));
        try std.testing.expectEqualStrings("st_c0604_c02", std.mem.span(@as([*:0]const u8, @ptrCast(p.next().?))));
        try std.testing.expectEqualStrings("st_c0604", std.mem.span(@as([*:0]const u8, @ptrCast(p.next().?))));
        try std.testing.expectEqual(null, p.next());
        var none: Plainer = .of(@ptrCast(@constCast("st_menu_2")));
        try std.testing.expectEqual(null, none.next());
    }

    test portraitOf {
        var buffer: [32]u8 = undefined;
        try std.testing.expectEqualStrings("c0530", portraitOf("chr0530", &buffer).?);
        try std.testing.expectEqualStrings("c0604_c02", portraitOf("chr0604_c02", &buffer).?);
        try std.testing.expectEqualStrings("e0010", portraitOf("etc0010", &buffer).?);
        try std.testing.expectEqual(null, portraitOf("npc", &buffer));
    }

    test shared {
        for (shared) |x| {
            for (kinds) |kind| {
                if (std.mem.eql(u8, kind, x.kind)) break;
            } else return error.NotAKind;
            try std.testing.expect(std.mem.startsWith(u8, x.file, "\x1f\x8b"));
        }
    }

    test Rows {
        const r: Rows = .{ .bytes = &.{ 0, 0, 7, 1, 0, 8, 0, 0, 9 }, .stride = 3 };
        try std.testing.expectEqual(2, r.countOf(0));
        var out: [6]u8 = undefined;
        r.copyTo(&.{5}, &out);
        try std.testing.expectEqualSlices(u8, &.{ 5, 0, 7, 5, 0, 9 }, &out);
    }
};

test {
    _ = tests;
}
