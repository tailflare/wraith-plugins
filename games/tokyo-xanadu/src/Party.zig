//! The Party window. The party and outfits are the ED8 plugin's.

const std = @import("std");
const sdk = @import("wraith_sdk");
const wraith = @import("wraith");
const Ed8 = @import("ed8plugin").Ed8Plugin;
const T = @import("tokyoxanadu").TokyoXanadu;
const Ui = @import("wraith_ui").Wraith.Ui;
const W = wraith.Wraith;
const Skry = wraith.Skry;

const Party = @This();

const no_one = 0xFFFF;

tasks: W.Tasks = .none,
party: Ed8.Party = .none,
outfits: Ed8.Outfits = .none,
panel: W.OverlayPanel = .none,
opener: Opener = .{},
opening: Skry.Owned = .none,

/// What the window shows. Its build and handlers run one at a time.
arena: std.heap.ArenaAllocator = undefined,
shown: Shown = .{},

picked: ?u16 = null,
adding: ?u16 = null,

/// The outfits picked, by character.
worn: std.array_hash_map.Auto(u16, Worn) = .empty,

const Worn = struct { outfit: u32, by: Skry.Owned };

/// Copied on the game's thread.
const Shown = struct {
    members: []const u16 = &.{},
    attackers: usize = 0,
    supporters: usize = 0,
    controlled: ?u16 = null,

    /// Who can be added.
    others: []const u16 = &.{},

    /// The picked one's.
    outfits: []const Outfit = &.{},

    names: std.array_hash_map.Auto(u16, []const u8) = .empty,

    fn placeOf(s: *const Shown, id: u16) ?usize {
        return std.mem.findScalar(u16, s.members, id);
    }

    fn nameOf(s: *const Shown, id: u16) []const u8 {
        return s.names.get(id) orelse "";
    }
};

const Outfit = struct { id: u32, name: []const u8 };

const Change = union(enum) {
    add: u16,
    remove: u16,
    control: u16,

    /// Adds `id` first if they aren't in it.
    swapIn: struct { id: u16, with: u16 },

    move: struct { id: u16, to: usize },
};

pub fn start(p: *Party, given: W.Api) void {
    p.party = given.plugins().get(Ed8.Party);
    p.outfits = given.plugins().get(Ed8.Outfits);
    if (p.party.table == null) return given.log().write(.err, "the ED8 plugin can't change the party here, so there's no Party window");
    p.tasks = given.tasks();
    p.arena = .init(sdk.allocator);
    p.panel = given.panels().add(.{ .key = .from("party"), .title = .from("Party"), .icon = .from("users"), .size = .{ .width = 400, .height = 480 } }, .init(p, build), .none);
    p.opener = .{ .panel = p.panel };
    p.opening = given.tweaks().of(T.OpenParty).attach(.from(&p.opener));
}

pub fn stop(p: *Party) void {
    if (p.panel.table == null) return;
    sdk.drop(&p.opening);
    sdk.drop(&p.panel);
    for (p.worn.values()) |*x| sdk.drop(&x.by);
    p.worn.deinit(sdk.allocator);
    p.arena.deinit();
}

const Opener = struct {
    panel: W.OverlayPanel = .none,

    pub fn start(o: *Opener, _: T.OpenParty) W.TweakError.Error!void {
        o.panel.setOpen(true);
    }
};

// The game's thread

const Job = struct {
    party: *Party,
    what: ?Change,
    did: bool = false,

    fn run(j: *Job) void {
        j.did = if (j.what) |what| j.party.changed(what) else if (j.party.read()) true else |_| false;
    }
};

/// Reads the party between the game's updates, or changes it.
fn within(p: *Party, what: ?Change) bool {
    var job: Job = .{ .party = p, .what = what };
    p.tasks.within(W.Update, .after, .init(&job, Job.run)) catch return false;
    return job.did;
}

fn read(p: *Party) error{OutOfMemory}!void {
    const a = p.arena.allocator();
    const s = &p.shown;
    s.members = try a.dupe(u16, p.party.members());
    if (s.members.len == 0) return;
    s.attackers = p.party.attackers();
    s.supporters = p.party.supporters();
    s.controlled = p.party.controlled();
    s.others = try a.dupe(u16, p.party.everyone());
    for ([_][]const u16{ s.members, s.others }) |ids| for (ids) |id| {
        if (p.party.nameOf(id)) |name| try s.names.put(a, id, try a.dupe(u8, name));
    };
    if (p.picked == null or s.placeOf(p.picked.?) == null) p.picked = s.members[0];
    if (p.outfits.table == null) return;
    const all = p.outfits.of(p.picked.?);
    const outfits = try a.alloc(Outfit, all.len);
    for (outfits, all) |*x, outfit| x.* = .{ .id = outfit.id, .name = try a.dupe(u8, outfit.name.slice()) };
    s.outfits = outfits;
}

fn changed(p: *Party, what: Change) bool {
    return switch (what) {
        .add => |id| p.party.add(id),
        .remove => |id| p.party.remove(id),
        .control => |id| p.party.control(id),
        .swapIn => |x| (std.mem.findScalar(u16, p.party.members(), x.id) != null or p.party.add(x.id)) and p.party.swap(x.id, x.with),
        .move => |x| p.party.move(x.id, @intCast(x.to)),
    };
}

fn change(p: *Party, what: Change) void {
    if (!p.within(what)) sdk.log.write(.warn, "the game wouldn't change the party: {t}", .{what});
}

// The window

fn build(p: *Party, ui: Ui.View) void {
    ui.with(.{ .key = .from("party") }).live(500, .init(p, contents));
}

fn contents(p: *Party, in: Ui.View) void {
    _ = p.arena.reset(.retain_capacity);
    p.shown = .{};
    const ui = in.column();
    if (!p.within(null)) {
        p.shown = .{};
        return ui.with(.{ .tone = .danger }).text("The party couldn't be read.");
    }
    if (p.shown.members.len == 0) return ui.with(.{ .tone = .quiet }).text("Load a save to see the party.");
    p.describe(ui) catch sdk.log.write(.warn, "out of memory for the Party window", .{});
}

const columns = [_]Ui.Column{
    .{ .title = .from("#"), .part = 12, .digits = 2, .sorts = false },
    .{ .title = .from("Name"), .part = 50, .sorts = false },
    .{ .title = .from("Role"), .part = 38, .sorts = false },
};

fn describe(p: *Party, ui: Ui.View) error{OutOfMemory}!void {
    const a = p.arena.allocator();
    const members = p.shown.members;
    const keys = try a.alloc(u64, members.len);
    for (keys, members) |*key, id| key.* = id;
    // Of a small table's title and rows. A longer one scrolls
    const height = 24 + 20 * @as(f32, @floatFromInt(std.math.clamp(members.len, 4, 10)));
    const table = ui.with(.{ .key = .from("members") }).scroll(height).with(.{ .size = .small }).tableOf(@as([]const Ui.Column, &columns), @as([]const u64, keys), .init(p, row));
    table.picked(.init(p, pick));
    table.dragged(.init(p, drop));
    if (p.picked) |id| table.picks(&[_]u64{id});
    try p.adds(a, ui);
    if (p.picked) |id| if (p.shown.placeOf(id)) |at| try p.one(a, ui, id, at);
}

fn row(p: *Party, ui: Ui.View, i: u64) void {
    const s = &p.shown;
    if (i >= s.members.len) return;
    const at: usize = @intCast(i);
    const id = s.members[at];
    var digits: [8]u8 = undefined;
    ui.with(.{ .tone = .quiet }).text(std.fmt.bufPrint(&digits, "{d}", .{at + 1}) catch unreachable);
    ui.text(s.nameOf(id));
    if (id == s.controlled) return ui.with(.{ .tone = .main }).text("Playing");
    ui.with(.{ .tone = .soft }).text(if (at < s.attackers) "Attacker" else if (at < s.attackers + s.supporters) "Support" else "Reserve");
}

fn pick(p: *Party, keys: []const u64) void {
    if (keys.len > 0) p.picked = @intCast(keys[0]);
}

fn drop(p: *Party, key: u64, to: u64, place: Ui.RowPlace) void {
    const id: u16 = @intCast(key);
    const from = p.shown.placeOf(id) orelse return;
    var at = p.shown.placeOf(@intCast(to)) orelse return;
    if (place != .before) at += 1;
    if (at > from) at -= 1;
    if (at != from) p.change(.{ .move = .{ .id = id, .to = at } });
}

// The picked one

fn one(p: *Party, a: std.mem.Allocator, ui: Ui.View, id: u16, at: usize) error{OutOfMemory}!void {
    const s = &p.shown;
    const can_play = id != s.controlled and at < s.attackers;
    const can_rise = at > 0;
    const can_sink = at + 1 < s.members.len;
    const can_leave = s.members.len > 1;
    const in = ui.with(.{ .key = .from("picked") }).section(s.nameOf(id));

    const buttons = in.with(.{ .key = .from("buttons"), .spacing = 6 }).flow();
    buttons.with(.{ .size = .small, .enabled = can_play, .tip = .from("Also puts them first") }).button("Play as", .init(p, play));
    buttons.with(.{ .size = .small, .enabled = can_rise }).button("Up", .init(p, up));
    buttons.with(.{ .size = .small, .enabled = can_sink }).button("Down", .init(p, down));
    buttons.with(.{ .size = .small, .enabled = can_leave }).button("Take out", .init(p, takeOut));

    ui.with(.{ .enabled = can_play }).command("Play as", &.{}, .init(p, play));
    ui.with(.{ .enabled = can_rise }).command("Move up", &.{}, .init(p, up));
    ui.with(.{ .enabled = can_sink }).command("Move down", &.{}, .init(p, down));
    ui.line();
    ui.with(.{ .enabled = can_leave }).command("Take out", &.{}, .init(p, takeOut));

    if (s.outfits.len == 0) return;
    const choices = try a.alloc(Ui.Choice, s.outfits.len + 1);
    choices[0] = .{ .value = -1, .label = .from("As equipped") };
    for (choices[1..], s.outfits) |*choice, x| choice.* = .{ .value = x.id, .label = .from(x.name) };
    const now: i64 = if (p.worn.get(id)) |x| x.outfit else -1;
    in.with(.{ .key = .from("outfit"), .tip = .from("They don't need its item") }).pick("Outfit", @as([]const Ui.Choice, choices), now, .init(p, setOutfit));
}

fn setOutfit(p: *Party, to: i64) void {
    const id = p.picked orelse return;
    var had = p.worn.fetchSwapRemove(id);
    // After the new one's on, so they're only dressed once
    defer if (had) |*x| sdk.drop(&x.value.by);
    const outfit = for (p.shown.outfits) |x| {
        if (x.id == to) break x.id;
    } else return;
    var by = p.outfits.wear(id, outfit);
    if (by.table != null) if (p.worn.put(sdk.allocator, id, .{ .outfit = outfit, .by = by })) return else |_| {};
    sdk.drop(&by);
    sdk.log.write(.warn, "out of memory for an outfit", .{});
}

fn play(p: *Party) void {
    p.change(.{ .control = p.picked orelse return });
}

fn up(p: *Party) void {
    const id = p.picked orelse return;
    const at = p.shown.placeOf(id) orelse return;
    if (at > 0) p.change(.{ .move = .{ .id = id, .to = at - 1 } });
}

fn down(p: *Party) void {
    const id = p.picked orelse return;
    const at = p.shown.placeOf(id) orelse return;
    if (at + 1 < p.shown.members.len) p.change(.{ .move = .{ .id = id, .to = at + 1 } });
}

fn takeOut(p: *Party) void {
    p.change(.{ .remove = p.picked orelse return });
}

// Adding

fn adds(p: *Party, a: std.mem.Allocator, ui: Ui.View) error{OutOfMemory}!void {
    const s = &p.shown;
    var choices: std.ArrayList(Ui.Choice) = .empty;
    try choices.append(a, .{ .value = no_one, .label = .from("None") });
    for (s.others) |id| if (s.placeOf(id) == null and s.nameOf(id).len > 0) try choices.append(a, .{ .value = id, .label = .from(s.nameOf(id)) });
    if (p.adding) |id| if (s.placeOf(id) != null) {
        p.adding = null;
    };
    const in = ui.with(.{ .key = .from("add"), .spacing = 6 }).row();
    in.with(.{ .key = .from("who"), .grow = 1, .tip = .from("Ctrl+click to type an id") }).pick("", @as([]const Ui.Choice, choices.items), p.adding orelse no_one, .init(p, setAdding));
    in.with(.{ .key = .from("put"), .enabled = p.adding != null, .tip = .from("Adds them last") }).button("Add", .init(p, add));
    in.with(.{ .key = .from("swap"), .enabled = p.adding != null and p.picked != null, .tip = .from("Puts them in the selected one's place") }).button("Swap", .init(p, swapIn));
}

fn setAdding(p: *Party, to: i64) void {
    const id = std.math.cast(u16, to) orelse return;
    p.adding = if (id == no_one) null else id;
}

fn add(p: *Party) void {
    const id = p.adding orelse return;
    p.change(.{ .add = id });
    p.picked = id;
}

fn swapIn(p: *Party) void {
    const id = p.adding orelse return;
    p.change(.{ .swapIn = .{ .id = id, .with = p.picked orelse return } });
    p.picked = id;
}
