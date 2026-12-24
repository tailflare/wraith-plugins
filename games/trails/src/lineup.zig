//! ED8 games' one party, in the save, on the game's thread.

const std = @import("std");
const T = @import("trails").Trails;
const party = @import("party.zig");
const tables = @import("tables.zig");

const most = 64;

pub fn Lineup(comptime tag: tables.Tag) type {
    return struct {
        const Save = T.Save(tag);
        const List = T.Lineup;
        const FieldMap = T.FieldMap(tag);

        /// Everyone's flags, a list for each of Reverie's routes.
        const flag_lists = if (tag == .Reverie) 3 else 1;
        const flag_count = if (tag == .Cs2) 48 else 64;
        const joined: u32 = if (tag == .Cs2) 0x10000000 else 0x20000000;
        const no_field = 0x1000;

        /// Whether all the game's code it calls was found.
        pub fn isFound() bool {
            if (T.save_find(tag) == null or Save.join_find() == null or Save.leave_find() == null or FieldMap.setControlled_find() == null) return false;
            switch (tag) {
                .Cs1 => return Save.addSupport_find() != null and FieldMap.place_find() != null,
                .Cs2 => return List.append_find() != null and List.allocate_find() != null and FieldMap.place_find() != null,
                else => return FieldMap.placeParty_find() != null,
            }
        }

        fn idsOf(list: *List) []u16 {
            const first: [*]u16 = @ptrCast(list.ids orelse return &.{});
            return first[0..@min(tables.count(list.count), most)];
        }

        pub fn read(a: std.mem.Allocator, _: ?u32, to: *party.Shown) error{OutOfMemory}!void {
            const save = tables.saveOf(tag) orelse return;
            const ids = idsOf(&save.lineup);
            to.members = try a.alloc(T.Member, ids.len);
            for (to.members, ids) |*m, id| m.* = .{ .id = id };
            if (save.field) |field| to.active = std.mem.findScalar(u16, ids, field.controlled);
            to.front = @intCast(@min(ids.len, party.attacking + idsOf(&save.support).len));
            var others: std.ArrayList(u32) = .empty;
            // Those who have joined first
            for ([_]bool{ true, false }) |has_joined| {
                for (0..flag_count) |id| if (hasJoined(save, id) == has_joined) try others.append(a, @intCast(id));
            }
            to.others = others.items;
            to.is_fighting = tables.isInBattle(tag);
            to.is_there = true;
        }

        /// Cold Steel I doesn't say, so it's everyone in order.
        fn hasJoined(save: *Save, id: usize) bool {
            if (tag == .Cs1) return true;
            const flags: [*]const u32 = @ptrCast(&save.characterFlags);
            for (0..flag_lists) |i| if (flags[i * flag_count + id] & joined != 0) return true;
            return false;
        }

        /// Not in a battle, which goes on using whoever this takes off the field.
        pub fn change(_: u32, what: party.Change) bool {
            if (tables.isInBattle(tag)) return false;
            const save = tables.saveOf(tag) orelse return false;
            const ids = idsOf(&save.lineup);
            switch (what) {
                .add => |id| return add(save, id),
                .remove => |id| {
                    const at = placeOf(ids, id) orelse return false;
                    // The field needs someone to control
                    if (save.field) |field| if (field.controlled == ids[at]) {
                        const next = for (ids[0..@min(ids.len, party.attacking)]) |x| {
                            if (x != ids[at]) break x;
                        } else return false;
                        field.setControlled(next);
                    };
                    save.leave(@intCast(id));
                    return true;
                },
                .swap => |x| return swap(save, x.id, x.with),
                .swapIn => |x| return (placeOf(ids, x.id) != null or add(save, x.id)) and swap(save, x.id, x.with),
                .move => |x| {
                    const at = placeOf(ids, x.id) orelse return false;
                    if (x.to >= ids.len) return false;
                    if (at < x.to) std.mem.rotate(u16, ids[at .. x.to + 1], 1) else std.mem.rotate(u16, ids[x.to .. at + 1], at - x.to);
                    arranged(save);
                    return true;
                },
                // Whoever's first
                .leader => |id| return ids.len > 0 and swap(save, id, ids[0]),
                .active => |id| {
                    const at = placeOf(ids, id) orelse return false;
                    if (at >= party.attacking) return false;
                    (save.field orelse return false).setControlled(ids[at]);
                    return true;
                },
                .front, .flags => return false,
            }
        }

        fn placeOf(ids: []const u16, id: u32) ?usize {
            for (ids, 0..) |x, i| if (x == id) return i;
            return null;
        }

        /// Then what the game's scripts do after, which not every game's `join` does.
        fn add(save: *Save, id: u32) bool {
            if (id >= party.no_one or placeOf(idsOf(&save.lineup), id) != null) return false;
            var who: u16 = @intCast(id);
            save.join(who);
            const support = tables.count(save.support.count);
            const has_support = tables.count(save.lineup.count) > party.attacking + support;
            if (tag == .Cs1 and has_support) save.addSupport(who);
            if (tag == .Cs2 and has_support) {
                if (List.allocate((support + 1) * @sizeOf(u16), @alignOf(u16))) |buffer| save.support.append(buffer, &who);
            }
            switch (tag) {
                .Cs1, .Cs2, .Cs4 => if (save.fieldFlags & no_field == 0) {
                    if (save.field) |field| putOut(field);
                },
                else => {},
            }
            return true;
        }

        fn swap(save: *Save, id: u32, with: u32) bool {
            const ids = idsOf(&save.lineup);
            const i = placeOf(ids, id) orelse return false;
            const j = placeOf(ids, with) orelse return false;
            std.mem.swap(u16, &ids[i], &ids[j]);
            arranged(save);
            return true;
        }

        /// Makes `support` match a changed `lineup`, and puts them out.
        fn arranged(save: *Save) void {
            const ids = idsOf(&save.lineup);
            for (idsOf(&save.support), party.attacking..) |*x, i| {
                if (i < ids.len) x.* = ids[i];
            }
            const field = save.field orelse return;
            const front = ids[0..@min(ids.len, party.attacking)];
            if (front.len > 0 and placeOf(front, field.controlled) == null) field.setControlled(front[0]);
            putOut(field);
        }

        fn putOut(field: *FieldMap) void {
            switch (tag) {
                .Cs1, .Cs2 => field.place(),
                else => field.placeParty(1),
            }
        }
    };
}
