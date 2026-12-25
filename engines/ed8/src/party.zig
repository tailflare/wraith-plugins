//! `Ed8Plugin.Party`: the party in the save, changed with the game's own functions as its scripts do.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const F = @import("ed8plugin");
const names = @import("names.zig");
const W = wraith.Wraith;
const Skry = wraith.Skry;
const Ed8 = F.Ed8Plugin;

const most = 64;

pub fn Party(comptime tag: F.FalcomEd8) type {
    return struct {
        /// The game, whichever its exe.
        const base = tag.base();

        const Self = @This();
        const App = Ed8.App(tag);
        const Field = Ed8.Field(tag);
        const List = Ed8.Lineup;

        const attacking = if (base == .TokyoXanadu) 3 else 4;

        /// Everyone's flags, a list for each of Reverie's routes.
        const flag_lists = if (base == .Reverie) 3 else 1;

        const flag_count = switch (base) {
            .TokyoXanadu => 24,
            .Cs2 => 48,
            else => 64,
        };
        const joined: u32 = if (base == .Cs2) 0x10000000 else 0x20000000;
        const no_field = 0x1000;

        var only: Self = .{};
        var provided: Skry.Owned = .none;

        /// What `everyone` gives.
        all: [flag_count]u16 = undefined,

        pub fn start(given: W.Api) void {
            if (!isFound()) return given.log().write(.err, "the game's code isn't as expected, so the party can't be changed");
            provided = given.plugins().provide(Ed8.Party, .from(&only));
        }

        pub fn stop() void {
            sdk.drop(&provided);
        }

        /// Whether all the game's code it calls was found.
        fn isFound() bool {
            if (Ed8.app_find(tag) == null or App.join_find() == null or App.leave_find() == null or Field.setControlled_find() == null) return false;
            return switch (base) {
                .Cs1, .TokyoXanadu => App.addSupport_find() != null and Field.place_find() != null,
                .Cs2 => List.append_find() != null and List.allocate_find() != null and Field.place_find() != null,
                else => Field.placeParty_find() != null,
            };
        }

        fn appNow() ?*App {
            return Ed8.app_find(tag).?.*;
        }

        fn idsOf(list: *List) []u16 {
            const first: [*]u16 = @ptrCast(list.ids orelse return &.{});
            return first[0..@min(names.count(list.count), most)];
        }

        // `Ed8Plugin.Party`

        pub fn members(_: *Self) []const u16 {
            return idsOf(&(appNow() orelse return &.{}).lineup);
        }

        pub fn attackers(_: *Self) u32 {
            return attacking;
        }

        pub fn supporters(_: *Self) u32 {
            return @intCast(idsOf(&(appNow() orelse return 0).support).len);
        }

        pub fn everyone(x: *Self) []const u16 {
            const app = appNow() orelse return &.{};
            var count: usize = 0;
            for ([_]bool{ true, false }) |has_joined| {
                for (0..flag_count) |id| if (hasJoined(app, id) == has_joined) {
                    x.all[count] = @intCast(id);
                    count += 1;
                };
            }
            return &x.all;
        }

        /// Cold Steel I and Tokyo Xanadu don't say, so it's everyone in order.
        fn hasJoined(app: *App, id: usize) bool {
            if (base == .Cs1 or base == .TokyoXanadu) return true;
            const flags: [*]const u32 = @ptrCast(&app.characterFlags);
            for (0..flag_lists) |i| if (flags[i * flag_count + id] & joined != 0) return true;
            return false;
        }

        pub fn controlled(_: *Self) ?u16 {
            const field = (appNow() orelse return null).field orelse return null;
            return if (field.controlled == 0xFFFF) null else field.controlled;
        }

        /// A battle goes on using whoever `remove` takes off the field.
        pub fn isInBattle(_: *Self) bool {
            return isFighting();
        }

        pub fn isFighting() bool {
            if (base == .TokyoXanadu) return false;
            const field = (appNow() orelse return false).field orelse return false;
            const battle = field.battle orelse return false;
            return switch (base) {
                .Cs1, .Cs2 => true,
                else => battle.state != 0,
            };
        }

        /// Then what the game's scripts do after, which not every game's `join` does.
        pub fn add(_: *Self, id: u16) bool {
            const app = changeable() orelse return false;
            if (id == 0xFFFF or placeOf(idsOf(&app.lineup), id) != null) return false;
            var who = id;
            app.join(who);
            const support = names.count(app.support.count);
            if (names.count(app.lineup.count) > attacking + support) switch (base) {
                .Cs1, .TokyoXanadu => app.addSupport(who),
                .Cs2 => if (List.allocate((support + 1) * @sizeOf(u16), @alignOf(u16))) |buffer| app.support.append(buffer, &who),
                else => {},
            };
            switch (base) {
                .Cs1, .Cs2, .Cs4, .TokyoXanadu => if (app.fieldFlags & no_field == 0) {
                    if (app.field) |field| putOut(field);
                },
                else => {},
            }
            return true;
        }

        pub fn remove(_: *Self, id: u16) bool {
            const app = changeable() orelse return false;
            const ids = idsOf(&app.lineup);
            if (placeOf(ids, id) == null) return false;
            // The field needs someone to control
            if (app.field) |field| if (field.controlled == id) {
                const next = for (ids[0..@min(ids.len, attacking)]) |x| {
                    if (x != id) break x;
                } else return false;
                field.setControlled(next);
            };
            app.leave(id);
            return true;
        }

        pub fn swap(_: *Self, id: u16, with: u16) bool {
            const app = changeable() orelse return false;
            const ids = idsOf(&app.lineup);
            const i = placeOf(ids, id) orelse return false;
            const j = placeOf(ids, with) orelse return false;
            std.mem.swap(u16, &ids[i], &ids[j]);
            arranged(app);
            return true;
        }

        pub fn move(_: *Self, id: u16, to: u32) bool {
            const app = changeable() orelse return false;
            const ids = idsOf(&app.lineup);
            const at = placeOf(ids, id) orelse return false;
            if (to >= ids.len) return false;
            if (at < to) std.mem.rotate(u16, ids[at .. to + 1], 1) else std.mem.rotate(u16, ids[to .. at + 1], at - to);
            arranged(app);
            return true;
        }

        pub fn control(_: *Self, id: u16) bool {
            const app = changeable() orelse return false;
            const at = placeOf(idsOf(&app.lineup), id) orelse return false;
            if (at >= attacking) return false;
            (app.field orelse return false).setControlled(id);
            return true;
        }

        pub fn nameOf(_: *Self, id: u16) ?[]const u8 {
            return names.nameOf(tag, @bitCast(id));
        }

        fn changeable() ?*App {
            return if (isFighting()) null else appNow();
        }

        /// Makes `support` match a changed `lineup`, and puts them out.
        fn arranged(app: *App) void {
            const ids = idsOf(&app.lineup);
            for (idsOf(&app.support), attacking..) |*x, i| {
                if (i < ids.len) x.* = ids[i];
            }
            const field = app.field orelse return;
            const front = ids[0..@min(ids.len, attacking)];
            // Tokyo Xanadu's is always the first
            const could = if (base == .TokyoXanadu) front[0..@min(front.len, 1)] else front;
            if (front.len > 0 and placeOf(could, field.controlled) == null) field.setControlled(front[0]);
            putOut(field);
        }

        fn putOut(field: *Field) void {
            switch (base) {
                .Cs1, .Cs2, .TokyoXanadu => field.place(),
                else => field.placeParty(1),
            }
        }
    };
}

fn placeOf(ids: []const u16, id: u16) ?usize {
    return std.mem.findScalar(u16, ids, id);
}
