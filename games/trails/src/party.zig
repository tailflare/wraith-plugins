//! The Party window: who's in it, in order, who leads, and their flags.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const game = @import("game.zig");
const tables = @import("tables.zig");
const ed8 = @import("ed8.zig");
const outfits = @import("outfits.zig");
const Routes = @import("routes.zig").Routes;
const StandIns = @import("standins.zig").StandIns;
const Ui = @import("wraith_ui").Wraith.Ui;
const T = @import("trails").Trails;
const W = wraith.Wraith;
const Skry = wraith.Skry;

pub const no_one = 0xFFFF;

/// The first of them attack.
pub const attacking = 4;

/// What the window shows, copied on the game's thread.
pub const Shown = struct {
    is_there: bool = false,

    /// Nobody can be moved, but FDK games can change who leads.
    is_fighting: bool = false,

    playing: u32 = 0,
    route: u32 = 0,

    /// Each route's, null for an empty one.
    leaders: []?u32 = &.{},
    members: []T.Member = &.{},
    leader: usize = 0,

    /// How many attack or support.
    front: u32 = 0,

    /// Who you control, in ED8 games.
    active: ?usize = null,

    /// Who can be added.
    others: []const u32 = &.{},

    /// The picked one's.
    outfits: []const outfits.Outfit = &.{},
    names: std.array_hash_map.Auto(u32, []const u8) = .empty,

    fn placeOf(s: *const Shown, id: u32) ?usize {
        for (s.members, 0..) |m, i| if (m.id == id) return i;
        return null;
    }
};

pub const Change = union(enum) {
    add: u32,
    remove: u32,
    swap: Pair,

    /// Adds `id` first if they aren't in it.
    swapIn: Pair,

    move: struct { id: u32, to: usize },
    leader: u32,
    active: u32,
    front: u32,
    flags: struct { id: u32, flags: T.MemberFlags },

    const Pair = struct { id: u32, with: u32 };
};

pub fn isGuest(flags: T.MemberFlags) bool {
    return flags.join != 0;
}

pub fn lockOf(flags: T.MemberFlags) T.Lock {
    return @fromBackingInt(flags.lock);
}

const Flag = struct { field: []const u8, label: []const u8, tip: []const u8 };

pub fn Party(comptime tag: tables.Tag) type {
    return struct {
        const is_fdk = tables.isFdk(tag);
        const is_sky = tag == .Sora1 or tag == .Sora2;
        const has_front = is_fdk and tag != .Kuro;
        const Members = if (is_fdk) Routes(tag) else ed8.Lineup;
        const Outfits = if (is_fdk) outfits.Outfits(tag) else ed8.Outfits;

        const known: []const Flag = if (is_sky)
            &.{.{ .field = "offHud", .label = "Not on screen", .tip = "Left out of the party shown on screen" }}
        else
            &.{.{ .field = "equipLocked", .label = "Equipment locked", .tip = "Their equipment can't be changed" }};

        const unknown: []const Flag = @as([]const Flag, &.{
            .{ .field = "unknown4", .label = "0x4", .tip = "A script clears it with 0x100" },
            .{ .field = "unknown20", .label = "0x20", .tip = "Scripts set and clear it" },
        }) ++ @as([]const Flag, if (tag == .Sora1) &.{} else &.{
            .{ .field = "unknown100", .label = "0x100", .tip = "Not known" },
        }) ++ @as([]const Flag, if (is_sky) &.{} else &.{
            .{ .field = "unknown10", .label = "0x10", .tip = "Scripts set it, but nothing reads it" },
            .{ .field = "offHud", .label = "0x200", .tip = "Not seen used" },
            .{ .field = "unknown400", .label = "0x400", .tip = "Checked before the party menu swaps them" },
        });

        var tasks: W.Tasks = .none;
        var panel: W.OverlayPanel = .none;
        var opening: Skry.Owned = .none;

        // Its build and handlers run one at a time
        var arena: std.heap.ArenaAllocator = undefined;
        var shown: Shown = .{};

        /// Null for the one that's playing.
        var route: ?u32 = null;

        var picked: ?u32 = null;
        var adding: ?u32 = null;

        pub fn start(given: W.Api) void {
            if (!is_fdk) Members.start(given);
            if (!Members.isFound()) return given.log().write(.err, "the game's code isn't as expected, so there's no Party window");
            tasks = given.tasks();
            arena = .init(sdk.allocator);
            panel = given.panels().add(.{ .key = .from("party"), .title = .from("Party"), .icon = .from("users"), .size = .{ .width = 400, .height = 560 } }, .from(build), .none);
            opening = given.tweaks().of(T.OpenParty).attach(.from(&opener));
        }

        const Opener = struct {
            /// Handlers can't be empty.
            is_used: bool = true,

            pub fn start(_: *@This(), _: T.OpenParty) W.TweakError.Error!void {
                panel.setOpen(true);
            }
        };

        var opener: Opener = .{};

        pub fn stop() void {
            if (panel.table == null) return;
            sdk.drop(&opening);
            sdk.drop(&panel);
            arena.deinit();
            shown = .{};
        }

        // The game's thread

        fn read(_: void) W.TweakError.Error!void {
            const a = arena.allocator();
            Members.read(a, route, &shown) catch return error.Failed;
            for (shown.members) |m| name(a, m.id) catch return error.Failed;
            for (shown.others) |id| name(a, id) catch return error.Failed;
            for (shown.leaders) |leader| if (leader) |id| name(a, id) catch return error.Failed;
            if (picked == null or shown.placeOf(picked.?) == null) picked = if (shown.members.len > 0) shown.members[0].id else null;
            if (picked) |id| shown.outfits = Outfits.read(a, id) catch return error.Failed;
        }

        fn name(a: std.mem.Allocator, id: u32) error{OutOfMemory}!void {
            const at = try shown.names.getOrPut(a, id);
            if (at.found_existing) return;
            const text = if (is_fdk) if (tables.characterName(tag, id)) |x| try a.dupe(u8, x) else null else try Members.nameOf(a, id);
            at.value_ptr.* = text orelse try std.fmt.allocPrint(a, "#{d}", .{id});
        }

        const Asked = struct { route: u32, what: Change };

        fn change(what: Change) void {
            game.run(tasks, Asked{ .route = shown.route, .what = what }, struct {
                fn work(asked: Asked) W.TweakError.Error!void {
                    const did = Members.change(asked.route, asked.what);
                    if (is_sky) StandIns(tag).addRows();
                    if (!did) return error.Failed;
                }
            }.work) catch sdk.log.write(.warn, "the game wouldn't change the party: {t}", .{what});
        }

        // The window

        fn build(ui: Ui.View) void {
            ui.with(.{ .key = .from("party") }).live(500, .from(contents));
        }

        fn contents(in: Ui.View) void {
            _ = arena.reset(.retain_capacity);
            shown = .{};
            const ui = in.column();
            game.run(tasks, {}, read) catch {
                shown = .{};
                return ui.with(.{ .tone = .danger }).text("The party couldn't be read.");
            };
            if (!shown.is_there) return ui.with(.{ .tone = .quiet }).text("Load a save to see the party.");
            describe(ui) catch sdk.log.write(.warn, "out of memory for the Party window", .{});
        }

        fn describe(ui: Ui.View) error{OutOfMemory}!void {
            const a = arena.allocator();
            if (shown.is_fighting) ui.with(.{ .tone = .quiet }).text(if (is_fdk) "Only the leader can be changed in a battle." else "The party can't be changed in a battle.");
            if (is_fdk) try routes(a, ui);
            if (has_front) ui.with(.{ .key = .from("front"), .enabled = !shown.is_fighting, .tip = .from("The first 4 attack, the rest support, and anyone after them is in reserve") })
                .number("Attackers and support", @floatFromInt(shown.front), .{ .min = 1, .max = 8, .step = 1 }, .from(setFront));

            const keys = try a.alloc(u64, shown.members.len);
            for (keys, shown.members) |*key, m| key.* = m.id;
            const table = ui.with(.{ .key = .from("members") }).scroll(tableHeight(keys.len)).with(.{ .size = .small }).tableOf(@as([]const Ui.Column, &columns), @as([]const u64, keys), .from(row));
            table.empty("Nobody's in this party.");
            table.picked(.from(pick));
            if (!shown.is_fighting) table.dragged(.from(drop));
            if (picked) |id| table.picks(&[_]u64{id});

            try adds(a, ui);
            if (picked) |id| if (shown.placeOf(id)) |at| try one(a, ui, at);
        }

        /// Of a small table's title and rows. A longer one scrolls.
        fn tableHeight(count: usize) f32 {
            return 24 + 20 * @as(f32, @floatFromInt(std.math.clamp(count, 4, 10)));
        }

        const columns = [_]Ui.Column{
            .{ .title = .from("#"), .part = 12, .digits = 2, .sorts = false },
            .{ .title = .from("Name"), .part = 50, .sorts = false },
            .{ .title = .from("Role"), .part = 38, .sorts = false },
        };

        fn row(ui: Ui.View, i: u64) void {
            if (i >= shown.members.len) return;
            const at: usize = @intCast(i);
            const m = shown.members[at];
            var digits: [8]u8 = undefined;
            ui.with(.{ .tone = .quiet }).text(std.fmt.bufPrint(&digits, "{d}", .{at + 1}) catch unreachable);
            ui.text(nameOf(m.id));
            const role = roleOf(at, m.flags);
            if (at == shown.leader) return ui.with(.{ .tone = .warning, .tip = .from(role) }).text(if (at == shown.active) "Leader, active" else "Leader");
            if (at == shown.active) return ui.with(.{ .tone = .main, .tip = .from(role) }).text("Active");
            ui.with(.{ .tone = .soft }).text(role);
        }

        fn nameOf(id: u32) []const u8 {
            return shown.names.get(id) orelse "";
        }

        fn roleOf(at: usize, flags: T.MemberFlags) []const u8 {
            if (flags.join == 1) return "Guest";
            if (tag == .Kuro) return "Member";
            if (flags.join != 0) return "Extra";
            if (at >= shown.front) return "Reserve";
            return if (at < attacking) "Attacker" else "Support";
        }

        fn routes(a: std.mem.Allocator, ui: Ui.View) error{OutOfMemory}!void {
            var choices: std.ArrayList(Ui.Choice) = .empty;
            for (shown.leaders, 0..) |leader, i| {
                const id = leader orelse if (i == shown.route) no_one else continue;
                const playing = if (i == shown.playing) ", playing" else "";
                const label = if (id == no_one) try std.fmt.allocPrint(a, "Empty ({d}{s})", .{ i + 1, playing }) else try std.fmt.allocPrint(a, "{s}'s party ({d}{s})", .{ nameOf(id), i + 1, playing });
                try choices.append(a, .{ .value = @intCast(i), .label = .from(label) });
            }
            ui.with(.{ .key = .from("route") }).pick("Party", @as([]const Ui.Choice, choices.items), shown.route, .from(setRoute));
        }

        fn setRoute(to: i64) void {
            if (to < 0 or to >= shown.leaders.len) return;
            route = if (to == shown.playing) null else @intCast(to);
            picked = null;
        }

        fn setFront(to: f64) void {
            change(.{ .front = @round(std.math.clamp(to, 1, 8)) });
        }

        fn pick(keys: []const u64) void {
            if (keys.len > 0) picked = @intCast(keys[0]);
        }

        fn drop(key: u64, to: u64, place: Ui.RowPlace) void {
            const id: u32 = @intCast(key);
            const from = shown.placeOf(id) orelse return;
            var at = shown.placeOf(@intCast(to)) orelse return;
            if (place != .before) at += 1;
            if (at > from) at -= 1;
            if (at != from) change(.{ .move = .{ .id = id, .to = at } });
        }

        // The picked one

        fn one(a: std.mem.Allocator, ui: Ui.View, at: usize) error{OutOfMemory}!void {
            const m = shown.members[at];
            const guest = isGuest(m.flags);
            const can_rise = !shown.is_fighting and at > 0 and !guest;
            const can_sink = !shown.is_fighting and at + 1 < shown.members.len and !guest;
            const can_leave = !shown.is_fighting and shown.members.len > 1;
            const can_lead = (is_fdk or !shown.is_fighting) and at != shown.leader and at < attacking and !guest;
            const can_act = !shown.is_fighting and at != shown.active and at < attacking;
            const in = ui.with(.{ .key = .from("picked") }).section(nameOf(m.id));

            const buttons = in.with(.{ .key = .from("buttons"), .spacing = 6 }).flow();
            buttons.with(.{ .size = .small, .enabled = can_lead }).button("Make leader", .from(lead));
            if (!is_fdk) buttons.with(.{ .size = .small, .enabled = can_act, .tip = .from("Who you walk around as") }).button("Make active", .from(activate));
            buttons.with(.{ .size = .small, .enabled = can_rise }).button("Up", .from(up));
            buttons.with(.{ .size = .small, .enabled = can_sink }).button("Down", .from(down));
            buttons.with(.{ .size = .small, .enabled = can_leave }).button("Take out", .from(takeOut));

            ui.with(.{ .enabled = can_lead }).command("Make leader", &.{}, .from(lead));
            if (!is_fdk) ui.with(.{ .enabled = can_act }).command("Make active", &.{}, .from(activate));
            ui.with(.{ .enabled = can_rise }).command("Move up", &.{}, .from(up));
            ui.with(.{ .enabled = can_sink }).command("Move down", &.{}, .from(down));
            ui.line();
            ui.with(.{ .enabled = can_leave }).command("Take out", &.{}, .from(takeOut));

            try wears(a, in, m.id);
            if (!is_fdk) return;
            const flags = in.with(.{ .key = .from("flags"), .enabled = !shown.is_fighting }).column();
            flags.with(.{ .key = .from("join"), .tip = .from("How they joined. Guests and extras can't be moved") }).pick("Joined as", @as([]const Ui.Choice, &.{
                .{ .value = 0, .label = .from("Normal") },
                .{ .value = 1, .label = .from("Guest") },
                .{ .value = 2, .label = .from("Extra") },
            }), m.flags.join, .from(setJoin));
            if (has_front) flags.with(.{ .key = .from("lock"), .tip = .from("Keeps them in reserve, or attacking or supporting") }).pick("Lock", @as([]const Ui.Choice, &.{
                .{ .value = 0, .label = .from("Not locked") },
                .{ .value = 1, .label = .from("In reserve") },
                .{ .value = 2, .label = .from("In the lineup") },
            }), m.flags.lock, .from(setLock));
            toggles(flags, m.flags, known);
            toggles(in.with(.{ .key = .from("unknown"), .size = .small, .folded = true }).section("Unknown flags").with(.{ .enabled = !shown.is_fighting }).column(), m.flags, unknown);
        }

        fn wears(a: std.mem.Allocator, ui: Ui.View, id: u32) error{OutOfMemory}!void {
            if (shown.outfits.len == 0) return;
            const choices = try a.alloc(Ui.Choice, shown.outfits.len + 1);
            choices[0] = .{ .value = -1, .label = .from("As equipped") };
            for (choices[1..], shown.outfits) |*choice, x| choice.* = .{ .value = x.row, .label = .from(x.name) };
            const now: i64 = if (Outfits.picked(id)) |outfit| outfit else -1;
            ui.with(.{ .key = .from("outfit"), .tip = .from("They don't need its item") }).pick("Outfit", @as([]const Ui.Choice, choices), now, .from(setOutfit));
        }

        fn setOutfit(to: i64) void {
            const id = picked orelse return;
            if (to < 0) return Outfits.pick(id, null);
            for (shown.outfits) |x| if (x.row == to) return Outfits.pick(id, x.row);
        }

        fn toggles(ui: Ui.View, flags: T.MemberFlags, comptime all: []const Flag) void {
            inline for (all) |flag| {
                ui.with(.{ .key = .from(flag.field), .tip = .from(flag.tip) }).toggle(flag.label, @field(flags, flag.field), .from(struct {
                    fn set(on: bool) void {
                        var to = flagsOf() orelse return;
                        @field(to, flag.field) = on;
                        setFlags(to);
                    }
                }.set));
            }
        }

        fn flagsOf() ?T.MemberFlags {
            return shown.members[shown.placeOf(picked orelse return null) orelse return null].flags;
        }

        fn setFlags(to: T.MemberFlags) void {
            change(.{ .flags = .{ .id = picked orelse return, .flags = to } });
        }

        fn setJoin(to: i64) void {
            var flags = flagsOf() orelse return;
            flags.join = std.math.cast(u2, to) orelse return;
            setFlags(flags);
        }

        fn setLock(to: i64) void {
            var flags = flagsOf() orelse return;
            flags.lock = std.math.cast(u2, to) orelse return;
            setFlags(flags);
        }

        fn lead() void {
            change(.{ .leader = picked orelse return });
        }

        fn activate() void {
            change(.{ .active = picked orelse return });
        }

        fn up() void {
            const id = picked orelse return;
            const at = shown.placeOf(id) orelse return;
            if (at > 0) change(.{ .move = .{ .id = id, .to = at - 1 } });
        }

        fn down() void {
            const id = picked orelse return;
            const at = shown.placeOf(id) orelse return;
            if (at + 1 < shown.members.len) change(.{ .move = .{ .id = id, .to = at + 1 } });
        }

        fn takeOut() void {
            change(.{ .remove = picked orelse return });
        }

        // Adding

        fn adds(a: std.mem.Allocator, ui: Ui.View) error{OutOfMemory}!void {
            var choices: std.ArrayList(Ui.Choice) = .empty;
            try choices.append(a, .{ .value = no_one, .label = .from("None") });
            for (shown.others) |id| if (shown.placeOf(id) == null and nameOf(id).len > 0 and nameOf(id)[0] != '#') try choices.append(a, .{ .value = id, .label = .from(nameOf(id)) });
            if (adding) |id| if (shown.placeOf(id) != null) {
                adding = null;
            };
            const id = adding orelse no_one;
            const can = !shown.is_fighting and id < no_one and (!is_fdk or id != 0);
            const in = ui.with(.{ .key = .from("add"), .spacing = 6 }).row();
            in.with(.{ .key = .from("who"), .grow = 1, .tip = .from("Ctrl+click to type an id") }).pick("", @as([]const Ui.Choice, choices.items), id, .from(setAdding));
            in.with(.{ .key = .from("put"), .enabled = can, .tip = .from("Adds them last") }).button("Add", .from(add));
            in.with(.{ .key = .from("swap"), .enabled = can and picked != null, .tip = .from("Puts them in the selected one's place") }).button("Swap", .from(swapIn));
        }

        fn setAdding(to: i64) void {
            const id = std.math.cast(u16, to) orelse return;
            adding = if (id == no_one) null else id;
        }

        fn add() void {
            const id = adding orelse return;
            change(.{ .add = id });
            picked = id;
        }

        fn swapIn() void {
            const id = adding orelse return;
            change(.{ .swapIn = .{ .id = id, .with = picked orelse return } });
            picked = id;
        }
    };
}
