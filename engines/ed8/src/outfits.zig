//! `Ed8Plugin.Outfits`: a hook on what the game asks for what someone has on.

const std = @import("std");
const sdk = @import("wraith_sdk");
const skry = @import("skry").skry;
const wraith = @import("wraith");
const F = @import("ed8plugin");
const assets = @import("assets.zig");
const names = @import("names.zig");
const Party = @import("party.zig").Party;
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ed8 = F.Ed8Plugin;

const a = sdk.allocator;
const io = sdk.io;

/// For the usual model, where no row of t_attach has it.
const usual_row = std.math.maxInt(u32);

/// On a row of t_name, for a model with no row in t_attach.
const named: u32 = 1 << 30;

const outfit_kind = 5;
const no_item = 9999;

/// Not in a DLC.
const no_dlc = 0xFFFF;

pub fn Outfits(comptime tag: F.FalcomEd8) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const Self = @This();
        const App = Ed8.App(tag);
        const Character = Ed8.Character(tag);
        const Row = Ed8.AttachRow(tag);
        const NameRow = Ed8.NameRow(tag);
        const ItemRow = Ed8.ItemRow(tag);

        const worn_fn = switch (base) {
            .Cs1, .Cs2 => Character.outfit_find,
            .Cs3 => Character.attached_find,
            .Cs4, .Reverie => Character.attachedOf_find,
            .TokyoXanadu => Character.outfitOf_find,
        };
        const Worn = sdk.hooks.FnOf(@TypeOf(worn_fn()));
        const detour = switch (base) {
            .Cs1, .Cs2 => outfitBy,
            .Cs3 => attachedBy,
            .Cs4, .Reverie => attachedOf,
            .TokyoXanadu => outfitOf,
        };

        /// Where models are, in `Assets`.
        const model_folders: []const []const u8 = if (base == .TokyoXanadu) &.{ "", "dlc/asset/D3D11/" } else &.{ "data/asset/D3D11/", "data/dlc/asset/D3D11/" };

        var only: Self = .{};
        var provided: Skry.Owned = .none;
        var worn: W.Detour(Worn) = .{ .hook = .none, .original = undefined };
        var putting: W.AskedWork = .none;
        var tasks: W.Tasks = .none;
        var listed: W.Assets = .none;

        /// What `of` gives.
        var arena: std.heap.ArenaAllocator = .init(a);

        /// The newest last.
        var wears: std.ArrayList(*Wear) = .empty;

        /// Who's to be dressed again.
        var stale: std.ArrayList(u16) = .empty;

        /// Over `wears` and `stale`.
        var lock: std.Io.Mutex = .init;

        /// What `wear` gives.
        const Wear = struct {
            id: u16,
            outfit: u32,

            pub fn drop(x: *Wear) void {
                {
                    lock.lockUncancelable(io);
                    defer lock.unlock(io);
                    if (std.mem.findScalar(*Wear, wears.items, x)) |i| _ = wears.orderedRemove(i);
                    dressAgain(x.id);
                }
                a.destroy(x);
            }
        };

        pub fn start(given: W.Api) void {
            tasks = given.tasks();
            listed = given.assets();
            const lost = "outfits can't be picked";
            if (wearFn() == null) return given.log().write(.err, "the game's code isn't as expected, so " ++ lost);
            putting = given.phases().whenAsked(W.Update, .after, .from(putOn));
            if (putting.table == null) return;
            if (!sdk.hooks.add(Worn, worn_fn(), detour, &worn, lost, .{})) return;
            provided = given.plugins().provide(Ed8.Outfits, .from(&only));
        }

        /// What had them has dropped them by now, but the game's yet to dress them.
        pub fn stop() void {
            sdk.drop(&provided);
            sdk.drop(&putting);
            if (stale.items.len > 0) tasks.within(W.Update, .after, .from(putOn)) catch sdk.log.write(.warn, "outfits stay till the characters are next made", .{});
            sdk.drop(&worn.hook);
            wears.deinit(a);
            wears = .empty;
            stale.deinit(a);
            stale = .empty;
            arena.deinit();
            arena = .init(a);
        }

        /// The game's for swapping someone's model.
        fn wearFn() if (base == .Cs1) @TypeOf(Character.wearNamed_find()) else @TypeOf(Character.wear_find()) {
            return if (base == .Cs1) Character.wearNamed_find() else Character.wear_find();
        }

        // `Ed8Plugin.Outfits`

        pub fn wear(_: *Self, id: u16, outfit: u32) Skry.Owned {
            const x = a.create(Wear) catch return .none;
            x.* = .{ .id = id, .outfit = outfit };
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            wears.append(a, x) catch {
                a.destroy(x);
                return .none;
            };
            dressAgain(id);
            return .from(x);
        }

        pub fn of(_: *Self, id: u16) []const Ed8.Outfit {
            _ = arena.reset(.retain_capacity);
            return read(arena.allocator(), id) catch {
                sdk.log.write(.warn, "out of memory for the list of outfits", .{});
                return &.{};
            };
        }

        /// Call with `lock` held.
        fn dressAgain(id: u16) void {
            if (std.mem.findScalar(u16, stale.items, id) == null) stale.append(a, id) catch return sdk.log.write(.warn, "out of memory to change an outfit", .{});
            putting.ask();
        }

        fn picked(id: u16) ?u32 {
            lock.lockUncancelable(io);
            defer lock.unlock(io);
            var i = wears.items.len;
            while (i > 0) {
                i -= 1;
                if (wears.items[i].id == id) return wears.items[i].outfit;
            }
            return null;
        }

        fn putOn() void {
            lock.lockUncancelable(io);
            var ids = stale;
            stale = .empty;
            lock.unlock(io);
            defer ids.deinit(a);
            const field = (appNow() orelse return).field orelse return;
            const people: [*]const ?*Character = @ptrCast(field.people orelse return);
            const is_fighting = Party(tag).isFighting();
            for (people[0..names.count(field.peopleCount)]) |one| {
                const who = one orelse continue;
                if (std.mem.findScalar(u16, ids.items, dressedAs(who)) == null) continue;
                if (base == .Cs1) {
                    who.wearNamed(null);
                } else if (!who.isScripted) who.wear(null, true) else continue;
                if (is_fighting) arm(who);
            }
        }

        /// A new model starts with its weapon away.
        fn arm(who: *Character) void {
            for ([_][*:0]const u8{ "ShowEquip", "AniBtlWait" }) |script| {
                const name: *u8 = @ptrCast(@constCast(script));
                switch (base) {
                    .Cs1 => if (Character.runScriptIn_find() != null) who.runScriptIn(0, name, true, true, false),
                    .Reverie => if (Character.runScriptWith_find() != null) who.runScriptWith(name, true, 0),
                    .TokyoXanadu => {},
                    else => if (Character.runScript_find() != null) who.runScript(name, true),
                }
            }
        }

        /// Whose clothes they wear, as the game works it out.
        fn dressedAs(who: *const Character) u16 {
            const id: u16 = @bitCast(who.id);
            return switch (base) {
                .Cs1 => if (id == 999) 0 else id,
                .Cs2 => switch (id) {
                    999, 900...904 => 0,
                    905...909 => 18,
                    else => id,
                },
                .Cs3 => if (who.wearsAs != 0xFFFF) who.wearsAs else id,
                .TokyoXanadu => switch (id) {
                    0x83E...0x842 => id: {
                        const field = (appNow() orelse break :id id).field orelse break :id id;
                        const double = field.double orelse break :id id;
                        break :id @bitCast((double.of orelse break :id id).id);
                    },
                    else => id,
                },
                else => id,
            };
        }

        fn outfitBy(who: *Character, other: ?*u8, dlc: ?*u16) callconv(skry.thiscall) ?*u8 {
            return swapped(dressedAs(who), outfit_kind, worn.original(who, other, dlc), dlc);
        }

        fn outfitOf(id: u16, other: ?*u8, dlc: ?*u16) callconv(.c) ?*u8 {
            return swapped(id, outfit_kind, worn.original(id, other, dlc), dlc);
        }

        fn attachedBy(who: *Character, other: ?*u8, kind: u16, dlc: ?*u16) callconv(.c) ?*u8 {
            return swapped(dressedAs(who), kind, worn.original(who, other, kind, dlc), dlc);
        }

        fn attachedOf(id: u16, other: ?*u8, kind: u16, dlc: ?*u16) callconv(.c) ?*u8 {
            return swapped(id, kind, worn.original(id, other, kind, dlc), dlc);
        }

        fn swapped(id: u16, kind: u16, usual: ?*u8, dlc: ?*u16) ?*u8 {
            if (kind != outfit_kind) return usual;
            const outfit = picked(id) orelse return usual;
            const model = modelAt(outfit, id) orelse return usual;
            if (dlc) |to| to.* = dlcAt(outfit, id);
            return model;
        }

        /// Cold Steel II never looks in one.
        fn dlcAt(outfit: u32, id: u16) u16 {
            if (base == .Cs2) return no_dlc;
            const row = rowOf(outfit, id) orelse return no_dlc;
            return (itemOf(row.item) orelse return no_dlc).dlc;
        }

        fn modelAt(outfit: u32, id: u16) ?*u8 {
            const at = if (rowOf(outfit, id)) |row|
                row.model
            else if (outfit == usual_row)
                (nameRowOf(id) orelse return null).model
            else named: {
                const all = nameRows();
                if (outfit & named == 0 or outfit & ~named >= all.len) return null;
                break :named all[outfit & ~named].model;
            };
            const text = names.textAt(at);
            return if (text.len > 0) @constCast(&text[0]) else null;
        }

        // The game's tables, empty till they're loaded

        fn appNow() ?*App {
            return (Ed8.app_find(tag) orelse return null).*;
        }

        fn rows() []const Row {
            const table = (appNow() orelse return &.{}).attached orelse return &.{};
            const first: [*]const Row = @ptrCast(table.rows orelse return &.{});
            return first[0..names.count(table.count)];
        }

        fn rowOf(outfit: u32, id: u16) ?*const Row {
            const all = rows();
            return if (outfit < all.len and all[outfit].character == id) &all[outfit] else null;
        }

        fn nameRows() []const NameRow {
            const table = (appNow() orelse return &.{}).names orelse return &.{};
            const first: [*]const NameRow = @ptrCast(table.rows orelse return &.{});
            return first[0..names.count(table.count)];
        }

        fn nameRowOf(id: u16) ?*const NameRow {
            for (nameRows()) |*row| if (row.id == @as(i16, @bitCast(id))) return row;
            return null;
        }

        fn itemOf(id: u16) ?*const ItemRow {
            if (id >= if (base == .Cs1) 3000 else 5000) return null;
            const table = (appNow() orelse return null).items orelse return null;
            const first: [*]const ?*const ItemRow = @ptrCast(&table.rows);
            return first[id];
        }

        /// Whether the game has a file for it, as its tables name some it doesn't. True till they're listed.
        fn isThere(model: []const u8) bool {
            if (!assets.isListed()) return true;
            var path: [256]u8 = undefined;
            for (model_folders) |folder| {
                const text = std.fmt.bufPrint(&path, "{s}{s}.pkg", .{ folder, model }) catch return true;
                if (listed.withId(.{ .kind = .path, .scope = .empty, .text = .from(text), .value = 0 }) != null) return true;
            }
            return false;
        }

        /// Models are the game's own texts, which stay.
        fn read(to: std.mem.Allocator, id: u16) error{OutOfMemory}![]const Ed8.Outfit {
            const usual = if (nameRowOf(id)) |row| names.textAt(row.model) else "";
            const character = try to.dupe(u8, names.nameOf(tag, @bitCast(id)) orelse "");
            var found: std.ArrayList(Ed8.Outfit) = .empty;
            var models: std.ArrayList([]const u8) = .empty;
            for (rows(), 0..) |*row, i| {
                if (row.character != id or row.kind != outfit_kind) continue;
                const model = names.textAt(row.model);
                if (model.len == 0 or holds(models.items, model) or !isThere(model)) continue;
                try models.append(to, model);
                const item = if (row.item != no_item) if (itemOf(row.item)) |x| try to.dupe(u8, names.shownAt(tag, x.name)) else "" else "";
                const label = if (item.len > 0) nameIn(item, character) else if (std.mem.eql(u8, model, usual)) "Default" else try modelName(to, model, character) orelse model;
                try found.append(to, .{ .id = @intCast(i), .name = .from(label) });
            }
            if (usual.len == 0) return found.items;
            if (!holds(models.items, usual) and isThere(usual)) {
                try found.insert(to, 0, .{ .id = usual_row, .name = .from("Default") });
                try models.append(to, usual);
            }
            for (nameRows(), 0..) |*row, i| {
                const model = names.textAt(row.model);
                if (!isOther(model, baseOf(usual)) or holds(models.items, model) or !isThere(model)) continue;
                try models.append(to, model);
                try found.append(to, .{ .id = named | @as(u32, @intCast(i)), .name = .from(try modelName(to, model, character) orelse model) });
            }
            return found.items;
        }

        /// `Disguised` for the model t_name has as `Rean (Disguised)`.
        fn modelName(to: std.mem.Allocator, model: []const u8, character: []const u8) error{OutOfMemory}!?[]const u8 {
            var other: ?[]const u8 = null;
            for (nameRows()) |*row| {
                if (!std.mem.eql(u8, names.textAt(row.model), model)) continue;
                const text = try to.dupe(u8, names.shownAt(tag, row.name));
                if (text.len == 0) continue;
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

/// `Casualwear` for Asuka's `Asuka's Casualwear`, and `S Wear` for `S Wear - Asuka`.
fn nameIn(item: []const u8, character: []const u8) []const u8 {
    const all = std.mem.trim(u8, item, " ");
    if (character.len == 0) return all;
    if (std.mem.startsWith(u8, all, character)) {
        const rest = all[character.len..];
        for ([_][]const u8{ " - ", ": ", "'s ", "' ", "･", "・", "の" }) |between| {
            if (rest.len > between.len and std.mem.startsWith(u8, rest, between)) return rest[between.len..];
        }
    }
    if (std.mem.endsWith(u8, all, character)) {
        const rest = all[0 .. all.len - character.len];
        if (rest.len > 3 and std.mem.endsWith(u8, rest, " - ")) return rest[0 .. rest.len - 3];
    }
    return all;
}

/// Whose model it is, like `C_CHR000` for `C_CHR000_C01`.
fn baseOf(model: []const u8) []const u8 {
    const first = std.mem.findScalar(u8, model, '_') orelse return model;
    return model[0 .. std.mem.findScalarPos(u8, model, first + 1, '_') orelse return model];
}

/// Whether it's a model of the same person.
fn isOther(model: []const u8, base: []const u8) bool {
    if (!std.mem.startsWith(u8, model, base)) return false;
    return model.len == base.len or model[base.len] == '_';
}

fn inBrackets(text: []const u8) ?[]const u8 {
    const all = std.mem.trimEnd(u8, text, " ");
    for ([_][2][]const u8{ .{ "(", ")" }, .{ "（", "）" } }) |pair| {
        const at = (std.mem.find(u8, all, pair[0]) orelse continue) + pair[0].len;
        if (std.mem.endsWith(u8, all, pair[1]) and all.len > at + pair[1].len) return all[at .. all.len - pair[1].len];
    }
    return null;
}

const tests = struct {
    test nameIn {
        try std.testing.expectEqualStrings("Bitten Neck", nameIn("Rean: Bitten Neck", "Rean"));
        try std.testing.expectEqualStrings("Casualwear", nameIn("Asuka's Casualwear ", "Asuka"));
        try std.testing.expectEqualStrings("Towel", nameIn("Emma' Towel", "Emma"));
        try std.testing.expectEqualStrings("S Wear", nameIn("S Wear - Kou", "Kou"));
        try std.testing.expectEqualStrings("Kou -", nameIn("Kou - ", "Kou"));
        try std.testing.expectEqualStrings(" - Kou"[1..], nameIn(" - Kou", "Kou"));
        try std.testing.expectEqualStrings("私服", nameIn("アリサの私服", "アリサ"));
        try std.testing.expectEqualStrings("ラクロス部", nameIn("アリサ･ラクロス部", "アリサ"));
        try std.testing.expectEqualStrings("Rider Suit", nameIn("Rider Suit", "Asuka"));
    }

    test isOther {
        try std.testing.expect(isOther("C_CHR018_C00", baseOf("C_CHR018_C01")));
        try std.testing.expect(isOther("C_CHR000_C05", baseOf("C_CHR000")));
        try std.testing.expect(!isOther("C_CHR001", baseOf("C_CHR000")));
    }

    test inBrackets {
        try std.testing.expectEqualStrings("Disguised, Hood Up", inBrackets("Rean (Disguised, Hood Up)").?);
        try std.testing.expectEqualStrings("シスター服", inBrackets("アンゼリカ（シスター服）").?);
        try std.testing.expectEqual(null, inBrackets("Rean"));
        try std.testing.expectEqual(null, inBrackets("Rean ()"));
    }
};

test {
    _ = tests;
}
