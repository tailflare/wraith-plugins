//! FDK games' parties, one for each route, on the game's thread.

const std = @import("std");
const T = @import("trails").Trails;
const party = @import("party.zig");
const tables = @import("tables.zig");

/// More than any has, for a count that isn't one.
const most = 64;

pub fn Routes(comptime tag: tables.Tag) type {
    return struct {
        const Party = T.Party(tag);
        const Member = T.Member;

        const count = switch (tag) {
            .Kai => 11,
            .Kuro, .Kuro2 => 5,
            else => 4,
        };

        /// The field's state that puts the party out.
        const putting_out = switch (tag) {
            .Kuro => 0x11,
            .Kuro2 => 0x19,
            .Sora1 => 0x14,
            .Sora2 => 0x13,
            else => 0,
        };

        /// Whether all the game's code it calls was found.
        pub fn isFound() bool {
            if (T.field_find(tag) == null or T.battles_find(tag) == null) return false;
            if (tag == .Kuro) return true;
            if (tag == .Kai and (T.FieldMap(tag).applyParty_find() == null or Party.setLeader_find() == null)) return false;
            if (tag == .Kuro2) {
                if (Party.erase_find() == null) return false;
            } else if (Party.remove_find() == null) return false;
            return Party.add_find() != null and Party.setFront_find() != null and Party.lockToReserve_find() != null;
        }

        fn fieldOf() ?*T.FieldMap(tag) {
            return (T.field_find(tag) orelse return null).*;
        }

        fn partiesOf(field: *T.FieldMap(tag)) ?*[count]Party {
            return @ptrCast(field.parties orelse return null);
        }

        fn membersOf(p: *Party) []Member {
            const first: [*]Member = @ptrCast(p.slots orelse return &.{});
            return first[0..@min(p.count, most)];
        }

        pub fn read(a: std.mem.Allocator, wanted: ?u32, to: *party.Shown) error{OutOfMemory}!void {
            const field = fieldOf() orelse return;
            const parties = partiesOf(field) orelse return;
            if (field.playing >= count) return;
            to.playing = field.playing;
            to.route = wanted orelse field.playing;
            to.leaders = try a.alloc(?u32, count);
            for (parties, to.leaders) |*p, *leader| {
                const all = membersOf(p);
                leader.* = if (all.len > 0) all[@min(p.leader, all.len - 1)].id else null;
            }
            const p = &parties[to.route];
            to.members = try a.dupe(Member, membersOf(p));
            to.leader = p.leader;
            to.front = if (tag == .Kuro) 0 else p.front;
            var ids: std.ArrayList(u32) = .empty;
            if (tables.saveOf(tag)) |save| for (&save.roster) |*x| {
                if (x.id == 0 or x.id >= party.no_one or std.mem.findScalar(u32, ids.items, x.id) != null) continue;
                try ids.append(a, x.id);
            };
            to.others = ids.items;
            to.is_fighting = tables.isInBattle(tag);
            to.is_there = true;
        }

        /// Everyone in any route's, some more than once.
        pub fn everyone(out: []u32) []u32 {
            const parties = partiesOf(fieldOf() orelse return out[0..0]) orelse return out[0..0];
            var n: usize = 0;
            for (parties) |*p| for (membersOf(p)) |m| {
                if (n == out.len) return out;
                out[n] = m.id;
                n += 1;
            };
            return out[0..n];
        }

        pub const at_most = count * most;

        /// Only who leads in a battle, as anyone added isn't made a fighter.
        pub fn change(route: u32, what: party.Change) bool {
            if (what != .leader and tables.isInBattle(tag)) return false;
            const field = fieldOf() orelse return false;
            const parties = partiesOf(field) orelse return false;
            if (route >= count) return false;
            const did = changeIn(&parties[route], what);
            if (route == field.playing) putOut(field);
            return did;
        }

        fn changeIn(p: *Party, what: party.Change) bool {
            switch (what) {
                .add => |id| return add(p, id),
                .remove => |id| return remove(p, id),
                .swap => |x| return swap(p, x.id, x.with),
                .swapIn => |x| return (placeOf(p, x.id) != null or add(p, x.id)) and swap(p, x.id, x.with),
                .move => |x| {
                    var at = placeOf(p, x.id) orelse return false;
                    while (at != x.to) {
                        const next = if (x.to > at) at + 1 else at - 1;
                        const all = membersOf(p);
                        if (next >= all.len or !swap(p, x.id, all[next].id)) return false;
                        at = next;
                    }
                    return true;
                },
                .leader => |id| {
                    lead(p, id);
                    return true;
                },
                .front => |n| return if (tag == .Kuro) false else p.setFront(n),
                .flags => |x| return setFlags(p, x.id, x.flags),
                .active => return false,
            }
        }

        fn placeOf(p: *Party, id: u32) ?usize {
            for (membersOf(p), 0..) |m, i| if (m.id == id) return i;
            return null;
        }

        /// Puts the party that's playing out again.
        pub fn refresh() void {
            if (fieldOf()) |field| putOut(field);
        }

        /// On the field's next update.
        fn putOut(field: *T.FieldMap(tag)) void {
            if (tag == .Kai) return field.applyParty(0, false);
            if (tag == .Kuro) {
                if (field.isPartyWaiting) return;
                field.isPartyWaiting = true;
                field.unknown = 0;
            } else {
                if (field.partyWait != 0) return;
                field.partyWait = 8;
            }
            field.partyFlags = 0;
            const top = field.top + 1;
            if (top < 0 or top >= field.states.len) return;
            field.top = top;
            field.states[@intCast(top)] = .{ .id = -1, .state = putting_out, .extra = 0 };
        }

        /// Daybreak I's scripts do it themselves, like this.
        fn add(p: *Party, id: u32) bool {
            if (tag != .Kuro) return p.add(id, .{});
            if (placeOf(p, id) != null or p.count >= most) return false;
            const first: [*]Member = @ptrCast(p.slots orelse return false);
            first[p.count] = .{ .id = id };
            p.count += 1;
            return true;
        }

        fn remove(p: *Party, id: u32) bool {
            if (tag != .Kuro and tag != .Kuro2) return p.remove(id);
            const at = placeOf(p, id) orelse return false;
            const all = membersOf(p);
            if (tag == .Kuro2) p.erase(&all[at]) else {
                @memmove(all[at .. all.len - 1], all[at + 1 ..]);
                p.count -= 1;
            }
            if (p.count > 0) p.leader = @min(p.leader, p.count - 1);
            return true;
        }

        fn lead(p: *Party, id: u32) void {
            if (tag == .Kai) return p.setLeader(id);
            if (placeOf(p, id)) |i| p.leader = @intCast(i);
        }

        /// Guests stay put, as in the game's own menu.
        fn swap(p: *Party, id: u32, with: u32) bool {
            unlock(p, id, with);
            unlock(p, with, id);
            const i = placeOf(p, id) orelse return false;
            const j = placeOf(p, with) orelse return false;
            if (i == j) return true;
            const all = membersOf(p);
            if (party.isGuest(all[i].flags) or party.isGuest(all[j].flags)) return false;
            const leader = if (p.leader < all.len) all[p.leader].id else null;
            std.mem.swap(Member, &all[i], &all[j]);
            if (leader) |one| lead(p, one);
            return true;
        }

        /// Takes off a lock that would keep `id` from where `other` is.
        fn unlock(p: *Party, id: u32, other: u32) void {
            if (tag == .Kuro) return;
            const i = placeOf(p, id) orelse return;
            const j = placeOf(p, other) orelse return;
            const all = membersOf(p);
            switch (party.lockOf(all[i].flags)) {
                .reserve => if (j < p.front) {
                    _ = p.lockToReserve(id, false);
                },
                .lineup => if (j >= p.front) {
                    all[i].flags.lock = 0;
                },
                else => {},
            }
        }

        /// The game locks to reserve itself, as that moves them.
        fn setFlags(p: *Party, id: u32, flags: T.MemberFlags) bool {
            const i = placeOf(p, id) orelse return false;
            const at = &membersOf(p)[i].flags;
            const was = party.lockOf(at.*) == .reserve;
            const now = party.lockOf(flags) == .reserve;
            const old = at.lock;
            at.* = flags;
            if (tag == .Kuro or was == now) return true;
            at.lock = if (was) old else 0;
            if (!p.lockToReserve(id, now)) return false;
            if (!now) if (placeOf(p, id)) |k| {
                membersOf(p)[k].flags.lock = flags.lock;
            };
            return true;
        }
    };
}
