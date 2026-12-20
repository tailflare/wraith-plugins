//! Keeps posed meshes animating at full detail, paused too. Game thread only.

const std = @import("std");
const Reflection = @import("Reflection.zig");
const memory = @import("memory.zig");
const U = @import("unreal").Unreal;

const gpa = memory.allocator;

/// A component, and its slot in the object array.
pub const Live = struct { component: usize, slot: u32 };

/// Updates a let go mesh ticks in a paused world, to drop our edits.
const release_after = 3;

/// A mesh being held, and what to put back.
const Held = struct {
    mesh: Live,

    /// The held mesh it copies bones from, by slot.
    leader: ?u32 = null,

    uro: bool = false,
    interval: f32 = 0,
    lod: i32 = 0,

    /// Set while it ticks through a pause.
    frozen: ?struct { rate: f32, tickable: bool } = null,

    /// Updates left before it's let go, once it isn't wanted.
    left: u8 = release_after,
};

const Offsets = struct {
    uro: ?U.UnrealBit = null,
    forced_lod: ?usize = null,
    rate: ?usize = null,
    interval: ?usize = null,
    tick_bit: ?U.UnrealBit = null,
};

var ue: *const Reflection = undefined;
var skinned: usize = 0;
var leader_at: ?usize = null;
var off: Offsets = .{};
var held: std.ArrayList(Held) = .empty;
var was_paused = false;

pub fn start(reflection: *const Reflection, skinned_class: usize, leader: ?usize) void {
    ue = reflection;
    skinned = skinned_class;
    leader_at = leader;
    const P = U.Posing;
    const tick = declared(P.tick_find);
    off = .{
        .uro = bit(P.uro_find),
        .forced_lod = declared(P.forcedLod_find),
        .rate = declared(P.rate_find),
        .interval = if (tick) |t| if (declared(P.tickInterval_find)) |i| t + i else null else null,
        .tick_bit = if (tick) |t| if (bit(P.tickWhenPaused_find)) |b| .{ .offset = @intCast(t + b.offset), .mask = b.mask } else null else null,
    };
}

pub fn any() bool {
    return held.items.len > 0;
}

/// Holds `wanted`, and lets go of the rest. Once an update.
pub fn hold(wanted: []const Live, paused: bool) void {
    var added = false;
    for (wanted) |m| {
        if (!ue.objects.isAt(m.component, m.slot)) continue;
        added = holdOne(m) or added;
    }
    if (paused and (added or !was_paused)) holdFollowers();
    var i: usize = 0;
    while (i < held.items.len) {
        const h = &held.items[i];
        if (!ue.objects.isAt(h.mesh.component, h.mesh.slot)) {
            _ = held.swapRemove(i);
            continue;
        }
        const keep = if (h.leader) |l| paused and isWanted(wanted, l) else isWanted(wanted, h.mesh.slot);
        if (keep) h.left = release_after else if (paused and h.left > 0) h.left -= 1 else {
            release(h);
            _ = held.swapRemove(i);
            continue;
        }
        if (paused) freeze(h) else thaw(h);
        i += 1;
    }
    was_paused = paused;
}

/// Every held mesh back as it was.
pub fn releaseAll() void {
    for (held.items) |*h| if (ue.objects.isAt(h.mesh.component, h.mesh.slot)) release(h);
    held.clearRetainingCapacity();
}

pub fn deinit() void {
    held.deinit(gpa);
    held = .empty;
    was_paused = false;
}

/// The skinned meshes copying bones from the one in `slot`.
pub fn followersOf(slot: u32, out: *std.ArrayList(Live)) error{OutOfMemory}!void {
    const at = leader_at orelse return;
    for (0..ue.objects.countPlain()) |i| {
        const obj = ue.objects.getPlain(i);
        if (!ue.isLive(obj, skinned)) continue;
        // A weak pointer, its object's index first
        if (ue.mem.live(i32, obj + at) != @as(i32, @bitCast(slot))) continue;
        try out.append(gpa, .{ .component = obj, .slot = @intCast(i) });
    }
}

fn isWanted(wanted: []const Live, slot: u32) bool {
    for (wanted) |m| if (m.slot == slot) return true;
    return false;
}

/// Every bone, every frame, at full detail, set each update. True if new.
fn holdOne(m: Live) bool {
    const mem = ue.mem;
    const c = m.component;
    var new = false;
    const h = for (held.items) |*h| {
        if (h.mesh.component == c and h.leader == null) break h;
    } else blk: {
        held.append(gpa, .{
            .mesh = m,
            .uro = if (off.uro) |b| mem.live(u8, c + b.offset) & b.mask != 0 else false,
            .interval = if (off.interval) |i| mem.live(f32, c + i) else 0,
            .lod = if (off.forced_lod) |l| mem.live(i32, c + l) else 0,
        }) catch return false;
        new = true;
        break :blk &held.items[held.items.len - 1];
    };
    h.leader = null;
    if (off.uro) |b| {
        const v = mem.live(u8, c + b.offset);
        if (v & b.mask != 0) mem.setLive(u8, c + b.offset, v & ~b.mask);
    }
    if (off.interval) |i| if (mem.live(f32, c + i) != 0) mem.setLive(f32, c + i, 0);
    if (off.forced_lod) |l| if (mem.live(i32, c + l) != 1) {
        U.SkinnedMeshComponent.SetForcedLOD(@ptrFromInt(c), 1).check() catch {};
    };
    return new;
}

/// Meshes copying a held one's bones, ticked through a pause.
fn holdFollowers() void {
    var found: std.ArrayList(Live) = .empty;
    defer found.deinit(gpa);
    const n = held.items.len;
    for (0..n) |k| {
        const h = held.items[k];
        if (h.leader != null) continue;
        found.clearRetainingCapacity();
        followersOf(h.mesh.slot, &found) catch return;
        for (found.items) |f| {
            const known = for (held.items) |x| {
                if (x.mesh.component == f.component) break true;
            } else false;
            if (!known) held.append(gpa, .{ .mesh = f, .leader = h.mesh.slot }) catch return;
        }
    }
}

fn freeze(h: *Held) void {
    if (h.frozen != null) return;
    const rate_at = off.rate orelse return;
    const mem = ue.mem;
    const c = h.mesh.component;
    const follows = h.leader != null;
    const tickable = if (off.tick_bit) |b| mem.live(u8, c + b.offset) & b.mask != 0 else false;
    h.frozen = .{ .rate = if (follows) 0 else mem.live(f32, c + rate_at), .tickable = tickable };
    if (!follows) mem.setLive(f32, c + rate_at, 0);
    if (!tickable) U.ActorComponent.SetTickableWhenPaused(@ptrFromInt(c), true).check() catch {};
}

fn thaw(h: *Held) void {
    const was = h.frozen orelse return;
    h.frozen = null;
    const c = h.mesh.component;
    if (h.leader == null) ue.mem.setLive(f32, c + off.rate.?, was.rate);
    if (!was.tickable) U.ActorComponent.SetTickableWhenPaused(@ptrFromInt(c), false).check() catch {};
}

fn release(h: *Held) void {
    thaw(h);
    if (h.leader != null) return;
    const mem = ue.mem;
    const c = h.mesh.component;
    if (off.uro) |b| {
        const v = mem.live(u8, c + b.offset);
        mem.setLive(u8, c + b.offset, if (h.uro) v | b.mask else v & ~b.mask);
    }
    if (off.interval) |i| mem.setLive(f32, c + i, h.interval);
    if (off.forced_lod) |l| if (mem.live(i32, c + l) != h.lod) {
        U.SkinnedMeshComponent.SetForcedLOD(@ptrFromInt(c), h.lod).check() catch {};
    };
}

fn declared(find: anytype) ?usize {
    const o = find() orelse return null;
    return if (o.* == 0) null else o.*;
}

fn bit(find: anytype) ?U.UnrealBit {
    const b = (find() orelse return null).*;
    return if (b.mask == 0) null else b;
}
