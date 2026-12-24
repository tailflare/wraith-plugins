//! Party members can wear any outfit the game has for them, without its item.

const std = @import("std");
const sdk = @import("wraith_sdk");
const skry = @import("skry").skry;
const wraith = @import("wraith");
const game = @import("game.zig");
const io = sdk.io;
const tables = @import("tables.zig");
const Routes = @import("routes.zig").Routes;
const T = @import("trails").Trails;
const W = wraith.Wraith;

pub const Outfit = struct {
    /// In the costume table, or t_name with `named`.
    row: u32,

    name: []const u8,
};

/// For the usual model, where no row has it.
const usual_row = std.math.maxInt(u32);

/// On a row of t_name, for a model with no costume.
const named: u32 = 1 << 30;

/// Not in a DLC.
const no_dlc = 0xFFFF;

pub fn Outfits(comptime tag: tables.Tag) type {
    return struct {
        const is_fdk = tables.isFdk(tag);
        const Wearer = T.Wearer(tag);
        const Costume = T.Costume(tag);
        const Rows = tables.Rows(Costume);

        /// Daybreak I's is part of a bigger function, and ED8 games' give the model.
        const worn_fn = switch (tag) {
            .Kuro => Wearer.model_find,
            .Cs1, .Cs2 => Wearer.outfit_find,
            .Cs3 => Wearer.costume_find,
            .Cs4, .Reverie => Wearer.costumeOf_find,
            else => rowFn,
        };
        const Worn = sdk.hooks.FnOf(@TypeOf(worn_fn()));
        const detour = switch (tag) {
            .Kuro => modelBy,
            .Cs1, .Cs2 => outfitOf,
            .Cs3 => costumeOf,
            .Cs4, .Reverie => costumeById,
            else => wornBy,
        };

        /// A costume's `kind` for an outfit.
        const outfit_kind = if (is_fdk) 0 else 5;

        const no_item = if (is_fdk) 0 else 9999;

        var worn: W.Detour(Worn) = .{ .hook = .none, .original = undefined };
        var tasks: W.Tasks = .none;
        var assets: W.Assets = .none;

        /// Where models are, in the engine plugin's assets.
        const model_folders: []const []const u8 = if (is_fdk) &.{"asset/common/model"} else &.{ "data/asset/D3D11", "data/dlc/asset/D3D11" };
        const model_ending = if (is_fdk) ".mdl" else ".pkg";

        /// Rows of the costume table by character.
        var picks: std.array_hash_map.Auto(u32, u32) = .empty;

        /// For models with no costume, by their row in t_name.
        var made: std.array_hash_map.Auto(u32, *Costume) = .empty;

        /// Over `picks` and `made`.
        var lock: std.Io.Mutex = .init;

        fn rowFn() @TypeOf(T.CostumeTable.worn_find(tag)) {
            return T.CostumeTable.worn_find(tag);
        }

        /// ED8 games' for swapping someone's model.
        fn wearFn() if (tag == .Cs1) @TypeOf(Wearer.wearNamed_find()) else @TypeOf(Wearer.wear_find()) {
            return if (tag == .Cs1) Wearer.wearNamed_find() else Wearer.wear_find();
        }

        pub fn start(given: W.Api) void {
            tasks = given.tasks();
            assets = given.assets();
            if (!is_fdk and wearFn() == null) return given.log().write(.err, "the game's code isn't as expected, so there's no picking outfits");
            if (sdk.hooks.add(Worn, worn_fn(), detour, &worn, "there's no picking outfits", .{ .enabled = false })) worn.hook.setEnabled(true);
        }

        /// Everyone's back in what they had on.
        pub fn stop() void {
            lock.lockUncancelable(io);
            var had = picks;
            picks = .empty;
            lock.unlock(io);
            defer had.deinit(sdk.allocator);
            if (had.count() > 0) game.run(tasks, @as([]const u32, had.keys()), putOn) catch sdk.log.write(.warn, "the party's outfits stay till they're next put out", .{});
            sdk.drop(&worn.hook);
            for (made.values()) |row| sdk.allocator.destroy(row);
            made.deinit(sdk.allocator);
            made = .empty;
        }

        pub fn isFound() bool {
            return worn.hook.table != null;
        }

        /// Null for what the game has them in.
        pub fn pick(id: u32, row: ?u32) void {
            {
                lock.lockUncancelable(io);
                defer lock.unlock(io);
                if (row) |to| picks.put(sdk.allocator, id, to) catch return sdk.log.write(.warn, "out of memory for an outfit", .{}) else _ = picks.swapRemove(id);
            }
            game.run(tasks, @as([]const u32, &.{id}), putOn) catch sdk.log.write(.warn, "the game wouldn't change an outfit", .{});
        }

        pub fn picked(id: u32) ?u32 {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            return picks.get(id);
        }

        fn putOn(ids: []const u32) W.TweakError.Error!void {
            if (is_fdk) return Routes(tag).refresh();
            const field = (tables.saveOf(tag) orelse return).field orelse return;
            const people: [*]const ?*Wearer = @ptrCast(field.people orelse return);
            const is_fighting = tables.isInBattle(tag);
            for (people[0..tables.count(field.peopleCount)]) |one| {
                const who = one orelse continue;
                if (std.mem.findScalar(u32, ids, idOf(who)) == null) continue;
                if (tag == .Cs1) {
                    who.wearNamed(null);
                } else if (!who.isScripted) who.wear(null, true) else continue;
                if (is_fighting) arm(who);
            }
        }

        /// A new model starts with its weapon away.
        fn arm(who: *Wearer) void {
            for ([_][*:0]const u8{ "ShowEquip", "AniBtlWait" }) |script| {
                const name: *u8 = @ptrCast(@constCast(script));
                switch (tag) {
                    .Cs1 => if (Wearer.runScriptIn_find() != null) who.runScriptIn(0, name, true, true, false),
                    .Reverie => if (Wearer.runScriptWith_find() != null) who.runScriptWith(name, true, 0),
                    else => if (Wearer.runScript_find() != null) who.runScript(name, true),
                }
            }
        }

        /// Whose clothes they wear, as the game works it out.
        fn idOf(who: *const Wearer) u32 {
            return switch (tag) {
                .Cs1 => if (who.id == 999) 0 else who.id,
                .Cs2 => switch (who.id) {
                    999, 900...904 => 0,
                    905...909 => 18,
                    else => who.id,
                },
                .Cs3 => if (who.wearsAs != 0xFFFF) who.wearsAs else who.id,
                else => who.id,
            };
        }

        fn outfitOf(who: *Wearer, other: ?*u8, dlc: ?*u16) callconv(skry.thiscall) ?*u8 {
            return swapped(idOf(who), outfit_kind, worn.original(who, other, dlc), dlc);
        }

        fn costumeOf(who: *Wearer, other: ?*u8, kind: u16, dlc: ?*u16) callconv(.c) ?*u8 {
            return swapped(idOf(who), kind, worn.original(who, other, kind, dlc), dlc);
        }

        fn costumeById(id: u16, other: ?*u8, kind: u16, dlc: ?*u16) callconv(.c) ?*u8 {
            return swapped(id, kind, worn.original(id, other, kind, dlc), dlc);
        }

        fn swapped(id: u32, kind: u16, usual: ?*u8, dlc: ?*u16) ?*u8 {
            if (kind != outfit_kind) return usual;
            const i = picked(id) orelse return usual;
            const model = modelAt(i, id) orelse return usual;
            if (dlc) |to| to.* = dlcAt(i, id);
            return model;
        }

        /// Cold Steel II never looks in one.
        fn dlcAt(i: u32, id: u32) u16 {
            if (tag == .Cs2 or i & named != 0) return no_dlc;
            const row = rowOf(tables.costumesOf(tag), i, id) orelse return no_dlc;
            const items = tables.Items(tag).get() orelse return no_dlc;
            return (items.find(row.item) orelse return no_dlc).dlc;
        }

        /// A pick's model.
        fn modelAt(i: u32, id: u32) ?*u8 {
            const at = if (i == usual_row) blk: {
                const names = tables.namesOf(tag) orelse return null;
                break :blk (names.find(id) orelse return null).model;
            } else if (i & named != 0) blk: {
                const names = tables.namesOf(tag) orelse return null;
                break :blk if (i & ~named < names.count) names.at(i & ~named).model else null;
            } else (rowOf(tables.costumesOf(tag), i, id) orelse return null).model;
            return @ptrCast(@constCast(tables.startOf(tag, at) orelse return null));
        }

        fn wornBy(table: *T.CostumeTable, character: u32) callconv(.c) ?*Costume {
            const usual = worn.original(table, character);
            const i = picked(character) orelse return usual;
            if (i == usual_row) return null;
            const rows: ?Rows = .of(@ptrCast(@alignCast(table)));
            if (i & named != 0) return madeRow(rows, i & ~named) orelse usual;
            return rowOf(rows, i, character) orelse usual;
        }

        /// A copy of a costume with t_name's model, as the game takes a row.
        fn madeRow(all: ?Rows, i: u32) ?*Costume {
            const rows = all orelse return null;
            const model = modelAt(i | named, 0) orelse return null;
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            if (made.get(i)) |row| return row;
            const row = sdk.allocator.create(Costume) catch return null;
            row.* = rows.at(0).*;
            row.kind = 0;
            row.item = 0;
            row.model = model;
            made.put(sdk.allocator, i, row) catch {
                sdk.allocator.destroy(row);
                return null;
            };
            return row;
        }

        fn modelBy(wearer: *Wearer) callconv(.c) ?*u8 {
            const usual = worn.original(wearer);
            const i = picked(wearer.id) orelse return usual;
            if (wearer.scripted != 0) return usual;
            return modelAt(i, wearer.id) orelse usual;
        }

        fn rowOf(all: ?Rows, i: u32, character: u32) ?*Costume {
            const rows = all orelse return null;
            return if (i < rows.count and rows.at(i).character == character) @constCast(rows.at(i)) else null;
        }

        /// Whether the game has a file for it, as its tables name some it doesn't.
        fn isThere(model: []const u8) bool {
            var path: [256]u8 = undefined;
            for (model_folders) |folder| {
                const text = std.fmt.bufPrint(&path, "{s}/{s}{s}", .{ folder, model, model_ending }) catch return true;
                if (assets.withId(.{ .kind = .path, .scope = .empty, .text = .from(text), .value = 0 }) != null) return true;
            }
            return false;
        }

        /// Not yet as the game starts, or if its archives can't be read.
        fn areListed() bool {
            const in = std.fs.path.dirnamePosix(model_folders[0]).?;
            for (assets.folders(in, false, &.{})) |folder| if (std.mem.eql(u8, folder.path.slice(), model_folders[0])) return folder.count > 0;
            return false;
        }

        /// All the models a character has, on the game's thread.
        pub fn read(a: std.mem.Allocator, id: u32) error{OutOfMemory}![]const Outfit {
            if (!isFound()) return &.{};
            const rows = tables.costumesOf(tag) orelse return &.{};
            const items: ?tables.Items(tag) = .get();
            const usual = tables.modelOf(tag, id);
            const character = tables.characterName(tag, id) orelse "";
            var found: std.ArrayList(Outfit) = .empty;
            var models: std.ArrayList([]const u8) = .empty;
            const all = !areListed();
            for (0..rows.count) |i| {
                const row = rows.at(i);
                if (row.character != id or row.kind != outfit_kind) continue;
                const model = tables.textOf(tag, row.model) orelse continue;
                if (holds(models.items, model) or !(all or isThere(model))) continue;
                try models.append(a, model);
                const name = if (items) |x| if (row.item != no_item) if (x.find(row.item)) |item| tables.nameOf(tag, item) else null else null else null;
                const label = if (name) |text| nameIn(text, character) else if (usual != null and std.mem.eql(u8, model, usual.?)) "Default" else modelName(model, character) orelse model;
                try found.append(a, .{ .row = @intCast(i), .name = try a.dupe(u8, label) });
            }
            const known = usual orelse return found.items;
            if (!holds(models.items, known) and (all or isThere(known))) {
                try found.insert(a, 0, .{ .row = usual_row, .name = "Default" });
                try models.append(a, known);
            }
            const names = tables.namesOf(tag) orelse return found.items;
            for (0..names.count) |i| {
                const row = names.at(i);
                const model = tables.textOf(tag, row.model) orelse continue;
                if (!isOther(model, baseOf(known, if (is_fdk) 1 else 2)) or holds(models.items, model) or !(all or isThere(model))) continue;
                try models.append(a, model);
                try found.append(a, .{ .row = named | @as(u32, @intCast(i)), .name = try a.dupe(u8, modelName(model, character) orelse model) });
            }
            return found.items;
        }

        /// `Disguised` for the model t_name has as `Ixs (Disguised)`.
        fn modelName(model: []const u8, character: []const u8) ?[]const u8 {
            const rows = tables.namesOf(tag) orelse return null;
            var other: ?[]const u8 = null;
            for (0..rows.count) |i| {
                const row = rows.at(i);
                if (!std.mem.eql(u8, tables.textOf(tag, row.model) orelse continue, model)) continue;
                const text = tables.textOf(tag, row.name) orelse continue;
                if (!isReadable(text)) continue;
                if (inBrackets(text)) |name| return name;
                if (other == null and !std.mem.eql(u8, text, character)) other = nameIn(text, character);
            }
            return other;
        }
    };
}

fn holds(all: []const []const u8, text: []const u8) bool {
    for (all) |x| if (std.mem.eql(u8, x, text)) return true;
    return false;
}

/// `Towel` for Van's `Van's Towel`, and `Hot Spring` for Estelle's `Estelle - Hot Spring`.
fn nameIn(item: []const u8, character: []const u8) []const u8 {
    var all = std.mem.trim(u8, item, " ");
    if (std.mem.startsWith(u8, all, "◆")) all = all["◆".len..];
    if (character.len == 0 or !std.mem.startsWith(u8, all, character)) return all;
    const rest = all[character.len..];
    for ([_][]const u8{ " - ", ": ", "'s ", "' " }) |between| {
        if (rest.len > between.len and std.mem.startsWith(u8, rest, between)) return rest[between.len..];
    }
    return all;
}

/// Not Japanese, as its makers' notes in Sky 2nd are.
fn isReadable(text: []const u8) bool {
    for (text) |c| switch (c) {
        0xE3...0xE9, 0xEF => return false,
        else => {},
    };
    return true;
}

test isReadable {
    try std.testing.expect(isReadable("Agnès (Goddess)"));
    try std.testing.expect(!isReadable("秘書"));
}

/// Whose model it is: a name's first `parts`, like `C_CHR000` for `C_CHR000_C01`.
fn baseOf(model: []const u8, parts: usize) []const u8 {
    var at: usize = 0;
    for (0..parts) |_| at = (std.mem.findScalarPos(u8, model, at, '_') orelse return model) + 1;
    return model[0 .. at - 1];
}

/// Whether it's a model of the same person.
fn isOther(model: []const u8, base: []const u8) bool {
    if (!std.mem.startsWith(u8, model, base)) return false;
    return model.len == base.len or model[base.len] == '_';
}

test isOther {
    try std.testing.expect(isOther("chr0122", baseOf("chr0122_c10", 1)));
    try std.testing.expect(isOther("chr0000_c08", baseOf("chr0000", 1)));
    try std.testing.expect(isOther("chr5101_c97", baseOf("chr5101", 1)));
    try std.testing.expect(!isOther("chr0123", baseOf("chr0122", 1)));
    try std.testing.expect(isOther("C_CHR018_C00", baseOf("C_CHR018_C01", 2)));
    try std.testing.expect(isOther("C_CHR000_C05", baseOf("C_CHR000", 2)));
    try std.testing.expect(!isOther("C_CHR001", baseOf("C_CHR000", 2)));
}

fn inBrackets(text: []const u8) ?[]const u8 {
    const all = std.mem.trimEnd(u8, text, " ");
    const at = std.mem.findScalar(u8, all, '(') orelse return null;
    return if (all[all.len - 1] == ')' and all.len > at + 2) all[at + 1 .. all.len - 1] else null;
}

test inBrackets {
    try std.testing.expectEqualStrings("Remnant Outfit, Hood Up", inBrackets("Ixs (Remnant Outfit, Hood Up)").?);
    try std.testing.expectEqual(null, inBrackets("Ixs the Glinting Bullet"));
    try std.testing.expectEqual(null, inBrackets("Ixs ()"));
}

test nameIn {
    try std.testing.expectEqualStrings("Hot Spring", nameIn("Estelle - Hot Spring", "Estelle"));
    try std.testing.expectEqualStrings("Azure Knight", nameIn("Kloe - Azure Knight  ", "Kloe"));
    try std.testing.expectEqualStrings("NEO Bracer Outfit", nameIn("NEO Bracer Outfit", "Estelle"));
    try std.testing.expectEqualStrings("Old Outfit", nameIn("Van's Old Outfit", "Van"));
    try std.testing.expectEqualStrings("Bitten Neck", nameIn("Rean: Bitten Neck", "Rean"));
    try std.testing.expectEqualStrings("Towel", nameIn("Agnès' Towel", "Agnès"));
    try std.testing.expectEqualStrings("Wedding Dress", nameIn("◆Elaine's Wedding Dress", "Elaine"));
    try std.testing.expectEqualStrings("Van Samue Attire", nameIn("Van Samue Attire", "Van"));
    try std.testing.expectEqualStrings("Kloe -", nameIn("Kloe - ", "Kloe"));
}
