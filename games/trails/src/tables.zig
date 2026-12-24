//! The game's save and data tables, which are there once it has loaded them.

const std = @import("std");
const F = @import("trails");
const T = F.Trails;

pub const Tag = F.TrailsGames;

pub fn isFdk(comptime tag: Tag) bool {
    return switch (tag) {
        .Kai, .Kuro, .Kuro2, .Sora1, .Sora2 => true,
        .Cs1, .Cs2, .Cs3, .Cs4, .Reverie => false,
    };
}

pub fn saveOf(comptime tag: Tag) ?*T.Save(tag) {
    return (T.save_find(tag) orelse return null).*;
}

pub fn isInBattle(comptime tag: Tag) bool {
    if (comptime isFdk(tag)) {
        const battles = (T.battles_find(tag) orelse return false).* orelse return false;
        return battles.isInBattle;
    }
    const field = (saveOf(tag) orelse return false).field orelse return false;
    const battle = field.battle orelse return false;
    return switch (tag) {
        .Cs1, .Cs2 => true,
        else => battle.state != 0,
    };
}

/// ED8 games have a flag in counts' top bit.
pub fn count(x: u32) usize {
    return x & 0x7FFF_FFFF;
}

/// FDK games have ids for Sepith and G-Tokens too.
pub fn isItem(comptime tag: Tag, id: u32) bool {
    return !isFdk(tag) or id < 0x136 or id > 0x13F;
}

/// A table's rows.
pub fn Rows(comptime Row: type) type {
    return struct {
        const Self = @This();

        first: [*]const u8,
        stride: usize,
        count: usize,

        /// Null till it's loaded.
        pub fn in(holder: ?*T.TableHolder) ?Self {
            return .of((holder orelse return null).table orelse return null);
        }

        pub fn of(table: *const T.Table) ?Self {
            const sections: [*]const T.TableSection = @ptrCast(table.sections orelse return null);
            const data: [*]const u8 = @ptrCast(table.data orelse return null);
            const section = &sections[table.section];
            if (section.stride == 0 or section.count == 0) return null;
            return .{ .first = data + section.offset, .stride = section.stride, .count = section.count };
        }

        /// An ED8 game's.
        pub fn listed(list: anytype) ?Self {
            const all = list orelse return null;
            return .{ .first = @ptrCast(all.rows orelse return null), .stride = @sizeOf(Row), .count = count(all.count) };
        }

        pub fn at(r: Self, i: usize) *const Row {
            return @ptrCast(@alignCast(r.first + i * r.stride));
        }

        pub fn find(r: Self, id: u32) ?*const Row {
            for (0..r.count) |i| if (r.at(i).id == id) return r.at(i);
            return null;
        }
    };
}

pub fn Items(comptime tag: Tag) type {
    return struct {
        const Self = @This();
        const Item = T.Item(tag);

        rows: if (isFdk(tag)) Rows(Item) else []const ?*const Item,

        /// Null till they're loaded.
        pub fn get() ?Self {
            if (comptime isFdk(tag)) {
                const tables = (T.tables_find(tag) orelse return null).* orelse return null;
                return .{ .rows = Rows(Item).in(tables.items) orelse return null };
            }
            const table = (saveOf(tag) orelse return null).items orelse return null;
            const first: [*]const ?*const Item = @ptrCast(&table.rows);
            const rows = first[0..if (tag == .Cs1) 3000 else 5000];
            for (rows) |row| {
                if (row != null) return .{ .rows = rows };
            }
            return null;
        }

        pub fn len(x: Self) usize {
            return if (comptime isFdk(tag)) x.rows.count else x.rows.len;
        }

        /// Null where there's no such item.
        pub fn at(x: Self, i: usize) ?*const Item {
            return if (comptime isFdk(tag)) x.rows.at(i) else x.rows[i];
        }

        pub fn idAt(x: Self, i: usize) u32 {
            return if (comptime isFdk(tag)) x.rows.at(i).id else @intCast(i);
        }

        pub fn find(x: Self, id: u32) ?*const Item {
            if (comptime isFdk(tag)) return x.rows.find(id);
            return if (id < x.rows.len) x.rows[id] else null;
        }
    };
}

/// The most of it you can carry.
pub fn mostOf(comptime tag: Tag, item: *const T.Item(tag)) u32 {
    return switch (tag) {
        .Cs1, .Cs2, .Cs3 => item.mostByte,
        else => item.most,
    };
}

/// The table's own text. Null for one without a name.
pub fn nameOf(comptime tag: Tag, item: *const T.Item(tag)) ?[]const u8 {
    return textOf(tag, item.name);
}

/// t_name's rows. Null till they're loaded.
pub fn namesOf(comptime tag: Tag) ?Rows(T.Name(tag)) {
    if (comptime isFdk(tag)) return .in(((T.tables_find(tag) orelse return null).* orelse return null).names);
    return .listed((saveOf(tag) orelse return null).names);
}

/// t_costume's rows, or t_attach's in ED8 games.
pub fn costumesOf(comptime tag: Tag) ?Rows(T.Costume(tag)) {
    if (comptime isFdk(tag)) return .in(((T.tables_find(tag) orelse return null).* orelse return null).costumes);
    return .listed((saveOf(tag) orelse return null).costumes);
}

/// What the game calls a character, like "Van".
pub fn characterName(comptime tag: Tag, id: u32) ?[]const u8 {
    const rows = namesOf(tag) orelse return null;
    return textOf(tag, (rows.find(id) orelse return null).name);
}

/// The model a character has, like `chr5000`.
pub fn modelOf(comptime tag: Tag, id: u32) ?[]const u8 {
    const rows = namesOf(tag) orelse return null;
    return textOf(tag, (rows.find(id) orelse return null).model);
}

pub fn textOf(comptime tag: Tag, at: ?*const u8) ?[]const u8 {
    const text = std.mem.span(startOf(tag, at) orelse return null);
    return if (text.len > 0 and std.unicode.utf8ValidateSlice(text)) text else null;
}

/// ED8 games have a flag in a text's lowest bit.
pub fn startOf(comptime tag: Tag, at: ?*const u8) ?[*:0]const u8 {
    const address = @intFromPtr(at orelse return null);
    return @ptrFromInt(if (comptime isFdk(tag)) address else address & ~@as(usize, 1));
}
