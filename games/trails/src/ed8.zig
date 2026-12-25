//! ED8 games' party and outfits, which the ED8 plugin gives.

const std = @import("std");
const sdk = @import("wraith_sdk");
const skry = @import("skry").skry;
const wraith = @import("wraith");
const party = @import("party.zig");
const Outfit = @import("outfits.zig").Outfit;
const Ed8 = @import("ed8plugin").Ed8Plugin;
const T = @import("trails").Trails;
const W = wraith.Wraith;
const Skry = wraith.Skry;

/// The one party, on the game's thread.
pub const Lineup = struct {
    var given: Ed8.Party = .none;

    pub fn start(api: W.Api) void {
        given = api.plugins().get(Ed8.Party);
    }

    pub fn isFound() bool {
        return given.table != null;
    }

    pub fn read(a: std.mem.Allocator, _: ?u32, to: *party.Shown) error{OutOfMemory}!void {
        const ids = given.members();
        if (ids.len == 0) return;
        to.members = try a.alloc(T.Member, ids.len);
        for (to.members, ids) |*m, id| m.* = .{ .id = id };
        if (given.controlled()) |id| to.active = std.mem.findScalar(u16, ids, id);
        to.front = @intCast(@min(ids.len, given.attackers() + given.supporters()));
        const all = given.everyone();
        const others = try a.alloc(u32, all.len);
        for (others, all) |*other, id| other.* = id;
        to.others = others;
        to.is_fighting = given.isInBattle();
        to.is_there = true;
    }

    pub fn change(_: u32, what: party.Change) bool {
        switch (what) {
            .add => |id| return given.add(@intCast(id)),
            .remove => |id| return given.remove(@intCast(id)),
            .swap => |x| return given.swap(@intCast(x.id), @intCast(x.with)),
            .swapIn => |x| {
                const id: u16 = @intCast(x.id);
                const is_in = std.mem.findScalar(u16, given.members(), id) != null;
                return (is_in or given.add(id)) and given.swap(id, @intCast(x.with));
            },
            .move => |x| return given.move(@intCast(x.id), @intCast(x.to)),
            // Whoever's first
            .leader => |id| {
                const ids = given.members();
                return ids.len > 0 and given.swap(@intCast(id), ids[0]);
            },
            .active => |id| return given.control(@intCast(id)),
            .front, .flags => return false,
        }
    }

    pub fn nameOf(a: std.mem.Allocator, id: u32) error{OutOfMemory}!?[]const u8 {
        return if (given.nameOf(@intCast(id))) |name| try a.dupe(u8, name) else null;
    }
};

pub const Outfits = struct {
    var given: Ed8.Outfits = .none;

    /// Each character's pick.
    var picks: std.array_hash_map.Auto(u32, struct { outfit: u32, worn: Skry.Owned }) = .empty;

    pub fn start(api: W.Api) void {
        given = api.plugins().get(Ed8.Outfits);
    }

    pub fn stop() void {
        for (picks.values()) |*x| sdk.drop(&x.worn);
        picks.deinit(sdk.allocator);
        picks = .empty;
        given = .none;
    }

    /// Null for what the game has them in.
    pub fn pick(id: u32, outfit: ?u32) void {
        var had = picks.fetchSwapRemove(id);
        defer if (had) |*x| sdk.drop(&x.value.worn);
        const to = outfit orelse return;
        var worn = given.wear(@intCast(id), to);
        if (worn.table != null) if (picks.put(sdk.allocator, id, .{ .outfit = to, .worn = worn })) return else |_| {};
        sdk.drop(&worn);
        sdk.log.write(.warn, "out of memory for an outfit", .{});
    }

    pub fn picked(id: u32) ?u32 {
        return (picks.get(id) orelse return null).outfit;
    }

    /// On the game's thread.
    pub fn read(a: std.mem.Allocator, id: u32) error{OutOfMemory}![]const Outfit {
        if (given.table == null) return &.{};
        const all = given.of(@intCast(id));
        const to = try a.alloc(Outfit, all.len);
        for (to, all) |*x, one| x.* = .{ .row = one.id, .name = try a.dupe(u8, one.name.slice()) };
        return to;
    }
};
